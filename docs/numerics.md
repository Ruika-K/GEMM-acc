# Numerics of the int8 datapath

This note fixes the arithmetic of the output requantisation (int32 to int8,
with ReLU) before it is implemented: the formula, the widths, the rounding,
the parameters and where they live. The numbers marked *measured* come from
`model/explore_requant.py`: a float MLP 784-128-10 trained on MNIST (97.49 %
top-1 on the 10 000 test images), quantised in several ways. They are an
exploration; the end-to-end results will come from the bit-accurate model and
the RTL.

## 1. Quantisation scheme

A real value `r` is stored as an integer `q` with a scale `s` and a zero point
`zp`:

```
r = s * (q - zp)
```

| Tensor | Type | Zero point | Scale |
|---|---|---|---|
| Weights | int8, -127 .. 127 | 0 (symmetric) | per tensor: `max|W| / 127` |
| Activations (layer inputs) | int8, -128 .. 127 | any, per tensor | from the calibrated range |
| Bias | int32 | 0 | `s_in * s_w` |
| Accumulator | int32 | 0 | `s_in * s_w` |

**Weights symmetric, activations asymmetric.** The array computes
`sum_k A[i][k] * B[k][j]` and has no hardware to subtract zero points. Expand
the product of a layer with input zero point `zp_in` and weight zero point
`zp_w`:

```
sum_k (A[i][k] - zp_in) * (B[k][j] - zp_w)
  = sum_k A[i][k] B[k][j]  -  zp_in * sum_k B[k][j]  -  zp_w * sum_k A[i][k]  +  K zp_in zp_w
```

* `zp_in * sum_k B[k][j]` depends only on the column `j` and on the weights,
  both known before the run. It is folded into the bias:
  `bias_q[j] = round(bias[j] / (s_in s_w)) - zp_in * sum_k B[k][j]`. It costs
  nothing in hardware.
* `zp_w * sum_k A[i][k]` depends on the input row, which is only known at run
  time. It would need a row sum next to the array. With `zp_w = 0` the term
  and the last one disappear.

So the zero point is free for activations and expensive for weights; the
scheme takes the free one.

**Why use the zero point at all.** All four variants reach the same accuracy
on this network (*measured*: 97.46 - 97.51 % against 97.49 % in float; the
differences are a handful of images). The asymmetric form wins on two points
that do not depend on the network:

* **The input layer is exact.** An MNIST pixel `p` (0 .. 255) with the float
  input `p / 255` becomes `q = p - 128`, `s = 1/255`, `zp = -128`, with no
  rounding at all. The symmetric form has to round `p * 127 / 255`.
* **ReLU outputs use all 256 codes.** After ReLU nothing is negative; with
  `zp = 0` the codes -128 .. -1 are never used, which is one bit lost on every
  hidden activation. With `zp = -128` the real 0 is code -128 and the range
  `0 .. max` gets all of -128 .. 127.

The price is a larger bias: with `128 * sum_k B[k][j]` folded in it reaches
0.67 M in the first layer (*measured*), against 4.4 k without it. Both fit int32 with room to
spare (section 4). The symmetric form stays available: it is `zp_out = 0`.

**Per-tensor, not per-channel, weight scales.** *Measured*: per-channel
scales change top-1 by +0.01 pp (asymmetric) and +0.05 pp (symmetric), and
agreement with the float network by +0.01 / -0.04 pp: nothing that this test
set can tell apart. In hardware, per-channel scaling needs one `(M0, S)` pair
per output column, i.e. a parameter memory of `N` entries and a load stream
for it (an extra SRAM macro on the chip). Per-channel scales matter for
networks whose channels have very different ranges, typically convolutions
with batch normalisation folded in; this MLP is not one. The RTL is
per-tensor; per-channel stays in the numpy model as a measured alternative.

## 2. Requantisation formula

For every element of `C` (one output of a layer, before the next layer):

```
y   = round_half_up(acc * M0 / 2^S)         M0, S: the scale, section 3
out = clamp(y + zp_out, lo, hi)             zp_out, lo, hi: int8
```

with `M0 * 2^-S ~= M_real = s_in * s_w / s_out`. In integers:

```
y = (acc * M0 + 2^(S-1)) >> S               >> is the arithmetic shift (floor)
```

**ReLU is the lower clamp.** The real value 0 is the code `zp_out`, so
`lo = zp_out` is ReLU and `lo = -128` is no activation function. `hi` is
normally 127; `hi = zp_out + round(6 / s_out)` would be ReLU6, for free.

**Softmax does not care about the zero point of the logits.** The softmax of
Reset 2 subtracts the maximum of the row first, and `zp_out` cancels in
`x - max`. The logit layer can therefore use the asymmetric form like the
others.

## 3. The scale: M0 and S

`M_real` is a real number, in practice well below 1 (*measured*: 4.2e-4 for
the first layer, 1.5e-3 for the second, i.e. about `2^-11` and `2^-9`). It is
written as

```
M_real ~= M0 * 2^-S,    2^15 <= M0 < 2^16   (M0 unsigned, 16 bits, normalised)
```

Computed offline: with `M_real` in `[2^e, 2^(e+1))`, `S = 15 - e` and
`M0 = round(M_real * 2^S)`; if that rounds up to `2^16`, take `M0 = 2^15` and
`S - 1`. In float64, on the host.

**Error bound.** Rounding `M0` costs at most half a step, `2^-S / 2`, and the
step is at most `2^-15` of `M0 * 2^-S`, so the relative error of the scale is

```
|M0 2^-S - M_real| / M_real  <=  (2^-S / 2) / (2^15 2^-S)  =  2^-16
```

The output error before the final rounding is `|acc| * |delta M| = |y| *
2^-16`. Any `y` that does not saturate has `|y| <= 255` (the int8 range plus
any zero point), so the error is below `255 * 2^-16 < 2^-8` LSB. It can only
change the result where the exact value lies within `2^-8` LSB of a rounding
boundary, and then by one LSB. *Measured* against requantisation with the
exact float scale: 0.010 % of the first layer's outputs differ (by 1 LSB)
with 16 bits, 0.05 % with 12, 2.9 % with 8; top-1 stays within
97.46 - 97.50 % for every width from 6 bits up. The final rounding itself contributes the usual 0.5 LSB; 16 bits make the
scale's share of the error negligible next to it, at the cost of a 32 x 16
multiplier where 12 bits would need 32 x 12.

**Range of S: 16 .. 47.** `S >= 16` is `M_real < 1`, i.e. `s_out > s_in s_w`:
the output step is coarser than the accumulator step. The opposite would give
the int8 output a finer resolution than the int32 sum it comes from, which no
sensible quantisation does. `S <= 47` is `M_real >= 2^-32`. *Measured*: 27
and 25 for the two layers (24 - 28 over all four variants). The range keeps the shifter small: a fixed shift of 15 plus a variable
shift of 0 .. 31 (section 5).

**This is not TensorFlow Lite's formula.** TFLite's reference kernel takes a
31-bit `M0`, multiplies with a rounding "doubling high multiply" and then
does a rounding shift: two roundings. Here there is one rounding, which is
simpler and slightly more accurate, but not bit-identical to TFLite. The
golden model is our own (section 6), so that is fine; it matters only if
TFLite outputs are ever compared bit for bit.

## 4. Widths

| Quantity | Bound | Bits |
|---|---|---|
| `acc` | `ACC_W = 32`, signed; *measured* at most 0.99 M (2^19.9) | 32 |
| `M0` | `< 2^16`, unsigned | 16 |
| `acc * M0 + 2^(S-1)` | `< 2^47 + 2^46` in magnitude | 49, signed |
| `p >> S` | `< 2^48 / 2^16 = 2^32` | 33, signed |
| the same, saturated | -256 .. 255 | 9 |
| `lo - zp_out`, `hi - zp_out` | -255 .. 255 | 9 |
| the clamped value | `lo - zp_out .. hi - zp_out` | 9 |
| `+ zp_out` | `lo .. hi` | 8 |

The accumulator bound of `docs/spec.md` (26 bits for int8 and `K_MAX = 1024`)
plus the folded zero point term (`128 * 1024 * 127 < 2^24`) and the real bias
(4.4 k *measured*) stays below 2^26: there is no overflow to worry about in int32.

Nothing after the shift has to be wider than 9 bits. The clamp and the zero
point change places:

```
clamp(y + zp, lo, hi)  ==  clamp(y, lo - zp, hi - zp) + zp
```

(adding `zp` shifts the value and both bounds alike). `lo - zp` and `hi - zp`
lie in -255 .. 255, so the shifted value `y` can be saturated to -256 .. 255
first: a `y` above 255 clamps to `hi - zp` as 255 does, one below -256 to
`lo - zp` as -256 does. And the final `+ zp` can be done modulo 2^8, because
its result lies in `lo .. hi`, inside int8.

## 5. Rounding

**Round half up**: `floor(x + 1/2)`, i.e. ties go towards plus infinity:
1.5 to 2, -1.5 to -1, 2.5 to 3, -2.5 to -2.

| `acc` | `M0`, `S` | exact | `y` |
|---|---|---|---|
| 3 | 32768, 16 | 1.5 | 2 |
| -3 | 32768, 16 | -1.5 | -1 |
| 5 | 32768, 16 | 2.5 | 3 |
| -5 | 32768, 16 | -2.5 | -2 |
| -1 | 32768, 16 | -0.5 | 0 |

These are the tie vectors of the testbench.

Why not round half to even (no bias on ties) or half away from zero (the
symmetric choice): both need to know that the dropped bits are exactly a
half, an OR over `S - 1` bits with `S` variable, and away-from-zero also needs
the sign. Round half up is one adder. Its bias is only on exact ties, and an
exact tie needs the low `S` bits of `acc * M0` to be exactly `2^(S-1)`: with
`S` around 27 that is a probability of about `2^-27` per output for data that
is not constructed for it. *Measured*: no tie in 2.56 M outputs.

**In hardware**, the constant `2^(S-1)` is added in the multiplier: it is a
17th row of the compressor tree that sums the 16 partial products of
`acc * M0`. A tree of 16 rows and one of 17 both take 6 levels, so the row
is free, and it saves an add after the shift. The constant depends only on
`S`, which does not change during a run, and is registered ahead.

A first version avoided the moving constant with the identity

```
(p + 2^(S-1)) >> S  ==  ((p >> (S-1)) + 1) >> 1
```

(write `p = q 2^(S-1) + r` with `0 <= r < 2^(S-1)`: the left side is
`floor((q+1)/2 + r/2^S)`, and `r/2^S < 1/2` never reaches the next integer,
so both sides are `floor((q+1)/2)`). It is correct, and it is still checked
by `model/test_quant.py`, but its `+ 1` is a 12-bit increment after the
shift, and at the slow corner that increment made the slowest stage
(section 7).

**In the golden model**, `>>` on Python or numpy integers is the floor shift,
the same as the arithmetic shift in hardware. Never `np.round` there: it
rounds half to even. (Offline steps such as quantising weights or computing
`M0` may use any rounding; they produce parameters, not outputs.)

## 6. Where the parameters live, and the interface

Per tensor, so they are registers in the CSR block, write-protected while
`BUSY` or `LOADING` like the dimensions:

| Offset | Name | Fields |
|---|---|---|
| 0x14 | `CFG` | `[0] BIAS_EN` `[1] REQ_EN` (new) |
| 0x20 | `QSCALE` | `[15:0] M0` `[21:16] S` (16 .. 47) |
| 0x24 | `QOUT` | `[7:0] ZP_OUT` `[15:8] LO` `[23:16] HI`, all signed |

`START` with `REQ_EN` set and `S` outside 16 .. 47 or `LO > HI` is rejected
and sets `ERR`, like a bad dimension.

* **Where:** after `gemm_out`, on the element stream, as a pipeline of its own
  with valid / ready. Not before the output FIFO: the credit logic counts on
  a fixed latency from the array to the FIFO. Not inside `gemm_out`: its pop
  of the FIFO head is the slowest path of the chip. After `gemm_out` there is
  one element per cycle, so one multiplier is enough.
* **Output format unchanged:** one element per `m_axis` beat, the int8 result
  sign-extended to 32 bits. With `REQ_EN = 0` the stage passes the int32
  results through, and the accelerator behaves as before, 2 cycles later.
* **`DONE`, `TLAST` and `CYCLES`** must come from the end of the new stage,
  not from `gemm_out`: `DONE` has to be visible to a register read issued
  after the host has seen `TLAST`.
* **Tile period:** the stage sits after the array and the credit loop, so
  `K + 2 ROWS - 1` is unchanged. A run gets longer by the latency of the
  stage, once per run (a few cycles), not once per tile.
* **Pipeline** (`rtl/gemm_requant.sv`): input register; `acc * M0 + 2^(S-1)`
  as two rows from a 3:2 compressor tree, over two stages; the 49-bit add of
  the two rows, over two stages; the shift by `S`; the saturation to 9 bits,
  over two stages; the comparisons with `lo - zp` and `hi - zp`; `+ zp` in
  8 bits and the choice of the clamp; a 12-entry output FIFO. Latency 11
  cycles, one element per cycle (section 7 for how it got there). With
  `REQ_EN = 0` the int32 values go from the input register straight to the
  FIFO, 2 cycles.

## 7. Implementation and verification

**Bit accuracy.** `model/quant.py` is the reference: integer numpy, `>>` for
the floor shift, no `np.round` on any output. `model/test_quant.py` checks
the RTL's way of computing it (16 partial products and the rounding row,
fixed plus variable shift, 9-bit saturation, clamp to `lo - zp .. hi - zp`,
`+ zp` modulo 2^8) against the
reference on 2358 edge cases, among them 504 exact ties covering every `S`
from 16 to 47, and on 200 000 random cases. The same edge cases and ties, and
random cases under stalls, run through `gemm_requant` in simulation
(`tb/test_gemm_requant.py`), for `ACC_W` = 32 and 20.

**The tests catch errors.** Deliberate changes to the RTL, each run against
the testbench. In the first version: rounding without the `+ 1`, the upper
saturation bound at 255 instead of 2047, the variable shift off by one, and
the zero point subtracted instead of added. In the present one: no rounding
row, `lo + zp` instead of `lo - zp`, and the saturation looking at one bit
too few, and in version 4 the carry between the two halves of the add
dropped. Every one failed the edge and random tests. Two changes passed, as
they must: in the first version the lower saturation bound at -2047 instead
of -2048 (with that margin the outputs are the same), and in version 4 the
saturation test without its top bit (bit 32 of the shifted value always
equals bit 31: the value is below 2^31 in magnitude, the extra bit is the
room for the rounding constant).

**Timing before layout.** `syn/asic/run.py requant`: the stage alone,
mapped like the chip (ABC script `ABC_DELAY`, 3 ns target at the typical
corner), timed with OpenSTA.

| Version | Latency | Slow corner | Typical corner | Area |
|---|---|---|---|---|
| 1: whole compressor tree in one stage, enables on every register | 7 | 117 MHz | 242 MHz | 63 200 um2 |
| 2: tree over two stages, no enables after the input register | 8 | 131 MHz | 281 MHz | 66 500 um2 |
| 3: rounding row in the tree, clamp before the zero point | 9 | 136 MHz | 307 MHz | 76 000 um2 |
| 3 with `synth -noabc`, chip's ABC script | 9 | 145 MHz | 296 MHz | 76 100 um2 |
| 3 with `synth -noabc`, Yosys' default ABC script | 9 | 67 MHz | 128 MHz | 73 900 um2 |
| 4: add and saturation over two stages each, clamp after the add, direct pass-through | 11 | **188 MHz** | 382 MHz | 73 100 um2 |

The slowest path of version 1 ran from the input register through the whole
tree into the register of its two rows: 0.73 ns clock to output, 0.64 ns
for the fanout of one bit of acc to its 16 partial products, about 1 ns per
level of the tree (two 4-input ORs of 1.5 ns each among them), and 0.53 ns
for the enable multiplexer of the register. A level per nanosecond matches
the PE: its multiplier tree of 4 levels plus the accumulate stage makes
179 MHz at the slow corner before layout (`mac_m4`). Version 2 therefore got
a register in the middle of the tree, and its data registers after the
input register load every cycle instead of under an enable.

In version 2 the tree was no longer the problem (both halves 189 - 218 MHz,
the 48-bit add 168 MHz, the shift 267 MHz). The two slowest stages were the
small ones at the end: the saturation with the 12-bit `+ 1` of the rounding
(131 MHz) and the 13-bit add of the zero point followed by two comparisons
(142 MHz). Carry chains of 12 and 13 bits after a multiplexer, in a flow
that maps them to ripple chains (the same effect as in the control logic,
`docs/results.md`), at a corner where a 4-input OR takes 1.5 ns. Version 3
removes both chains instead of adding stages for them: the rounding
constant goes into the tree, and the clamp moves in front of the zero point
(sections 4 and 5), which leaves a 9-bit comparison and an 8-bit add.

That bought little: in version 3 the saturation alone, a test whether 25
bits are all equal followed by a 9-bit multiplexer, still made 136 MHz, the
9-bit comparison 166 MHz, the 49-bit add 154 MHz.

**The flow is not the cause.** The suspect was the quick ABC pass at the end
of Yosys' `synth`, which turns prefix adders into chains (a lone 48-bit add,
below). Without it (`synth -noabc`, rows 4 and 5 of the table) the stage
made 145 MHz with the chip's ABC script and 67 MHz with Yosys' default one,
whose 49-bit add took 12 ns. Small gains in some stages, losses in others:
the chip flow stays as it is.

**The cells are.** The slowest path of version 3 was the 25-bit test, mapped
as a chain `or4 -> or3 -> or4 -> or4` of 1.50, 0.97, 1.42 and 1.31 ns, then a
multiplexer. ABC maps at the typical corner, where a 4-input OR is fast; at
the slow corner, with its stack of four PMOS transistors, it is 2.5 - 3 times
slower, more than the 2.1 of the chip as a whole (version 3: 307 against
136 MHz). Such logic has to be cut by hand, as the control logic was
(`gemm_dcnt`, `gemm_rem`).

**The target.** The chip runs at 197 MHz after layout because that is the
speed of the PE (179 MHz at the slow corner before layout, `mac_m4`, 198
after). A stage of the requantisation that is slower than the PE before
layout is likely to become the chip's slowest path after it. Every stage of
the requantisation is therefore cut to at least the PE's speed before
layout. Version 4: the 49-bit add in two halves of 24 and 25 bits with a
registered carry (as `gemm_cpa` does at the array edge); the saturation in
two stages, all-zero and all-one flags of groups of 4 bits, then their
combination; the comparisons alone in their stage, and the clamp's choice
after the 8-bit add of the zero point (the add is only chosen when its
result lies in `lo .. hi`). The first half of the tree, at 177 MHz, is left
as it is. Version 4 also sends the int32 values of `REQ_EN = 0` from the
input register straight to the output FIFO, instead of through 9 stages of
registers.

Version 4 makes 188 MHz at the slow corner before layout, above the PE's 179.
The stages now lie close together: the clamp and zero point 188, the first
half of the tree 198 - 211, the high half of the add 199, the second half of
the tree 204, the output FIFO 214 MHz. 1080 flip-flops, 73 100 um2, about
17 % on top of the chip's standard cells.

`syn/asic/stage_slack.py requant` lists the worst slack into every register
of the stage, by name, so that the next slowest stage shows at once.

An estimate made here before the first run, with Yosys and ABC at the
typical corner only and no static timing analysis, had version 1 at
about 4.5 ns at the slow corner. It was off by almost a factor of two: it
left out the clock-to-output and setup times, the fanout of acc, and the
enable multiplexers, and assumed a typical-to-slow factor from the whole
chip. Two things from it still hold:

* The Booth version (two 32 x 8 products) came out at 3.44 ns at the
  typical corner against 2.05 - 2.28 ns for the compressor tree, with the
  same flow: its final adders are ripple-carry chains.
* A lone 48-bit add took 4.78 ns with Yosys' `synth` as is and 1.86 ns with
  `synth -noabc`: the quick ABC pass at the end of `synth` turns the Sklansky
  prefix tree back into a ripple chain before the mapping for delay. The
  chip flow knows this effect (`ABC_DELAY` in `syn/asic/run.py`, for the
  control logic), and the stage is synthesised with that script.

**Area.** In the table, from `syn/asic/run.py`, before layout. Version 2
has 977 flip-flops, a third of them the middle of the tree (6 rows of 48
bits); the chip's standard cells take 0.42 mm2, so the stage adds about
16 % to them. An estimate made here with Yosys alone (45 100 um2 for a
version close to 1) was a third too low.

**Cycles.** A run takes 11 cycles more than before, once; with `REQ_EN = 0`,
2 cycles more. The tile period is the same (the `throughput` test, 16 tiles of
a 4 x 4 array: 31 cycles per tile with and without the stage).

**The chip, with older tools.** The chip with the stage (`chip_8_m4`) and
without it (`chip_8_m4_base`, `REQUANT = 0`) went through the whole flow in
a cloud session, with the same tools for both: OpenROAD 2.0-12381 and
OpenSTA 2.5.0 (both 2024-02), Yosys 0.71, Magic 8.3.465, Netgen 1.5.272,
KLayout 0.28.16, open_pdks 1.0.471, SRAM macros of VLSIDA/sky130_sram_macros
965df15. The flow is written for OpenROAD 26Q3; a layer outside the
repository renamed or dropped the options the old tools do not know, and
worked around three of their faults: detailed routing crashed on the wider
SRAM clock-tree wires (non-default rule; dropped, those wires keep the
default width), the antenna repair after detailed routing stopped with an
error (skipped; the nets left are counted below), and OpenSTA did not finish
the slow-corner reports inside OpenROAD (the routed layout is written before
them; the numbers below come from `sta_flat.tcl`, as in the flow). These
numbers compare the two chips; the chip's own numbers are those of the
OpenROAD 26Q3 run in `syn/asic/pnr_results.csv` and `signoff_results.csv`,
where the stage is not yet included.

| | without the stage | with the stage | difference |
|---|---|---|---|
| synthesis: area / flip-flops / slow corner | 757 949 um2 / 13 761 / 143 MHz | 831 235 um2 / 14 842 / 144 MHz | +73 286 um2 / +1 081 |
| after layout: standard cells and macros | 5 131 097 um2 | 5 214 510 um2 | +83 413 um2 (+1.6 %) |
| die, utilisation | 9.89 mm2, 53 % | 9.89 mm2, 53 % | 0 |
| slow corner after layout (worst path) | 148 MHz (`u_load`, -1.771 ns) | 172 MHz (`u_load`, -0.800 ns) | |
| worst path into the stage, slow corner | | -0.459 ns = 183 MHz (`p4_q`) | |
| routing DRC | 0 | 0 | 0 |
| KLayout DRC | 1 156 (li.3, li.1) | 1 229 (li.3, li.1) | +73 |
| LVS | do not match | do not match | |
| antenna nets left | 341 | 351 | +10 |
| gate-level simulation, registers at 0 / at 1 | 19 / 12 of 19 pass (see below) | 19 / 19 of 19 pass | |

What these numbers say:

* **Timing.** In both chips the slowest path is in the loader (`u_load`),
  not in the stage. The old `repair_timing` gives up early (in the chip with
  the stage: 1 006 endpoints over the period, 11 buffers inserted, 31 cells
  resized), so where each run ends depends on chance: that the chip with the
  stage comes out faster than the one without says nothing about the stage.
  What counts is that the stage's slowest path after layout (183 MHz, the
  high half of the 49-bit add, `p4_q`) is faster than the rest of the chip.
  Whether it stays above 197 MHz needs the OpenROAD 26Q3 run.
* **Sign-off.** These tools do not reproduce a clean sign-off even for the
  unchanged PE macro (KLayout 18 li.3, LVS no match; clean with 26Q3), so
  they cannot show that the chip is clean. Every KLayout violation outside
  the PE macro lies on a filler or decap cell (1 138 of 1 138 without the
  stage, 1 211 of 1 211 with it), none on a logic cell; their number follows
  the number of decap cells. LVS fails on two things of the tools: Magic
  names the pins of the antenna diode device `1`/`2` where the PDK's SPICE
  says `anode`/`cathode`, and the extraction connects signal nets to the
  power pins of decap cells, the cells of the li violations. The stage adds
  no new kind of violation.
* **Gate-level simulation.** The routed netlist with the stage passes all 19
  tests, the four of the stage included (`requant_runs` alone 102 us of
  simulated time), with all registers starting at 0 and at 1. The chip
  without the stage fails 12 tests with registers starting at 1: the test
  bench's clock has an edge at time 0, before the zero-delay netlist has
  settled, and registers capture X there. The A read address of `gemm_seq`
  (`a_addr_q`, not reset; `start` clears it) keeps the X: bit 9's next value
  is `(t1 & t2) | ...`, where `t1` and `t2` both depend on the bit and their
  product is 0 while `start` is 1, but X & X stays X in simulation. The X
  reaches the read chip select of the A memory and from there the outputs.
  With the clock held off until 50 ps (the edge at time 0 removed, nothing
  else changed) all 19 tests pass with registers at 0 and at 1. Whether
  a register catches the X at time 0 depends on the netlist (the depth of
  its buffering in delta cycles), so it can come back with any new layout.

## 8. Open points

* The stage in the chip with OpenROAD 26Q3: place and route, gate-level
  simulation, sign-off. Until then: PE macro signed off clean, the chip with
  the stage in progress. The chip ran at 197 MHz without the stage.
* Gate-level simulation: remove the clock edge at time 0 in the wrapper of
  `syn/asic/gls.py` (see section 7), so that the X captured there cannot
  survive in registers that are not reset; or reset `a_addr_q` (and the
  other address registers of `gemm_seq`) in the RTL.
* Per-channel scaling, if there is time at the end (it is in the cut list):
  a memory of `(M0, S)` per column, loaded like the bias, read with the
  column index that `gemm_out` already knows.
