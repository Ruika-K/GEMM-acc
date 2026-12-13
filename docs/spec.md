# GEMM accelerator specification

Status legend: **[done]** implemented and verified in simulation,
**[planned]** specified but not implemented yet.

## 1. Function

```
C[M x N] = A[M x K] * B[K x N] + bias[N]
```

* A, B: signed integers, `DATA_W` bits (default int8).
* bias: optional signed vector, `ACC_W` bits, added to every row of C. This is
  the fully connected layer of a quantised network: `M` input vectors, `K`
  inputs, `N` outputs.
* C: signed, `ACC_W` bits; or, with the output requantisation on
  (`CFG.REQ_EN`), int8:

  ```
  C8[i][j] = clamp(((C[i][j] * M0 + 2^(S-1)) >> S) + ZP_OUT, LO, HI)
  ```

  with `M0`, `S`, `ZP_OUT`, `LO`, `HI` from registers (section 5.2). This is
  the output stage of a quantised layer; ReLU is `LO = ZP_OUT`. The arithmetic
  is derived in [numerics.md](numerics.md), and `model/quant.py` is its
  bit-accurate reference.

`M`, `K` and `N` are run-time values; the array size is a compile-time value.
Matrices larger than the array are processed tile by tile.

`gemm_core`, the engine underneath, supports a full `M x N` addend D rather
than a bias vector. The top level only exposes the bias form because a full D
costs `M x N x ACC_W` bits of memory for little practical use.

The BLAS scalars `alpha` and `beta` are deliberately not supported: they cost
two extra multipliers per output and quantised inference does not need them.

## 2. Architecture

```
            +------+        +-----------+
 s_axis --> | load | -----> | A/B/bias  | ---+
            +------+        | memories  |    | a, b, d
                            +-----------+    v
            +------+   cmd, read addresses +------+  rows  +-----+
 s_axi  --> | csr  | --start--> | seq | -> | core | -----> | out | --+
            +------+                       +------+        +-----+   |
                                                    +---------+      |
                                          m_axis <-- | requant | <--+
                                                    +---------+
```

Inside `gemm_core`:

```
          +------+   beats   +----------+     +-------+     +---------+
 cmd ---> | ctrl | --------> | input    | --> | skew  | --> |  array  |
 d, ab -> |      |           | register |     | lines |     |         |
          +------+           +----------+     +-------+     +---------+
             ^ credit                                            |
             |                 +------+     +---------+          |
 c  <--------+-----------------| FIFO | <-- | de-skew | <--------+
                               +------+     +---------+
```

| Module           | Role |
|------------------|------|
| `gemm_mac`       | Multiply-accumulate datapath of a PE |
| `gemm_mac_cs`    | The same without a carry-propagate adder in the multiplier (`MUL_CS = 1`) |
| `gemm_pe`        | Processing element: forwarding registers around a `gemm_mac` |
| `gemm_cpa`       | Pipelined adder at the north edge, only with `ACC_SEG > 0` |
| `gemm_array`     | `ROWS x COLS` mesh of PEs, no skew logic |
| `gemm_delay`     | Fixed delay line used for skew and de-skew |
| `gemm_fifo`      | Output FIFO |
| `gemm_ctrl`      | Tile sequencer and output credits |
| `gemm_core`      | One-tile engine: the modules above |
| `gemm_mem`       | Operand memory, one word per array edge |
| `gemm_load`      | Writes the row-major input stream into the memories |
| `gemm_tile_iter` | Walks the tiles of a matrix |
| `gemm_dcnt`      | Down-counter that only reports when it reaches 1 (loader) |
| `gemm_seq`       | Feeds commands, operands and bias to the core |
| `gemm_out`       | Serialises result rows |
| `gemm_requant`   | Output requantisation, int32 to int8 (2.7) |
| `gemm_csr`       | AXI4-Lite registers |
| `gemm_top`       | Top level |

All of it is **[done]**.

### 2.1 Output-stationary systolic array

Each PE owns one element of C and accumulates it in place.

| Signal            | Direction      | Registered per PE |
|-------------------|----------------|-------------------|
| A operand + valid | west -> east   | yes               |
| B operand         | north -> south | yes               |
| shift control     | west -> east   | yes               |
| shift chain       | south -> north | (the accumulator) |

Accumulation happens inside a PE and uses none of these connections. The
shift chain is only used while `shift` is high: the accumulators of a column
then form a shift register that moves results north, out of the array, and
takes the next addend in from the south.

Every connection is between neighbouring PEs. The only signal with fan-out
larger than one PE is `shift_i`, which feeds the `ROWS` PEs of the west column.

Why output-stationary: the `K` dimension is unrolled in time, so `K` is not
limited by the array size. Only `M` and `N` have to be tiled.

### 2.2 Processing element

```
if (shift)          acc <= c_i;             // drain / preload
else if (mac_valid) acc <= acc + a * b;     // accumulate
```

`shift` has priority over accumulation. With `PE_PIPE = 1` the product is
registered before it reaches the adder, and the shift control is taken one
stage later as well, so that operands and shift control have the same latency
to the accumulator. The phase spacing rules in section 4 therefore do not
depend on `PE_PIPE`.

Only control registers (valid, shift) are reset. Operand, product and
accumulator registers are not: the shift phase that starts every tile
overwrites the accumulators.

**Saved carries (`ACC_SEG`).** The 32-bit adder in front of the accumulator is
the longest path of the plain PE. With `ACC_SEG = n > 0` it is cut into n-bit
segments, and the carry out of a segment is saved in a flip-flop and added to
the next segment one cycle later instead of rippling on in the same cycle:

```
segment s:  {carry_s+1, sum_s} <= sum_s + addend_s + carry_s
```

The accumulated value is then the stored sum plus the saved carries, each at
the bit position where its segment starts. Since accumulation is a running
sum, a carry that arrives a cycle late is not lost, it is just still pending.
The pending carries travel along the shift chain together with the sum (the
chain is `ACC_W + ceil(ACC_W / n) - 1` bits wide), and one pipelined adder per
column at the north edge (`gemm_cpa`) adds them in. `ACC_SEG = 1` is a full
carry-save accumulator. A preloaded addend enters with its carries at zero.

Seen from outside the array this changes one thing: results appear
`ceil(ACC_W / CPA_SEG)` cycles later (two with the defaults). The spacing
rules of section 4 and the tile period are the same.

**Multiplier without a final adder (`MUL_CS`).** A multiplier reduces its
partial products to two rows and then adds the two rows; that addition is the
other carry chain of the PE. With `MUL_CS = 1` the datapath is `gemm_mac_cs`,
which stops at the two rows:

```
stage 1   partial products -> 3:2 compressor tree -> two rows     [register]
stage 2   accumulator + two rows -> 3:2 compressor -> segmented add
```

The partial products are Baugh-Wooley, so every row in the tree is positive
and the tree needs no sign extension; the constant that makes up for the
inverted terms is split so that the rows add up to the product plus
`2^(2*DATA_W-1)`, which fits in `2*DATA_W` bits. The top bit of the two rows
is then rewritten in a way that gives two `ACC_W`-bit rows whose sum is the
sign-extended product, without the sign of that sum being known. The second
stage is the segmented addition described above, with one layer of full
adders in front. Combined with `ACC_SEG > 0` a PE has no carry chain longer
than `ACC_SEG` bits. Function and timing contract are those of `gemm_mac`.

### 2.3 Skew and de-skew

All beats are registered once at the core boundary and then delayed:

| Path | Delay (cycles) |
|------|----------------|
| A, row `i` (data and valid) | `i + IN_PIPE` |
| B, column `j` | `j + IN_PIPE` |
| D, column `j` | `j + PE_PIPE + IN_PIPE` |
| shift control | `IN_PIPE` |
| C, column `j` (after the array) | `COLS - 1 - j` |
| result tag (valid, last) | `COLS - 1 + PE_PIPE + IN_PIPE`, plus the latency of the final adders if `ACC_SEG > 0` |

`IN_PIPE` (default 0) adds the same number of stages to every line, so that
row 0 and column 0 get a register next to the array that does not also take
the operand from the memory; the chip uses 1. D is registered in every cycle
and masked per column after its register, by whether the shift beat takes D.

Data delay lines have no reset so that FPGA tools can map them onto
shift-register LUTs. Only the 1-bit valid and tag lines are reset.

### 2.4 Core controller

The controller knows nothing about skew. It issues two kinds of beats:

* **shift beat**: one step of the shift chains. It drains one row of the
  tile that was just computed and preloads one row of the next tile.
* **operand beat**: one column of A and one row of B.

```
IDLE --cmd--> SHIFT --ROWS beats--> MAC --K beats--> WAIT --ROWS-1 cycles--+
                ^                                                         |
                +---------------------------------------------------------+
```

* `SHIFT`: a beat is issued when the D row it needs is valid and an output
  FIFO slot is available for the result row it releases. Beats do not have to
  be consecutive.
* `MAC`: a beat is issued on every A/B handshake. A missing beat is simply an
  empty slot in the array.
* `WAIT`: the last array row receives its operands `ROWS - 1` cycles late.
* One command is buffered. If it is already waiting when a tile finishes, its
  preload shares the shift phase with the drain of that tile; otherwise the
  tile is drained on its own and the core returns to idle.

Nothing in the core is ever stalled by a global enable: a stalled stream only
means that fewer beats are issued.

**Output flow control.** A result row reaches the output FIFO `COLS + PE_PIPE`
cycles after the decision to release it, so a plain ready signal would arrive
too late. The controller keeps a credit counter, initialised to `OUT_DEPTH`,
decremented when a result row is released and incremented when a row leaves
the FIFO. The FIFO can never overflow.

### 2.5 Operand memories

The array consumes a column segment of A (`ROWS` elements) and a row segment of
B (`COLS` elements) in every operand beat. To deliver them in one cycle, each
memory word holds one such segment:

```
A[i][k]  ->  a_mem   [(i / ROWS) * K + k],  lane i % ROWS
B[k][j]  ->  b_mem   [(j / COLS) * K + k],  lane j % COLS
bias[j]  ->  bias_mem[ j / COLS         ],  lane j % COLS
```

* Words are written one lane at a time (byte-write-enable style), so the host
  can send plain row-major data and the loader needs no buffering.
* For a given tile, both read addresses are `base + k`: they simply count up.
  Moving to another tile adds `K` to a base register. No multiplier or divider
  is used anywhere in the address logic.
* Lanes beyond the matrix edge are never written. They hold stale data, which
  the core ignores (section 5.1).

Capacity: `ceil(M / ROWS) * K <= A_DEPTH`, `ceil(N / COLS) * K <= B_DEPTH`,
`ceil(N / COLS) <= BIAS_DEPTH`.

### 2.6 Tiling

Tiles are visited in row-major order: for each band of `ROWS` result rows, for
each group of `COLS` result columns. The last tile of a band or of a column
group may be smaller.

The four streams that touch the core (commands, operands, bias, results) each
own a `gemm_tile_iter` and advance it at their own pace. The command of the
next tile is therefore offered to the core while the current tile is still
computing, which is the condition for the drain / preload overlap of 2.4.

The operand stream uses the registered memory output as its holding stage: a
new word is read whenever that stage is empty or its beat is being accepted,
which gives one beat per cycle without an extra skid buffer.

### 2.7 Output requantisation

`gemm_requant` sits on the element stream after `gemm_out`, outside the core:
the tile period and the credit loop of the core are not affected, and a run
gets longer by its latency, once: 11 cycles with `REQ_EN`, 2 without.

```
  0  input register
  1  16 partial products of acc * M0 and 2^(S-1), 3:2 compressor tree to 6 rows
  2  the rest of the tree, to 2 rows
  3  add of the low 24 bits of the two rows, carry out
  4  add of the high bits: acc * M0 + 2^(S-1), 49 bits           (round half up)
  5  >> S: a fixed 16, then 0 .. 31
  6  all-zero / all-one flags of 4-bit groups of the bits above 8
  7  saturate to 9 bits
  8  compare with LO - ZP_OUT and HI - ZP_OUT
  9  + ZP_OUT in 8 bits, or LO, or HI
     output FIFO, 12 entries
```

* One element per cycle, one multiplier. The pipeline never stalls: like the
  core, the stage accepts an element only when its output FIFO is sure to
  have room for it, so its ready is a register. `gemm_out` pops the core's
  output FIFO with that ready, and that pop is the slowest path of the chip.
* The rounding constant `2^(S-1)` is a 17th row of the multiplier's
  compressor tree, and the clamp comes before the zero point:
  `clamp(y + zp, lo, hi) == clamp(y, lo - zp, hi - zp) + zp`. The constants
  depend only on the configuration and are registered ahead. The 9-bit
  saturation and the 8-bit add are exact; see [numerics.md](numerics.md).
* No stage has more than three levels of the tree, a 25-bit add, a 4-bit
  test or a 9-bit comparison: at the slow corner, and in this flow, a level
  of the tree takes about 1 ns and wide comparisons become chains of slow
  4-input ORs. The target is the PE's own speed before layout.
* The multiplier is a compressor tree and one add, like `gemm_mac_cs`: Yosys'
  Booth multiplier ends in a ripple-carry adder.
* With `REQ_EN` off, the int32 values go from the input register straight
  to the output FIFO.
* `DONE` and `CYCLES` end when the last element leaves the stage.

## 3. Parameters

| Parameter    | Default | Meaning |
|--------------|---------|---------|
| `DATA_W`     | 8       | Operand width, signed |
| `ROWS`       | 8       | Array rows (tile size in M) |
| `COLS`       | 8       | Array columns (tile size in N) |
| `ACC_W`      | 32      | Accumulator width, signed (at most 32) |
| `PE_PIPE`    | 1       | 1: register between multiplier and adder |
| `ACC_SEG`    | 0       | 0: plain accumulator adder. n: save a carry every n bits (1: full carry-save) |
| `MUL_CS`     | 0       | 1: multiplier without a final adder (`gemm_mac_cs`); meant to be used with `ACC_SEG > 0` |
| `CPA_SEG`    | 16      | With `ACC_SEG > 0`: bits added per cycle by the final adders |
| `K_MAX`      | 1024    | Largest K, sizes the K counter |
| `OUT_DEPTH`  | `ROWS`  | Output FIFO depth in rows |
| `IN_PIPE`    | 0       | Extra register stages between the input registers and the array (2.3) |
| `CLOCK_GATING` | 0     | 1: the clock of the core datapath (input registers, delay lines, array, output FIFO) stops while the core is idle; the controller keeps the free clock. ASIC only |
| `A_DEPTH`    | 1024    | A memory depth, words of `ROWS` elements |
| `B_DEPTH`    | 1024    | B memory depth, words of `COLS` elements |
| `BIAS_DEPTH` | 64      | Bias memory depth, words of `COLS` elements |
| `DIM_W`      | 16      | Width of the M, K, N registers |
| `REQUANT`    | 1       | Output requantisation stage (`gemm_requant`); 0: `gemm_out` drives `m_axis` directly |

Accumulator sizing: the largest product magnitude is `2^(2*DATA_W-2)`, so `K`
products fit in `2*DATA_W + ceil(log2(K))` bits. For int8 and `K_MAX = 1024`
that is 26 bits. The default of 32 leaves headroom for the bias and matches the
int32 bias convention of quantised networks.

`OUT_DEPTH` can be any value from 1. With `OUT_DEPTH >= ROWS` a whole tile can
be drained without waiting for the consumer.

## 4. Array timing contract

`gemm_array` has no skew logic. Whatever drives it must follow this contract;
in `gemm_core` that is the controller plus the delay lines. Cycle numbers refer
to the cycle in which a value is presented at an array edge.

**Operand slot** `t`:

```
a_i[i] = A[i][k], a_valid_i[i] = 1   at cycle t + i
b_i[j] = B[k][j]                     at cycle t + j
```

Row `i` is delayed by `i` cycles and column `j` by `j` cycles, so `A[i][k]`
and `B[k][j]` reach PE(i, j) in the same cycle, `t + i + j`. Slots may be
empty (valid low on every row).

**Shift beat** `s`: `shift_i` is high in cycle `s`. Column `j` shifts in cycle
`s + j + PE_PIPE`, and in that cycle

```
c_valid_o[j] = 1
c_o[j]       = next row of the previous result   (row 0 leaves first)
c_i[j]       = next row of the new addend        (row 0 enters first)
```

With `ACC_SEG > 0`, `c_valid_o[j]` and `c_o[j]` are delayed by the final adder
(`ceil(ACC_W / CPA_SEG)` cycles); `c_i[j]` is not.

A shift phase is `ROWS` beats, not necessarily consecutive. One phase drains
the previous tile and preloads the next one.

**Spacing:**

```
first operand slot  >  last shift beat of the preload
next shift beat     >= last operand slot + ROWS
```

The minimum tile period is therefore `K + 2*ROWS - 1` cycles and the array
utilisation is `K / (K + 2*ROWS - 1)`. Both bounds are exercised at equality by
the array testbench; `gemm_core` and `gemm_top` are checked to reach this
period when nothing stalls.

## 5. Interfaces

### 5.1 `gemm_core`

All streams use valid / ready. Multi-word payloads are packed with element 0
in the least significant bits.

| Stream | Direction | Beats per tile | Payload |
|--------|-----------|----------------|---------|
| `cmd`  | in        | 1              | `m`, `n`, `k`, `has_d` (all sizes at least 1) |
| `d`    | in        | `m` if `has_d` | row of D: `COLS x ACC_W` |
| `ab`   | in        | `k`            | column of A: `ROWS x DATA_W`; row of B: `COLS x DATA_W` |
| `c`    | out       | `m`            | row of C: `COLS x ACC_W`; `c_last_o` on row `m - 1` |

* B and D columns `>= n` are ignored and C columns `>= n` read as zero. A rows
  `>= m` are ignored: those array rows still compute but are never drained.
* No ready output depends combinationally on a valid input.

### 5.2 Top level

| Port group | Protocol | Use |
|------------|----------|-----|
| `s_axi`    | AXI4-Lite, 32-bit data | Registers |
| `s_axis`   | AXI4-Stream, 32-bit `TDATA` | Operand elements, one per beat, in the low bits; `TLAST` not used |
| `m_axis`   | AXI4-Stream, 32-bit `TDATA` | Result elements, sign-extended, one per beat; `TLAST` on the last one |
| `irq_o`    | level | Follows `STATUS.DONE` |

One clock (`aclk`), synchronous active-low reset (`aresetn`).

**Registers**

| Offset | Name     | Access | Fields |
|--------|----------|--------|--------|
| 0x00   | `CTRL`   | W      | `[0] START` `[1] LOAD_A` `[2] LOAD_B` `[3] LOAD_BIAS`; write 1 to trigger, reads 0 |
| 0x04   | `STATUS` | R / W1C | `[0] BUSY` `[1] DONE` `[2] LOADING` `[3] ERR` (write 1 to clear `ERR`) |
| 0x08   | `DIM_M`  | RW     | Rows of A and C |
| 0x0C   | `DIM_K`  | RW     | Columns of A, rows of B |
| 0x10   | `DIM_N`  | RW     | Columns of B and C |
| 0x14   | `CFG`    | RW     | `[0] BIAS_EN` `[1] REQ_EN` (reads 0 with `REQUANT = 0`) |
| 0x18   | `CYCLES` | R      | Clock cycles of the last run, `START` to last result element |
| 0x1C   | `INFO`   | R      | `[7:0] ROWS` `[15:8] COLS` `[23:16] DATA_W` `[31:24] ACC_W` |
| 0x20   | `QSCALE` | RW     | `[15:0] M0` (unsigned) `[21:16] S` |
| 0x24   | `QOUT`   | RW     | `[7:0] ZP_OUT` `[15:8] LO` `[23:16] HI` (signed) |

* One `CTRL` request per write. A request is accepted only while neither
  `BUSY` nor `LOADING`, with the dimensions it needs in `1 .. 2^DIM_W - 1` and
  `K <= K_MAX`; `START` with `REQ_EN` also needs `16 <= S <= 47` and
  `LO <= HI`. Otherwise it is dropped and `ERR` is set.
* `DIM_*`, `CFG`, `QSCALE` and `QOUT` are write-protected while `BUSY` or
  `LOADING`.
* With `REQ_EN`, every result element is the int8 value, sign-extended to 32
  bits; the stream is otherwise the same.
* `DONE` is set together with the last result element and cleared by the next
  `START`.
* `ERR` is also set when a load does not fit its memory. The stream is still
  consumed to the end, the out-of-range writes are dropped.

**Host sequence**

1. Write `DIM_M`, `DIM_K`, `DIM_N`, `CFG`.
2. Write `LOAD_A`, send `M * K` elements of A in row-major order.
3. Write `LOAD_B`, send `K * N` elements of B in row-major order.
4. If `BIAS_EN`: write `LOAD_BIAS`, send `N` elements.
5. With `REQ_EN`: write `QSCALE` and `QOUT` (any time before `START`).
6. Write `START`, receive `M * N` elements.

Operands stay in the memories. A later run can replace only one of them,
provided `K` and `N` are unchanged for a kept B, and `K` for a kept A.

**Result order.** Results leave tile by tile (row-major over tiles) and
row by row inside a tile; only valid elements are sent. For `N <= COLS` this is
plain row-major order. `tb/gemm_host.py` contains the reference reordering
(`untile`).

## 6. Verification

* cocotb testbenches, numpy reference model.
* Three levels, each with its own testbench:
  * `gemm_array` with a testbench-generated edge schedule, so the timing
    contract is verified independently of the logic that implements it;
  * `gemm_core` through its four streams, each with an independent random
    stall pattern;
  * `gemm_top` through AXI, driven by a host model that follows the sequence
    of section 5.2.
* Top-level tests: register access and byte strobes, exact and ragged matrix
  shapes down to 1 x 1 x 1, back-to-back runs with unrelated shapes (stale data
  in memories and unused lanes), reuse of loaded operands, restart immediately
  after `TLAST`, stalled streams and delayed register accesses, extreme values,
  rejected requests, load overflow, and a throughput check on a 16-tile run.
* Output requantisation: `model/quant.py` is the reference, and
  `model/test_quant.py` checks the way the RTL computes it (partial products,
  shift, saturation, rounding) against it, step by step, on edge cases,
  exact ties for every `S` and 200 000 random cases. `gemm_requant` has its own
  testbench (the same edge cases and ties, random cases under stalls on both
  sides, the pass-through, one element per cycle and a fixed latency), and
  the top level runs random shapes and parameters, ReLU, stalls, the
  registers and their checks, and a two-layer quantised MLP from
  `model/quant.py` whose first-layer output is the A operand of the second.
* Inputs carry random data whenever they are not valid, and operands outside
  the active region are random or stale, so anything that should be ignored is
  actively wrong.
* Array sizes include non-square, single-row and 1 x 1; both `PE_PIPE`
  settings and output FIFO depths from 1 upwards are covered.
* Lint: `verilator --lint-only -Wall`.

## 7. Roadmap

1. **[done]** PE and array, verified in simulation.
2. **[done]** Skew / de-skew lines, controller and output FIFO; run-time
   `m`, `n`, `k` per tile.
3. **[done]** Tiling, operand memories, AXI4-Lite and AXI4-Stream interfaces.
4. **[done]** Implementation, results in [results.md](results.md): ASIC
   synthesis on sky130 for the complete accelerator, place and route and
   gate-level simulation for the array, FPGA prototypes on ECP5 and
   Zynq-7000, and the saved-carry accumulator and the multiplier without a
   final adder that came out of the timing analysis.
5. **[in progress]** Physical design beyond the array. Done: the PE as a
   hard macro and hierarchical place and route of arrays up to 16 x 16; the
   control logic restructured so that the complete accelerator is as fast as
   the array before layout; the complete chip with SRAM macros placed and
   routed. Planned: power from simulated activity, clock gating, a clock tree
   with less skew between PEs.
6. **[in progress]** An int8 inference datapath: output requantisation with
   ReLU **[done]** (in simulation; not yet in the chip), softmax, an MNIST
   MLP end to end.
7. **[planned]** Extensions, in no fixed order: row-major result order through
   a band buffer, several elements per input beat, weight-stationary mode,
   overlapping drain with the next compute phase, operand gating for unused
   rows, zero skipping.