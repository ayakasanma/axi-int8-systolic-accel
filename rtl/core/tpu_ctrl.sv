`default_nettype none

// =============================================================================
// Core Tile / Compute Controller (tpu_ctrl)
//   Executes the deterministic loop nest:
//     IDLE -> WAIT_WGT -> per mb: WAIT_ACT(pp) -> WAIT_OUT(h) ->
//       per nt: per kt: WLOAD (bias+weights on kt=0, weights on kt>0) ->
//                       STREAM (rows) -> ARR_DRAIN -> (last kt: PPU_FLUSH) ->
//       release Act[pp], mark Out[h] full, toggle pp (if pingpong_en) & h ->
//     WAIT_DRAIN_ALL -> SEND_DONE -> IDLE
//   Tracks perf_cycles, perf_active, perf_stall and holds done_data stable
//   while done_valid is awaiting done_ready.
// =============================================================================
module tpu_ctrl #(
  parameter int ACC_ROWS  = 16,
  parameter int BUF_DEPTH = 512,
  parameter int ARRAY_DIM = 8,
  parameter int DATA_W    = 64,
  parameter int ACC_W     = 32
) (
  input  wire                         clk,
  input  wire                         rst_n,
  // Configuration snapshot from CDC
  input  wire                         cfg_valid,
  input  wire [95:0]                  cfg_data,
  // Done/perf handshake to CDC
  output wire                         done_valid,
  input  wire                         done_ready,
  output wire [95:0]                  done_data,
  output wire                         core_busy,
  // Job start & latched config outputs to core sub-blocks
  output wire                         job_start,
  output wire [15:0]                  cfg_dim_m_raw,
  output wire [15:0]                  cfg_dim_n_raw,
  output wire [15:0]                  cfg_dim_k_raw,
  output wire                         cfg_pingpong_raw,
  output wire [30:0]                  rq_mult,
  output wire [5:0]                   rq_shift,
  output wire signed [7:0]            rq_zp,
  output wire                         relu_en,
  output wire                         pingpong_en,
  output wire                         cg_disable,
  // Buffer status & handshakes
  input  wire                         wgt_ready,
  input  wire [1:0]                   act_full,
  input  wire [1:0]                   out_full,
  input  wire                         drain_all_done,
  output wire                         act_consume_done_en,
  output wire                         act_consume_done_sel,
  output wire                         out_fill_done_en,
  output wire                         out_fill_done_sel,
  // u_wgt read port (exclusive after wgt_ready)
  output wire                         wgt_rd_cs,
  output wire [$clog2(BUF_DEPTH)-1:0] wgt_rd_addr,
  input  wire [DATA_W-1:0]            wgt_rd_rdata,
  // u_act0 / u_act1 read ports (exclusive while act_full[pp] == 1)
  output wire                         act0_rd_cs,
  output wire [$clog2(BUF_DEPTH)-1:0] act0_rd_addr,
  output wire                         act1_rd_cs,
  output wire [$clog2(BUF_DEPTH)-1:0] act1_rd_addr,
  output wire                         act_rd_sel_d1,
  // Systolic array control & weight load interface
  output wire                         array_busy,
  output wire [$clog2(ARRAY_DIM):0]   n_valid,
  output wire                         wl_en,
  output wire [$clog2(ARRAY_DIM)-1:0] wl_row,
  output wire [DATA_W-1:0]            wl_data,
  // Systolic array activation stream metadata (1-cycle aligned with Act rdata)
  output wire                         arr_in_valid,
  output wire [$clog2(ACC_ROWS)-1:0]  arr_in_row_idx,
  output wire                         arr_in_kt_first,
  output wire                         arr_in_kt_last,
  output wire                         arr_in_last_row,
  output wire [$clog2(BUF_DEPTH)-1:0] arr_in_out_addr,
  output wire [$clog2(ARRAY_DIM):0]   arr_in_n_valid,
  // Current tile biases for acc_buf
  output wire [ARRAY_DIM*ACC_W-1:0]   tile_bias,
  // Completion feedback from array & PPU
  input  wire                         arr_out_valid,
  input  wire                         arr_out_last_row,
  input  wire                         ppu_out_valid,
  input  wire                         ppu_out_last
);

  import tpu_pkg::*;

  localparam int ADDR_W     = $clog2(BUF_DEPTH);
  localparam int HALF_DEPTH = BUF_DEPTH / 2;
  localparam int ROW_W      = $clog2(ACC_ROWS) + 1;
  localparam int ROW_IDX_W  = $clog2(ACC_ROWS);
  localparam int NVAL_W     = $clog2(ARRAY_DIM) + 1;
  localparam int WROW_W     = $clog2(ARRAY_DIM);

  localparam logic [15:0]       ACC_ROWS_U16 = ACC_ROWS[15:0];
  localparam logic [ROW_W-1:0]  ACC_ROWS_ROW = ACC_ROWS[ROW_W-1:0];
  localparam logic [ADDR_W-1:0] HALF_DEPTH_A = HALF_DEPTH[ADDR_W-1:0];

  typedef enum logic [3:0] {
    S_IDLE           = 4'd0,
    S_WAIT_WGT       = 4'd1,
    S_WAIT_ACT       = 4'd2,
    S_WAIT_OUT       = 4'd3,
    S_WLOAD          = 4'd4,
    S_STREAM         = 4'd5,
    S_ARR_DRAIN      = 4'd6,
    S_PPU_FLUSH      = 4'd7,
    S_WAIT_DRAIN_ALL = 4'd8,
    S_SEND_DONE      = 4'd9
  } ctrl_state_t;

  ctrl_state_t state_q;

  // Raw cfg fields for immediate latch by buf_fill / out_drain on job_start
  assign cfg_dim_m_raw    = cfg_data[CFG_M_MSB:CFG_M_LSB];
  assign cfg_dim_n_raw    = cfg_data[CFG_N_MSB:CFG_N_LSB];
  assign cfg_dim_k_raw    = cfg_data[CFG_K_MSB:CFG_K_LSB];
  assign cfg_pingpong_raw = cfg_data[CFG_PP_EN_BIT];
  assign job_start        = (state_q == S_IDLE) && cfg_valid;

  // Latched job config registers
  logic [15:0]       dim_n_q;
  logic [15:0]       dim_k_q;
  logic [13:0]       kt_q;
  logic [13:0]       nt_q;
  logic [15:0]       bias_words_q;
  logic [ADDR_W-1:0] bias_base_q;
  logic [30:0]       rq_mult_q;
  logic [5:0]        rq_shift_q;
  logic signed [7:0] rq_zp_q;
  logic              relu_en_q;
  logic              pingpong_en_q;
  logic              cg_disable_q;

  // Tile loop registers
  logic [15:0]        rem_m_q;
  logic [ROW_W-1:0]   cur_rows_q;
  logic               pp_q;
  logic               h_prod_q;
  logic [13:0]        nt_cnt_q;
  logic [13:0]        kt_cnt_q;
  logic [NVAL_W-1:0]  n_valid_q;

  // Weight & bias load state
  logic [3:0]         wload_step_q;
  logic [ADDR_W-1:0]  wgt_rd_addr_q;
  logic               wload_bias_cap_q;
  logic               wload_bias_valid_q;
  logic [1:0]         wload_bias_idx_q;
  logic               wload_wl_en_q;
  logic               wload_wrow_valid_q;
  logic [WROW_W-1:0]  wload_wrow_idx_q;
  logic [ACC_W-1:0]   bias_q [0:ARRAY_DIM-1];

  // Streaming state & 1-cycle SRAM-aligned pipeline registers
  logic [ROW_IDX_W-1:0] stream_row_q;
  logic [ADDR_W-1:0]    act_rd_addr_q;
  logic [ADDR_W-1:0]    out_offset_q;

  logic                 arr_in_valid_q;
  logic [ROW_IDX_W-1:0] arr_in_row_q;
  logic                 arr_in_kt_first_q;
  logic                 arr_in_kt_last_q;
  logic                 arr_in_last_row_q;
  logic [ADDR_W-1:0]    arr_in_out_addr_q;
  logic [NVAL_W-1:0]    arr_in_n_valid_q;
  logic                 act_rd_sel_d1_q;

  // Performance counters
  logic [31:0] perf_cycles_q;
  logic [31:0] perf_active_q;
  logic [31:0] perf_stall_q;

  // Derived values on cfg_valid
  wire [13:0]       cfg_kt        = 14'(({1'b0, cfg_dim_k_raw} + 17'd7) >> 3);
  wire [13:0]       cfg_nt        = 14'(({1'b0, cfg_dim_n_raw} + 17'd7) >> 3);
  wire [15:0]       cfg_bias_w    = 16'(({1'b0, cfg_dim_n_raw} + 17'd1) >> 1);
  wire [ADDR_W-4:0] cfg_kt_nt     = cfg_kt[ADDR_W-4:0] * cfg_nt[ADDR_W-4:0];
  wire [ADDR_W-1:0] cfg_bias_base = {cfg_kt_nt, 3'b000};

  // WLOAD combinational decode
  wire wload_has_bias = (kt_cnt_q == 14'd0);
  wire [3:0] wload_last_step = wload_has_bias ? 4'd12 : 4'd8;

  logic              wgt_cs_c;
  logic [ADDR_W-1:0] wgt_addr_c;
  logic              issue_bias_c;
  logic              bias_in_bounds_c;
  logic [1:0]        bias_step_idx_c;
  logic              issue_wrow_c;
  logic              wrow_in_bounds_c;
  logic [WROW_W-1:0] wrow_step_idx_c;
  logic [15:0]       wload_j_idx_c;
  logic [2:0]        wload_r_step_c;
  logic [15:0]       wload_k_idx_c;

  always_comb begin
    wgt_cs_c         = 1'b0;
    wgt_addr_c       = '0;
    issue_bias_c     = 1'b0;
    bias_in_bounds_c = 1'b0;
    bias_step_idx_c  = 2'd0;
    issue_wrow_c     = 1'b0;
    wrow_in_bounds_c = 1'b0;
    wrow_step_idx_c  = '0;
    wload_j_idx_c    = 16'd0;
    wload_r_step_c   = 3'd0;
    wload_k_idx_c    = 16'd0;

    if (state_q == S_WLOAD) begin
      if (wload_has_bias && (wload_step_q < 4'd4)) begin
        issue_bias_c     = 1'b1;
        bias_step_idx_c  = wload_step_q[1:0];
        wload_j_idx_c    = {nt_cnt_q, 2'b00} + {14'd0, bias_step_idx_c};
        bias_in_bounds_c = (wload_j_idx_c < bias_words_q);
        wgt_cs_c         = bias_in_bounds_c;
        wgt_addr_c       = bias_base_q + wload_j_idx_c[ADDR_W-1:0];
      end else if ((wload_has_bias && (wload_step_q >= 4'd4) && (wload_step_q < 4'd12)) ||
                   (!wload_has_bias && (wload_step_q < 4'd8))) begin
        wload_r_step_c   = wload_has_bias ? 3'(wload_step_q - 4'd4) : wload_step_q[2:0];
        issue_wrow_c     = 1'b1;
        wrow_step_idx_c  = wload_r_step_c[WROW_W-1:0];
        wload_k_idx_c    = {kt_cnt_q[12:0], 3'b000} + {13'd0, wrow_step_idx_c};
        wrow_in_bounds_c = (wload_k_idx_c < dim_k_q);
        wgt_cs_c         = wrow_in_bounds_c;
        wgt_addr_c       = wgt_rd_addr_q;
      end
    end
  end

  // Masked weight-load data to systolic_array
  logic [DATA_W-1:0] wl_data_c;
  always_comb begin
    wl_data_c = '0;
    if (wload_wrow_valid_q) begin
      for (int c = 0; c < ARRAY_DIM; c = c + 1) begin
        if (c[NVAL_W-1:0] < n_valid_q) begin
          wl_data_c[c*8 +: 8] = wgt_rd_rdata[c*8 +: 8];
        end
      end
    end
  end

  // Pack tile_bias for acc_buf
  logic [ARRAY_DIM*ACC_W-1:0] tile_bias_c;
  always_comb begin
    for (int c = 0; c < ARRAY_DIM; c = c + 1) begin
      tile_bias_c[c*ACC_W +: ACC_W] = bias_q[c];
    end
  end

  // Next-tile helpers
  wire is_last_nt = (nt_cnt_q == (nt_q - 14'd1));
  wire is_last_kt = (kt_cnt_q == (kt_q - 14'd1));
  wire [ROW_IDX_W-1:0] last_stream_row = cur_rows_q[ROW_IDX_W-1:0] - {{(ROW_IDX_W-1){1'b0}}, 1'b1};
  // Note: when cur_rows_q == ACC_ROWS (16), cur_rows_q[3:0] == 0, and 0 - 1 wraps to 4'd15!
  // That works cleanly for any power-of-2 ACC_ROWS; check explicitly with wider subtraction:
  wire [ROW_W-1:0] last_stream_row_w = cur_rows_q - {{(ROW_W-1){1'b0}}, 1'b1};
  wire is_last_stream_row = ({1'b0, stream_row_q} == last_stream_row_w);

  wire [15:0] cur_rows_u16 = {{(16-ROW_W){1'b0}}, cur_rows_q};
  wire [15:0] rem_m_next   = rem_m_q - cur_rows_u16;

  wire [13:0] nt_next      = nt_cnt_q + 14'd1;
  wire [15:0] n_rem_next   = dim_n_q - {nt_next[12:0], 3'b000};
  wire [NVAL_W-1:0] n_valid_next = (n_rem_next >= 16'd8) ? 4'd8 : n_rem_next[NVAL_W-1:0];
  wire [NVAL_W-1:0] n_valid_init = (dim_n_q >= 16'd8)    ? 4'd8 : dim_n_q[NVAL_W-1:0];

  wire mb_complete_pulse = (state_q == S_PPU_FLUSH) && ppu_out_valid && ppu_out_last && is_last_nt;

  // Output assignments
  assign core_busy   = (state_q != S_IDLE);
  assign done_valid  = (state_q == S_SEND_DONE);
  assign done_data[DONE_CYCLES_MSB:DONE_CYCLES_LSB] = perf_cycles_q;
  assign done_data[DONE_ACTIVE_MSB:DONE_ACTIVE_LSB] = perf_active_q;
  assign done_data[DONE_STALL_MSB:DONE_STALL_LSB]   = perf_stall_q;

  assign rq_mult     = rq_mult_q;
  assign rq_shift    = rq_shift_q;
  assign rq_zp       = rq_zp_q;
  assign relu_en     = relu_en_q;
  assign pingpong_en = pingpong_en_q;
  assign cg_disable  = cg_disable_q;

  assign act_consume_done_en  = mb_complete_pulse;
  assign act_consume_done_sel = pp_q;
  assign out_fill_done_en     = mb_complete_pulse;
  assign out_fill_done_sel    = h_prod_q;

  assign wgt_rd_cs   = wgt_cs_c;
  assign wgt_rd_addr = wgt_addr_c;

  assign act0_rd_cs   = (state_q == S_STREAM) && (pp_q == 1'b0);
  assign act0_rd_addr = act_rd_addr_q;
  assign act1_rd_cs   = (state_q == S_STREAM) && (pp_q == 1'b1);
  assign act1_rd_addr = act_rd_addr_q;
  assign act_rd_sel_d1 = act_rd_sel_d1_q;

  assign array_busy  = (state_q == S_STREAM) || (state_q == S_ARR_DRAIN);
  assign n_valid     = n_valid_q;
  assign wl_en       = wload_wl_en_q;
  assign wl_row      = wload_wrow_idx_q;
  assign wl_data     = wl_data_c;

  assign arr_in_valid    = arr_in_valid_q;
  assign arr_in_row_idx  = arr_in_row_q;
  assign arr_in_kt_first = arr_in_kt_first_q;
  assign arr_in_kt_last  = arr_in_kt_last_q;
  assign arr_in_last_row = arr_in_last_row_q;
  assign arr_in_out_addr = arr_in_out_addr_q;
  assign arr_in_n_valid  = arr_in_n_valid_q;
  assign tile_bias       = tile_bias_c;

  /* verilator lint_off UNUSEDSIGNAL */
  wire [ROW_IDX_W-1:0] _unused_last_stream_row = last_stream_row;
  /* verilator lint_on UNUSEDSIGNAL */

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state_q            <= S_IDLE;
      dim_n_q            <= 16'd0;
      dim_k_q            <= 16'd0;
      kt_q               <= 14'd0;
      nt_q               <= 14'd0;
      bias_words_q       <= 16'd0;
      bias_base_q        <= '0;
      rq_mult_q          <= 31'd0;
      rq_shift_q         <= 6'd0;
      rq_zp_q            <= 8'sd0;
      relu_en_q          <= 1'b0;
      pingpong_en_q      <= 1'b1;
      cg_disable_q       <= 1'b0;
      rem_m_q            <= 16'd0;
      cur_rows_q         <= '0;
      pp_q               <= 1'b0;
      h_prod_q           <= 1'b0;
      nt_cnt_q           <= 14'd0;
      kt_cnt_q           <= 14'd0;
      n_valid_q          <= 4'd8;
      wload_step_q       <= 4'd0;
      wgt_rd_addr_q      <= '0;
      wload_bias_cap_q   <= 1'b0;
      wload_bias_valid_q <= 1'b0;
      wload_bias_idx_q   <= 2'd0;
      wload_wl_en_q      <= 1'b0;
      wload_wrow_valid_q <= 1'b0;
      wload_wrow_idx_q   <= '0;
      for (int c = 0; c < ARRAY_DIM; c = c + 1) begin
        bias_q[c] <= '0;
      end
      stream_row_q       <= '0;
      act_rd_addr_q      <= '0;
      out_offset_q       <= '0;
      arr_in_valid_q     <= 1'b0;
      arr_in_row_q       <= '0;
      arr_in_kt_first_q  <= 1'b0;
      arr_in_kt_last_q   <= 1'b0;
      arr_in_last_row_q  <= 1'b0;
      arr_in_out_addr_q  <= '0;
      arr_in_n_valid_q   <= 4'd8;
      act_rd_sel_d1_q    <= 1'b0;
      perf_cycles_q      <= 32'd0;
      perf_active_q      <= 32'd0;
      perf_stall_q       <= 32'd0;
    end else begin
      // Default single-cycle pipeline clears
      arr_in_valid_q   <= 1'b0;
      wload_bias_cap_q <= 1'b0;
      wload_wl_en_q    <= 1'b0;

      // Capture bias words returned by u_wgt (1 cycle after bias read issue)
      if (wload_bias_cap_q) begin
        bias_q[{wload_bias_idx_q, 1'b0}] <= (wload_bias_valid_q && ({1'b0, wload_bias_idx_q, 1'b0} < n_valid_q))
                                            ? wgt_rd_rdata[31:0]  : 32'd0;
        bias_q[{wload_bias_idx_q, 1'b1}] <= (wload_bias_valid_q && ({1'b0, wload_bias_idx_q, 1'b1} < n_valid_q))
                                            ? wgt_rd_rdata[63:32] : 32'd0;
      end

      // Performance counters: active from accepting cfg_valid until S_SEND_DONE
      if ((state_q != S_IDLE) && (state_q != S_SEND_DONE)) begin
        perf_cycles_q <= perf_cycles_q + 32'd1;
        if (arr_in_valid_q) begin
          perf_active_q <= perf_active_q + 32'd1;
        end
        if ((state_q == S_WAIT_WGT) || (state_q == S_WAIT_ACT) || (state_q == S_WAIT_OUT)) begin
          perf_stall_q <= perf_stall_q + 32'd1;
        end
      end

      unique case (state_q)
        S_IDLE: begin
          if (cfg_valid) begin
            dim_n_q       <= cfg_dim_n_raw;
            dim_k_q       <= cfg_dim_k_raw;
            kt_q          <= cfg_kt;
            nt_q          <= cfg_nt;
            bias_words_q  <= cfg_bias_w;
            bias_base_q   <= cfg_bias_base;
            rq_mult_q     <= cfg_data[CFG_RQ_MULT_MSB:CFG_RQ_MULT_LSB];
            rq_shift_q    <= cfg_data[CFG_RQ_SHIFT_MSB:CFG_RQ_SHIFT_LSB];
            rq_zp_q       <= signed'(cfg_data[CFG_RQ_ZP_MSB:CFG_RQ_ZP_LSB]);
            relu_en_q     <= cfg_data[CFG_RELU_EN_BIT];
            pingpong_en_q <= cfg_data[CFG_PP_EN_BIT];
            cg_disable_q  <= cfg_data[CFG_CG_DIS_BIT];
            rem_m_q       <= cfg_dim_m_raw;
            cur_rows_q    <= (cfg_dim_m_raw > ACC_ROWS_U16) ? ACC_ROWS_ROW : cfg_dim_m_raw[ROW_W-1:0];
            pp_q          <= 1'b0;
            h_prod_q      <= 1'b0;
            perf_cycles_q <= 32'd0;
            perf_active_q <= 32'd0;
            perf_stall_q  <= 32'd0;
            state_q       <= S_WAIT_WGT;
          end
        end

        S_WAIT_WGT: begin
          if (wgt_ready) begin
            state_q <= S_WAIT_ACT;
          end
        end

        S_WAIT_ACT: begin
          if (act_full[pp_q]) begin
            state_q <= S_WAIT_OUT;
          end
        end

        S_WAIT_OUT: begin
          if (!out_full[h_prod_q]) begin
            nt_cnt_q      <= 14'd0;
            kt_cnt_q      <= 14'd0;
            n_valid_q     <= n_valid_init;
            wload_step_q  <= 4'd0;
            wgt_rd_addr_q <= '0;
            state_q       <= S_WLOAD;
          end
        end

        S_WLOAD: begin
          if (issue_bias_c) begin
            wload_bias_cap_q   <= 1'b1;
            wload_bias_valid_q <= bias_in_bounds_c;
            wload_bias_idx_q   <= bias_step_idx_c;
          end
          if (issue_wrow_c) begin
            wload_wl_en_q      <= 1'b1;
            wload_wrow_valid_q <= wrow_in_bounds_c;
            wload_wrow_idx_q   <= wrow_step_idx_c;
            wgt_rd_addr_q      <= wgt_rd_addr_q + nt_q[ADDR_W-1:0];
          end

          if (wload_step_q == wload_last_step) begin
            stream_row_q  <= '0;
            act_rd_addr_q <= kt_cnt_q[ADDR_W-1:0];
            out_offset_q  <= nt_cnt_q[ADDR_W-1:0];
            state_q       <= S_STREAM;
          end else begin
            wload_step_q <= wload_step_q + 4'd1;
          end
        end

        S_STREAM: begin
          arr_in_valid_q    <= 1'b1;
          arr_in_row_q      <= stream_row_q;
          arr_in_kt_first_q <= (kt_cnt_q == 14'd0);
          arr_in_kt_last_q  <= is_last_kt;
          arr_in_last_row_q <= is_last_stream_row;
          arr_in_out_addr_q <= h_prod_q ? (out_offset_q + HALF_DEPTH_A) : out_offset_q;
          arr_in_n_valid_q  <= n_valid_q;
          act_rd_sel_d1_q   <= pp_q;

          if (is_last_stream_row) begin
            state_q <= S_ARR_DRAIN;
          end else begin
            stream_row_q  <= stream_row_q + {{(ROW_IDX_W-1){1'b0}}, 1'b1};
            act_rd_addr_q <= act_rd_addr_q + kt_q[ADDR_W-1:0];
            out_offset_q  <= out_offset_q + nt_q[ADDR_W-1:0];
          end
        end

        S_ARR_DRAIN: begin
          if (arr_out_valid && arr_out_last_row) begin
            if (is_last_kt) begin
              state_q <= S_PPU_FLUSH;
            end else begin
              kt_cnt_q     <= kt_cnt_q + 14'd1;
              wload_step_q <= 4'd0;
              state_q      <= S_WLOAD;
            end
          end
        end

        S_PPU_FLUSH: begin
          if (ppu_out_valid && ppu_out_last) begin
            if (!is_last_nt) begin
              nt_cnt_q      <= nt_next;
              kt_cnt_q      <= 14'd0;
              n_valid_q     <= n_valid_next;
              wload_step_q  <= 4'd0;
              wgt_rd_addr_q <= nt_next[ADDR_W-1:0];
              state_q       <= S_WLOAD;
            end else begin
              // M-block completed: release Act[pp], mark Out[h] full (via mb_complete_pulse)
              pp_q     <= pingpong_en_q ? ~pp_q : 1'b0;
              h_prod_q <= ~h_prod_q;
              if (rem_m_next == 16'd0) begin
                state_q <= S_WAIT_DRAIN_ALL;
              end else begin
                rem_m_q    <= rem_m_next;
                cur_rows_q <= (rem_m_next > ACC_ROWS_U16) ? ACC_ROWS_ROW : rem_m_next[ROW_W-1:0];
                state_q    <= S_WAIT_ACT;
              end
            end
          end
        end

        S_WAIT_DRAIN_ALL: begin
          if (drain_all_done) begin
            state_q <= S_SEND_DONE;
          end
        end

        S_SEND_DONE: begin
          if (done_ready) begin
            state_q <= S_IDLE;
          end
        end

        default: state_q <= S_IDLE;
      endcase
    end
  end

endmodule

`default_nettype wire
