`default_nettype none

// =============================================================================
// Weight-Stationary INT8 Multiply-Accumulate Processing Element (PE)
//   - w_q: stationary signed INT8 weight, clocked by row weight-load ICG
//   - a_q: activation passed west-to-east, clocked by column datapath ICG
//   - p_q: partial sum passed north-to-south, clocked by column datapath ICG
// =============================================================================
module pe #(
  parameter int ELEM_W = 8,
  parameter int PSUM_W = 20
) (
  input  wire                     w_clk,
  input  wire                     d_clk,
  input  wire                     rst_n,
  input  wire                     w_en,
  input  wire                     d_en,
  input  wire signed [ELEM_W-1:0] w_in,
  input  wire signed [ELEM_W-1:0] a_in,
  input  wire signed [PSUM_W-1:0] p_in,
  output wire signed [ELEM_W-1:0] a_out,
  output wire signed [PSUM_W-1:0] p_out
);

  logic signed [ELEM_W-1:0]   w_q;
  logic signed [ELEM_W-1:0]   a_q;
  logic signed [PSUM_W-1:0]   p_q;
  logic signed [2*ELEM_W-1:0] prod;
  logic signed [PSUM_W-1:0]   prod_ext;
  logic signed [PSUM_W-1:0]   p_next;

  assign prod     = a_in * w_q;
  assign prod_ext = {{(PSUM_W - 2*ELEM_W){prod[2*ELEM_W-1]}}, prod};
  assign p_next   = p_in + prod_ext;

`ifdef ICG_AS_ENABLE
  always_ff @(posedge w_clk or negedge rst_n) begin
    if (!rst_n) begin
      w_q <= '0;
    end else if (w_en) begin
      w_q <= w_in;
    end
  end

  always_ff @(posedge d_clk or negedge rst_n) begin
    if (!rst_n) begin
      a_q <= '0;
      p_q <= '0;
    end else if (d_en) begin
      a_q <= a_in;
      p_q <= p_next;
    end
  end
`else
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_pe_den = d_en;
  /* verilator lint_on UNUSEDSIGNAL */

  // Functional w_en guard ensures CG_DISABLE=1 (free-running w_clk) never
  // corrupts stationary weights outside weight-load cycles.
  always_ff @(posedge w_clk or negedge rst_n) begin
    if (!rst_n) begin
      w_q <= '0;
    end else if (w_en) begin
      w_q <= w_in;
    end
  end

  always_ff @(posedge d_clk or negedge rst_n) begin
    if (!rst_n) begin
      a_q <= '0;
      p_q <= '0;
    end else begin
      a_q <= a_in;
      p_q <= p_next;
    end
  end
`endif

  assign a_out = a_q;
  assign p_out = p_q;

endmodule

`default_nettype wire
