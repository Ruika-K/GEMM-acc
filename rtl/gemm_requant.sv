// -----------------------------------------------------------------------------
// gemm_requant: output requantisation, int32 -> int8, on the result stream.
//
//   y   = (acc * M0 + 2^(S-1)) >> S          round half up, >> is the floor shift
//   out = clamp(y + zp, lo, hi)              ReLU: lo = zp
//
// M0 is 16 bits unsigned, S is 16 .. 47, zp, lo and hi are int8 (see
// docs/numerics.md for the derivation, model/quant.py for the reference). The
// configuration must not change while elements are in flight; the register
// block write-protects it during a run. With en_i low the elements pass
// through unchanged, with the same latency.
//
// Pipeline, one element per cycle:
//
//   0  input register
//   1  16 partial products of acc * M0 and the rounding constant 2^(S-1) as
//      a 17th row; levels 1 - 3 of a 3:2 compressor tree: 17 -> 12 -> 8 -> 6
//   2  levels 4 - 6: 6 -> 4 -> 3 -> 2 rows
//   3  add of the low 24 bits of the two rows, carry out
//   4  add of the high bits with that carry: acc * M0 + 2^(S-1), 49 bits
//   5  shift right by S = 16 + (S - 16): fixed 16, then 0 .. 31
//   6  saturation, first half: all-zero and all-one flags of 4-bit groups
//   7  saturation, second half: combine the flags, saturate to 9 bits
//   8  compare with lo - zp and hi - zp
//   9  + zp in 8 bits; the comparisons choose between it, lo and hi
//
// then an output FIFO. Stages 8 and 9 use clamp(y + zp, lo, hi) ==
// clamp(y, lo - zp, hi - zp) + zp: lo - zp and hi - zp come from the
// configuration and are registered ahead, like 2^(S-1). The add cannot
// overflow 8 bits when it is chosen, since its result then lies in lo .. hi.
// Saturating to 9 bits is exact because lo - zp and hi - zp lie in
// -255 .. 255: a value above 255 clamps to hi - zp as 255 does, one below
// -256 to lo - zp as -256 does. model/test_quant.py checks all of it against
// the reference.
//
// The multiplier is built like the one of gemm_mac_cs, for the same reason:
// Yosys' Booth multiplier ends in a ripple-carry adder. The rows are the
// sign-extended acc shifted by i, where bit i of M0 is set; everything is
// modulo 2^49, which is exact because the sum fits in 49 bits. A row for the
// rounding constant costs nothing: 16 and 17 rows both take 6 levels.
//
// Timing (docs/numerics.md, section 7): at the slow corner a level of the
// tree takes about 1 ns, and this flow maps wide additions, comparisons and
// reductions to chains of 4-input ORs that take 1.3 - 1.5 ns each. No stage
// therefore has more than three levels of the tree, an add of 25 bits, a
// test of 4 bits or a comparison of 9 bits; the target is the PE's own
// speed before layout (179 MHz at the slow corner), so that the stage does
// not limit the chip. Only the input register and the valid bits load under
// an enable: the data registers after it load every cycle (the enable
// multiplexer was 0.5 ns of every stage), and with the input register
// holding its value they load the same values while nothing arrives.
//
// With en_i low the elements go from the input register straight to the
// output FIFO, unchanged: the int32 results take 2 cycles instead of 11.
//
// Flow control: the pipeline never stalls. Like gemm_core, the stage counts
// credits for its output FIFO: an element is accepted only if the FIFO will
// have room for it whatever the sink does, and s_ready_o comes straight from
// a register. The source, gemm_out, pops the output FIFO of the core with
// that ready; the pop is the slowest path of the chip, and a ready from the
// AXI pin through more logic would have made it longer.
// -----------------------------------------------------------------------------
module gemm_requant #(
    parameter int ACC_W  = 32,
    parameter int AXIS_W = 32
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // Configuration
    input  logic                    en_i,
    input  logic [15:0]             m0_i,
    input  logic [5:0]              s_i,       // 16 .. 47
    input  logic signed [7:0]       zp_i,
    input  logic signed [7:0]       lo_i,
    input  logic signed [7:0]       hi_i,

    // Results in, one element per beat
    input  logic                    s_valid_i,
    output logic                    s_ready_o,
    input  logic signed [ACC_W-1:0] s_data_i,
    input  logic                    s_last_i,

    // Results out
    output logic                    m_valid_o,
    input  logic                    m_ready_i,
    output logic [AXIS_W-1:0]       m_data_o,
    output logic                    m_last_o
);

    localparam int STAGES = 10;
    // Accepted in cycle c, an element is in stage 9 in cycle c + 9, in the
    // head of the FIFO in c + 11 and popped there at the earliest: it holds
    // its credit for 12 cycles, so 12 credits sustain one element per cycle.
    localparam int DEPTH  = STAGES + 2;
    localparam int CW     = $clog2(DEPTH + 1);
    localparam int M0_W   = 16;
    localparam int NROWS  = M0_W + 1;          // partial products + rounding constant
    localparam int S_MAX  = 47;
    // Wide enough for acc * M0 + 2^(S-1): |acc * M0| < 2^(ACC_W+15), and the
    // rounding constant up to 2^46 whatever ACC_W is. 49 bits for ACC_W = 32.
    localparam int PW     = (ACC_W + M0_W + 1 > S_MAX + 1) ? ACC_W + M0_W + 1 : S_MAX + 1;
    localparam int TW     = PW - 16;           // after the fixed shift

`ifndef SYNTHESIS
    // Room for the 12-bit saturation, and the pass-through fits the stream
    initial begin
        if (ACC_W < 13 || ACC_W > AXIS_W) $fatal(1, "gemm_requant: 13 <= ACC_W <= AXIS_W");
    end
`endif

    // ------------------------------------------------------------------
    // Credits for the output FIFO
    // ------------------------------------------------------------------
    logic          accept, pop;
    logic [CW-1:0] used_q, used_n;
    logic          ready_q;

    assign s_ready_o = ready_q;
    assign accept    = s_valid_i && ready_q;
    assign pop       = m_valid_o && m_ready_i;

    always_comb begin
        used_n = used_q;
        if (accept && !pop)      used_n = used_q + 1'b1;
        else if (!accept && pop) used_n = used_q - 1'b1;
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            used_q  <= '0;
            ready_q <= 1'b0;
        end else begin
            used_q  <= used_n;
            ready_q <= (used_n < CW'(DEPTH));
        end
    end

    // ------------------------------------------------------------------
    // Pipeline. Valid and last are reset; the data registers only load
    // while their stage gets a valid element.
    // ------------------------------------------------------------------
    logic [STAGES-1:0] v_q, last_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            v_q    <= '0;
            last_q <= '0;
        end else begin
            v_q    <= {v_q[STAGES-2:0], accept};
            last_q <= {last_q[STAGES-2:0], s_last_i};
        end
    end

    // Stage 0: input register
    logic signed [ACC_W-1:0] acc0_q;
    always_ff @(posedge clk) begin
        if (accept) acc0_q <= s_data_i;
    end

    // Constants from the configuration, registered ahead. The configuration
    // is set before a run starts, long before the first element arrives.
    logic [PW-1:0]     rnd_q;
    logic signed [8:0] lo_m_q, hi_m_q;
    always_ff @(posedge clk) begin
        rnd_q  <= PW'(1) << (s_i - 6'd1);
        lo_m_q <= 9'(lo_i) - 9'(zp_i);
        hi_m_q <= 9'(hi_i) - 9'(zp_i);
    end

    // Stages 1 and 2: partial products and compressor tree
    function automatic integer rows_at(input integer level);
        integer n, l;
        begin
            n = NROWS;
            for (l = 0; l < level; l = l + 1) n = 2 * (n / 3) + (n % 3);
            rows_at = n;
        end
    endfunction

    function automatic integer tree_levels(input integer first);
        integer n, l;
        begin
            n = first;
            l = 0;
            while (n > 2) begin
                n = 2 * (n / 3) + (n % 3);
                l = l + 1;
            end
            tree_levels = l;
        end
    endfunction

    localparam int LEVELS = tree_levels(NROWS);      // 17 rows: 6 levels
    localparam int SPLIT  = LEVELS / 2;              // register after level 3
    localparam int MID    = rows_at(SPLIT);          // 6 rows there

    // row[l][r]: row r at the output of level l - 1 (row[0]: partial
    // products); lin[l][r]: the input of level l, which is row[l] except at
    // the pipeline register (see gemm_mac_cs for the tree itself).
    /* verilator lint_off UNOPTFLAT */
    logic [PW-1:0] row [0:LEVELS][0:NROWS-1];
    logic [PW-1:0] lin [0:LEVELS-1][0:NROWS-1];
    logic [PW-1:0] mid_q [0:MID-1];
    logic [PW-1:0] acc_ext;
    assign acc_ext = PW'(acc0_q);                      // sign extended

    for (genvar i = 0; i < M0_W; i++) begin : g_pp
        assign row[0][i] = m0_i[i] ? (acc_ext << i) : '0;
    end
    assign row[0][M0_W] = rnd_q;

    for (genvar l = 0; l < LEVELS; l++) begin : g_level
        localparam int N = rows_at(l);

        for (genvar r = 0; r < NROWS; r++) begin : g_in
            if (l == SPLIT && r < MID) begin : g_reg
                assign lin[l][r] = mid_q[r];
            end else begin : g_wire
                assign lin[l][r] = row[l][r];
            end
        end

        for (genvar t = 0; t < N / 3; t++) begin : g_csa
            logic [PW-1:0] x, y, z;
            assign x = lin[l][3*t];
            assign y = lin[l][3*t+1];
            assign z = lin[l][3*t+2];
            assign row[l+1][2*t]   = x ^ y ^ z;
            // Modulo 2^PW: the carry out of the top bit is dropped.
            assign row[l+1][2*t+1] = {(x[PW-2:0] & y[PW-2:0]) | (x[PW-2:0] & z[PW-2:0])
                                      | (y[PW-2:0] & z[PW-2:0]), 1'b0};
        end

        for (genvar t = 0; t < N % 3; t++) begin : g_pass
            assign row[l+1][2*(N/3) + t] = lin[l][3*(N/3) + t];
        end

        for (genvar t = 2 * (N / 3) + (N % 3); t < NROWS; t++) begin : g_unused
            assign row[l+1][t] = '0;
        end
    end
    /* verilator lint_on UNOPTFLAT */

    logic [PW-1:0] sum2_q, carry2_q;
    always_ff @(posedge clk) begin
        for (int r = 0; r < MID; r++) mid_q[r] <= row[SPLIT][r];   // stage 1
        sum2_q   <= row[LEVELS][0];                                // stage 2
        carry2_q <= row[LEVELS][1];
    end

    // Stages 3 and 4: acc * M0 + 2^(S-1) = sum + carry, in two halves. Of
    // the low half only bits 16 .. 23 and the carry out are kept: the shift
    // drops the 16 bits below.
    localparam int LO = 24;
    localparam int HI = PW - LO;
    logic [LO:0]     lo_sum;
    logic [LO-17:0]  plo3_q;
    logic            c3_q;
    logic [HI-1:0]   shi3_q, chi3_q;
    assign lo_sum = {1'b0, sum2_q[LO-1:0]} + {1'b0, carry2_q[LO-1:0]};
    always_ff @(posedge clk) begin
        plo3_q <= lo_sum[LO-1:16];
        c3_q   <= lo_sum[LO];
        shi3_q <= sum2_q[PW-1:LO];
        chi3_q <= carry2_q[PW-1:LO];
    end

    logic signed [TW-1:0] p4_q;          // (acc * M0 + 2^(S-1)) >> 16
    always_ff @(posedge clk) begin
        p4_q <= {HI'(shi3_q + chi3_q + HI'(c3_q)), plo3_q};
    end

    // Stage 5: shift by S - 16
    logic signed [TW-1:0] t5_q;
    logic        [4:0]    sh;
    assign sh = 5'(s_i - 6'd16);
    always_ff @(posedge clk) begin
        t5_q <= p4_q >>> sh;
    end

    // Stage 6: does t fit in 9 bits, i.e. are bits 8 .. TW-1 all equal?
    // All-zero and all-one flags of groups of 4 of them.
    localparam int NB = TW - 8;
    localparam int NG = (NB + 3) / 4;
    logic [NG-1:0] z6_q, o6_q;
    logic [8:0]    t6_q;
    logic          sign6_q;
    for (genvar g = 0; g < NG; g++) begin : g_sat
        localparam int W = (NB - 4 * g < 4) ? NB - 4 * g : 4;
        always_ff @(posedge clk) begin
            z6_q[g] <= ~|t5_q[8 + 4*g +: W];
            o6_q[g] <=  &t5_q[8 + 4*g +: W];
        end
    end
    always_ff @(posedge clk) begin
        t6_q    <= t5_q[8:0];
        sign6_q <= t5_q[TW-1];
    end

    // Stage 7: saturate to 9 bits
    logic signed [8:0] y7_q;
    always_ff @(posedge clk) begin
        y7_q <= (&z6_q || &o6_q) ? t6_q : (sign6_q ? 9'sh100 : 9'sh0FF);
    end

    // Stage 8: compare with lo - zp and hi - zp
    logic       lt8_q, gt8_q;
    logic [7:0] y8_q;
    always_ff @(posedge clk) begin
        lt8_q <= (y7_q < lo_m_q);
        gt8_q <= (y7_q > hi_m_q);
        y8_q  <= y7_q[7:0];
    end

    // Stage 9: + zp in 8 bits, then the clamp chooses
    logic signed [7:0] out9_q;
    always_ff @(posedge clk) begin
        out9_q <= lt8_q ? lo_i : gt8_q ? hi_i : y8_q + zp_i;
    end

    // ------------------------------------------------------------------
    // Output FIFO: sign-extended element and last
    // ------------------------------------------------------------------
    // With requantisation off, the element goes in from the input
    // register. en_i does not change while elements are in flight.
    logic [AXIS_W:0] fifo_in, fifo_out;
    logic            push;
    assign push    = en_i ? v_q[STAGES-1] : v_q[0];
    assign fifo_in = en_i ? {last_q[STAGES-1], AXIS_W'(out9_q)}
                          : {last_q[0], AXIS_W'(acc0_q)};

    gemm_fifo #(.WIDTH(AXIS_W + 1), .DEPTH(DEPTH)) u_fifo (
        .clk    (clk),
        .rst_n  (rst_n),
        .push_i (push),
        .data_i (fifo_in),
        .valid_o(m_valid_o),
        .ready_i(m_ready_i),
        .data_o (fifo_out)
    );

    assign m_data_o = fifo_out[AXIS_W-1:0];
    assign m_last_o = fifo_out[AXIS_W];

endmodule
