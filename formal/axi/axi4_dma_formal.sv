// =============================================================================
// Module: axi4_dma_formal
// Description:
//   Black-box SymbiYosys formal verification harness for axi4_dma.
//   Checks live AR/AW 4KB non-crossing, 8-byte alignment, fixed AXI4 fields,
//   MAX_BURST bound, non-zero WSTRB, and channel stability under backpressure.
//   Universal 4KB burst splitter invariants (over all 512 page offsets and all
//   16-bit rem_words >= 1) and AW/W independence covers live inside axi4_dma.sv
//   under `ifdef FORMAL.
// =============================================================================
`default_nettype none

module axi4_dma_formal #(
  parameter int AXI_ID_W   = 4,
  parameter int AXI_ADDR_W = 32,
  parameter int AXI_DATA_W = 64,
  parameter int FIFO_DEPTH = 32,
  parameter int MAX_BURST  = 16
) (
  input wire                        aclk,
  input wire                        bus_rst_n,

  // Job launch inputs
  input wire                        job_start,
  input wire [15:0]                 job_dim_m,
  input wire [15:0]                 job_dim_n,
  input wire [15:0]                 job_dim_k,
  input wire [AXI_ADDR_W-1:0]       job_a_addr,
  input wire [AXI_ADDR_W-1:0]       job_a_stride,
  input wire [AXI_ADDR_W-1:0]       job_w_addr,
  input wire [AXI_ADDR_W-1:0]       job_w_stride,
  input wire [AXI_ADDR_W-1:0]       job_bias_addr,
  input wire [AXI_ADDR_W-1:0]       job_c_addr,
  input wire [AXI_ADDR_W-1:0]       job_c_stride,

  // AXI slave responses
  input wire                        m_axi_awready,
  input wire                        m_axi_wready,
  input wire [AXI_ID_W-1:0]         m_axi_bid,
  input wire [1:0]                  m_axi_bresp,
  input wire                        m_axi_bvalid,
  input wire                        m_axi_arready,
  input wire [AXI_ID_W-1:0]         m_axi_rid,
  input wire [AXI_DATA_W-1:0]       m_axi_rdata,
  input wire [1:0]                  m_axi_rresp,
  input wire                        m_axi_rlast,
  input wire                        m_axi_rvalid,

  // FIFO credit/data inputs
  input wire                        in_wready,
  input wire [$clog2(FIFO_DEPTH):0] in_wfree,
  input wire [AXI_DATA_W-1:0]       out_rdata,
  input wire                        out_rvalid,
  input wire [$clog2(FIFO_DEPTH):0] out_ravail
);

  // DUT outputs
  wire                        dma_rd_done;
  wire                        dma_wr_done;
  wire                        dma_rd_beat;
  wire                        dma_wr_beat;
  wire                        dma_rd_err_valid;
  wire [1:0]                  dma_rd_err_resp;
  wire [AXI_ADDR_W-1:0]       dma_rd_err_addr;
  wire                        dma_wr_err_valid;
  wire [1:0]                  dma_wr_err_resp;
  wire [AXI_ADDR_W-1:0]       dma_wr_err_addr;

  wire [AXI_ID_W-1:0]         m_axi_awid;
  wire [AXI_ADDR_W-1:0]       m_axi_awaddr;
  wire [7:0]                  m_axi_awlen;
  wire [2:0]                  m_axi_awsize;
  wire [1:0]                  m_axi_awburst;
  wire                        m_axi_awlock;
  wire [3:0]                  m_axi_awcache;
  wire [2:0]                  m_axi_awprot;
  wire [3:0]                  m_axi_awqos;
  wire                        m_axi_awvalid;
  wire [AXI_DATA_W-1:0]       m_axi_wdata;
  wire [AXI_DATA_W/8-1:0]     m_axi_wstrb;
  wire                        m_axi_wlast;
  wire                        m_axi_wvalid;
  wire                        m_axi_bready;
  wire [AXI_ID_W-1:0]         m_axi_arid;
  wire [AXI_ADDR_W-1:0]       m_axi_araddr;
  wire [7:0]                  m_axi_arlen;
  wire [2:0]                  m_axi_arsize;
  wire [1:0]                  m_axi_arburst;
  wire                        m_axi_arlock;
  wire [3:0]                  m_axi_arcache;
  wire [2:0]                  m_axi_arprot;
  wire [3:0]                  m_axi_arqos;
  wire                        m_axi_arvalid;
  wire                        m_axi_rready;
  wire [AXI_DATA_W-1:0]       in_wdata;
  wire                        in_wvalid;
  wire                        out_rready;

  axi4_dma #(
    .AXI_ID_W   (AXI_ID_W),
    .AXI_ADDR_W (AXI_ADDR_W),
    .AXI_DATA_W (AXI_DATA_W),
    .FIFO_DEPTH (FIFO_DEPTH),
    .MAX_BURST  (MAX_BURST)
  ) u_dut (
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

`ifdef FORMAL
  localparam logic [8:0] MAX_BURST_9 = MAX_BURST[8:0];

  reg f_past_valid = 1'b0;

  wire [12:0] f_ar_end = {1'b0, m_axi_araddr[11:0]} +
                         (({5'd0, m_axi_arlen} + 13'd1) << 3);
  wire [12:0] f_aw_end = {1'b0, m_axi_awaddr[11:0]} +
                         (({5'd0, m_axi_awlen} + 13'd1) << 3);

  always @(*) begin
    if (!f_past_valid) begin
      assume (!bus_rst_n);
    end
  end

  always @(posedge aclk) begin
    f_past_valid <= 1'b1;

    if (bus_rst_n) begin
      // Validated START contract from axi4_lite_csr
      if (job_start) begin
        assume (job_dim_m >= 16'd1);
        assume (job_dim_n >= 16'd1);
        assume (job_dim_k >= 16'd1);
        assume (job_a_addr[2:0]    == 3'd0);
        assume (job_a_stride[2:0]  == 3'd0);
        assume (job_w_addr[2:0]    == 3'd0);
        assume (job_w_stride[2:0]  == 3'd0);
        assume (job_bias_addr[2:0] == 3'd0);
        assume (job_c_addr[2:0]    == 3'd0);
        assume (job_c_stride[2:0]  == 3'd0);
      end

      // 1. AR channel 4KB, alignment, and fixed field invariants
      if (m_axi_arvalid) begin
        assert (f_ar_end <= 13'd4096);
        assert (m_axi_araddr[2:0] == 3'd0);
        assert (m_axi_arid == {AXI_ID_W{1'b0}});
        assert (m_axi_arsize == 3'b011);
        assert (m_axi_arburst == 2'b01);
        assert (m_axi_arlock == 1'b0);
        assert (m_axi_arcache == 4'b0011);
        assert (m_axi_arprot == 3'b000);
        assert (m_axi_arqos == 4'b0000);
        assert ({1'b0, m_axi_arlen} < MAX_BURST_9);
      end

      // 2. AW channel 4KB, alignment, and fixed field invariants
      if (m_axi_awvalid) begin
        assert (f_aw_end <= 13'd4096);
        assert (m_axi_awaddr[2:0] == 3'd0);
        assert (m_axi_awid == {AXI_ID_W{1'b0}});
        assert (m_axi_awsize == 3'b011);
        assert (m_axi_awburst == 2'b01);
        assert (m_axi_awlock == 1'b0);
        assert (m_axi_awcache == 4'b0011);
        assert (m_axi_awprot == 3'b000);
        assert (m_axi_awqos == 4'b0000);
        assert ({1'b0, m_axi_awlen} < MAX_BURST_9);
      end

      // 3. W channel non-zero WSTRB invariant
      if (m_axi_wvalid) begin
        assert (m_axi_wstrb != 8'h00);
      end

      // 4. Channel stability under backpressure
      if (f_past_valid && $past(bus_rst_n)) begin
        if ($past(m_axi_arvalid && !m_axi_arready)) begin
          assert (m_axi_arvalid && $stable(m_axi_araddr) && $stable(m_axi_arlen));
        end
        if ($past(m_axi_awvalid && !m_axi_awready)) begin
          assert (m_axi_awvalid && $stable(m_axi_awaddr) && $stable(m_axi_awlen));
        end
        if ($past(m_axi_wvalid && !m_axi_wready)) begin
          assert (m_axi_wvalid && $stable(m_axi_wstrb) && $stable(m_axi_wlast));
        end
      end

      // 5. Reachability cover points
      cover (m_axi_arvalid && (m_axi_araddr[11:0] == 12'hFF8) && (m_axi_arlen == 8'd0));
      cover (m_axi_awvalid && (f_aw_end == 13'd4096) && (m_axi_awaddr[11:0] != 12'h000));
      cover (m_axi_wvalid && m_axi_wlast && (m_axi_wstrb == 8'h01));
      cover (dma_rd_done);
      cover (dma_wr_done);
    end
  end
`endif

endmodule

`default_nettype wire
