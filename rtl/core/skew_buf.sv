`default_nettype none

// =============================================================================
// Input Activation Skew Triangle Buffer
//   Row r (0 .. ARRAY_DIM-1) is delayed by exactly r cycles.
//   Total registers for ARRAY_DIM=8: 0+1+2+3+4+5+6+7 = 28 int8 registers.
// =============================================================================
module skew_buf #(
  parameter int ARRAY_DIM = 8,
  parameter int ELEM_W    = 8
) (
  input  wire                        clk,
  input  wire                        rst_n,
  input  wire                        en,
  input  wire [ARRAY_DIM*ELEM_W-1:0] a_in,
  output wire [ARRAY_DIM*ELEM_W-1:0] a_out
);

`ifndef ICG_AS_ENABLE
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_skew_en = en;
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  genvar r;
  generate
    for (r = 0; r < ARRAY_DIM; r = r + 1) begin : gen_row
      if (r == 0) begin : gen_delay0
        assign a_out[0 +: ELEM_W] = a_in[0 +: ELEM_W];
      end else begin : gen_delay_n
        logic [ELEM_W-1:0] d_q [0:r-1];

        always_ff @(posedge clk or negedge rst_n) begin
          if (!rst_n) begin
            for (int i = 0; i < r; i = i + 1) begin
              d_q[i] <= '0;
            end
          end else begin
`ifdef ICG_AS_ENABLE
            if (en) begin
              d_q[0] <= a_in[r*ELEM_W +: ELEM_W];
              for (int i = 1; i < r; i = i + 1) begin
                d_q[i] <= d_q[i-1];
              end
            end
`else
            d_q[0] <= a_in[r*ELEM_W +: ELEM_W];
            for (int i = 1; i < r; i = i + 1) begin
              d_q[i] <= d_q[i-1];
            end
`endif
          end
        end

        assign a_out[r*ELEM_W +: ELEM_W] = d_q[r-1];
      end
    end
  endgenerate

endmodule

`default_nettype wire
