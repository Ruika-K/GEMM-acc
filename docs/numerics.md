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
| `acc * M0` | `< 2^31 * 2^16 = 2^47` in magnitude | 48, signed |
| `y` after the shift | `< 2^47 / 2^16 = 2^31` | 32, signed |
| `y + zp_out` before the clamp | see below | 10 after saturation |

The accumulator bound of `docs/spec.md` (26 bits for int8 and `K_MAX = 1024`)
plus the folded zero point term (`128 * 1024 * 127 < 2^24`) and the real bias
(4.4 k *measured*) stays below 2^26: there is no overflow to worry about in int32.

The adder for the zero point does not have to be 32 bits wide: `y` is first
saturated to -512 .. 511. That is exact, because `|zp_out| <= 128`: any `y`
outside -512 .. 511 gives `y + zp_out` outside -384 .. 383, which the clamp
to int8 sends to the same bound as the saturated value does.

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

**In hardware**, the constant `2^(S-1)` moves with `S`. The same result
without it:

```
(p + 2^(S-1)) >> S  ==  ((p >> (S-1)) + 1) >> 1
```

Proof: write `p = q 2^(S-1) + r` with `0 <= r < 2^(S-1)`. The left side is
`floor((q+1)/2 + r/2^S)`. If `q+1` is even, `(q+1)/2` is an integer and
`r/2^S < 1/2` does not reach the next one; if it is odd, `(q+1)/2` is a half
and `r/2^S < 1/2` does not reach the next integer either. Both cases give
`floor((q+1)/2)`, the right side. So: shift by `S - 1`, add 1, drop one more
bit. With `S - 1 = 15 + (S - 16)`, the shift is a fixed 15 (wiring) and a
variable 0 .. 31.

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
  results through, and the accelerator behaves exactly as before.
* **`DONE`, `TLAST` and `CYCLES`** must come from the end of the new stage,
  not from `gemm_out`: `DONE` has to be visible to a register read issued
  after the host has seen `TLAST`.
* **Tile period:** the stage sits after the array and the credit loop, so
  `K + 2 ROWS - 1` is unchanged. A run gets longer by the latency of the
  stage, once per run (a few cycles), not once per tile.
* **Pipeline (to be fixed in the RTL, against 197 MHz at the slow corner):**
  the 32 x 16 multiplication in two stages (for example two 32 x 8 partial
  products, added in the second), then the shift, then round, saturate, add
  the zero point and clamp.

## 7. Open points for the RTL

* The number of pipeline stages: decided by synthesis of the stage alone at
  the slow corner, before it goes into the chip.
* Per-channel scaling, if there is time at the end (it is in the cut list):
  a memory of `(M0, S)` per column, loaded like the bias, read with the
  column index that `gemm_out` already knows.
