`default_nettype none

// =============================================================================
// K-Tiling Accumulator Buffer (ACC_ROWS x ARRAY_DIM x int32)
//   - On kt == 0 (in_kt_first): seeds accumulation from per-tile bias[0..7]
//   - On kt > 0:                reads and updates acc_q[in_row_idx][0..7]
//   - All additions wrap modulo 2^32 (exact int32 two's-complement wrap)
//   - On last kt (in_kt_last):  forwards 8x int32 sums to PPU (1-cycle reg)
//   - acc_q storage is ICG-gated by (in_valid && !in_kt_last) || cg_disable
// =============================================================================
module acc_buf #(
  parameter int ACC_ROWS  = 16,
  parameter int ARRAY_DIM = 8,
  parameter int PSUM_W    = 20,
  parameter int ACC_W     = 32,
  parameter int META_W    = 16
) (
  input  wire                        clk,
  input  wire                        rst_n,
  input  wire                        cg_disable,
  // From systolic_array
  input  wire                        in_valid,
  input  wire [$clog2(ACC_ROWS)-1:0] in_row_idx,
  input  wire                        in_kt_first,
  input  wire                        in_kt_last,
  input  wire [META_W-1:0]           in_meta,
  input  wire [ARRAY_DIM*PSUM_W-1:0] in_psum,
  // Current N-tile biases (held stable across kt == 0 pass)
  input  wire [ARRAY_DIM*ACC_W-1:0]  bias,
  // To PPU (1-cycle registered stage on last kt)
  output wire                        out_valid,
  output wire [META_W-1:0]           out_meta,
  output wire [ARRAY_DIM*ACC_W-1:0]  out_acc
);

  // ICG for accumulator storage (clocked only when writing intermediate k-tiles)
  wire acc_we     = in_valid && !in_kt_last;
  wire acc_icg_en = acc_we || cg_disable;
  wire gclk_acc;

  icg_cell u_icg_acc (
    .clk  (clk),
    .en   (acc_icg_en),
    .te   (1'b0),
    .gclk (gclk_acc)
  );

  // Per-lane generated accumulator storage + int32 wrap-around adder
  wire [ARRAY_DIM*ACC_W-1:0] sum_packed;

  genvar gc;
  generate
    for (gc = 0; gc < ARRAY_DIM; gc = gc + 1) begin : gen_lane
      logic signed [ACC_W-1:0] acc_q [0:ACC_ROWS-1];

      wire signed [PSUM_W-1:0] psum_s   = signed'(in_psum[gc*PSUM_W +: PSUM_W]);
      wire signed [ACC_W-1:0]  psum_ext = {{(ACC_W - PSUM_W){psum_s[PSUM_W-1]}}, psum_s};
      wire signed [ACC_W-1:0]  bias_s   = signed'(bias[gc*ACC_W +: ACC_W]);
      wire signed [ACC_W-1:0]  base_s   = in_kt_first ? bias_s : acc_q[in_row_idx];
      wire signed [ACC_W-1:0]  sum_s    = base_s + psum_ext;

      // Functional acc_we guard ensures CG_DISABLE=1 never corrupts acc_q
      always_ff @(posedge gclk_acc or negedge rst_n) begin
        if (!rst_n) begin
          for (int r = 0; r < ACC_ROWS; r = r + 1) begin
            acc_q[r] <= '0;
          end
        end else if (acc_we) begin
          acc_q[in_row_idx] <= sum_s;
        end
      end

      assign sum_packed[gc*ACC_W +: ACC_W] = sum_s;
    end
  endgenerate

  // Output register stage into PPU (valid bit on ungated clk)
  logic                       out_valid_q;
  logic [META_W-1:0]          out_meta_q;
  logic [ARRAY_DIM*ACC_W-1:0] out_acc_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      out_valid_q <= 1'b0;
      out_meta_q  <= '0;
      out_acc_q   <= '0;
    end else begin
      out_valid_q <= in_valid && in_kt_last;
      if (in_valid && in_kt_last) begin
        out_meta_q <= in_meta;
        out_acc_q  <= sum_packed;
      end
    end
  end

  assign out_valid = out_valid_q;
  assign out_meta  = out_meta_q;
  assign out_acc   = out_acc_q;

endmodule

`default_nettype wire
