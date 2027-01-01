`default_nettype none

// =============================================================================
// Input Stream Buffer Filler (buf_fill)
//   Consumes FWFT IN FIFO stream in deterministic order:
//     1) Weights: k = 0..K-1, nt = 0..NT-1 -> u_wgt[k*NT + nt]
//     2) Bias:    j = 0..BIAS_WORDS-1      -> u_wgt[KT*8*NT + j]
//        (asserts wgt_ready once weights + bias are loaded)
//     3) Activations: for each M-block (rows = min(ACC_ROWS, rem_m)):
//          wait !act_full[pf] -> r = 0..rows-1, kt = 0..KT-1 -> u_act[pf][r*KT+kt]
//          Zero-masks bytes kt*8 + b >= K on each row's last kt word.
//          When pingpong_en == 1, alternates pf between Act0 and Act1;
//          when pingpong_en == 0, uses Act0 only (serialized baseline).
// =============================================================================
module buf_fill #(
  parameter int ACC_ROWS  = 16,
  parameter int BUF_DEPTH = 512,
  parameter int DATA_W    = 64
) (
  input  wire                         clk,
  input  wire                         rst_n,
  // Job configuration handshake (pulsed when tpu_ctrl accepts cfg_valid)
  input  wire                         job_start,
  input  wire [15:0]                  cfg_dim_m,
  input  wire [15:0]                  cfg_dim_n,
  input  wire [15:0]                  cfg_dim_k,
  input  wire                         cfg_pingpong_en,
  // IN FIFO FWFT read interface
  input  wire [DATA_W-1:0]            in_data,
  input  wire                         in_valid,
  output wire                         in_ready,
  // Buffer status & completion signals
  input  wire [1:0]                   act_full,
  output wire                         wgt_ready,
  output wire                         act_fill_done_en,
  output wire                         act_fill_done_sel,
  // u_wgt SRAM write interface
  output wire                         wgt_cs,
  output wire                         wgt_we,
  output wire [$clog2(BUF_DEPTH)-1:0] wgt_addr,
  output wire [DATA_W-1:0]            wgt_wdata,
  // u_act0 / u_act1 SRAM write interfaces
  output wire                         act0_cs,
  output wire                         act0_we,
  output wire [$clog2(BUF_DEPTH)-1:0] act0_addr,
  output wire [DATA_W-1:0]            act0_wdata,
  output wire                         act1_cs,
  output wire                         act1_we,
  output wire [$clog2(BUF_DEPTH)-1:0] act1_addr,
  output wire [DATA_W-1:0]            act1_wdata
);

  localparam int ADDR_W = $clog2(BUF_DEPTH);
  localparam int ROW_W  = $clog2(ACC_ROWS) + 1;
  localparam logic [15:0] ACC_ROWS_U16 = ACC_ROWS[15:0];
  localparam logic [ROW_W-1:0] ACC_ROWS_ROW = ACC_ROWS[ROW_W-1:0];

  typedef enum logic [1:0] {
    BF_IDLE = 2'd0,
    BF_WGT  = 2'd1,
    BF_BIAS = 2'd2,
    BF_ACT  = 2'd3
  } bf_state_t;

  bf_state_t state_q;

  // Latched job parameters
  logic [15:0]       dim_m_q;
  logic [15:0]       dim_k_q;
  logic [13:0]       kt_q;
  logic [13:0]       nt_q;
  logic [15:0]       bias_words_q;
  logic [ADDR_W-1:0] bias_base_q;
  logic [3:0]        k_tail_valid_q;
  logic              pingpong_en_q;

  // Loop & address counters
  logic [15:0]       k_cnt_q;
  logic [13:0]       nt_cnt_q;
  logic [15:0]       bias_cnt_q;
  logic [ADDR_W-1:0] wgt_addr_q;

  logic [15:0]       rem_m_q;
  logic [ROW_W-1:0]  cur_rows_q;
  logic [ROW_W-1:0]  r_cnt_q;
  logic [13:0]       kt_cnt_q;
  logic [ADDR_W-1:0] act_addr_q;
  logic              pf_q;
  logic              wgt_ready_q;

  // Derived config calculations on job_start
  wire [13:0]       cfg_kt        = 14'(({1'b0, cfg_dim_k} + 17'd7) >> 3);
  wire [13:0]       cfg_nt        = 14'(({1'b0, cfg_dim_n} + 17'd7) >> 3);
  wire [15:0]       cfg_bias_w    = 16'(({1'b0, cfg_dim_n} + 17'd1) >> 1);
  wire [ADDR_W-4:0] cfg_kt_nt     = cfg_kt[ADDR_W-4:0] * cfg_nt[ADDR_W-4:0];
  wire [ADDR_W-1:0] cfg_bias_base = {cfg_kt_nt, 3'b000};

  // Combinational ready & fire
  logic in_ready_c;
  always_comb begin
    unique case (state_q)
      BF_WGT:  in_ready_c = 1'b1;
      BF_BIAS: in_ready_c = 1'b1;
      BF_ACT:  in_ready_c = !act_full[pf_q];
      default: in_ready_c = 1'b0;
    endcase
  end

  wire in_fire = in_valid && in_ready_c;

  // Zero-mask bytes kt*8 + b >= K on the last kt word of each activation row
  wire is_last_kt = (kt_cnt_q == (kt_q - 14'd1));
  logic [DATA_W-1:0] act_masked_data;

  always_comb begin
    act_masked_data = in_data;
    if (is_last_kt) begin
      for (int b = 0; b < 8; b = b + 1) begin
        if (b[3:0] >= k_tail_valid_q) begin
          act_masked_data[b*8 +: 8] = 8'h00;
        end
      end
    end
  end

  // Completion indicators
  wire is_last_wgt  = (k_cnt_q == (dim_k_q - 16'd1)) && (nt_cnt_q == (nt_q - 14'd1));
  wire is_last_bias = (bias_cnt_q == (bias_words_q - 16'd1));
  wire is_last_act_block = (r_cnt_q == (cur_rows_q - {{(ROW_W-1){1'b0}}, 1'b1})) && is_last_kt;

  // SRAM write port outputs
  assign in_ready          = in_ready_c;
  assign wgt_ready         = wgt_ready_q;
  assign act_fill_done_en  = (state_q == BF_ACT) && in_fire && is_last_act_block;
  assign act_fill_done_sel = pf_q;

  assign wgt_cs    = ((state_q == BF_WGT) || (state_q == BF_BIAS)) && in_fire;
  assign wgt_we    = wgt_cs;
  assign wgt_addr  = wgt_addr_q;
  assign wgt_wdata = in_data;

  assign act0_cs    = (state_q == BF_ACT) && in_fire && (pf_q == 1'b0);
  assign act0_we    = act0_cs;
  assign act0_addr  = act_addr_q;
  assign act0_wdata = act_masked_data;

  assign act1_cs    = (state_q == BF_ACT) && in_fire && (pf_q == 1'b1);
  assign act1_we    = act1_cs;
  assign act1_addr  = act_addr_q;
  assign act1_wdata = act_masked_data;

  // Next-block remaining M computation
  wire [15:0] cur_rows_u16 = {{(16-ROW_W){1'b0}}, cur_rows_q};
  wire [15:0] rem_m_next   = rem_m_q - cur_rows_u16;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state_q        <= BF_IDLE;
      dim_m_q        <= 16'd0;
      dim_k_q        <= 16'd0;
      kt_q           <= 14'd0;
      nt_q           <= 14'd0;
      bias_words_q   <= 16'd0;
      bias_base_q    <= '0;
      k_tail_valid_q <= 4'd8;
      pingpong_en_q  <= 1'b1;
      k_cnt_q        <= 16'd0;
      nt_cnt_q       <= 14'd0;
      bias_cnt_q     <= 16'd0;
      wgt_addr_q     <= '0;
      rem_m_q        <= 16'd0;
      cur_rows_q     <= '0;
      r_cnt_q        <= '0;
      kt_cnt_q       <= 14'd0;
      act_addr_q     <= '0;
      pf_q           <= 1'b0;
      wgt_ready_q    <= 1'b0;
    end else begin
      if (job_start) begin
        dim_m_q        <= cfg_dim_m;
        dim_k_q        <= cfg_dim_k;
        kt_q           <= cfg_kt;
        nt_q           <= cfg_nt;
        bias_words_q   <= cfg_bias_w;
        bias_base_q    <= cfg_bias_base;
        k_tail_valid_q <= (cfg_dim_k[2:0] == 3'd0) ? 4'd8 : {1'b0, cfg_dim_k[2:0]};
        pingpong_en_q  <= cfg_pingpong_en;
        k_cnt_q        <= 16'd0;
        nt_cnt_q       <= 14'd0;
        bias_cnt_q     <= 16'd0;
        wgt_addr_q     <= '0;
        rem_m_q        <= cfg_dim_m;
        cur_rows_q     <= (cfg_dim_m > ACC_ROWS_U16) ? ACC_ROWS_ROW : cfg_dim_m[ROW_W-1:0];
        r_cnt_q        <= '0;
        kt_cnt_q       <= 14'd0;
        act_addr_q     <= '0;
        pf_q           <= 1'b0;
        wgt_ready_q    <= 1'b0;
        state_q        <= BF_WGT;
      end else begin
        unique case (state_q)
          BF_IDLE: begin
            // Hold idle until next job_start
          end

          BF_WGT: begin
            if (in_fire) begin
              if (is_last_wgt) begin
                bias_cnt_q <= 16'd0;
                wgt_addr_q <= bias_base_q;
                state_q    <= BF_BIAS;
              end else begin
                wgt_addr_q <= wgt_addr_q + {{(ADDR_W-1){1'b0}}, 1'b1};
                if (nt_cnt_q == (nt_q - 14'd1)) begin
                  nt_cnt_q <= 14'd0;
                  k_cnt_q  <= k_cnt_q + 16'd1;
                end else begin
                  nt_cnt_q <= nt_cnt_q + 14'd1;
                end
              end
            end
          end

          BF_BIAS: begin
            if (in_fire) begin
              if (is_last_bias) begin
                wgt_ready_q <= 1'b1;
                rem_m_q     <= dim_m_q;
                cur_rows_q  <= (dim_m_q > ACC_ROWS_U16) ? ACC_ROWS_ROW : dim_m_q[ROW_W-1:0];
                r_cnt_q     <= '0;
                kt_cnt_q    <= 14'd0;
                act_addr_q  <= '0;
                pf_q        <= 1'b0;
                state_q     <= BF_ACT;
              end else begin
                bias_cnt_q <= bias_cnt_q + 16'd1;
                wgt_addr_q <= wgt_addr_q + {{(ADDR_W-1){1'b0}}, 1'b1};
              end
            end
          end

          BF_ACT: begin
            if (in_fire) begin
              if (is_last_act_block) begin
                if (rem_m_next == 16'd0) begin
                  state_q <= BF_IDLE;
                end else begin
                  rem_m_q    <= rem_m_next;
                  cur_rows_q <= (rem_m_next > ACC_ROWS_U16) ? ACC_ROWS_ROW : rem_m_next[ROW_W-1:0];
                  r_cnt_q    <= '0;
                  kt_cnt_q   <= 14'd0;
                  act_addr_q <= '0;
                  pf_q       <= pingpong_en_q ? ~pf_q : 1'b0;
                end
              end else begin
                act_addr_q <= act_addr_q + {{(ADDR_W-1){1'b0}}, 1'b1};
                if (is_last_kt) begin
                  kt_cnt_q <= 14'd0;
                  r_cnt_q  <= r_cnt_q + {{(ROW_W-1){1'b0}}, 1'b1};
                end else begin
                  kt_cnt_q <= kt_cnt_q + 14'd1;
                end
              end
            end
          end

          default: state_q <= BF_IDLE;
        endcase
      end
    end
  end

endmodule

`default_nettype wire
