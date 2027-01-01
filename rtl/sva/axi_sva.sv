// =============================================================================
// Module: axi_sva
// Description:
//   Concurrent SystemVerilog Assertions (SVA) protocol checker for both the
//   AXI4-Lite slave interface (s_axil_*) and the AXI4 master interface
//   (m_axi_*) of tpu_bus_side / tpu_top.
//
// Checked Invariants (F40):
//   - AXI4-Lite AW/W/B/AR/R VALID and payload stability under backpressure.
//   - AXI4-Lite B/R response validity (OKAY/SLVERR) and transaction ordering.
//   - AXI4 AW/W/B/AR/R VALID and payload stability under backpressure.
//   - 4KB page boundary non-crossing on every AW and AR transfer.
//   - 8-byte alignment, AxSIZE=3'b011, AxBURST=2'b01 (INCR), AxLEN < MAX_BURST,
//     and fixed ID/LOCK/CACHE/PROT/QOS fields on every AW and AR.
//   - Non-zero WSTRB on every valid W beat.
//   - Exact WLAST beat count matching AWLEN+1 (supports AW-before-W,
//     W-before-AW, and simultaneous AW+W).
//   - B response strictly after both AW and WLAST handshakes; R response
//     strictly after AR handshake with exact RLAST beat count.
//
// Compilation Guard (D13):
//   Wrapped in `ifndef SYNTHESIS and `ifndef __ICARUS__ for Verilator/VCS.
// =============================================================================
`default_nettype none

`ifndef SYNTHESIS
`ifndef __ICARUS__

module axi_sva #(
  parameter int AXI_ID_W   = 4,
  parameter int AXI_ADDR_W = 32,
  parameter int AXI_DATA_W = 64,
  parameter int MAX_BURST  = 16
) (
  input wire                    aclk,
  input wire                    bus_rst_n,

  // AXI4-Lite slave signals
  input wire [11:0]             s_axil_awaddr,
  input wire [2:0]              s_axil_awprot,
  input wire                    s_axil_awvalid,
  input wire                    s_axil_awready,
  input wire [31:0]             s_axil_wdata,
  input wire [3:0]              s_axil_wstrb,
  input wire                    s_axil_wvalid,
  input wire                    s_axil_wready,
  input wire [1:0]              s_axil_bresp,
  input wire                    s_axil_bvalid,
  input wire                    s_axil_bready,
  input wire [11:0]             s_axil_araddr,
  input wire [2:0]              s_axil_arprot,
  input wire                    s_axil_arvalid,
  input wire                    s_axil_arready,
  input wire [31:0]             s_axil_rdata,
  input wire [1:0]              s_axil_rresp,
  input wire                    s_axil_rvalid,
  input wire                    s_axil_rready,

  // AXI4 master signals
  input wire [AXI_ID_W-1:0]     m_axi_awid,
  input wire [AXI_ADDR_W-1:0]   m_axi_awaddr,
  input wire [7:0]              m_axi_awlen,
  input wire [2:0]              m_axi_awsize,
  input wire [1:0]              m_axi_awburst,
  input wire                    m_axi_awlock,
  input wire [3:0]              m_axi_awcache,
  input wire [2:0]              m_axi_awprot,
  input wire [3:0]              m_axi_awqos,
  input wire                    m_axi_awvalid,
  input wire                    m_axi_awready,
  input wire [AXI_DATA_W-1:0]   m_axi_wdata,
  input wire [AXI_DATA_W/8-1:0] m_axi_wstrb,
  input wire                    m_axi_wlast,
  input wire                    m_axi_wvalid,
  input wire                    m_axi_wready,
  input wire [AXI_ID_W-1:0]     m_axi_bid,
  input wire [1:0]              m_axi_bresp,
  input wire                    m_axi_bvalid,
  input wire                    m_axi_bready,
  input wire [AXI_ID_W-1:0]     m_axi_arid,
  input wire [AXI_ADDR_W-1:0]   m_axi_araddr,
  input wire [7:0]              m_axi_arlen,
  input wire [2:0]              m_axi_arsize,
  input wire [1:0]              m_axi_arburst,
  input wire                    m_axi_arlock,
  input wire [3:0]              m_axi_arcache,
  input wire [2:0]              m_axi_arprot,
  input wire [3:0]              m_axi_arqos,
  input wire                    m_axi_arvalid,
  input wire                    m_axi_arready,
  input wire [AXI_ID_W-1:0]     m_axi_rid,
  input wire [AXI_DATA_W-1:0]   m_axi_rdata,
  input wire [1:0]              m_axi_rresp,
  input wire                    m_axi_rlast,
  input wire                    m_axi_rvalid,
  input wire                    m_axi_rready
);

  localparam logic [2:0] EXP_AXSIZE  = 3'($clog2(AXI_DATA_W / 8));
  localparam logic [8:0] MAX_BURST_9 = 9'(MAX_BURST);

  // ---------------------------------------------------------------------------
  // Scoreboard Tracking Registers (Ordering & Beat Count Verification)
  // ---------------------------------------------------------------------------
  logic [31:0] axil_aw_cnt;
  logic [31:0] axil_w_cnt;
  logic [31:0] axil_b_cnt;
  logic [31:0] axil_ar_cnt;
  logic [31:0] axil_r_cnt;

  logic [31:0] axi_aw_cnt;
  logic [31:0] axi_wlast_cnt;
  logic [31:0] axi_b_cnt;
  logic [31:0] axi_wchk_cnt;
  logic [7:0]  aw_len_buf [0:3];
  logic [7:0]  w_len_buf  [0:3];
  logic [7:0]  w_beat_idx;

  logic [31:0] axi_ar_cnt;
  logic [31:0] axi_rlast_cnt;
  logic [7:0]  ar_len_buf [0:3];
  logic [7:0]  r_beat_idx;

  always_ff @(posedge aclk or negedge bus_rst_n) begin
    if (!bus_rst_n) begin
      axil_aw_cnt   <= 32'd0;
      axil_w_cnt    <= 32'd0;
      axil_b_cnt    <= 32'd0;
      axil_ar_cnt   <= 32'd0;
      axil_r_cnt    <= 32'd0;
      axi_aw_cnt    <= 32'd0;
      axi_wlast_cnt <= 32'd0;
      axi_b_cnt     <= 32'd0;
      axi_wchk_cnt  <= 32'd0;
      w_beat_idx    <= 8'd0;
      axi_ar_cnt    <= 32'd0;
      axi_rlast_cnt <= 32'd0;
      r_beat_idx    <= 8'd0;
      for (int i = 0; i < 4; i++) begin
        aw_len_buf[i] <= 8'd0;
        w_len_buf[i]  <= 8'd0;
        ar_len_buf[i] <= 8'd0;
      end
    end else begin
      // AXI4-Lite counters
      if (s_axil_awvalid && s_axil_awready) axil_aw_cnt <= axil_aw_cnt + 32'd1;
      if (s_axil_wvalid  && s_axil_wready)  axil_w_cnt  <= axil_w_cnt  + 32'd1;
      if (s_axil_bvalid  && s_axil_bready)  axil_b_cnt  <= axil_b_cnt  + 32'd1;
      if (s_axil_arvalid && s_axil_arready) axil_ar_cnt <= axil_ar_cnt + 32'd1;
      if (s_axil_rvalid  && s_axil_rready)  axil_r_cnt  <= axil_r_cnt  + 32'd1;

      // AXI4 Master Write tracking
      if (m_axi_awvalid && m_axi_awready) begin
        aw_len_buf[axi_aw_cnt[1:0]] <= m_axi_awlen;
        axi_aw_cnt                  <= axi_aw_cnt + 32'd1;
      end
      if (m_axi_wvalid && m_axi_wready) begin
        if (m_axi_wlast) begin
          w_len_buf[axi_wlast_cnt[1:0]] <= w_beat_idx;
          w_beat_idx                    <= 8'd0;
          axi_wlast_cnt                 <= axi_wlast_cnt + 32'd1;
        end else begin
          w_beat_idx <= w_beat_idx + 8'd1;
        end
      end
      if ((axi_aw_cnt > axi_wchk_cnt) && (axi_wlast_cnt > axi_wchk_cnt)) begin
        axi_wchk_cnt <= axi_wchk_cnt + 32'd1;
      end
      if (m_axi_bvalid && m_axi_bready) begin
        axi_b_cnt <= axi_b_cnt + 32'd1;
      end

      // AXI4 Master Read tracking
      if (m_axi_arvalid && m_axi_arready) begin
        ar_len_buf[axi_ar_cnt[1:0]] <= m_axi_arlen;
        axi_ar_cnt                  <= axi_ar_cnt + 32'd1;
      end
      if (m_axi_rvalid && m_axi_rready) begin
        if (m_axi_rlast) begin
          r_beat_idx    <= 8'd0;
          axi_rlast_cnt <= axi_rlast_cnt + 32'd1;
        end else begin
          r_beat_idx <= r_beat_idx + 8'd1;
        end
      end
    end
  end

  // ===========================================================================
  // 1. AXI4-Lite Slave Protocol Assertions
  // ===========================================================================
  a_axil_aw_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (s_axil_awvalid && !s_axil_awready) |=>
      (s_axil_awvalid && $stable(s_axil_awaddr) && $stable(s_axil_awprot))
  ) else $error("AXI-Lite AW channel unstable under backpressure");

  a_axil_w_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (s_axil_wvalid && !s_axil_wready) |=>
      (s_axil_wvalid && $stable(s_axil_wdata) && $stable(s_axil_wstrb))
  ) else $error("AXI-Lite W channel unstable under backpressure");

  a_axil_b_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (s_axil_bvalid && !s_axil_bready) |=>
      (s_axil_bvalid && $stable(s_axil_bresp))
  ) else $error("AXI-Lite B channel unstable under backpressure");

  a_axil_ar_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (s_axil_arvalid && !s_axil_arready) |=>
      (s_axil_arvalid && $stable(s_axil_araddr) && $stable(s_axil_arprot))
  ) else $error("AXI-Lite AR channel unstable under backpressure");

  a_axil_r_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (s_axil_rvalid && !s_axil_rready) |=>
      (s_axil_rvalid && $stable(s_axil_rdata) && $stable(s_axil_rresp))
  ) else $error("AXI-Lite R channel unstable under backpressure");

  a_axil_bresp_legal: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    s_axil_bvalid |-> (s_axil_bresp == 2'b00 || s_axil_bresp == 2'b10)
  ) else $error("AXI-Lite BRESP illegal value: %b", s_axil_bresp);

  a_axil_rresp_legal: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    s_axil_rvalid |-> (s_axil_rresp == 2'b00 || s_axil_rresp == 2'b10)
  ) else $error("AXI-Lite RRESP illegal value: %b", s_axil_rresp);

  a_axil_b_after_aw_w: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    s_axil_bvalid |-> ((axil_b_cnt < axil_aw_cnt) && (axil_b_cnt < axil_w_cnt))
  ) else $error("AXI-Lite BVALID asserted without prior AW and W handshakes");

  a_axil_r_after_ar: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    s_axil_rvalid |-> (axil_r_cnt < axil_ar_cnt)
  ) else $error("AXI-Lite RVALID asserted without prior AR handshake");

  // ===========================================================================
  // 2. AXI4 Master Channel Stability Assertions
  // ===========================================================================
  a_axi_aw_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_awvalid && !m_axi_awready) |=>
      (m_axi_awvalid && $stable(m_axi_awid) && $stable(m_axi_awaddr) &&
       $stable(m_axi_awlen) && $stable(m_axi_awsize) && $stable(m_axi_awburst) &&
       $stable(m_axi_awlock) && $stable(m_axi_awcache) && $stable(m_axi_awprot) &&
       $stable(m_axi_awqos))
  ) else $error("AXI4 AW channel unstable under backpressure");

  a_axi_w_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_wvalid && !m_axi_wready) |=>
      (m_axi_wvalid && $stable(m_axi_wdata) && $stable(m_axi_wstrb) && $stable(m_axi_wlast))
  ) else $error("AXI4 W channel unstable under backpressure");

  a_axi_b_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_bvalid && !m_axi_bready) |=>
      (m_axi_bvalid && $stable(m_axi_bid) && $stable(m_axi_bresp))
  ) else $error("AXI4 B channel unstable under backpressure");

  a_axi_ar_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_arvalid && !m_axi_arready) |=>
      (m_axi_arvalid && $stable(m_axi_arid) && $stable(m_axi_araddr) &&
       $stable(m_axi_arlen) && $stable(m_axi_arsize) && $stable(m_axi_arburst) &&
       $stable(m_axi_arlock) && $stable(m_axi_arcache) && $stable(m_axi_arprot) &&
       $stable(m_axi_arqos))
  ) else $error("AXI4 AR channel unstable under backpressure");

  a_axi_r_stable: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_rvalid && !m_axi_rready) |=>
      (m_axi_rvalid && $stable(m_axi_rid) && $stable(m_axi_rdata) &&
       $stable(m_axi_rresp) && $stable(m_axi_rlast))
  ) else $error("AXI4 R channel unstable under backpressure");

  // ===========================================================================
  // 3. AXI4 Master Burst, 4KB Boundary, Field, WSTRB & Ordering Assertions
  // ===========================================================================
  wire [12:0] aw_end_offset = {1'b0, m_axi_awaddr[11:0]} +
                              (({5'd0, m_axi_awlen} + 13'd1) << 3);
  wire [12:0] ar_end_offset = {1'b0, m_axi_araddr[11:0]} +
                              (({5'd0, m_axi_arlen} + 13'd1) << 3);

  a_axi_aw_4kb: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_awvalid |-> (aw_end_offset <= 13'd4096)
  ) else $error("AXI4 AW burst crosses 4KB boundary: addr=0x%08h len=%0d",
                m_axi_awaddr, m_axi_awlen);

  a_axi_ar_4kb: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_arvalid |-> (ar_end_offset <= 13'd4096)
  ) else $error("AXI4 AR burst crosses 4KB boundary: addr=0x%08h len=%0d",
                m_axi_araddr, m_axi_arlen);

  a_axi_aw_align: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_awvalid |-> (m_axi_awaddr[2:0] == 3'd0)
  ) else $error("AXI4 AW address not 8-byte aligned: addr=0x%08h", m_axi_awaddr);

  a_axi_ar_align: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_arvalid |-> (m_axi_araddr[2:0] == 3'd0)
  ) else $error("AXI4 AR address not 8-byte aligned: addr=0x%08h", m_axi_araddr);

  a_axi_aw_fields: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_awvalid |->
      ((m_axi_awid == '0) && (m_axi_awsize == EXP_AXSIZE) &&
       (m_axi_awburst == 2'b01) && (m_axi_awlock == 1'b0) &&
       (m_axi_awcache == 4'b0011) && (m_axi_awprot == 3'b000) &&
       (m_axi_awqos == 4'b0000) && ({1'b0, m_axi_awlen} < MAX_BURST_9))
  ) else $error("AXI4 AW fixed field or MAX_BURST violation");

  a_axi_ar_fields: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_arvalid |->
      ((m_axi_arid == '0) && (m_axi_arsize == EXP_AXSIZE) &&
       (m_axi_arburst == 2'b01) && (m_axi_arlock == 1'b0) &&
       (m_axi_arcache == 4'b0011) && (m_axi_arprot == 3'b000) &&
       (m_axi_arqos == 4'b0000) && ({1'b0, m_axi_arlen} < MAX_BURST_9))
  ) else $error("AXI4 AR fixed field or MAX_BURST violation");

  a_axi_wstrb_nonzero: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_wvalid |-> (m_axi_wstrb != '0)
  ) else $error("AXI4 WSTRB is zero on valid W beat");

  a_axi_wlast_count: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    ((axi_aw_cnt > axi_wchk_cnt) && (axi_wlast_cnt > axi_wchk_cnt)) |->
      (w_len_buf[axi_wchk_cnt[1:0]] == aw_len_buf[axi_wchk_cnt[1:0]])
  ) else $error("AXI4 WLAST beat count (%0d) != AWLEN (%0d)",
                w_len_buf[axi_wchk_cnt[1:0]], aw_len_buf[axi_wchk_cnt[1:0]]);

  a_axi_w_no_overflow: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_wvalid && m_axi_wready && !m_axi_wlast) |-> (w_beat_idx < 8'd255)
  ) else $error("AXI4 W burst exceeded 256 beats without WLAST");

  a_axi_b_after_aw_wlast: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_bvalid |-> ((axi_b_cnt < axi_aw_cnt) && (axi_b_cnt < axi_wlast_cnt))
  ) else $error("AXI4 BVALID asserted before both AW and WLAST completed");

  a_axi_r_after_ar: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    m_axi_rvalid |-> (axi_rlast_cnt < axi_ar_cnt)
  ) else $error("AXI4 RVALID asserted without prior AR handshake");

  a_axi_rlast_count: assert property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_rvalid && m_axi_rready) |->
      (m_axi_rlast == (r_beat_idx == ar_len_buf[axi_rlast_cnt[1:0]]))
  ) else $error("AXI4 RLAST beat mismatch: beat=%0d expected=%0d",
                r_beat_idx, ar_len_buf[axi_rlast_cnt[1:0]]);

  // Cover points (Verilator --coverage-user)
  c_axil_w_before_aw: cover property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (s_axil_wvalid && s_axil_wready && !s_axil_awvalid)
  );
  c_axil_aw_before_w: cover property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (s_axil_awvalid && s_axil_awready && !s_axil_wvalid)
  );
  c_axi_ar_4kb_exact: cover property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_arvalid && m_axi_arready && (ar_end_offset == 13'd4096))
  );
  c_axi_aw_4kb_exact: cover property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_awvalid && m_axi_awready && (aw_end_offset == 13'd4096))
  );
  c_axi_w_before_aw: cover property (
    @(posedge aclk) disable iff (!bus_rst_n)
    (m_axi_wvalid && m_axi_wready && m_axi_awvalid && !m_axi_awready)
  );

  // Consume upper address bits cleanly for lint
  wire _unused_ok = &{1'b0, m_axi_awaddr[AXI_ADDR_W-1:12], m_axi_araddr[AXI_ADDR_W-1:12]};

endmodule

`endif // __ICARUS__
`endif // SYNTHESIS

`default_nettype wire
