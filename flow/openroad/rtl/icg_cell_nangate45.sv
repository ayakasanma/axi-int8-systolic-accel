`default_nettype none

// =============================================================================
// Nangate45 Open-Source PDK Shadow Flow wrapper for icg_cell
// Maps behavioral icg_cell directly onto Nangate45 standard-cell ICG
// CLKGATETST_X2 (latch_posedge_precontrol: CK, E, SE -> GCK).
//
// Used ONLY by flow/openroad/synth.tcl (Open-Source PDK Shadow Flow, D15).
// Does NOT modify rtl/core/icg_cell.sv or SAED32 flow collateral.
// =============================================================================
(* blackbox *)
module CLKGATETST_X2 (
  input  wire CK,
  input  wire E,
  input  wire SE,
  output wire GCK
);
endmodule

module icg_cell (
  input  wire clk,
  input  wire en,
  input  wire te,
  output wire gclk
);

  CLKGATETST_X2 u_icg (
    .CK  (clk),
    .E   (en),
    .SE  (te),
    .GCK (gclk)
  );

endmodule

`default_nettype wire
