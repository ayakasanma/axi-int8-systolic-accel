`default_nettype none

// =============================================================================
// Output Partial-Sum De-Skew Triangle Buffer
//   Column c (0 .. ARRAY_DIM-1) is delayed by (ARRAY_DIM - 1 - c) cycles.
//   Each column c is clocked by its corresponding column ICG gclk_col[c].
//   Total registers for ARRAY_DIM=8: 7+6+5+4+3+2+1+0 = 28 PSUM_W registers.
// =============================================================================
module deskew_buf #(
  parameter int ARRAY_DIM = 8,
  parameter int PSUM_W    = 20
) (
  input  wire [ARRAY_DIM-1:0]        col_clk,
  input  wire                        rst_n,
  input  wire [ARRAY_DIM-1:0]        col_en,
  input  wire [ARRAY_DIM*PSUM_W-1:0] p_in,
  output wire [ARRAY_DIM*PSUM_W-1:0] p_out
);

`ifndef ICG_AS_ENABLE
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_deskew_en = |col_en;
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  genvar c;
  generate
    for (c = 0; c < ARRAY_DIM; c = c + 1) begin : gen_col
      localparam int STAGES = ARRAY_DIM - 1 - c;
      if (STAGES == 0) begin : gen_delay0
        /* verilator lint_off UNUSEDSIGNAL */
        wire _unused_last_col_clk = col_clk[c];
        wire _unused_last_col_en  = col_en[c];
        /* verilator lint_on UNUSEDSIGNAL */
        assign p_out[c*PSUM_W +: PSUM_W] = p_in[c*PSUM_W +: PSUM_W];
      end else begin : gen_delay_n
        logic [PSUM_W-1:0] d_q [0:STAGES-1];

        always_ff @(posedge col_clk[c] or negedge rst_n) begin
          if (!rst_n) begin
            for (int i = 0; i < STAGES; i = i + 1) begin
              d_q[i] <= '0;
            end
          end else begin
`ifdef ICG_AS_ENABLE
            if (col_en[c]) begin
              d_q[0] <= p_in[c*PSUM_W +: PSUM_W];
              for (int i = 1; i < STAGES; i = i + 1) begin
                d_q[i] <= d_q[i-1];
              end
            end
`else
            d_q[0] <= p_in[c*PSUM_W +: PSUM_W];
            for (int i = 1; i < STAGES; i = i + 1) begin
              d_q[i] <= d_q[i-1];
            end
`endif
          end
        end

        assign p_out[c*PSUM_W +: PSUM_W] = d_q[STAGES-1];
      end
    end
  endgenerate

endmodule

`default_nettype wire
