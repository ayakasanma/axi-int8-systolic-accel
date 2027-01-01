// =============================================================================
// Module: tpu_top
// Description:
//   Top-level integration of the Dual-Clock AXI4 INT8 8x8 Weight-Stationary
//   Systolic Array Accelerator.
//
// Clock / Reset Domains:
//   - aclk / bus_rst_n     : u_bus (AXI4-Lite CSR + AXI4 Master DMA), IRQ,
//                            bus-side CDC interfaces, u_core_busy_sync
//   - core_clk / core_rst_n: u_core (tpu_ctrl, 4 logical SRAM buffers / 8x
//                            SRAM1RW512x32, 8x8 ICG-gated systolic array,
//                            acc_buf, PPU, out_drain), core-side CDC interfaces
//
// Normative Instance Names (required by flow/constraints/cdc.sdc,
// flow/config/design.tcl, flow/sim/cdc_notiming.opt, and floorplan scripts):
//   - u_rst_sync_bus    (rst_sync)
//   - u_rst_sync_core   (rst_sync)
//   - u_core_busy_sync  (sync_2ff #(.WIDTH(1)))
//   - u_bus             (tpu_bus_side)
//   - u_cfg_cdc         (cdc_req_ack #(.WIDTH(96)))
//   - u_done_cdc        (cdc_req_ack #(.WIDTH(96)))
//   - u_in_fifo         (async_fifo #(.WIDTH(64), .DEPTH(FIFO_DEPTH)))
//   - u_out_fifo        (async_fifo #(.WIDTH(64), .DEPTH(FIFO_DEPTH)))
//   - u_core            (tpu_core)
// =============================================================================
`default_nettype none

module tpu_top #(
  parameter int AXI_ID_W   = 4,
  parameter int AXI_ADDR_W = 32,
  parameter int AXI_DATA_W = 64,
  parameter int ACC_ROWS   = 16,
  parameter int BUF_DEPTH  = 512,
  parameter int FIFO_DEPTH = 32,
  parameter int MAX_BURST  = 16
) (
  input  wire                         aclk,
  input  wire                         aresetn,
  input  wire                         core_clk,
  output wire                         irq,

  // AXI4-Lite slave (12-bit byte address, 32-bit data)
  input  wire [11:0]                  s_axil_awaddr,
  input  wire [2:0]                   s_axil_awprot,
  input  wire                         s_axil_awvalid,
  output wire                         s_axil_awready,
  input  wire [31:0]                  s_axil_wdata,
  input  wire [3:0]                   s_axil_wstrb,
  input  wire                         s_axil_wvalid,
  output wire                         s_axil_wready,
  output wire [1:0]                   s_axil_bresp,
  output wire                         s_axil_bvalid,
  input  wire                         s_axil_bready,
  input  wire [11:0]                  s_axil_araddr,
  input  wire [2:0]                   s_axil_arprot,
  input  wire                         s_axil_arvalid,
  output wire                         s_axil_arready,
  output wire [31:0]                  s_axil_rdata,
  output wire [1:0]                   s_axil_rresp,
  output wire                         s_axil_rvalid,
  input  wire                         s_axil_rready,

  // AXI4 master (full signal set)
  output wire [AXI_ID_W-1:0]          m_axi_awid,
  output wire [AXI_ADDR_W-1:0]        m_axi_awaddr,
  output wire [7:0]                   m_axi_awlen,
  output wire [2:0]                   m_axi_awsize,
  output wire [1:0]                   m_axi_awburst,
  output wire                         m_axi_awlock,
  output wire [3:0]                   m_axi_awcache,
  output wire [2:0]                   m_axi_awprot,
  output wire [3:0]                   m_axi_awqos,
  output wire                         m_axi_awvalid,
  input  wire                         m_axi_awready,
  output wire [AXI_DATA_W-1:0]        m_axi_wdata,
  output wire [AXI_DATA_W/8-1:0]      m_axi_wstrb,
  output wire                         m_axi_wlast,
  output wire                         m_axi_wvalid,
  input  wire                         m_axi_wready,
  input  wire [AXI_ID_W-1:0]          m_axi_bid,
  input  wire [1:0]                   m_axi_bresp,
  input  wire                         m_axi_bvalid,
  output wire                         m_axi_bready,
  output wire [AXI_ID_W-1:0]          m_axi_arid,
  output wire [AXI_ADDR_W-1:0]        m_axi_araddr,
  output wire [7:0]                   m_axi_arlen,
  output wire [2:0]                   m_axi_arsize,
  output wire [1:0]                   m_axi_arburst,
  output wire                         m_axi_arlock,
  output wire [3:0]                   m_axi_arcache,
  output wire [2:0]                   m_axi_arprot,
  output wire [3:0]                   m_axi_arqos,
  output wire                         m_axi_arvalid,
  input  wire                         m_axi_arready,
  input  wire [AXI_ID_W-1:0]          m_axi_rid,
  input  wire [AXI_DATA_W-1:0]        m_axi_rdata,
  input  wire [1:0]                   m_axi_rresp,
  input  wire                         m_axi_rlast,
  input  wire                         m_axi_rvalid,
  output wire                         m_axi_rready
);

  localparam int FIFO_CNT_W = $clog2(FIFO_DEPTH) + 1;

  // ---------------------------------------------------------------------------
  // Internal Reset & CDC Interconnect Wires
  // ---------------------------------------------------------------------------
  wire                  bus_rst_n;
  wire                  core_rst_n;

  wire                  core_busy;
  wire                  core_busy_sync;

  // Config CDC (aclk -> core_clk)
  wire                  bus_cfg_valid;
  wire                  bus_cfg_ready;
  wire [95:0]           bus_cfg_data;
  wire                  core_cfg_valid;
  wire [95:0]           core_cfg_data;

  // Done + perf CDC (core_clk -> aclk)
  wire                  core_done_valid;
  wire                  core_done_ready;
  wire [95:0]           core_done_data;
  wire                  bus_done_valid;
  wire [95:0]           bus_done_data;

  // IN Async FIFO (aclk write -> core_clk read, 64b)
  wire [63:0]           in_fifo_wdata;
  wire                  in_fifo_wvalid;
  wire                  in_fifo_wready;
  wire [FIFO_CNT_W-1:0] in_fifo_wfree;
  wire [63:0]           in_fifo_rdata;
  wire                  in_fifo_rvalid;
  wire                  in_fifo_rready;
  wire [FIFO_CNT_W-1:0] in_fifo_ravail;

  // OUT Async FIFO (core_clk write -> aclk read, 64b)
  wire [63:0]           out_fifo_wdata;
  wire                  out_fifo_wvalid;
  wire                  out_fifo_wready;
  wire [FIFO_CNT_W-1:0] out_fifo_wfree;
  wire [63:0]           out_fifo_rdata;
  wire                  out_fifo_rvalid;
  wire                  out_fifo_rready;
  wire [FIFO_CNT_W-1:0] out_fifo_ravail;

  // ---------------------------------------------------------------------------
  // Per-Domain Reset Synchronizers (async-assert, 2-FF sync-deassert)
  // ---------------------------------------------------------------------------
  rst_sync u_rst_sync_bus (
    .clk    (aclk),
    .arst_n (aresetn),
    .rst_n  (bus_rst_n)
  );

  rst_sync u_rst_sync_core (
    .clk    (core_clk),
    .arst_n (aresetn),
    .rst_n  (core_rst_n)
  );

  // ---------------------------------------------------------------------------
  // Single-Bit core_busy Status Synchronizer (core_clk -> aclk)
  // ---------------------------------------------------------------------------
  sync_2ff #(
    .WIDTH   (1),
    .RST_VAL (1'b0)
  ) u_core_busy_sync (
    .clk   (aclk),
    .rst_n (bus_rst_n),
    .d     (core_busy),
    .q     (core_busy_sync)
  );

  // ---------------------------------------------------------------------------
  // Bus-Clock Subsystem: AXI4-Lite CSR + AXI4 Master DMA + IRQ
  // ---------------------------------------------------------------------------
  tpu_bus_side #(
    .AXI_ID_W   (AXI_ID_W),
    .AXI_ADDR_W (AXI_ADDR_W),
    .AXI_DATA_W (AXI_DATA_W),
    .ACC_ROWS   (ACC_ROWS),
    .BUF_DEPTH  (BUF_DEPTH),
    .FIFO_DEPTH (FIFO_DEPTH),
    .MAX_BURST  (MAX_BURST)
  ) u_bus (
    .aclk           (aclk),
    .bus_rst_n      (bus_rst_n),
    .s_axil_awaddr  (s_axil_awaddr),
    .s_axil_awprot  (s_axil_awprot),
    .s_axil_awvalid (s_axil_awvalid),
    .s_axil_awready (s_axil_awready),
    .s_axil_wdata   (s_axil_wdata),
    .s_axil_wstrb   (s_axil_wstrb),
    .s_axil_wvalid  (s_axil_wvalid),
    .s_axil_wready  (s_axil_wready),
    .s_axil_bresp   (s_axil_bresp),
    .s_axil_bvalid  (s_axil_bvalid),
    .s_axil_bready  (s_axil_bready),
    .s_axil_araddr  (s_axil_araddr),
    .s_axil_arprot  (s_axil_arprot),
    .s_axil_arvalid (s_axil_arvalid),
    .s_axil_arready (s_axil_arready),
    .s_axil_rdata   (s_axil_rdata),
    .s_axil_rresp   (s_axil_rresp),
    .s_axil_rvalid  (s_axil_rvalid),
    .s_axil_rready  (s_axil_rready),
    .m_axi_awid     (m_axi_awid),
    .m_axi_awaddr   (m_axi_awaddr),
    .m_axi_awlen    (m_axi_awlen),
    .m_axi_awsize   (m_axi_awsize),
    .m_axi_awburst  (m_axi_awburst),
    .m_axi_awlock   (m_axi_awlock),
    .m_axi_awcache  (m_axi_awcache),
    .m_axi_awprot   (m_axi_awprot),
    .m_axi_awqos    (m_axi_awqos),
    .m_axi_awvalid  (m_axi_awvalid),
    .m_axi_awready  (m_axi_awready),
    .m_axi_wdata    (m_axi_wdata),
    .m_axi_wstrb    (m_axi_wstrb),
    .m_axi_wlast    (m_axi_wlast),
    .m_axi_wvalid   (m_axi_wvalid),
    .m_axi_wready   (m_axi_wready),
    .m_axi_bid      (m_axi_bid),
    .m_axi_bresp    (m_axi_bresp),
    .m_axi_bvalid   (m_axi_bvalid),
    .m_axi_bready   (m_axi_bready),
    .m_axi_arid     (m_axi_arid),
    .m_axi_araddr   (m_axi_araddr),
    .m_axi_arlen    (m_axi_arlen),
    .m_axi_arsize   (m_axi_arsize),
    .m_axi_arburst  (m_axi_arburst),
    .m_axi_arlock   (m_axi_arlock),
    .m_axi_arcache  (m_axi_arcache),
    .m_axi_arprot   (m_axi_arprot),
    .m_axi_arqos    (m_axi_arqos),
    .m_axi_arvalid  (m_axi_arvalid),
    .m_axi_arready  (m_axi_arready),
    .m_axi_rid      (m_axi_rid),
    .m_axi_rdata    (m_axi_rdata),
    .m_axi_rresp    (m_axi_rresp),
    .m_axi_rlast    (m_axi_rlast),
    .m_axi_rvalid   (m_axi_rvalid),
    .m_axi_rready   (m_axi_rready),
    .irq            (irq),
    .cfg_valid      (bus_cfg_valid),
    .cfg_ready      (bus_cfg_ready),
    .cfg_data       (bus_cfg_data),
    .done_valid     (bus_done_valid),
    .done_data      (bus_done_data),
    .in_wdata       (in_fifo_wdata),
    .in_wvalid      (in_fifo_wvalid),
    .in_wready      (in_fifo_wready),
    .in_wfree       (in_fifo_wfree),
    .out_rdata      (out_fifo_rdata),
    .out_rvalid     (out_fifo_rvalid),
    .out_rready     (out_fifo_rready),
    .out_ravail     (out_fifo_ravail),
    .core_busy_sync (core_busy_sync)
  );

  // ---------------------------------------------------------------------------
  // 2-Phase Toggle Req/Ack CDC Handshakes (96-bit cfg & done/perf payloads)
  // ---------------------------------------------------------------------------
  cdc_req_ack #(
    .WIDTH (96)
  ) u_cfg_cdc (
    .src_clk   (aclk),
    .src_rst_n (bus_rst_n),
    .src_valid (bus_cfg_valid),
    .src_ready (bus_cfg_ready),
    .src_data  (bus_cfg_data),
    .dst_clk   (core_clk),
    .dst_rst_n (core_rst_n),
    .dst_valid (core_cfg_valid),
    .dst_data  (core_cfg_data)
  );

  cdc_req_ack #(
    .WIDTH (96)
  ) u_done_cdc (
    .src_clk   (core_clk),
    .src_rst_n (core_rst_n),
    .src_valid (core_done_valid),
    .src_ready (core_done_ready),
    .src_data  (core_done_data),
    .dst_clk   (aclk),
    .dst_rst_n (bus_rst_n),
    .dst_valid (bus_done_valid),
    .dst_data  (bus_done_data)
  );

  // ---------------------------------------------------------------------------
  // Gray-Code Asynchronous Data FIFOs (FWFT, 64-bit x FIFO_DEPTH)
  // ---------------------------------------------------------------------------
  async_fifo #(
    .WIDTH (64),
    .DEPTH (FIFO_DEPTH)
  ) u_in_fifo (
    .wclk   (aclk),
    .wrst_n (bus_rst_n),
    .wdata  (in_fifo_wdata),
    .wvalid (in_fifo_wvalid),
    .wready (in_fifo_wready),
    .wfree  (in_fifo_wfree),
    .rclk   (core_clk),
    .rrst_n (core_rst_n),
    .rdata  (in_fifo_rdata),
    .rvalid (in_fifo_rvalid),
    .rready (in_fifo_rready),
    .ravail (in_fifo_ravail)
  );

  async_fifo #(
    .WIDTH (64),
    .DEPTH (FIFO_DEPTH)
  ) u_out_fifo (
    .wclk   (core_clk),
    .wrst_n (core_rst_n),
    .wdata  (out_fifo_wdata),
    .wvalid (out_fifo_wvalid),
    .wready (out_fifo_wready),
    .wfree  (out_fifo_wfree),
    .rclk   (aclk),
    .rrst_n (bus_rst_n),
    .rdata  (out_fifo_rdata),
    .rvalid (out_fifo_rvalid),
    .rready (out_fifo_rready),
    .ravail (out_fifo_ravail)
  );

  // ---------------------------------------------------------------------------
  // Core-Clock Subsystem: 8x8 INT8 Systolic Array + 4 Logical SRAM Buffers + PPU
  // ---------------------------------------------------------------------------
  tpu_core #(
    .ACC_ROWS  (ACC_ROWS),
    .BUF_DEPTH (BUF_DEPTH)
  ) u_core (
    .core_clk   (core_clk),
    .core_rst_n (core_rst_n),
    .cfg_valid  (core_cfg_valid),
    .cfg_data   (core_cfg_data),
    .done_valid (core_done_valid),
    .done_ready (core_done_ready),
    .done_data  (core_done_data),
    .in_data    (in_fifo_rdata),
    .in_valid   (in_fifo_rvalid),
    .in_ready   (in_fifo_rready),
    .out_data   (out_fifo_wdata),
    .out_valid  (out_fifo_wvalid),
    .out_ready  (out_fifo_wready),
    .core_busy  (core_busy)
  );

  // Consume unused FIFO credit outputs cleanly for lint
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_ok = &{1'b0, in_fifo_ravail, out_fifo_wfree};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
