`default_nettype none
/* verilator lint_off DECLFILENAME */

// =============================================================================
// Simulation-only behavioral stub models matching SAED32 SRAM1RW pinout and
// 1-cycle synchronous read / write semantics.
// NOT included in synthesis filelists (DC/ICC2/PT use vendor SAED32 .db/.ndm).
// =============================================================================

module SRAM1RW512x32 (
  input  wire [8:0]  A,
  input  wire        CE,
  input  wire        WEB,
  input  wire        OEB,
  input  wire        CSB,
  input  wire [31:0] I,
  output wire [31:0] O
);
  wire re = (~CSB) & WEB;
  wire we = (~CSB) & (~WEB);

  reg [31:0] mem [0:511];
  reg [31:0] dout;

  always @(posedge CE) begin
    if (re) begin
      dout <= mem[A];
    end
    if (we) begin
      mem[A] <= I;
    end
  end

`ifdef VERILATOR
  assign O = OEB ? 32'h0000_0000 : dout;
`else
  assign O = OEB ? 32'hzzzz_zzzz : dout;
`endif
endmodule

module SRAM1RW256x32 (
  input  wire [7:0]  A,
  input  wire        CE,
  input  wire        WEB,
  input  wire        OEB,
  input  wire        CSB,
  input  wire [31:0] I,
  output wire [31:0] O
);
  wire re = (~CSB) & WEB;
  wire we = (~CSB) & (~WEB);

  reg [31:0] mem [0:255];
  reg [31:0] dout;

  always @(posedge CE) begin
    if (re) begin
      dout <= mem[A];
    end
    if (we) begin
      mem[A] <= I;
    end
  end

`ifdef VERILATOR
  assign O = OEB ? 32'h0000_0000 : dout;
`else
  assign O = OEB ? 32'hzzzz_zzzz : dout;
`endif
endmodule

/* verilator lint_on DECLFILENAME */
`default_nettype wire
