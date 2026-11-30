// -----------------------------------------------------------------------------
// Registers as modules of their own, for the ASIC flow's sake.
//
// syn/asic/run.py synthesises module by module (no flattening), and ABC
// restructures the logic of each module without knowing which inputs arrive
// late. A register in a module of its own keeps its last gates (and itself)
// out of that restructuring:
//
//   gemm_reg      a plain register with synchronous reset. Two instances fed
//                 from the same signal stay two registers, which synthesis
//                 would merge if they were in one module; each can then be
//                 placed next to the logic it drives (gemm_csr: the start
//                 pulse).
//   gemm_sel_reg  q <= load_d_i on load_i, else d_i on en_i, else q: the late
//                 enable only drives the select of the last multiplexer
//                 (gemm_tile_iter: next_i).
//   gemm_rem      a count that steps down by a constant (gemm_tile_iter: rows
//                 and columns left), with the subtraction split in halves.
// -----------------------------------------------------------------------------
module gemm_reg #(
    parameter int W = 1
) (
    input  logic         clk,
    input  logic         rst_n,
    input  logic [W-1:0] d_i,
    output logic [W-1:0] q_o
);
    always_ff @(posedge clk) begin
        if (!rst_n) q_o <= '0;
        else        q_o <= d_i;
    end
endmodule

/* verilator lint_off DECLFILENAME */
module gemm_sel_reg #(
    parameter int W = 1
) (
    input  logic         clk,
    input  logic         load_i,
    input  logic [W-1:0] load_d_i,
    input  logic         en_i,
    input  logic [W-1:0] d_i,
    output logic [W-1:0] q_o
);
    always_ff @(posedge clk) begin
        if (load_i)    q_o <= load_d_i;
        else if (en_i) q_o <= d_i;
    end
endmodule

// -----------------------------------------------------------------------------
// gemm_rem: a count (>= 1) that steps down by STEP, and tells what it will be.
//
// A W-bit subtraction has a borrow chain through all W bits (16 in the tile
// iterator: after synthesis an OR chain that set the slowest paths of the
// routed chip). As in gemm_dcnt, the count is split: the low half is kept as
// it is and STEP is subtracted from it alone; the high half is kept as
// high - 1 and "high is 0", and only takes the borrow of the low half. Two
// chains of half the length, side by side.
//
// Outputs, from registers only:
//   lo_step_o    low half of count - STEP (the low bits are a tile's size)
//   le2_o        count <= 2 * STEP (after a step, at most STEP are left)
// load_i loads value_i, step_i subtracts STEP (load_i first); both only
// select in the last multiplexer. Stepping needs count > STEP.
// -----------------------------------------------------------------------------
module gemm_rem #(
    parameter int W    = 16,
    parameter int STEP = 8
) (
    input  logic                 clk,
    input  logic                 load_i,
    input  logic [W-1:0]         value_i,
    input  logic                 step_i,
    output logic [(W+1)/2-1:0]   lo_step_o,
    output logic                 le2_o
);
    localparam int LW = (W + 1) / 2;
    localparam int HW = W - LW;

    if (2 * STEP >= (1 << LW)) begin : g_check
        $error("gemm_rem: 2 * STEP must fit in the low half");
    end

    logic [LW-1:0] lo_q;
    logic [HW-1:0] hi_m1_q;
    logic          hi_zero_q;

    logic [LW:0]   sub;
    logic          borrow;
    assign sub       = {1'b0, lo_q} - (LW + 1)'(STEP);
    assign borrow    = sub[LW];
    assign lo_step_o = sub[LW-1:0];
    assign le2_o     = hi_zero_q && (lo_q <= LW'(2 * STEP));

    logic [HW-1:0] hi_m1_step;
    logic          hi_zero_step;
    assign hi_m1_step   = borrow ? hi_m1_q - 1'b1 : hi_m1_q;
    assign hi_zero_step = borrow ? (hi_m1_q == '0) : hi_zero_q;

    gemm_sel_reg #(.W(LW)) u_lo (.clk, .load_i, .load_d_i(value_i[LW-1:0]), .en_i(step_i),
                                 .d_i(sub[LW-1:0]), .q_o(lo_q));
    gemm_sel_reg #(.W(HW)) u_hi_m1 (.clk, .load_i, .load_d_i(value_i[W-1:LW] - 1'b1), .en_i(step_i),
                                    .d_i(hi_m1_step), .q_o(hi_m1_q));
    gemm_sel_reg #(.W(1)) u_hi_zero (.clk, .load_i, .load_d_i(value_i[W-1:LW] == '0), .en_i(step_i),
                                     .d_i(hi_zero_step), .q_o(hi_zero_q));
endmodule
/* verilator lint_on DECLFILENAME */
