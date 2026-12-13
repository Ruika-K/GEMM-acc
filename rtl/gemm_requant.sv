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
//   3  the carry-propagate add of the two rows: acc * M0 + 2^(S-1), 49 bits
//   4  shift right by S = 16 + (S - 16): fixed 16, then 0 .. 31
//   5  saturate to 9 bits, -256 .. 255
//   6  clamp to lo - zp .. hi - zp
//   7  + zp, in 8 bits
//
// then an output FIFO. Stages 6 and 7 use clamp(y + zp, lo, hi) ==
// clamp(y, lo - zp, hi - zp) + zp: lo - zp and hi - zp come from the
// configuration and are registered ahead, like 2^(S-1), so that no stage has
// more than a 9-bit comparison or an 8-bit add. The add cannot overflow 8
// bits: its result lies in lo .. hi. Saturating to 9 bits is exact because
// lo - zp and hi - zp lie in -255 .. 255: a value above 255 clamps to hi - zp
// as 255 does, one below -256 to lo - zp as -256 does. model/test_quant.py
// checks all of it against the reference.
//
// The multiplier is built like the one of gemm_mac_cs, for the same reason:
// Yosys' Booth multiplier ends in a ripple-carry adder. The rows are the
// sign-extended acc shifted by i, where bit i of M0 is set; everything is
// modulo 2^49, which is exact because the sum fits in 49 bits. A row for the
// rounding constant costs nothing: 16 and 17 rows both take 6 levels.
//
// Timing (docs/numerics.md, section 7): at the slow corner a level of the
// tree takes about 1 ns, so the tree is split over two stages; and carry
// chains are slow in this flow, so the +1 of the rounding went into the tree
// and the zero point after the clamp. Only the input register and the valid
// bits load under an enable: the data registers after it load every cycle
// (the enable multiplexer was 0.5 ns of every stage), and with the input
// register holding its value they load the same values while nothing
// arrives.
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

    localparam int STAGES = 8;
    // Accepted in cycle c, an element is in stage 7 in cycle c + 7, in the
    // head of the FIFO in c + 9 and popped there at the earliest: it holds
    // its credit for 10 cycles, so 10 credits sustain one element per cycle.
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

    // Stage 3: acc * M0 + 2^(S-1)
    logic signed [PW-1:0] p3_q;
    always_ff @(posedge clk) begin
        p3_q <= sum2_q + carry2_q;
    end

    // Stage 4: shift by S
    logic signed [TW-1:0] p_fix, t4_q;
    logic        [4:0]    sh;
    assign p_fix = TW'(p3_q >>> 16);
    assign sh    = 5'(s_i - 6'd16);
    always_ff @(posedge clk) begin
        t4_q <= p_fix >>> sh;
    end

    // Stage 5: saturate to 9 bits
    logic signed [8:0] y5_q;
    logic              t_fits;
    assign t_fits = (t4_q[TW-1:8] == '0) || (t4_q[TW-1:8] == '1);
    always_ff @(posedge clk) begin
        y5_q <= t_fits ? t4_q[8:0] : (t4_q[TW-1] ? 9'sh100 : 9'sh0FF);
    end

    // Stage 6: clamp to lo - zp .. hi - zp; only the low 8 bits are kept,
    // since the add of stage 7 is modulo 2^8 anyway
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [8:0] c6;                // bit 8 is not needed, see above
    /* verilator lint_on UNUSEDSIGNAL */
    logic        [7:0] c6_q;
    assign c6 = (y5_q < lo_m_q) ? lo_m_q : (y5_q > hi_m_q) ? hi_m_q : y5_q;
    always_ff @(posedge clk) begin
        c6_q <= c6[7:0];
    end

    // Stage 7: + zp, in 8 bits (the result lies in lo .. hi)
    logic signed [7:0] out7_q;
    always_ff @(posedge clk) begin
        out7_q <= c6_q + zp_i;
    end

    // The pass-through: the input value follows the pipeline, only while
    // requantisation is off.
    logic signed [ACC_W-1:0] acc_q [1:STAGES-1];
    always_ff @(posedge clk) begin
        if (!en_i) begin
            if (v_q[0]) acc_q[1] <= acc0_q;
            for (int i = 2; i < STAGES; i++) begin
                if (v_q[i-1]) acc_q[i] <= acc_q[i-1];
            end
        end
    end

    // ------------------------------------------------------------------
    // Output FIFO: sign-extended element and last
    // ------------------------------------------------------------------
    logic [AXIS_W:0] fifo_in, fifo_out;
    assign fifo_in = {last_q[STAGES-1],
                      en_i ? AXIS_W'(out7_q) : AXIS_W'(acc_q[STAGES-1])};

    gemm_fifo #(.WIDTH(AXIS_W + 1), .DEPTH(DEPTH)) u_fifo (
        .clk    (clk),
        .rst_n  (rst_n),
        .push_i (v_q[STAGES-1]),
        .data_i (fifo_in),
        .valid_o(m_valid_o),
        .ready_i(m_ready_i),
        .data_o (fifo_out)
    );

    assign m_data_o = fifo_out[AXIS_W-1:0];
    assign m_last_o = fifo_out[AXIS_W];

endmodule
