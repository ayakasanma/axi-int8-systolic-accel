// =============================================================================
// Module: tpu_bus_side
// Description:
//   Bus-clock (aclk) domain subsystem integrating the AXI4-Lite slave CSR
//   register file / job controller (u_csr) and the AXI4 master DMA engine
//   (u_dma). Interfaces to CDC primitives (u_cfg_cdc, u_done_cdc, u_in_fifo,
//   u_out_fifo, core_busy sync) in tpu_top.
//
// Normative Contracts:
//   - Port list & parameters match PROJECT.md / M3 contract verbatim.
//   - Sub-instance names MUST be u_csr (axi4_lite_csr) and u_dma (axi4_dma).
//   - No dependency on tpu_pkg.
// =============================================================================
`default_nettype none

module tpu_bus_side #(
  parameter int AXI_ID_W   = 4,
  parameter int AXI_ADDR_W = 32,
  parameter int AXI_DATA_W = 64,
  parameter int ACC_ROWS   = 16,
  parameter int BUF_DEPTH  = 512,
  parameter int FIFO_DEPTH = 32,
  parameter int MAX_BURST  = 16
) (
  input  wire                         aclk,
  input  wire                         bus_rst_n,
  // AXI4-Lite slave (12-bit addr, 32-bit data)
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
  output wire                         m_axi_rready,
  output wire                         irq,
  // to u_cfg_cdc source
  output wire                         cfg_valid,
  input  wire                         cfg_ready,
  output wire [95:0]                  cfg_data,
  // from u_done_cdc destination
  input  wire                         done_valid,
  input  wire [95:0]                  done_data,
  // IN FIFO write side
  output wire [63:0]                  in_wdata,
  output wire                         in_wvalid,
  input  wire                         in_wready,
  input  wire [$clog2(FIFO_DEPTH):0]  in_wfree,
  // OUT FIFO read side (FWFT)
  input  wire [63:0]                  out_rdata,
  input  wire                         out_rvalid,
  output wire                         out_rready,
  input  wire [$clog2(FIFO_DEPTH):0]  out_ravail,
  // 2-FF synced core_busy
  input  wire                         core_busy_sync
);

  // ---------------------------------------------------------------------------
  // Internal Interconnect: u_csr <-> u_dma
  // ---------------------------------------------------------------------------
  wire        job_start;
  wire [15:0] job_dim_m;
  wire [15:0] job_dim_n;
  wire [15:0] job_dim_k;
  wire [31:0] job_a_addr;
  wire [31:0] job_a_stride;
  wire [31:0] job_w_addr;
  wire [31:0] job_w_stride;
  wire [31:0] job_bias_addr;
  wire [31:0] job_c_addr;
  wire [31:0] job_c_stride;

  wire        dma_rd_done;
  wire        dma_wr_done;
  wire        dma_rd_beat;
  wire        dma_wr_beat;
  wire        dma_rd_err_valid;
  wire [1:0]  dma_rd_err_resp;
  wire [31:0] dma_rd_err_addr;
  wire        dma_wr_err_valid;
  wire [1:0]  dma_wr_err_resp;
  wire [31:0] dma_wr_err_addr;

  // ---------------------------------------------------------------------------
  // AXI4-Lite Slave CSR & Job Controller (u_csr)
  // ---------------------------------------------------------------------------
  axi4_lite_csr #(
    .ACC_ROWS   (ACC_ROWS),
    .BUF_DEPTH  (BUF_DEPTH),
    .FIFO_DEPTH (FIFO_DEPTH)
  ) u_csr (
    .aclk             (aclk),
    .bus_rst_n        (bus_rst_n),
    .s_axil_awaddr    (s_axil_awaddr),
    .s_axil_awprot    (s_axil_awprot),
    .s_axil_awvalid   (s_axil_awvalid),
    .s_axil_awready   (s_axil_awready),
    .s_axil_wdata     (s_axil_wdata),
    .s_axil_wstrb     (s_axil_wstrb),
    .s_axil_wvalid    (s_axil_wvalid),
    .s_axil_wready    (s_axil_wready),
    .s_axil_bresp     (s_axil_bresp),
    .s_axil_bvalid    (s_axil_bvalid),
    .s_axil_bready    (s_axil_bready),
    .s_axil_araddr    (s_axil_araddr),
    .s_axil_arprot    (s_axil_arprot),
    .s_axil_arvalid   (s_axil_arvalid),
    .s_axil_arready   (s_axil_arready),
    .s_axil_rdata     (s_axil_rdata),
    .s_axil_rresp     (s_axil_rresp),
    .s_axil_rvalid    (s_axil_rvalid),
    .s_axil_rready    (s_axil_rready),
    .irq              (irq),
    .cfg_valid        (cfg_valid),
    .cfg_ready        (cfg_ready),
    .cfg_data         (cfg_data),
    .done_valid       (done_valid),
    .done_data        (done_data),
    .core_busy_sync   (core_busy_sync),
    .job_start        (job_start),
    .job_dim_m        (job_dim_m),
    .job_dim_n        (job_dim_n),
    .job_dim_k        (job_dim_k),
    .job_a_addr       (job_a_addr),
    .job_a_stride     (job_a_stride),
    .job_w_addr       (job_w_addr),
    .job_w_stride     (job_w_stride),
    .job_bias_addr    (job_bias_addr),
    .job_c_addr       (job_c_addr),
    .job_c_stride     (job_c_stride),
    .dma_rd_done      (dma_rd_done),
    .dma_wr_done      (dma_wr_done),
    .dma_rd_beat      (dma_rd_beat),
    .dma_wr_beat      (dma_wr_beat),
    .dma_rd_err_valid (dma_rd_err_valid),
    .dma_rd_err_resp  (dma_rd_err_resp),
    .dma_rd_err_addr  (dma_rd_err_addr),
    .dma_wr_err_valid (dma_wr_err_valid),
    .dma_wr_err_resp  (dma_wr_err_resp),
    .dma_wr_err_addr  (dma_wr_err_addr)
  );

  // ---------------------------------------------------------------------------
  // AXI4 Master DMA Engine (u_dma)
  // ---------------------------------------------------------------------------
  axi4_dma #(
    .AXI_ID_W   (AXI_ID_W),
    .AXI_ADDR_W (AXI_ADDR_W),
    .AXI_DATA_W (AXI_DATA_W),
    .FIFO_DEPTH (FIFO_DEPTH),
    .MAX_BURST  (MAX_BURST)
  ) u_dma (
    .aclk             (aclk),
    .bus_rst_n        (bus_rst_n),
    .job_start        (job_start),
    .job_dim_m        (job_dim_m),
    .job_dim_n        (job_dim_n),
    .job_dim_k        (job_dim_k),
    .job_a_addr       (job_a_addr),
    .job_a_stride     (job_a_stride),
    .job_w_addr       (job_w_addr),
    .job_w_stride     (job_w_stride),
    .job_bias_addr    (job_bias_addr),
    .job_c_addr       (job_c_addr),
    .job_c_stride     (job_c_stride),
    .dma_rd_done      (dma_rd_done),
    .dma_wr_done      (dma_wr_done),
    .dma_rd_beat      (dma_rd_beat),
    .dma_wr_beat      (dma_wr_beat),
    .dma_rd_err_valid (dma_rd_err_valid),
    .dma_rd_err_resp  (dma_rd_err_resp),
    .dma_rd_err_addr  (dma_rd_err_addr),
    .dma_wr_err_valid (dma_wr_err_valid),
    .dma_wr_err_resp  (dma_wr_err_resp),
    .dma_wr_err_addr  (dma_wr_err_addr),
    .m_axi_awid       (m_axi_awid),
    .m_axi_awaddr     (m_axi_awaddr),
    .m_axi_awlen      (m_axi_awlen),
    .m_axi_awsize     (m_axi_awsize),
    .m_axi_awburst    (m_axi_awburst),
    .m_axi_awlock     (m_axi_awlock),
    .m_axi_awcache    (m_axi_awcache),
    .m_axi_awprot     (m_axi_awprot),
    .m_axi_awqos      (m_axi_awqos),
    .m_axi_awvalid    (m_axi_awvalid),
    .m_axi_awready    (m_axi_awready),
    .m_axi_wdata      (m_axi_wdata),
    .m_axi_wstrb      (m_axi_wstrb),
    .m_axi_wlast      (m_axi_wlast),
    .m_axi_wvalid     (m_axi_wvalid),
    .m_axi_wready     (m_axi_wready),
    .m_axi_bid        (m_axi_bid),
    .m_axi_bresp      (m_axi_bresp),
    .m_axi_bvalid     (m_axi_bvalid),
    .m_axi_bready     (m_axi_bready),
    .m_axi_arid       (m_axi_arid),
    .m_axi_araddr     (m_axi_araddr),
    .m_axi_arlen      (m_axi_arlen),
    .m_axi_arsize     (m_axi_arsize),
    .m_axi_arburst    (m_axi_arburst),
    .m_axi_arlock     (m_axi_arlock),
    .m_axi_arcache    (m_axi_arcache),
    .m_axi_arprot     (m_axi_arprot),
    .m_axi_arqos      (m_axi_arqos),
    .m_axi_arvalid    (m_axi_arvalid),
    .m_axi_arready    (m_axi_arready),
    .m_axi_rid        (m_axi_rid),
    .m_axi_rdata      (m_axi_rdata),
    .m_axi_rresp      (m_axi_rresp),
    .m_axi_rlast      (m_axi_rlast),
    .m_axi_rvalid     (m_axi_rvalid),
    .m_axi_rready     (m_axi_rready),
    .in_wdata         (in_wdata),
    .in_wvalid        (in_wvalid),
    .in_wready        (in_wready),
    .in_wfree         (in_wfree),
    .out_rdata        (out_rdata),
    .out_rvalid       (out_rvalid),
    .out_rready       (out_rready),
    .out_ravail       (out_ravail)
  );

endmodule

`default_nettype wire
