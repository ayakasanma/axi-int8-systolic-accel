`default_nettype none

// =============================================================================
// Single-port SRAM wrapper mapping a 64-bit logical buffer to 2x SAED32 32-bit
// SRAM1RW macros side by side (u_sram_lo for [31:0], u_sram_hi for [63:32]).
// =============================================================================
module sram_sp #(
  parameter int DEPTH = 512,
  parameter int WIDTH = 64
) (
  input  wire                     clk,
  input  wire                     cs,
  input  wire                     we,
  input  wire [$clog2(DEPTH)-1:0] addr,
  input  wire [WIDTH-1:0]         wdata,
  output wire [WIDTH-1:0]         rdata
);

  wire csb = ~cs;
  wire web = ~we;

  generate
    if (DEPTH == 512 && WIDTH == 64) begin : gen_512x64
      SRAM1RW512x32 u_sram_lo (
        .A   (addr),
        .CE  (clk),
        .WEB (web),
        .OEB (1'b0),
        .CSB (csb),
        .I   (wdata[31:0]),
        .O   (rdata[31:0])
      );
      SRAM1RW512x32 u_sram_hi (
        .A   (addr),
        .CE  (clk),
        .WEB (web),
        .OEB (1'b0),
        .CSB (csb),
        .I   (wdata[63:32]),
        .O   (rdata[63:32])
      );
    end else if (DEPTH == 256 && WIDTH == 64) begin : gen_256x64
      SRAM1RW256x32 u_sram_lo (
        .A   (addr),
        .CE  (clk),
        .WEB (web),
        .OEB (1'b0),
        .CSB (csb),
        .I   (wdata[31:0]),
        .O   (rdata[31:0])
      );
      SRAM1RW256x32 u_sram_hi (
        .A   (addr),
        .CE  (clk),
        .WEB (web),
        .OEB (1'b0),
        .CSB (csb),
        .I   (wdata[63:32]),
        .O   (rdata[63:32])
      );
    end else begin : gen_generic
      logic [WIDTH-1:0] mem [0:DEPTH-1];
      logic [WIDTH-1:0] rdata_q;
      always_ff @(posedge clk) begin
        if (cs && !we) begin
          rdata_q <= mem[addr];
        end
        if (cs && we) begin
          mem[addr] <= wdata;
        end
      end
      assign rdata = rdata_q;
    end
  endgenerate

endmodule

`default_nettype wire
