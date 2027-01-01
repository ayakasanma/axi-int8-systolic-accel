`default_nettype none

// =============================================================================
// Integrated Clock Gating (ICG) cell wrapper
//   - SAED32_CELLS:  instantiates SAED32 CGLPPRX2_RVT integrated clock gate
//   - ICG_AS_ENABLE: bypasses clock gate (gclk = clk); downstream flops use
//                    explicit clock-enable logic (race-free sim fallback)
//   - Default:       latch-based behavioral ICG (standard synthesis/RTL model)
// =============================================================================
module icg_cell (
  input  wire clk,
  input  wire en,
  input  wire te,
  output wire gclk
);

`ifdef SAED32_CELLS
  CGLPPRX2_RVT u_icg (
    .CLK  (clk),
    .EN   (en),
    .SE   (te),
    .GCLK (gclk)
  );
`elsif ICG_AS_ENABLE
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_icg_en = en ^ te;
  /* verilator lint_on UNUSEDSIGNAL */
  assign gclk = clk;
`else
  logic en_lat;

  /* verilator lint_off LATCH */
  always_latch begin
    if (!clk) begin
      en_lat = en | te;
    end
  end
  /* verilator lint_on LATCH */

  assign gclk = clk & en_lat;
`endif

endmodule

`default_nettype wire
