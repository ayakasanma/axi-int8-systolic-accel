// =============================================================================
// File: rtl/sva/top_sva_bind.sv
// Description:
//   Top-level SVA bind file and cross-domain integration checker for tpu_top.
//
//   - Binds `axi_sva` onto `tpu_top` (verifying s_axil_* and m_axi_* protocol,
//     4KB non-crossing, alignment, WSTRB, WLAST/RLAST beat counts, and ordering).
//   - Defines and binds `tpu_top_sva` onto `tpu_top` (verifying top-level reset
//     synchronization, CDC handshake stability, and DMA-to-async_fifo credit
//     safety across u_in_fifo and u_out_fifo).
//   - Note: `core_sva` (in rtl/sva/core_sva.sv) and `async_fifo_sva` /
//     `cdc_req_ack_sva` / `rst_sync_sva` (in rtl/sva/cdc_sva.sv) already use
//     module-type `bind` statements, which automatically attach to `u_core`,
//     `u_in_fifo`, `u_out_fifo`, `u_cfg_cdc`, `u_done_cdc`, `u_rst_sync_bus`,
//     and `u_rst_sync_core` inside `tpu_top`. Re-binding them here would create
//     duplicate checker instances; keeping single canonical module-level binds
//     ensures zero duplicate-bind warnings/errors in Verilator and VCS.
//
// Compilation Guard (PROJECT.md D13):
//   Wrapped in `ifndef SYNTHESIS and `ifndef __ICARUS__.
// =============================================================================
`default_nettype none

`ifndef SYNTHESIS
`ifndef __ICARUS__

/* verilator lint_off DECLFILENAME */
module tpu_top_sva (
  input wire        aclk,
  input wire        core_clk,
  input wire        aresetn,
  input wire        bus_rst_n,
  input wire        core_rst_n,
  input wire        bus_cfg_valid,
  input wire        bus_cfg_ready,
  input wire [95:0] bus_cfg_data,
  input wire        core_done_valid,
  input wire        core_done_ready,
  input wire [95:0] core_done_data,
  input wire        in_fifo_wvalid,
  input wire        in_fifo_wready,
  input wire        out_fifo_rvalid,
  input wire        out_fifo_rready
);

  // 1. Both domain resets must stay low whenever external aresetn is low
  a_top_bus_rst_low: assert property (
    @(posedge aclk) (!aresetn) |-> (!bus_rst_n)
  ) else $error("[top_sva] bus_rst_n high while aresetn is asserted low");

  a_top_core_rst_low: assert property (
    @(posedge core_clk) (!aresetn) |-> (!core_rst_n)
  ) else $error("[top_sva] core_rst_n high while aresetn is asserted low");

  // 2. Bus -> Core cfg CDC source stability
  a_top_cfg_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (bus_cfg_valid && !bus_cfg_ready) |=> (bus_cfg_valid && $stable(bus_cfg_data))
  ) else $error("[top_sva] bus_cfg_valid/data unstable while waiting for u_cfg_cdc");

  // 3. Core -> Bus done CDC source stability
  a_top_done_stable: assert property (
    @(posedge core_clk) disable iff (!core_rst_n)
    (core_done_valid && !core_done_ready) |=> (core_done_valid && $stable(core_done_data))
  ) else $error("[top_sva] core_done_valid/data unstable while waiting for u_done_cdc");

  // 4. DMA credit-gating guarantees zero full-stalls on IN FIFO writes
  //    and zero empty-stalls on OUT FIFO reads (Feature F14)
  a_top_in_fifo_credit_safe: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    in_fifo_wvalid |-> in_fifo_wready
  ) else $error("[top_sva] DMA attempted IN FIFO write while u_in_fifo full (credit violation)");

  a_top_out_fifo_credit_safe: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    out_fifo_rready |-> out_fifo_rvalid
  ) else $error("[top_sva] DMA attempted OUT FIFO pop while u_out_fifo empty (credit violation)");

endmodule
/* verilator lint_on DECLFILENAME */

bind tpu_top axi_sva #(
  .AXI_ID_W   (AXI_ID_W),
  .AXI_ADDR_W (AXI_ADDR_W),
  .AXI_DATA_W (AXI_DATA_W),
  .MAX_BURST  (MAX_BURST)
) u_top_axi_sva (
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
  .m_axi_rready   (m_axi_rready)
);

bind tpu_top tpu_top_sva u_top_sva (
  .aclk            (aclk),
  .core_clk        (core_clk),
  .aresetn         (aresetn),
  .bus_rst_n       (bus_rst_n),
  .core_rst_n      (core_rst_n),
  .bus_cfg_valid   (bus_cfg_valid),
  .bus_cfg_ready   (bus_cfg_ready),
  .bus_cfg_data    (bus_cfg_data),
  .core_done_valid (core_done_valid),
  .core_done_ready (core_done_ready),
  .core_done_data  (core_done_data),
  .in_fifo_wvalid  (in_fifo_wvalid),
  .in_fifo_wready  (in_fifo_wready),
  .out_fifo_rvalid (out_fifo_rvalid),
  .out_fifo_rready (out_fifo_rready)
);

`endif // __ICARUS__
`endif // SYNTHESIS

`default_nettype wire
