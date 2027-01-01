// =============================================================================
// rst_sync.sv — Asynchronous-assert, 2-FF synchronous-deassert reset sync
//
// Normative SDC / dont_touch hook names:
//   - rst_meta_q : first reset-synchronizer stage
//   - rst_sync_q : second reset-synchronizer stage (drives rst_n)
// =============================================================================
`default_nettype none

module rst_sync (
  input  wire clk,
  input  wire arst_n,
  output wire rst_n
);

  logic rst_meta_q;
  logic rst_sync_q;

  always_ff @(posedge clk or negedge arst_n) begin
    if (!arst_n) begin
      rst_meta_q <= 1'b0;
      rst_sync_q <= 1'b0;
    end else begin
      rst_meta_q <= 1'b1;
      rst_sync_q <= rst_meta_q;
    end
  end

  assign rst_n = rst_sync_q;

endmodule

`default_nettype wire
