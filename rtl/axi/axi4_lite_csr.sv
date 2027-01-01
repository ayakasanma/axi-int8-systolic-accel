// =============================================================================
// Module: axi4_lite_csr
// Description:
//   AXI4-Lite slave CSR register file, START config validator, job lifecycle
//   controller, performance/debug counters, and level-high IRQ generator for
//   the dual-clock INT8 systolic array accelerator (aclk domain).
//
// Normative Contracts:
//   - Register map & validation per survey_2 §4.8 / PROJECT.md.
//   - Independent AW and W capture (supports AW-before-W, W-before-AW, and
//     simultaneous AW+W) with zero combinational coupling between channels.
//   - Full byte-enable (WSTRB) support on all writable registers and RW1C.
//   - Hardware IRQ set takes priority over simultaneous software W1C clear.
//   - Unmapped word offsets return SLVERR (2'b10), RDATA=0, write ignored.
//   - Config writes while BUSY are allowed; running job uses START snapshot.
//   - No dependency on tpu_pkg.
// =============================================================================
`default_nettype none

module axi4_lite_csr #(
  parameter int ACC_ROWS   = 16,
  parameter int BUF_DEPTH  = 512,
  parameter int FIFO_DEPTH = 32
) (
  input  wire        aclk,
  input  wire        bus_rst_n,

  // AXI4-Lite slave interface (12-bit byte address, 32-bit data)
  input  wire [11:0] s_axil_awaddr,
  input  wire [2:0]  s_axil_awprot,
  input  wire        s_axil_awvalid,
  output wire        s_axil_awready,
  input  wire [31:0] s_axil_wdata,
  input  wire [3:0]  s_axil_wstrb,
  input  wire        s_axil_wvalid,
  output wire        s_axil_wready,
  output wire [1:0]  s_axil_bresp,
  output wire        s_axil_bvalid,
  input  wire        s_axil_bready,
  input  wire [11:0] s_axil_araddr,
  input  wire [2:0]  s_axil_arprot,
  input  wire        s_axil_arvalid,
  output wire        s_axil_arready,
  output wire [31:0] s_axil_rdata,
  output wire [1:0]  s_axil_rresp,
  output wire        s_axil_rvalid,
  input  wire        s_axil_rready,

  // Level-high interrupt output
  output wire        irq,

  // CDC cfg handshake to core domain (via u_cfg_cdc)
  output wire        cfg_valid,
  input  wire        cfg_ready,
  output wire [95:0] cfg_data,

  // CDC done/perf pulse from core domain (via u_done_cdc)
  input  wire        done_valid,
  input  wire [95:0] done_data,

  // 2-FF synchronized core_busy status
  input  wire        core_busy_sync,

  // DMA control & snapshot interface (to u_dma)
  output wire        job_start,
  output wire [15:0] job_dim_m,
  output wire [15:0] job_dim_n,
  output wire [15:0] job_dim_k,
  output wire [31:0] job_a_addr,
  output wire [31:0] job_a_stride,
  output wire [31:0] job_w_addr,
  output wire [31:0] job_w_stride,
  output wire [31:0] job_bias_addr,
  output wire [31:0] job_c_addr,
  output wire [31:0] job_c_stride,

  // DMA status & error reporting (from u_dma)
  input  wire        dma_rd_done,
  input  wire        dma_wr_done,
  input  wire        dma_rd_beat,
  input  wire        dma_wr_beat,
  input  wire        dma_rd_err_valid,
  input  wire [1:0]  dma_rd_err_resp,
  input  wire [31:0] dma_rd_err_addr,
  input  wire        dma_wr_err_valid,
  input  wire [1:0]  dma_wr_err_resp,
  input  wire [31:0] dma_wr_err_addr
);

  // ---------------------------------------------------------------------------
  // Constants & Register Word Offsets (addr[11:2])
  // ---------------------------------------------------------------------------
  localparam int LOG2_FIFO_I = $clog2(FIFO_DEPTH);
  localparam int LOG2_BUF_I  = $clog2(BUF_DEPTH);
  localparam int OUT_HALF_I  = BUF_DEPTH / 2;

  localparam logic [3:0]  LOG2_FIFO_U4  = LOG2_FIFO_I[3:0];
  localparam logic [3:0]  LOG2_BUF_U4   = LOG2_BUF_I[3:0];
  localparam logic [7:0]  ACC_ROWS_U8   = ACC_ROWS[7:0];
  localparam logic [31:0] ACC_ROWS_U32  = ACC_ROWS[31:0];
  localparam logic [31:0] BUF_DEPTH_U32 = BUF_DEPTH[31:0];
  localparam logic [31:0] OUT_HALF_U32  = OUT_HALF_I[31:0];

  localparam logic [31:0] ID_VAL = 32'h5450_0100;
  localparam logic [31:0] HWCFG_VAL = {
    LOG2_FIFO_U4,
    LOG2_BUF_U4,
    LOG2_BUF_U4,
    LOG2_BUF_U4,
    ACC_ROWS_U8,
    8'd8
  };

  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;

  localparam logic [3:0] ERR_NONE    = 4'd0;
  localparam logic [3:0] ERR_CFG     = 4'd1;
  localparam logic [3:0] ERR_RD_RESP = 4'd2;
  localparam logic [3:0] ERR_WR_RESP = 4'd3;

  localparam logic [9:0] OFF_ID              = 10'h000; // 0x000
  localparam logic [9:0] OFF_HWCFG           = 10'h001; // 0x004
  localparam logic [9:0] OFF_CTRL            = 10'h002; // 0x008
  localparam logic [9:0] OFF_CFG             = 10'h003; // 0x00C
  localparam logic [9:0] OFF_STATUS          = 10'h004; // 0x010
  localparam logic [9:0] OFF_IRQ_EN          = 10'h005; // 0x014
  localparam logic [9:0] OFF_IRQ_STATUS      = 10'h006; // 0x018
  localparam logic [9:0] OFF_DIM_M           = 10'h008; // 0x020
  localparam logic [9:0] OFF_DIM_N           = 10'h009; // 0x024
  localparam logic [9:0] OFF_DIM_K           = 10'h00A; // 0x028
  localparam logic [9:0] OFF_A_ADDR          = 10'h00C; // 0x030
  localparam logic [9:0] OFF_A_STRIDE        = 10'h00D; // 0x034
  localparam logic [9:0] OFF_W_ADDR          = 10'h00E; // 0x038
  localparam logic [9:0] OFF_W_STRIDE        = 10'h00F; // 0x03C
  localparam logic [9:0] OFF_BIAS_ADDR       = 10'h010; // 0x040
  localparam logic [9:0] OFF_C_ADDR          = 10'h011; // 0x044
  localparam logic [9:0] OFF_C_STRIDE        = 10'h012; // 0x048
  localparam logic [9:0] OFF_RQ_MULT         = 10'h014; // 0x050
  localparam logic [9:0] OFF_RQ_SHIFT        = 10'h015; // 0x054
  localparam logic [9:0] OFF_RQ_ZP           = 10'h016; // 0x058
  localparam logic [9:0] OFF_PERF_CYCLES     = 10'h018; // 0x060
  localparam logic [9:0] OFF_PERF_ACTIVE     = 10'h019; // 0x064
  localparam logic [9:0] OFF_PERF_STALL      = 10'h01A; // 0x068
  localparam logic [9:0] OFF_PERF_BUS_CYCLES = 10'h01B; // 0x06C
  localparam logic [9:0] OFF_ERR_ADDR        = 10'h01C; // 0x070
  localparam logic [9:0] OFF_DMA_RD_BEATS    = 10'h01D; // 0x074
  localparam logic [9:0] OFF_DMA_WR_BEATS    = 10'h01E; // 0x078
  localparam logic [9:0] OFF_SCRATCH         = 10'h01F; // 0x07C

  // ---------------------------------------------------------------------------
  // Helper functions: byte-masked writes and CSR address decode
  // ---------------------------------------------------------------------------
  function automatic logic [31:0] apply_wstrb32(
    input logic [31:0] old_val,
    input logic [31:0] new_val,
    input logic [3:0]  strb
  );
    begin
      apply_wstrb32[7:0]   = strb[0] ? new_val[7:0]   : old_val[7:0];
      apply_wstrb32[15:8]  = strb[1] ? new_val[15:8]  : old_val[15:8];
      apply_wstrb32[23:16] = strb[2] ? new_val[23:16] : old_val[23:16];
      apply_wstrb32[31:24] = strb[3] ? new_val[31:24] : old_val[31:24];
    end
  endfunction

  function automatic logic [15:0] apply_wstrb16(
    input logic [15:0] old_val,
    input logic [15:0] new_val,
    input logic [1:0]  strb
  );
    begin
      apply_wstrb16[7:0]  = strb[0] ? new_val[7:0]  : old_val[7:0];
      apply_wstrb16[15:8] = strb[1] ? new_val[15:8] : old_val[15:8];
    end
  endfunction

  function automatic logic is_mapped_offset(input logic [9:0] off);
    begin
      case (off)
        OFF_ID,
        OFF_HWCFG,
        OFF_CTRL,
        OFF_CFG,
        OFF_STATUS,
        OFF_IRQ_EN,
        OFF_IRQ_STATUS,
        OFF_DIM_M,
        OFF_DIM_N,
        OFF_DIM_K,
        OFF_A_ADDR,
        OFF_A_STRIDE,
        OFF_W_ADDR,
        OFF_W_STRIDE,
        OFF_BIAS_ADDR,
        OFF_C_ADDR,
        OFF_C_STRIDE,
        OFF_RQ_MULT,
        OFF_RQ_SHIFT,
        OFF_RQ_ZP,
        OFF_PERF_CYCLES,
        OFF_PERF_ACTIVE,
        OFF_PERF_STALL,
        OFF_PERF_BUS_CYCLES,
        OFF_ERR_ADDR,
        OFF_DMA_RD_BEATS,
        OFF_DMA_WR_BEATS,
        OFF_SCRATCH: is_mapped_offset = 1'b1;
        default:     is_mapped_offset = 1'b0;
      endcase
    end
  endfunction

  // ---------------------------------------------------------------------------
  // AXI4-Lite Channel Holding Registers
  // ---------------------------------------------------------------------------
  logic        aw_captured_q;
  logic [9:0]  aw_off_q;
  logic        w_captured_q;
  logic [31:0] w_data_q;
  logic [3:0]  w_strb_q;
  logic        bvalid_q;
  logic [1:0]  bresp_q;

  logic        rvalid_q;
  logic [31:0] rdata_q;
  logic [1:0]  rresp_q;

  // ---------------------------------------------------------------------------
  // CSR Registers
  // ---------------------------------------------------------------------------
  logic [2:0]  cfg_reg_q;       // [0] RELU_EN, [1] PINGPONG_EN(1), [2] CG_DISABLE
  logic [1:0]  irq_en_q;        // [0] DONE_IE, [1] ERR_IE
  logic [1:0]  irq_status_q;    // [0] DONE, [1] ERR (RW1C)

  logic [15:0] dim_m_q;
  logic [15:0] dim_n_q;
  logic [15:0] dim_k_q;
  logic [31:0] a_addr_q;
  logic [31:0] a_stride_q;
  logic [31:0] w_addr_q;
  logic [31:0] w_stride_q;
  logic [31:0] bias_addr_q;
  logic [31:0] c_addr_q;
  logic [31:0] c_stride_q;
  logic [30:0] rq_mult_q;
  logic [5:0]  rq_shift_q;
  logic [7:0]  rq_zp_q;
  logic [31:0] scratch_q;

  // Status, error, and performance/debug registers
  logic        status_busy_q;
  logic        status_done_q;
  logic        status_err_q;
  logic [3:0]  status_err_code_q;
  logic [1:0]  status_err_resp_q;
  logic [31:0] err_addr_q;
  logic        err_latched_q;

  logic [31:0] perf_cycles_q;
  logic [31:0] perf_active_q;
  logic [31:0] perf_stall_q;
  logic [31:0] perf_bus_cycles_q;
  logic [31:0] dma_rd_beats_q;
  logic [31:0] dma_wr_beats_q;

  // Job completion tracking & CDC / DMA snapshot registers
  logic        cfg_valid_q;
  logic [95:0] cfg_data_q;
  logic        cfg_sent_q;
  logic        core_done_seen_q;
  logic        dma_rd_done_seen_q;
  logic        dma_wr_done_seen_q;

  logic        job_start_q;
  logic [15:0] snap_dim_m_q;
  logic [15:0] snap_dim_n_q;
  logic [15:0] snap_dim_k_q;
  logic [31:0] snap_a_addr_q;
  logic [31:0] snap_a_stride_q;
  logic [31:0] snap_w_addr_q;
  logic [31:0] snap_w_stride_q;
  logic [31:0] snap_bias_addr_q;
  logic [31:0] snap_c_addr_q;
  logic [31:0] snap_c_stride_q;

  // ---------------------------------------------------------------------------
  // AXI4-Lite Handshake Combinational Decode
  // ---------------------------------------------------------------------------
  // Ready signals are purely registered (zero combinational channel coupling).
  assign s_axil_awready = !aw_captured_q && !bvalid_q;
  assign s_axil_wready  = !w_captured_q  && !bvalid_q;
  assign s_axil_bvalid  = bvalid_q;
  assign s_axil_bresp   = bresp_q;

  assign s_axil_arready = !rvalid_q;
  assign s_axil_rvalid  = rvalid_q;
  assign s_axil_rdata   = rdata_q;
  assign s_axil_rresp   = rresp_q;

  wire        aw_fire   = s_axil_awvalid && s_axil_awready;
  wire        w_fire    = s_axil_wvalid  && s_axil_wready;
  wire        ar_fire   = s_axil_arvalid && s_axil_arready;
  wire        wr_commit = (aw_captured_q || aw_fire) && (w_captured_q || w_fire);

  wire [9:0]  wr_off    = aw_captured_q ? aw_off_q  : s_axil_awaddr[11:2];
  wire [31:0] wr_data   = w_captured_q  ? w_data_q  : s_axil_wdata;
  wire [3:0]  wr_strb   = w_captured_q  ? w_strb_q  : s_axil_wstrb;
  wire        wr_mapped = is_mapped_offset(wr_off);

  wire [9:0]  rd_off    = s_axil_araddr[11:2];
  wire        rd_mapped = is_mapped_offset(rd_off);

  // ---------------------------------------------------------------------------
  // START Configuration Validation (32-bit unsigned arithmetic: overflow-free)
  // ---------------------------------------------------------------------------
  wire [31:0] dim_m_u32      = {16'd0, dim_m_q};
  wire [31:0] dim_n_u32      = {16'd0, dim_n_q};
  wire [31:0] dim_k_u32      = {16'd0, dim_k_q};
  wire [31:0] kt_u32         = (dim_k_u32 + 32'd7) >> 3;
  wire [31:0] nt_u32         = (dim_n_u32 + 32'd7) >> 3;
  wire [31:0] bias_words_u32 = (dim_n_u32 + 32'd1) >> 1;

  wire        chk_dims   = (dim_m_q != 16'd0) && (dim_n_q != 16'd0) && (dim_k_q != 16'd0);
  wire        chk_act    = (ACC_ROWS_U32 * kt_u32) <= BUF_DEPTH_U32;
  wire        chk_out    = (ACC_ROWS_U32 * nt_u32) <= OUT_HALF_U32;
  // Max kt_u32 = 8192, max nt_u32 = 8192 -> 8192*8192*8 + 32768 < 2^30 (no 32-bit overflow)
  wire        chk_wgt    = ((kt_u32 * nt_u32 * 32'd8) + bias_words_u32) <= BUF_DEPTH_U32;
  wire        chk_align  = (a_addr_q[2:0]    == 3'd0) &&
                           (a_stride_q[2:0]  == 3'd0) &&
                           (w_addr_q[2:0]    == 3'd0) &&
                           (w_stride_q[2:0]  == 3'd0) &&
                           (bias_addr_q[2:0] == 3'd0) &&
                           (c_addr_q[2:0]    == 3'd0) &&
                           (c_stride_q[2:0]  == 3'd0);
  wire        chk_stride = (a_stride_q >= (kt_u32 << 3)) &&
                           (w_stride_q >= (nt_u32 << 3)) &&
                           (c_stride_q >= (nt_u32 << 3));

  wire        cfg_valid_ok   = chk_dims && chk_act && chk_out && chk_wgt && chk_align && chk_stride;
  wire        start_req      = wr_commit && (wr_off == OFF_CTRL) && wr_strb[0] && wr_data[0];
  wire        start_accepted = start_req && !status_busy_q && cfg_valid_ok;
  wire        start_cfg_err  = start_req && !status_busy_q && !cfg_valid_ok;

  // ---------------------------------------------------------------------------
  // Job Completion & Interrupt Event Signals
  // ---------------------------------------------------------------------------
  wire next_cfg_sent    = cfg_sent_q        || (cfg_valid_q && cfg_ready);
  wire next_core_done   = core_done_seen_q  || done_valid;
  wire next_dma_rd_done = dma_rd_done_seen_q || dma_rd_done;
  wire next_dma_wr_done = dma_wr_done_seen_q || dma_wr_done;

  wire job_complete     = status_busy_q && next_cfg_sent && next_core_done &&
                          next_dma_rd_done && next_dma_wr_done;

  wire dma_any_err      = status_busy_q && (dma_rd_err_valid || dma_wr_err_valid);
  wire hw_set_done      = job_complete;
  wire hw_set_err       = start_cfg_err || dma_any_err;

  wire sw_clr_done      = wr_commit && (wr_off == OFF_IRQ_STATUS) && wr_strb[0] && wr_data[0];
  wire sw_clr_err       = wr_commit && (wr_off == OFF_IRQ_STATUS) && wr_strb[0] && wr_data[1];

  // ---------------------------------------------------------------------------
  // Read Data Mux
  // ---------------------------------------------------------------------------
  logic [31:0] rd_mux_data;
  always_comb begin
    rd_mux_data = 32'd0;
    case (rd_off)
      OFF_ID:              rd_mux_data = ID_VAL;
      OFF_HWCFG:           rd_mux_data = HWCFG_VAL;
      OFF_CTRL:            rd_mux_data = 32'd0;
      OFF_CFG:             rd_mux_data = {29'd0, cfg_reg_q};
      OFF_STATUS:          rd_mux_data = {15'd0, core_busy_sync, 6'd0, status_err_resp_q,
                                          status_err_code_q, 1'b0, status_err_q,
                                          status_done_q, status_busy_q};
      OFF_IRQ_EN:          rd_mux_data = {30'd0, irq_en_q};
      OFF_IRQ_STATUS:      rd_mux_data = {30'd0, irq_status_q};
      OFF_DIM_M:           rd_mux_data = {16'd0, dim_m_q};
      OFF_DIM_N:           rd_mux_data = {16'd0, dim_n_q};
      OFF_DIM_K:           rd_mux_data = {16'd0, dim_k_q};
      OFF_A_ADDR:          rd_mux_data = a_addr_q;
      OFF_A_STRIDE:        rd_mux_data = a_stride_q;
      OFF_W_ADDR:          rd_mux_data = w_addr_q;
      OFF_W_STRIDE:        rd_mux_data = w_stride_q;
      OFF_BIAS_ADDR:       rd_mux_data = bias_addr_q;
      OFF_C_ADDR:          rd_mux_data = c_addr_q;
      OFF_C_STRIDE:        rd_mux_data = c_stride_q;
      OFF_RQ_MULT:         rd_mux_data = {1'b0, rq_mult_q};
      OFF_RQ_SHIFT:        rd_mux_data = {26'd0, rq_shift_q};
      OFF_RQ_ZP:           rd_mux_data = {24'd0, rq_zp_q};
      OFF_PERF_CYCLES:     rd_mux_data = perf_cycles_q;
      OFF_PERF_ACTIVE:     rd_mux_data = perf_active_q;
      OFF_PERF_STALL:      rd_mux_data = perf_stall_q;
      OFF_PERF_BUS_CYCLES: rd_mux_data = perf_bus_cycles_q;
      OFF_ERR_ADDR:        rd_mux_data = err_addr_q;
      OFF_DMA_RD_BEATS:    rd_mux_data = dma_rd_beats_q;
      OFF_DMA_WR_BEATS:    rd_mux_data = dma_wr_beats_q;
      OFF_SCRATCH:         rd_mux_data = scratch_q;
      default:             rd_mux_data = 32'd0;
    endcase
  end

  // ---------------------------------------------------------------------------
  // Sequential Logic (Async-Assert, Active-Low Reset)
  // ---------------------------------------------------------------------------
  always_ff @(posedge aclk or negedge bus_rst_n) begin
    if (!bus_rst_n) begin
      // AXI4-Lite channel state
      aw_captured_q      <= 1'b0;
      aw_off_q           <= 10'd0;
      w_captured_q       <= 1'b0;
      w_data_q           <= 32'd0;
      w_strb_q           <= 4'd0;
      bvalid_q           <= 1'b0;
      bresp_q            <= RESP_OKAY;
      rvalid_q           <= 1'b0;
      rdata_q            <= 32'd0;
      rresp_q            <= RESP_OKAY;

      // Writable CSRs
      cfg_reg_q          <= 3'b010; // PINGPONG_EN=1, RELU_EN=0, CG_DISABLE=0
      irq_en_q           <= 2'b00;
      irq_status_q       <= 2'b00;
      dim_m_q            <= 16'd0;
      dim_n_q            <= 16'd0;
      dim_k_q            <= 16'd0;
      a_addr_q           <= 32'd0;
      a_stride_q         <= 32'd0;
      w_addr_q           <= 32'd0;
      w_stride_q         <= 32'd0;
      bias_addr_q        <= 32'd0;
      c_addr_q           <= 32'd0;
      c_stride_q         <= 32'd0;
      rq_mult_q          <= 31'd0;
      rq_shift_q         <= 6'd0;
      rq_zp_q            <= 8'd0;
      scratch_q          <= 32'd0;

      // Status, error, and perf registers
      status_busy_q      <= 1'b0;
      status_done_q      <= 1'b0;
      status_err_q       <= 1'b0;
      status_err_code_q  <= ERR_NONE;
      status_err_resp_q  <= 2'd0;
      err_addr_q         <= 32'd0;
      err_latched_q      <= 1'b0;
      perf_cycles_q      <= 32'd0;
      perf_active_q      <= 32'd0;
      perf_stall_q       <= 32'd0;
      perf_bus_cycles_q  <= 32'd0;
      dma_rd_beats_q     <= 32'd0;
      dma_wr_beats_q     <= 32'd0;

      // Job tracking & snapshot registers
      cfg_valid_q        <= 1'b0;
      cfg_data_q         <= 96'd0;
      cfg_sent_q         <= 1'b0;
      core_done_seen_q   <= 1'b0;
      dma_rd_done_seen_q <= 1'b0;
      dma_wr_done_seen_q <= 1'b0;
      job_start_q        <= 1'b0;
      snap_dim_m_q       <= 16'd0;
      snap_dim_n_q       <= 16'd0;
      snap_dim_k_q       <= 16'd0;
      snap_a_addr_q      <= 32'd0;
      snap_a_stride_q    <= 32'd0;
      snap_w_addr_q      <= 32'd0;
      snap_w_stride_q    <= 32'd0;
      snap_bias_addr_q   <= 32'd0;
      snap_c_addr_q      <= 32'd0;
      snap_c_stride_q    <= 32'd0;
    end else begin
      // Default: single-cycle pulse cleared
      job_start_q <= 1'b0;

      // -----------------------------------------------------------------------
      // AXI4-Lite Write Channel FSM
      // -----------------------------------------------------------------------
      if (bvalid_q && s_axil_bready) begin
        bvalid_q <= 1'b0;
      end

      if (wr_commit) begin
        aw_captured_q <= 1'b0;
        w_captured_q  <= 1'b0;
        bvalid_q      <= 1'b1;
        bresp_q       <= wr_mapped ? RESP_OKAY : RESP_SLVERR;
      end else begin
        if (aw_fire) begin
          aw_captured_q <= 1'b1;
          aw_off_q      <= s_axil_awaddr[11:2];
        end
        if (w_fire) begin
          w_captured_q <= 1'b1;
          w_data_q     <= s_axil_wdata;
          w_strb_q     <= s_axil_wstrb;
        end
      end

      // -----------------------------------------------------------------------
      // AXI4-Lite Read Channel FSM
      // -----------------------------------------------------------------------
      if (rvalid_q && s_axil_rready) begin
        rvalid_q <= 1'b0;
      end else if (ar_fire) begin
        rvalid_q <= 1'b1;
        rdata_q  <= rd_mapped ? rd_mux_data : 32'd0;
        rresp_q  <= rd_mapped ? RESP_OKAY   : RESP_SLVERR;
      end

      // -----------------------------------------------------------------------
      // Writable CSR Updates (allowed even while BUSY; job uses snapshot)
      // -----------------------------------------------------------------------
      if (wr_commit && wr_mapped) begin
        case (wr_off)
          OFF_CFG: begin
            if (wr_strb[0]) cfg_reg_q <= wr_data[2:0];
          end
          OFF_IRQ_EN: begin
            if (wr_strb[0]) irq_en_q <= wr_data[1:0];
          end
          OFF_DIM_M:     dim_m_q     <= apply_wstrb16(dim_m_q, wr_data[15:0], wr_strb[1:0]);
          OFF_DIM_N:     dim_n_q     <= apply_wstrb16(dim_n_q, wr_data[15:0], wr_strb[1:0]);
          OFF_DIM_K:     dim_k_q     <= apply_wstrb16(dim_k_q, wr_data[15:0], wr_strb[1:0]);
          OFF_A_ADDR:    a_addr_q    <= apply_wstrb32(a_addr_q,    wr_data, wr_strb);
          OFF_A_STRIDE:  a_stride_q  <= apply_wstrb32(a_stride_q,  wr_data, wr_strb);
          OFF_W_ADDR:    w_addr_q    <= apply_wstrb32(w_addr_q,    wr_data, wr_strb);
          OFF_W_STRIDE:  w_stride_q  <= apply_wstrb32(w_stride_q,  wr_data, wr_strb);
          OFF_BIAS_ADDR: bias_addr_q <= apply_wstrb32(bias_addr_q, wr_data, wr_strb);
          OFF_C_ADDR:    c_addr_q    <= apply_wstrb32(c_addr_q,    wr_data, wr_strb);
          OFF_C_STRIDE:  c_stride_q  <= apply_wstrb32(c_stride_q,  wr_data, wr_strb);
          OFF_RQ_MULT: begin
            if (wr_strb[0]) rq_mult_q[7:0]   <= wr_data[7:0];
            if (wr_strb[1]) rq_mult_q[15:8]  <= wr_data[15:8];
            if (wr_strb[2]) rq_mult_q[23:16] <= wr_data[23:16];
            if (wr_strb[3]) rq_mult_q[30:24] <= wr_data[30:24];
          end
          OFF_RQ_SHIFT: begin
            if (wr_strb[0]) rq_shift_q <= wr_data[5:0];
          end
          OFF_RQ_ZP: begin
            if (wr_strb[0]) rq_zp_q <= wr_data[7:0];
          end
          OFF_SCRATCH:   scratch_q   <= apply_wstrb32(scratch_q, wr_data, wr_strb);
          default: begin
            // RO, WO (CTRL), or RW1C (IRQ_STATUS) handled separately
          end
        endcase
      end

      // -----------------------------------------------------------------------
      // IRQ_STATUS (RW1C; hardware set takes priority over simultaneous W1C)
      // -----------------------------------------------------------------------
      irq_status_q[0] <= hw_set_done ? 1'b1 : (sw_clr_done ? 1'b0 : irq_status_q[0]);
      irq_status_q[1] <= hw_set_err  ? 1'b1 : (sw_clr_err  ? 1'b0 : irq_status_q[1]);

      // -----------------------------------------------------------------------
      // CDC cfg_valid Handshake
      // -----------------------------------------------------------------------
      if (cfg_valid_q && cfg_ready) begin
        cfg_valid_q <= 1'b0;
        cfg_sent_q  <= 1'b1;
      end

      // -----------------------------------------------------------------------
      // Job Lifecycle: START / Active / Error / Completion
      // -----------------------------------------------------------------------
      if (start_cfg_err) begin
        status_err_q      <= 1'b1;
        status_err_code_q <= ERR_CFG;
        status_err_resp_q <= 2'd0;
        err_addr_q        <= 32'd0;
      end else if (start_accepted) begin
        status_busy_q      <= 1'b1;
        status_done_q      <= 1'b0;
        status_err_q       <= 1'b0;
        status_err_code_q  <= ERR_NONE;
        status_err_resp_q  <= 2'd0;
        err_addr_q         <= 32'd0;
        err_latched_q      <= 1'b0;

        perf_bus_cycles_q  <= 32'd0;
        dma_rd_beats_q     <= 32'd0;
        dma_wr_beats_q     <= 32'd0;

        cfg_sent_q         <= 1'b0;
        core_done_seen_q   <= 1'b0;
        dma_rd_done_seen_q <= 1'b0;
        dma_wr_done_seen_q <= 1'b0;

        // Capture snapshot for CDC cfg payload and DMA engine
        cfg_valid_q <= 1'b1;
        cfg_data_q  <= {
          cfg_reg_q[2], // [95]    cg_disable
          cfg_reg_q[1], // [94]    pingpong_en
          cfg_reg_q[0], // [93]    relu_en
          rq_zp_q,      // [92:85] rq_zp
          rq_shift_q,   // [84:79] rq_shift
          rq_mult_q,    // [78:48] rq_mult
          dim_k_q,      // [47:32] dim_k
          dim_n_q,      // [31:16] dim_n
          dim_m_q       // [15:0]  dim_m
        };

        job_start_q      <= 1'b1;
        snap_dim_m_q     <= dim_m_q;
        snap_dim_n_q     <= dim_n_q;
        snap_dim_k_q     <= dim_k_q;
        snap_a_addr_q    <= a_addr_q;
        snap_a_stride_q  <= a_stride_q;
        snap_w_addr_q    <= w_addr_q;
        snap_w_stride_q  <= w_stride_q;
        snap_bias_addr_q <= bias_addr_q;
        snap_c_addr_q    <= c_addr_q;
        snap_c_stride_q  <= c_stride_q;
      end else if (status_busy_q) begin
        // Count bus-side job cycles
        perf_bus_cycles_q <= perf_bus_cycles_q + 32'd1;

        // Count DMA read/write beats
        if (dma_rd_beat) dma_rd_beats_q <= dma_rd_beats_q + 32'd1;
        if (dma_wr_beat) dma_wr_beats_q <= dma_wr_beats_q + 32'd1;

        // Latch core completion and core performance counters
        if (done_valid) begin
          core_done_seen_q <= 1'b1;
          perf_cycles_q    <= done_data[31:0];
          perf_active_q    <= done_data[63:32];
          perf_stall_q     <= done_data[95:64];
        end

        if (dma_rd_done) dma_rd_done_seen_q <= 1'b1;
        if (dma_wr_done) dma_wr_done_seen_q <= 1'b1;

        // Continue-and-flag AXI error latching (preserve first error details)
        if (dma_rd_err_valid || dma_wr_err_valid) begin
          status_err_q <= 1'b1;
          if (!err_latched_q) begin
            err_latched_q     <= 1'b1;
            status_err_code_q <= dma_rd_err_valid ? ERR_RD_RESP : ERR_WR_RESP;
            status_err_resp_q <= dma_rd_err_valid ? dma_rd_err_resp : dma_wr_err_resp;
            err_addr_q        <= dma_rd_err_valid ? dma_rd_err_addr : dma_wr_err_addr;
          end
        end

        // Job finishes when cfg sent, core done received, and all DMA rd/wr B resps done
        if (job_complete) begin
          status_busy_q <= 1'b0;
          status_done_q <= 1'b1;
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Output Assignments
  // ---------------------------------------------------------------------------
  assign irq           = |(irq_status_q & irq_en_q);

  assign cfg_valid     = cfg_valid_q;
  assign cfg_data      = cfg_data_q;

  assign job_start     = job_start_q;
  assign job_dim_m     = snap_dim_m_q;
  assign job_dim_n     = snap_dim_n_q;
  assign job_dim_k     = snap_dim_k_q;
  assign job_a_addr    = snap_a_addr_q;
  assign job_a_stride  = snap_a_stride_q;
  assign job_w_addr    = snap_w_addr_q;
  assign job_w_stride  = snap_w_stride_q;
  assign job_bias_addr = snap_bias_addr_q;
  assign job_c_addr    = snap_c_addr_q;
  assign job_c_stride  = snap_c_stride_q;

  // Tie off intentionally unused input bits (prot and sub-word addr[1:0])
  wire _unused_ok = &{1'b0, s_axil_awprot, s_axil_arprot,
                      s_axil_awaddr[1:0], s_axil_araddr[1:0],
                      dim_m_u32};

`ifdef FORMAL
  reg f_csr_past_valid = 1'b0;
  always @(posedge aclk) begin
    f_csr_past_valid <= 1'b1;
    if (bus_rst_n) begin
      // Channel & job-lifecycle FSM invariants
      assert (!(aw_captured_q && w_captured_q));
      assert (!(bvalid_q && (aw_captured_q || w_captured_q)));
      assert (!(cfg_valid_q && (!status_busy_q || cfg_sent_q)));
      assert (irq == |(irq_status_q & irq_en_q));

      if (f_csr_past_valid && $past(bus_rst_n)) begin
        // job_start only pulses after valid START while idle
        if (job_start_q) begin
          assert (!$past(status_busy_q));
          assert ($past(cfg_valid_ok));
          assert (status_busy_q);
          assert (cfg_valid_q);
        end
        // Invalid START sets ERR_CODE=1, IRQ_STATUS.ERR=1, never launches job
        if ($past(start_cfg_err)) begin
          assert (!job_start_q);
          assert (!status_busy_q);
          assert (status_err_q);
          assert (status_err_code_q == ERR_CFG);
          assert (irq_status_q[1]);
        end
        // START while BUSY is ignored
        if ($past(status_busy_q && start_req)) begin
          assert (!job_start_q);
        end
      end

      // Reachability covers
      cover (job_start_q);
      cover (status_err_q && (status_err_code_q == ERR_CFG) && irq);
      cover (status_done_q && !status_busy_q && irq);
    end
  end
`endif

endmodule

`default_nettype wire
