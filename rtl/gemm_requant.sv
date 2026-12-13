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
//   1  16 partial products of acc * M0, levels 1 - 3 of a 3:2 compressor
//      tree: 16 -> 11 -> 8 -> 6 rows
//   2  levels 4 - 6: 6 -> 4 -> 3 -> 2 rows (carry-save form of acc * M0)
//   3  the carry-propagate add of the two rows: acc * M0, 48 bits
//   4  shift right by S - 1 = 15 + (S - 16): fixed 15, then 0 .. 31
//   5  saturate to 12 bits, + 1, >> 1: the rounded y, -1024 .. 1024
//   6  + zp, clamp to lo .. hi
//
// then an output FIFO. Steps 3 and 4 use
//
//   (p + 2^(S-1)) >> S  ==  ((p >> (S-1)) + 1) >> 1
//
// which needs no constant that moves with S. Saturating before the rounding
// add is exact: a shifted value above 2047 rounds to 1024 or more, below
// -2048 to -1024 or less, and with |zp| <= 128 either one clamps to the same
// bound as the saturated value does. model/test_quant.py checks these steps
// against the reference.
//
// The multiplier is built like the one of gemm_mac_cs, for the same reason:
// Yosys' Booth multiplier ends in a ripple-carry adder. Here the tree leaves
// two rows, and their sum is a plain "+", which the synthesis maps to a
// parallel-prefix adder. The rows are the sign-extended acc shifted by i,
// where bit i of M0 is set; everything is modulo 2^48, which is exact because
// the product fits in 48 bits. At the slow corner a level of the tree takes
// about 1 ns: the whole tree in one stage was a path of 8.3 ns before layout
// (docs/numerics.md, section 7), so it is split over two stages.
//
// Only the input register and the valid bits load under an enable. The data
// registers after it load every cycle: the enable multiplexer was 0.5 ns of
// every stage at the slow corner, and with the input register holding its
// value, the stages behind it see the same inputs and load the same values
// while nothing arrives.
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

    localparam int STAGES = 7;
    // Accepted in cycle c, an element is in stage 6 in cycle c + 6, in the
    // head of the FIFO in c + 8 and popped there at the earliest: it holds
    // its credit for 9 cycles, so 9 credits sustain one element per cycle.
    localparam int DEPTH  = STAGES + 2;
    localparam int CW     = $clog2(DEPTH + 1);
    localparam int M0_W   = 16;
    localparam int PW     = ACC_W + M0_W;      // |acc * M0| < 2^(ACC_W-1) * 2^16
    localparam int TW     = PW - 15;           // after the fixed shift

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

    // Stages 1 and 2: partial products and compressor tree
    function automatic integer rows_at(input integer level);
        integer n, l;
        begin
            n = M0_W;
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

    localparam int LEVELS = tree_levels(M0_W);       // 16 rows: 6 levels
    localparam int SPLIT  = LEVELS / 2;              // register after level 3
    localparam int MID    = rows_at(SPLIT);          // 6 rows there

    // row[l][r]: row r at the output of level l - 1 (row[0]: partial
    // products); lin[l][r]: the input of level l, which is row[l] except at
    // the pipeline register (see gemm_mac_cs for the tree itself).
    /* verilator lint_off UNOPTFLAT */
    logic [PW-1:0] row [0:LEVELS][0:M0_W-1];
    logic [PW-1:0] lin [0:LEVELS-1][0:M0_W-1];
    logic [PW-1:0] mid_q [0:MID-1];
    logic [PW-1:0] acc_ext;
    assign acc_ext = PW'(acc0_q);                      // sign extended

    for (genvar i = 0; i < M0_W; i++) begin : g_pp
        assign row[0][i] = m0_i[i] ? (acc_ext << i) : '0;
    end

    for (genvar l = 0; l < LEVELS; l++) begin : g_level
        localparam int N = rows_at(l);

        for (genvar r = 0; r < M0_W; r++) begin : g_in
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

        for (genvar t = 2 * (N / 3) + (N % 3); t < M0_W; t++) begin : g_unused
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

    // Stage 3: acc * M0
    logic signed [PW-1:0] p3_q;
    always_ff @(posedge clk) begin
        p3_q <= sum2_q + carry2_q;
    end

    // Stage 4: shift by S - 1
    logic signed [TW-1:0] p_fix, t4_q;
    logic        [4:0]    sh;
    assign p_fix = TW'(p3_q >>> 15);
    assign sh    = 5'(s_i - 6'd16);
    always_ff @(posedge clk) begin
        t4_q <= p_fix >>> sh;
    end

    // Stage 5: saturate to 12 bits, round
    logic signed [11:0] t12;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [12:0] t12_inc;          // bit 0 is dropped: the >> 1
    /* verilator lint_on UNUSEDSIGNAL */
    logic signed [11:0] y5_q;
    logic               t_fits;
    assign t_fits  = (t4_q[TW-1:11] == '0) || (t4_q[TW-1:11] == '1);
    assign t12     = t_fits ? t4_q[11:0] : (t4_q[TW-1] ? 12'sh800 : 12'sh7FF);
    assign t12_inc = 13'(t12) + 13'sd1;
    always_ff @(posedge clk) begin
        y5_q <= t12_inc[12:1];
    end

    // Stage 6: zero point, clamp
    logic signed [12:0] v6;
    logic signed [7:0]  out6, out6_q;
    assign v6   = 13'(y5_q) + 13'(zp_i);
    assign out6 = (v6 < 13'(lo_i)) ? lo_i : (v6 > 13'(hi_i)) ? hi_i : v6[7:0];
    always_ff @(posedge clk) begin
        out6_q <= out6;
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
                      en_i ? AXIS_W'(out6_q) : AXIS_W'(acc_q[STAGES-1])};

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
