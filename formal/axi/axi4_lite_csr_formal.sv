// =============================================================================
// Module: axi4_lite_csr_formal
// Description:
//   Black-box SymbiYosys formal verification harness for axi4_lite_csr.
//   Proves (unbounded k-induction) AXI4-Lite channel stability, arbitrary AW/W
//   arrival ordering (AW-before-W, W-before-AW, simultaneous), unmapped SLVERR
//   / RDATA=0, deadlock-free ready generation, and CDC cfg_valid stability.
//   Internal CSR invariants are also proved inside axi4_lite_csr under
//   `ifdef FORMAL.
// =============================================================================
`default_nettype none

module axi4_lite_csr_formal (
  input wire        aclk,
  input wire        bus_rst_n,

  input wire [11:0] s_axil_awaddr,
  input wire [2:0]  s_axil_awprot,
  input wire        s_axil_awvalid,
  input wire [31:0] s_axil_wdata,
  input wire [3:0]  s_axil_wstrb,
  input wire        s_axil_wvalid,
  input wire        s_axil_bready,
  input wire [11:0] s_axil_araddr,
  input wire [2:0]  s_axil_arprot,
  input wire        s_axil_arvalid,
  input wire        s_axil_rready,

  input wire        cfg_ready,
  input wire        done_valid,
  input wire [95:0] done_data,
  input wire        core_busy_sync,

  input wire        dma_rd_done,
  input wire        dma_wr_done,
  input wire        dma_rd_beat,
  input wire        dma_wr_beat,
  input wire        dma_rd_err_valid,
  input wire [1:0]  dma_rd_err_resp,
  input wire [31:0] dma_rd_err_addr,
  input wire        dma_wr_err_valid,
  input wire [1:0]  dma_wr_err_resp,
  input wire [31:0] dma_wr_err_addr
);

  // DUT outputs
  wire        s_axil_awready;
  wire        s_axil_wready;
  wire [1:0]  s_axil_bresp;
  wire        s_axil_bvalid;
  wire        s_axil_arready;
  wire [31:0] s_axil_rdata;
  wire [1:0]  s_axil_rresp;
  wire        s_axil_rvalid;
  wire        irq;
  wire        cfg_valid;
  wire [95:0] cfg_data;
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

  axi4_lite_csr #(
    .ACC_ROWS   (16),
    .BUF_DEPTH  (512),
    .FIFO_DEPTH (32)
  ) u_dut (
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

`ifdef FORMAL
  // Independent reference address map decode (survey_2 §4.8)
  function automatic logic ref_is_mapped(input logic [9:0] off);
    begin
      case (off)
        10'h000, 10'h001, 10'h002, 10'h003, 10'h004, 10'h005, 10'h006,
        10'h008, 10'h009, 10'h00A,
        10'h00C, 10'h00D, 10'h00E, 10'h00F, 10'h010, 10'h011, 10'h012,
        10'h014, 10'h015, 10'h016,
        10'h018, 10'h019, 10'h01A, 10'h01B, 10'h01C, 10'h01D, 10'h01E, 10'h01F:
          ref_is_mapped = 1'b1;
        default:
          ref_is_mapped = 1'b0;
      endcase
    end
  endfunction

  reg f_past_valid = 1'b0;

  // Shadow protocol trackers (async-reset to match DUT reset semantics!)
  reg f_aw_pend;
  reg f_w_pend;
  reg f_b_pend;
  reg f_r_pend;
  reg f_saw_w_before_aw;
  reg f_saw_aw_before_w;
  reg f_saw_simul_aw_w;

  wire f_aw_hs = s_axil_awvalid && s_axil_awready;
  wire f_w_hs  = s_axil_wvalid  && s_axil_wready;
  wire f_b_hs  = s_axil_bvalid  && s_axil_bready;
  wire f_ar_hs = s_axil_arvalid && s_axil_arready;
  wire f_r_hs  = s_axil_rvalid  && s_axil_rready;

  wire f_wr_pair_done = (f_aw_pend || f_aw_hs) && (f_w_pend || f_w_hs);
  wire f_ar_mapped    = ref_is_mapped(s_axil_araddr[11:2]);
  wire f_aw_mapped    = ref_is_mapped(s_axil_awaddr[11:2]);

  always @(*) begin
    if (!f_past_valid) begin
      assume (!bus_rst_n);
    end
  end

  always @(posedge aclk) begin
    f_past_valid <= 1'b1;
  end

  always @(posedge aclk or negedge bus_rst_n) begin
    if (!bus_rst_n) begin
      f_aw_pend         <= 1'b0;
      f_w_pend          <= 1'b0;
      f_b_pend          <= 1'b0;
      f_r_pend          <= 1'b0;
      f_saw_w_before_aw <= 1'b0;
      f_saw_aw_before_w <= 1'b0;
      f_saw_simul_aw_w  <= 1'b0;
    end else begin
      if (f_b_hs) f_b_pend <= 1'b0;
      if (f_wr_pair_done) begin
        f_aw_pend <= 1'b0;
        f_w_pend  <= 1'b0;
        f_b_pend  <= 1'b1;
        if (f_aw_hs && f_w_hs) f_saw_simul_aw_w <= 1'b1;
      end else begin
        if (f_aw_hs) begin
          f_aw_pend         <= 1'b1;
          f_saw_aw_before_w <= 1'b1;
        end
        if (f_w_hs) begin
          f_w_pend          <= 1'b1;
          f_saw_w_before_aw <= 1'b1;
        end
      end

      if (f_r_hs) begin
        f_r_pend <= 1'b0;
      end else if (f_ar_hs) begin
        f_r_pend <= 1'b1;
      end
    end
  end

  always @(posedge aclk) begin
    if (bus_rst_n) begin
      if (f_past_valid && $past(bus_rst_n)) begin
        // Assume compliant AXI4-Lite master inputs
        if ($past(s_axil_awvalid && !s_axil_awready)) begin
          assume (s_axil_awvalid && $stable(s_axil_awaddr) && $stable(s_axil_awprot));
        end
        if ($past(s_axil_wvalid && !s_axil_wready)) begin
          assume (s_axil_wvalid && $stable(s_axil_wdata) && $stable(s_axil_wstrb));
        end
        if ($past(s_axil_arvalid && !s_axil_arready)) begin
          assume (s_axil_arvalid && $stable(s_axil_araddr) && $stable(s_axil_arprot));
        end

        // 1. AXI4-Lite slave output stability under backpressure
        if ($past(s_axil_bvalid && !s_axil_bready)) begin
          assert (s_axil_bvalid && $stable(s_axil_bresp));
        end
        if ($past(s_axil_rvalid && !s_axil_rready)) begin
          assert (s_axil_rvalid && $stable(s_axil_rdata) && $stable(s_axil_rresp));
        end

        // 2. CDC cfg_valid / cfg_data stability under backpressure
        if ($past(cfg_valid && !cfg_ready)) begin
          assert (cfg_valid && $stable(cfg_data));
        end

        // 3. Direct AR -> R mapping check (self-inductive in 1 step!)
        if ($past(f_ar_hs)) begin
          assert (s_axil_rvalid);
          if ($past(f_ar_mapped)) begin
            assert (s_axil_rresp == 2'b00);
          end else begin
            assert (s_axil_rresp == 2'b10);
            assert (s_axil_rdata == 32'd0);
          end
        end

        // 4. Direct AW+W simultaneous or W-before-AW -> B mapping check (1-step inductive!)
        if ($past(f_aw_hs && (f_w_pend || f_w_hs))) begin
          assert (s_axil_bvalid);
          assert (s_axil_bresp == ($past(f_aw_mapped) ? 2'b00 : 2'b10));
        end
      end

      // 5. Legal response encodings whenever valid
      if (s_axil_bvalid) begin
        assert ((s_axil_bresp == 2'b00) || (s_axil_bresp == 2'b10));
      end
      if (s_axil_rvalid) begin
        assert ((s_axil_rresp == 2'b00) || (s_axil_rresp == 2'b10));
        if (s_axil_rresp == 2'b10) assert (s_axil_rdata == 32'd0);
      end

      // 6. Exact 1-to-1 channel handshake state & deadlock-free ready signals
      assert (!(f_aw_pend && f_w_pend));
      assert (!(f_b_pend && (f_aw_pend || f_w_pend)));
      assert (s_axil_bvalid  == f_b_pend);
      assert (s_axil_rvalid  == f_r_pend);
      assert (s_axil_awready == (!f_aw_pend && !f_b_pend));
      assert (s_axil_wready  == (!f_w_pend  && !f_b_pend));
      assert (s_axil_arready == (!f_r_pend));

      // 7. Cover points
      cover (f_saw_w_before_aw && f_b_hs && (s_axil_bresp == 2'b00));
      cover (f_saw_aw_before_w && f_b_hs && (s_axil_bresp == 2'b00));
      cover (f_saw_simul_aw_w  && f_b_hs && (s_axil_bresp == 2'b00));
      cover (f_b_hs && (s_axil_bresp == 2'b10));
      cover (f_r_hs && (s_axil_rresp == 2'b10) && (s_axil_rdata == 32'd0));
    end
  end
`endif

endmodule

`default_nettype wire
