`default_nettype none
// Yosys blackbox declaration for SRAM1RW512x32 (Open-Source Nangate45 Shadow Flow)
(* blackbox *)
module SRAM1RW512x32 (
  input  wire [8:0]  A,
  input  wire        CE,
  input  wire        WEB,
  input  wire        OEB,
  input  wire        CSB,
  input  wire [31:0] I,
  output wire [31:0] O
);
endmodule
`default_nettype wire
