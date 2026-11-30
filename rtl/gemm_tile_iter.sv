// -----------------------------------------------------------------------------
// gemm_tile_iter: walks the tiles of an M x N result in row-major tile order
// and reports the size of the current tile.
//
//   for (band = 0; band < ceil(M / ROWS); band++)        // tile rows
//     for (col = 0; col < ceil(N / COLS); col++)         // tile columns
//       tile_m = min(ROWS, rows left), tile_n = min(COLS, columns left)
//
// Every stream of the accelerator (commands, operands, bias, results) owns one
// instance and advances it at its own pace, so the streams stay decoupled.
// m_i and n_i must be stable from the cycle before start_i on and while
// valid_o is high (gemm_csr writes them in an earlier register access and
// locks them while the accelerator is busy).
// -----------------------------------------------------------------------------
module gemm_tile_iter #(
    parameter int ROWS  = 8,
    parameter int COLS  = 8,
    parameter int DIM_W = 16
) (
    input  logic                      clk,
    input  logic                      rst_n,

    input  logic                      start_i,
    input  logic [DIM_W-1:0]          m_i,
    input  logic [DIM_W-1:0]          n_i,

    input  logic                      next_i,      // advance to the next tile
    output logic                      valid_o,     // a current tile exists
    output logic [$clog2(ROWS+1)-1:0] tile_m_o,
    output logic [$clog2(COLS+1)-1:0] tile_n_o,
    output logic [$clog2(ROWS+1)-1:0] tile_m_last_o,  // tile_m_o - 1
    output logic [$clog2(COLS+1)-1:0] tile_n_last_o,  // tile_n_o - 1
    output logic [$clog2(COLS+1)-1:0] tile_n_last_n_o,  // tile_n_last_o after this cycle
    output logic                      col_last_o,  // last tile of its band
    output logic                      last_o       // last tile of the matrix
);

    localparam int MW = $clog2(ROWS + 1);
    localparam int NW = $clog2(COLS + 1);


    // "This is the last tile of its band / the last band" are kept as flags.
    // They are worked out when the remaining counts are written, from the old
    // count (left - step <= step is left <= 2 * step), so that no comparator
    // sits between the counters and the logic that uses the flags.
    //
    // The tile size and the tile size minus one are registers as well, for
    // the same reason: the streams compare a row or column counter with
    // tile_*_last_o to find the end of a tile, in the same cycle in which
    // that decides whether the iterator advances. All next values below are
    // worked out from registers only; next_i, which arrives late, only
    // chooses between them and the current ones.
    logic col_last_q, row_last_q;
    logic [MW-1:0] tile_m_q, tile_m_last_q;
    logic [NW-1:0] tile_n_q, tile_n_last_q;

    assign col_last_o    = col_last_q;
    assign last_o        = col_last_q && row_last_q;
    assign tile_m_o      = tile_m_q;
    assign tile_n_o      = tile_n_q;
    assign tile_m_last_o = tile_m_last_q;
    assign tile_n_last_o = tile_n_last_q;

    // Size of a tile that starts with `left` rows (columns) to go.
    // (In the last tile `left` is at most ROWS or COLS, so its low bits are it.)
    function automatic logic [MW-1:0] size_m(input logic last, input logic [MW-1:0] left);
        size_m = last ? left : MW'(ROWS);
    endfunction
    function automatic logic [NW-1:0] size_n(input logic last, input logic [NW-1:0] left);
        size_n = last ? left : NW'(COLS);
    endfunction

    // Next band, next tile of the band, first tile of a band.
    logic             row_last_next, col_last_next, col_last_first;
    // Low halves of the remaining counts after a step; only their low bits
    // (the size of a last tile) are used.
    /* verilator lint_off UNUSEDSIGNAL */
    logic [(DIM_W+1)/2-1:0] m_lo_next, n_lo_next;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [MW-1:0]    tile_m_next;
    logic [NW-1:0]    tile_n_next, tile_n_first;

    assign tile_m_next    = size_m(row_last_next, m_lo_next[MW-1:0]);
    assign tile_n_next    = size_n(col_last_next, n_lo_next[NW-1:0]);

    // The first tile of the matrix and of every band, worked out from m_i and
    // n_i one cycle ahead. start_i arrives late (it fans out to every
    // iterator and to most of the sequencer) and only selects these.
    logic          row_last_first;
    logic [MW-1:0] tile_m_first, tile_m_first_last;
    logic [NW-1:0] tile_n_first_last;

    always_ff @(posedge clk) begin
        row_last_first    <= (m_i <= DIM_W'(ROWS));
        tile_m_first      <= size_m(m_i <= DIM_W'(ROWS), m_i[MW-1:0]);
        tile_m_first_last <= size_m(m_i <= DIM_W'(ROWS), m_i[MW-1:0]) - 1'b1;
        col_last_first    <= (n_i <= DIM_W'(COLS));
        tile_n_first      <= size_n(n_i <= DIM_W'(COLS), n_i[NW-1:0]);
        tile_n_first_last <= size_n(n_i <= DIM_W'(COLS), n_i[NW-1:0]) - 1'b1;
    end

    // The value tile_n_last_q takes at the next edge, for a stream that keeps
    // its own end-of-row flag as a register (gemm_out).
    always_comb begin
        tile_n_last_n_o = tile_n_last_q;
        if (start_i) begin
            tile_n_last_n_o = tile_n_first_last;
        end else if (next_i && valid_o && !last_o) begin
            tile_n_last_n_o = col_last_q ? tile_n_first_last : tile_n_next - 1'b1;
        end
    end

    // Every register's value after an advance (next_i with valid_o), from
    // registers and the stable m_i, n_i only. next_i arrives late; it only
    // chooses between these and the current values, in the last multiplexer
    // before each register (gemm_sel_reg, gemm_rem). In one module with the
    // rest, synthesis merged that choice into the 16-bit subtraction of the
    // remaining rows and left five gates after next_i: the slowest path of
    // the routed chip. The remaining rows and columns themselves step down
    // in gemm_rem, whose subtraction is split in halves.
    //
    // The registers load the first tile (from m_i, n_i, and the registers
    // worked out from them a cycle ahead) on start_i and also in every cycle
    // in which the iterator is idle. start_i comes from far away and went to
    // every one of these registers, a buffer tree of 70, 25 and 12 loads in
    // the sequencer, on the slowest paths after the iterators themselves;
    // now it goes to one gate here, and that gate's local tree to the rest.
    // (Loading on start_i alone is still needed: an iterator that is not
    // advanced to its end, the bias stream of a run without bias, is still
    // valid when the next run starts.)
    logic adv, load_first;
    logic row_last_adv, col_last_adv;
    logic [MW-1:0] tile_m_adv, tile_m_last_adv;
    logic [NW-1:0] tile_n_adv, tile_n_last_adv;

    assign adv  = next_i && valid_o && !last_o;
    assign load_first = !valid_o || start_i;

    always_comb begin
        row_last_adv    = row_last_q;
        tile_m_adv      = tile_m_q;
        tile_m_last_adv = tile_m_last_q;
        if (col_last_q) begin
            col_last_adv    = col_last_first;
            tile_n_adv      = tile_n_first;
            tile_n_last_adv = tile_n_first_last;
            row_last_adv    = row_last_next;
            tile_m_adv      = tile_m_next;
            tile_m_last_adv = tile_m_next - 1'b1;
        end else begin
            col_last_adv    = col_last_next;
            tile_n_adv      = tile_n_next;
            tile_n_last_adv = tile_n_next - 1'b1;
        end
    end

    // Rows: one step per band. Columns: one step per tile, back to n_i at
    // the end of a band.
    gemm_rem #(.W(DIM_W), .STEP(ROWS)) u_m_rem (.clk, .load_i(load_first), .value_i(m_i),
                                                .step_i(adv && col_last_q),
                                                .lo_step_o(m_lo_next), .le2_o(row_last_next));
    gemm_rem #(.W(DIM_W), .STEP(COLS)) u_n_rem (.clk, .load_i(load_first || (adv && col_last_q)), .value_i(n_i),
                                                .step_i(adv), .lo_step_o(n_lo_next), .le2_o(col_last_next));

    // The band side changes only with the last tile of a band.
    gemm_sel_reg #(.W(1)) u_row_last (.clk, .load_i(load_first), .load_d_i(row_last_first), .en_i(adv && col_last_q),
                                      .d_i(row_last_adv), .q_o(row_last_q));
    gemm_sel_reg #(.W(MW)) u_tile_m (.clk, .load_i(load_first), .load_d_i(tile_m_first), .en_i(adv && col_last_q),
                                     .d_i(tile_m_adv), .q_o(tile_m_q));
    gemm_sel_reg #(.W(MW)) u_tile_m_last (.clk, .load_i(load_first), .load_d_i(tile_m_first_last),
                                          .en_i(adv && col_last_q), .d_i(tile_m_last_adv), .q_o(tile_m_last_q));
    gemm_sel_reg #(.W(1)) u_col_last (.clk, .load_i(load_first), .load_d_i(col_last_first), .en_i(adv),
                                      .d_i(col_last_adv), .q_o(col_last_q));
    gemm_sel_reg #(.W(NW)) u_tile_n (.clk, .load_i(load_first), .load_d_i(tile_n_first), .en_i(adv),
                                     .d_i(tile_n_adv), .q_o(tile_n_q));
    gemm_sel_reg #(.W(NW)) u_tile_n_last (.clk, .load_i(load_first), .load_d_i(tile_n_first_last), .en_i(adv),
                                          .d_i(tile_n_last_adv), .q_o(tile_n_last_q));

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            valid_o <= 1'b0;
        end else if (start_i) begin
            valid_o <= 1'b1;
        end else if (next_i && valid_o && last_o) begin
            valid_o <= 1'b0;
        end
    end

endmodule
