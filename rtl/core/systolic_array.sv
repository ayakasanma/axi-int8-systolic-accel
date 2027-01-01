`default_nettype none

// =============================================================================
// Parameterized ARRAY_DIM x ARRAY_DIM INT8 Weight-Stationary Systolic Array
//   - Direct row-addressed weight preload via per-row ICGs (gclk_wrow[r])
//   - Per-column datapath + de-skew ICGs (gclk_col[c]) active when
//     array_busy && (c < n_valid), overridden by cg_disable
//   - Latency from in_valid to out_valid: exactly (2*ARRAY_DIM - 1) cycles
//     (= 15 cycles for ARRAY_DIM = 8)
// =============================================================================
module systolic_array #(
  parameter int ARRAY_DIM  = 8,
  parameter int ELEM_W     = 8,
  parameter int PSUM_W     = 20,
  parameter int META_W     = 16
) (
  input  wire                        clk,
  input  wire                        rst_n,
  // Clock gating control
  input  wire                        array_busy,
  input  wire [$clog2(ARRAY_DIM):0]  n_valid,
  input  wire                        cg_disable,
  // Weight preload interface
  input  wire                        wl_en,
  input  wire [$clog2(ARRAY_DIM)-1:0] wl_row,
  input  wire [ARRAY_DIM*ELEM_W-1:0] wl_data,
  // Activation input interface (aligned 8-byte vector from Act SRAM)
  input  wire                        in_valid,
  input  wire [META_W-1:0]           in_meta,
  input  wire [ARRAY_DIM*ELEM_W-1:0] a_in,
  // De-skewed partial sum output interface
  output wire                        out_valid,
  output wire [META_W-1:0]           out_meta,
  output wire [ARRAY_DIM*PSUM_W-1:0] p_out
);

  localparam int ROW_W       = $clog2(ARRAY_DIM);
  localparam int NVAL_W      = $clog2(ARRAY_DIM) + 1;
  localparam int PIPE_LAT    = 2 * ARRAY_DIM - 1;

  // ---------------------------------------------------------------------------
  // ICG clock generation:
  //   - gclk_wrow[r]: row weight-load clock (active only when loading row r)
  //   - gclk_col[c]:  column PE + deskew clock (active when array_busy & c < n_valid)
  //   - gclk_skew:    input skew triangle clock (active when array_busy)
  // ---------------------------------------------------------------------------
  wire [ARRAY_DIM-1:0] wrow_load_en;
  wire [ARRAY_DIM-1:0] wrow_icg_en;
  wire [ARRAY_DIM-1:0] gclk_wrow;
  wire [ARRAY_DIM-1:0] col_en;
  wire [ARRAY_DIM-1:0] gclk_col;
  wire                 skew_en;
  wire                 gclk_skew;

  assign skew_en = array_busy || cg_disable;

  icg_cell u_icg_skew (
    .clk  (clk),
    .en   (skew_en),
    .te   (1'b0),
    .gclk (gclk_skew)
  );

  genvar gr, gc;
  generate
    for (gr = 0; gr < ARRAY_DIM; gr = gr + 1) begin : gen_wrow_icg
      localparam logic [ROW_W-1:0] ROW_IDX = gr[ROW_W-1:0];
      assign wrow_load_en[gr] = wl_en && (wl_row == ROW_IDX);
      assign wrow_icg_en[gr]  = wrow_load_en[gr] || cg_disable;
      icg_cell u_icg_wrow (
        .clk  (clk),
        .en   (wrow_icg_en[gr]),
        .te   (1'b0),
        .gclk (gclk_wrow[gr])
      );
    end

    for (gc = 0; gc < ARRAY_DIM; gc = gc + 1) begin : gen_col_icg
      localparam logic [NVAL_W-1:0] COL_IDX = gc[NVAL_W-1:0];
      assign col_en[gc] = (array_busy && (COL_IDX < n_valid)) || cg_disable;
      icg_cell u_icg_col (
        .clk  (clk),
        .en   (col_en[gc]),
        .te   (1'b0),
        .gclk (gclk_col[gc])
      );
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Input activation skew buffer
  // ---------------------------------------------------------------------------
  wire [ARRAY_DIM*ELEM_W-1:0] a_skew;

  skew_buf #(
    .ARRAY_DIM (ARRAY_DIM),
    .ELEM_W    (ELEM_W)
  ) u_skew_buf (
    .clk   (gclk_skew),
    .rst_n (rst_n),
    .en    (skew_en),
    .a_in  (a_in),
    .a_out (a_skew)
  );

  // ---------------------------------------------------------------------------
  // 2D PE mesh: a_mesh[r][c] flows west->east, p_mesh[r][c] flows north->south
  // ---------------------------------------------------------------------------
  wire signed [ELEM_W-1:0] a_mesh [0:ARRAY_DIM-1][0:ARRAY_DIM];
  wire signed [PSUM_W-1:0] p_mesh [0:ARRAY_DIM][0:ARRAY_DIM-1];
  wire [ARRAY_DIM*PSUM_W-1:0] p_bottom;

  generate
    for (gr = 0; gr < ARRAY_DIM; gr = gr + 1) begin : gen_mesh_a_in
      assign a_mesh[gr][0] = signed'(a_skew[gr*ELEM_W +: ELEM_W]);
    end

    for (gc = 0; gc < ARRAY_DIM; gc = gc + 1) begin : gen_mesh_p_in
      assign p_mesh[0][gc] = '0;
    end

    for (gr = 0; gr < ARRAY_DIM; gr = gr + 1) begin : gen_pe_row
      for (gc = 0; gc < ARRAY_DIM; gc = gc + 1) begin : gen_pe_col
        pe #(
          .ELEM_W (ELEM_W),
          .PSUM_W (PSUM_W)
        ) u_pe (
          .w_clk (gclk_wrow[gr]),
          .d_clk (gclk_col[gc]),
          .rst_n (rst_n),
          .w_en  (wrow_load_en[gr]),
          .d_en  (col_en[gc]),
          .w_in  (signed'(wl_data[gc*ELEM_W +: ELEM_W])),
          .a_in  (a_mesh[gr][gc]),
          .p_in  (p_mesh[gr][gc]),
          .a_out (a_mesh[gr][gc+1]),
          .p_out (p_mesh[gr+1][gc])
        );
      end
      /* verilator lint_off UNUSEDSIGNAL */
      wire signed [ELEM_W-1:0] _unused_a_east = a_mesh[gr][ARRAY_DIM];
      /* verilator lint_on UNUSEDSIGNAL */
    end

    for (gc = 0; gc < ARRAY_DIM; gc = gc + 1) begin : gen_p_bottom
      assign p_bottom[gc*PSUM_W +: PSUM_W] = p_mesh[ARRAY_DIM][gc];
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Output de-skew buffer (per-column ICG clocked)
  // ---------------------------------------------------------------------------
  wire [ARRAY_DIM*PSUM_W-1:0] p_deskew;

  deskew_buf #(
    .ARRAY_DIM (ARRAY_DIM),
    .PSUM_W    (PSUM_W)
  ) u_deskew_buf (
    .col_clk (gclk_col),
    .rst_n   (rst_n),
    .col_en  (col_en),
    .p_in    (p_bottom),
    .p_out   (p_deskew)
  );

  // Mask inactive padded columns to zero so frozen columns never leak stale data
  generate
    for (gc = 0; gc < ARRAY_DIM; gc = gc + 1) begin : gen_p_out_mask
      localparam logic [NVAL_W-1:0] COL_IDX = gc[NVAL_W-1:0];
      assign p_out[gc*PSUM_W +: PSUM_W] =
          (COL_IDX < n_valid) ? p_deskew[gc*PSUM_W +: PSUM_W] : '0;
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Sideband valid + metadata shift register (PIPE_LAT = 2*ARRAY_DIM - 1 stages)
  // Clocked by ungated clk so out_valid always clears cleanly on idle.
  // ---------------------------------------------------------------------------
  logic [PIPE_LAT-1:0] valid_pipe_q;
  logic [META_W-1:0]   meta_pipe_q [0:PIPE_LAT-1];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid_pipe_q <= '0;
      for (int i = 0; i < PIPE_LAT; i = i + 1) begin
        meta_pipe_q[i] <= '0;
      end
    end else begin
      valid_pipe_q[0] <= in_valid;
      meta_pipe_q[0]  <= in_meta;
      for (int i = 1; i < PIPE_LAT; i = i + 1) begin
        valid_pipe_q[i] <= valid_pipe_q[i-1];
        meta_pipe_q[i]  <= meta_pipe_q[i-1];
      end
    end
  end

  assign out_valid = valid_pipe_q[PIPE_LAT-1];
  assign out_meta  = meta_pipe_q[PIPE_LAT-1];

endmodule

`default_nettype wire
