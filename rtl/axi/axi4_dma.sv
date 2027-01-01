// =============================================================================
// Module: axi4_dma
// Description:
//   AXI4 Master DMA engine with decoupled read sequencer (rd_seq) and write
//   sequencer (wr_seq), 4KB-safe burst splitting, credit-gated AR/AW issue
//   against async FIFO occupancy, independent AW/W channel driving, row-tail
//   WSTRB masking, and continue-and-flag RRESP/BRESP error reporting.
//
// Normative Contracts (survey_2 §4.3, §4.9 / PROJECT.md):
//   - Fixed AXI4 fields: AxID=0, AxSIZE=3'b011 (8B), AxBURST=2'b01 (INCR),
//     AxLOCK=0, AxCACHE=4'b0011, AxPROT=3'b000, AxQOS=4'b0000.
//   - Read order (IN FIFO): W rows (k=0..K-1, NT words each) -> Bias
//     (ceil(N/2) words) -> A rows (m=0..M-1, KT words each).
//   - Write order (OUT FIFO): C rows (m=0..M-1, NT words each); tail word of
//     each row applies WSTRB = (1 << (N % 8)) - 1 when N % 8 != 0, else 8'hFF.
//   - Credit-gated AR (in_wfree >= len) and AW (out_ravail >= len); max 1
//     outstanding read and 1 outstanding write.
//   - AWVALID and WVALID driven independently once a write burst launches.
//   - No dependency on tpu_pkg.
// =============================================================================
`default_nettype none

module axi4_dma #(
  parameter int AXI_ID_W   = 4,
  parameter int AXI_ADDR_W = 32,
  parameter int AXI_DATA_W = 64,
  parameter int FIFO_DEPTH = 32,
  parameter int MAX_BURST  = 16
) (
  input  wire                        aclk,
  input  wire                        bus_rst_n,

  // Job launch & snapshotted descriptors (from u_csr)
  input  wire                        job_start,
  input  wire [15:0]                 job_dim_m,
  input  wire [15:0]                 job_dim_n,
  input  wire [15:0]                 job_dim_k,
  input  wire [AXI_ADDR_W-1:0]       job_a_addr,
  input  wire [AXI_ADDR_W-1:0]       job_a_stride,
  input  wire [AXI_ADDR_W-1:0]       job_w_addr,
  input  wire [AXI_ADDR_W-1:0]       job_w_stride,
  input  wire [AXI_ADDR_W-1:0]       job_bias_addr,
  input  wire [AXI_ADDR_W-1:0]       job_c_addr,
  input  wire [AXI_ADDR_W-1:0]       job_c_stride,

  // Status, beat counters, and error reporting (to u_csr)
  output wire                        dma_rd_done,
  output wire                        dma_wr_done,
  output wire                        dma_rd_beat,
  output wire                        dma_wr_beat,
  output wire                        dma_rd_err_valid,
  output wire [1:0]                  dma_rd_err_resp,
  output wire [AXI_ADDR_W-1:0]       dma_rd_err_addr,
  output wire                        dma_wr_err_valid,
  output wire [1:0]                  dma_wr_err_resp,
  output wire [AXI_ADDR_W-1:0]       dma_wr_err_addr,

  // AXI4 Master Interface
  output wire [AXI_ID_W-1:0]         m_axi_awid,
  output wire [AXI_ADDR_W-1:0]       m_axi_awaddr,
  output wire [7:0]                  m_axi_awlen,
  output wire [2:0]                  m_axi_awsize,
  output wire [1:0]                  m_axi_awburst,
  output wire                        m_axi_awlock,
  output wire [3:0]                  m_axi_awcache,
  output wire [2:0]                  m_axi_awprot,
  output wire [3:0]                  m_axi_awqos,
  output wire                        m_axi_awvalid,
  input  wire                        m_axi_awready,

  output wire [AXI_DATA_W-1:0]       m_axi_wdata,
  output wire [AXI_DATA_W/8-1:0]     m_axi_wstrb,
  output wire                        m_axi_wlast,
  output wire                        m_axi_wvalid,
  input  wire                        m_axi_wready,

  input  wire [AXI_ID_W-1:0]         m_axi_bid,
  input  wire [1:0]                  m_axi_bresp,
  input  wire                        m_axi_bvalid,
  output wire                        m_axi_bready,

  output wire [AXI_ID_W-1:0]         m_axi_arid,
  output wire [AXI_ADDR_W-1:0]       m_axi_araddr,
  output wire [7:0]                  m_axi_arlen,
  output wire [2:0]                  m_axi_arsize,
  output wire [1:0]                  m_axi_arburst,
  output wire                        m_axi_arlock,
  output wire [3:0]                  m_axi_arcache,
  output wire [2:0]                  m_axi_arprot,
  output wire [3:0]                  m_axi_arqos,
  output wire                        m_axi_arvalid,
  input  wire                        m_axi_arready,

  input  wire [AXI_ID_W-1:0]         m_axi_rid,
  input  wire [AXI_DATA_W-1:0]       m_axi_rdata,
  input  wire [1:0]                  m_axi_rresp,
  input  wire                        m_axi_rlast,
  input  wire                        m_axi_rvalid,
  output wire                        m_axi_rready,

  // IN FIFO write side (bus -> core)
  output wire [AXI_DATA_W-1:0]       in_wdata,
  output wire                        in_wvalid,
  input  wire                        in_wready,
  input  wire [$clog2(FIFO_DEPTH):0] in_wfree,

  // OUT FIFO read side (core -> bus, FWFT)
  input  wire [AXI_DATA_W-1:0]       out_rdata,
  input  wire                        out_rvalid,
  output wire                        out_rready,
  input  wire [$clog2(FIFO_DEPTH):0] out_ravail
);

  // ---------------------------------------------------------------------------
  // Local Parameters
  // ---------------------------------------------------------------------------
  localparam int FIFO_CNT_W    = $clog2(FIFO_DEPTH) + 1;
  localparam int RAW_MAX_BURST = (MAX_BURST < FIFO_DEPTH) ? MAX_BURST : FIFO_DEPTH;
  localparam int EFF_MAX_BURST = (RAW_MAX_BURST < 256) ? RAW_MAX_BURST : 256;
  localparam int AX_SIZE_INT   = $clog2(AXI_DATA_W / 8);
  localparam logic [15:0] EFF_MAX_BURST_U16 = EFF_MAX_BURST[15:0];
  localparam logic [8:0]  EFF_MAX_BURST_U9  = EFF_MAX_BURST[8:0];
  // Strict > ensures positive zero-extension widths for both operands
  localparam int CMP_W         = (FIFO_CNT_W > 9) ? (FIFO_CNT_W + 1) : 10;
  localparam logic [2:0] AX_SIZE_VAL = AX_SIZE_INT[2:0];
  localparam logic [1:0] RESP_OKAY   = 2'b00;

  // Read sequencer phases & transaction states
  localparam logic [1:0] RD_IDLE = 2'd0;
  localparam logic [1:0] RD_W    = 2'd1;
  localparam logic [1:0] RD_BIAS = 2'd2;
  localparam logic [1:0] RD_A    = 2'd3;

  localparam logic [1:0] RT_IDLE = 2'd0;
  localparam logic [1:0] RT_PREP = 2'd1;
  localparam logic [1:0] RT_AR   = 2'd2;
  localparam logic [1:0] RT_R    = 2'd3;

  // Write sequencer transaction states
  localparam logic [1:0] WT_IDLE   = 2'd0;
  localparam logic [1:0] WT_PREP   = 2'd1;
  localparam logic [1:0] WT_ACTIVE = 2'd2;
  localparam logic [1:0] WT_B      = 2'd3;

  // ---------------------------------------------------------------------------
  // Pure Combinational Helpers: 4KB-Safe Burst Splitter & Tail WSTRB
  // ---------------------------------------------------------------------------
  // For an 8-byte-aligned address a, (4096 - a[11:0]) >> 3 == 512 - a[11:3].
  // Result is in [1 .. min(rem_words, EFF_MAX_BURST, 512 - addr_word)].
  function automatic logic [8:0] calc_burst_len(
    input logic [8:0]  addr_word,
    input logic [15:0] rem_words
  );
    logic [9:0] words_to_4kb;
    logic [8:0] lim_burst;
    begin
      words_to_4kb   = 10'd512 - {1'b0, addr_word};
      lim_burst      = (rem_words < EFF_MAX_BURST_U16) ? rem_words[8:0] : EFF_MAX_BURST_U9;
      calc_burst_len = ({1'b0, lim_burst} < words_to_4kb) ? lim_burst : words_to_4kb[8:0];
    end
  endfunction

  function automatic logic [7:0] calc_tail_wstrb(input logic [2:0] n_rem);
    case (n_rem)
      3'd0:    calc_tail_wstrb = 8'hFF;
      3'd1:    calc_tail_wstrb = 8'h01;
      3'd2:    calc_tail_wstrb = 8'h03;
      3'd3:    calc_tail_wstrb = 8'h07;
      3'd4:    calc_tail_wstrb = 8'h0F;
      3'd5:    calc_tail_wstrb = 8'h1F;
      3'd6:    calc_tail_wstrb = 8'h3F;
      3'd7:    calc_tail_wstrb = 8'h7F;
      default: calc_tail_wstrb = 8'hFF;
    endcase
  endfunction

  // ---------------------------------------------------------------------------
  // Job Descriptor Snapshot Registers
  // ---------------------------------------------------------------------------
  wire [16:0] start_dim_k_p7  = {1'b0, job_dim_k} + 17'd7;
  wire [16:0] start_dim_n_p7  = {1'b0, job_dim_n} + 17'd7;
  wire [16:0] start_dim_n_p1  = {1'b0, job_dim_n} + 17'd1;
  wire [15:0] start_kt        = {2'd0, start_dim_k_p7[16:3]};
  wire [15:0] start_nt        = {2'd0, start_dim_n_p7[16:3]};
  wire [15:0] start_bias_wds  = start_dim_n_p1[16:1];

  logic [15:0]           job_m_q;
  logic [15:0]           job_kt_q;
  logic [15:0]           job_nt_q;
  logic [15:0]           job_bias_wds_q;
  logic [7:0]            job_tail_wstrb_q;
  logic [AXI_ADDR_W-1:0] job_a_addr_q;
  logic [AXI_ADDR_W-1:0] job_a_stride_q;
  logic [AXI_ADDR_W-1:0] job_w_stride_q;
  logic [AXI_ADDR_W-1:0] job_bias_addr_q;
  logic [AXI_ADDR_W-1:0] job_c_stride_q;

  // ---------------------------------------------------------------------------
  // Read Sequencer (rd_seq) State
  // ---------------------------------------------------------------------------
  logic [1:0]            rd_phase_q;
  logic [1:0]            rd_txn_q;
  logic [AXI_ADDR_W-1:0] rd_row_base_q;
  logic [AXI_ADDR_W-1:0] rd_cur_addr_q;
  logic [15:0]           rd_rows_rem_q;
  logic [15:0]           rd_words_rem_q;
  logic [AXI_ADDR_W-1:0] araddr_q;
  logic [7:0]            arlen_q;
  logic                  arvalid_q;
  logic [8:0]            rd_burst_len_q;
  logic [8:0]            rd_beats_rem_q;
  logic                  dma_rd_done_q;

  wire [8:0]             rd_next_len      = calc_burst_len(rd_cur_addr_q[11:3], rd_words_rem_q);
  wire [8:0]             rd_next_len_m1   = rd_next_len - 9'd1;
  wire [CMP_W-1:0]       in_wfree_ext     = {{(CMP_W - FIFO_CNT_W){1'b0}}, in_wfree};
  wire [CMP_W-1:0]       rd_next_len_ext  = {{(CMP_W - 9){1'b0}}, rd_next_len};
  wire                   rd_credit_ok     = (in_wfree_ext >= rd_next_len_ext);
  wire                   rd_in_r_phase    = (rd_txn_q == RT_R);
  wire                   r_hs             = rd_in_r_phase && m_axi_rvalid && in_wready;
  wire [AXI_ADDR_W-1:0]  rd_burst_bytes   = {{(AXI_ADDR_W - 12){1'b0}}, rd_burst_len_q, 3'b000};
  wire [AXI_ADDR_W-1:0]  rd_next_w_row    = rd_row_base_q + job_w_stride_q;
  wire [AXI_ADDR_W-1:0]  rd_next_a_row    = rd_row_base_q + job_a_stride_q;

  // ---------------------------------------------------------------------------
  // Write Sequencer (wr_seq) State
  // ---------------------------------------------------------------------------
  logic [1:0]            wr_txn_q;
  logic [AXI_ADDR_W-1:0] wr_row_base_q;
  logic [AXI_ADDR_W-1:0] wr_cur_addr_q;
  logic [15:0]           wr_rows_rem_q;
  logic [15:0]           wr_words_rem_q;
  logic [AXI_ADDR_W-1:0] awaddr_q;
  logic [7:0]            awlen_q;
  logic                  awvalid_q;
  logic                  w_active_q;
  logic [8:0]            wr_burst_len_q;
  logic [8:0]            wr_beats_rem_q;
  logic                  wr_is_row_last_q;
  logic                  dma_wr_done_q;

  wire [8:0]             wr_next_len      = calc_burst_len(wr_cur_addr_q[11:3], wr_words_rem_q);
  wire [8:0]             wr_next_len_m1   = wr_next_len - 9'd1;
  wire [CMP_W-1:0]       out_ravail_ext   = {{(CMP_W - FIFO_CNT_W){1'b0}}, out_ravail};
  wire [CMP_W-1:0]       wr_next_len_ext  = {{(CMP_W - 9){1'b0}}, wr_next_len};
  wire                   wr_credit_ok     = (out_ravail_ext >= wr_next_len_ext);
  wire                   w_hs             = w_active_q && out_rvalid && m_axi_wready;
  wire                   w_last_beat      = (wr_beats_rem_q == 9'd1);
  wire                   aw_done_now      = !awvalid_q || m_axi_awready;
  wire                   w_done_now       = !w_active_q || (w_hs && w_last_beat);
  wire                   b_hs             = (wr_txn_q == WT_B) && m_axi_bvalid;
  wire [AXI_ADDR_W-1:0]  wr_burst_bytes   = {{(AXI_ADDR_W - 12){1'b0}}, wr_burst_len_q, 3'b000};
  wire [AXI_ADDR_W-1:0]  wr_next_c_row    = wr_row_base_q + job_c_stride_q;

  // ---------------------------------------------------------------------------
  // Sequential Logic (Read & Write Sequencers)
  // ---------------------------------------------------------------------------
  always_ff @(posedge aclk or negedge bus_rst_n) begin
    if (!bus_rst_n) begin
      job_m_q          <= 16'd0;
      job_kt_q         <= 16'd0;
      job_nt_q         <= 16'd0;
      job_bias_wds_q   <= 16'd0;
      job_tail_wstrb_q <= 8'hFF;
      job_a_addr_q     <= '0;
      job_a_stride_q   <= '0;
      job_w_stride_q   <= '0;
      job_bias_addr_q  <= '0;
      job_c_stride_q   <= '0;

      // Read sequencer reset
      rd_phase_q       <= RD_IDLE;
      rd_txn_q         <= RT_IDLE;
      rd_row_base_q    <= '0;
      rd_cur_addr_q    <= '0;
      rd_rows_rem_q    <= 16'd0;
      rd_words_rem_q   <= 16'd0;
      araddr_q         <= '0;
      arlen_q          <= 8'd0;
      arvalid_q        <= 1'b0;
      rd_burst_len_q   <= 9'd0;
      rd_beats_rem_q   <= 9'd0;
      dma_rd_done_q    <= 1'b0;

      // Write sequencer reset
      wr_txn_q         <= WT_IDLE;
      wr_row_base_q    <= '0;
      wr_cur_addr_q    <= '0;
      wr_rows_rem_q    <= 16'd0;
      wr_words_rem_q   <= 16'd0;
      awaddr_q         <= '0;
      awlen_q          <= 8'd0;
      awvalid_q        <= 1'b0;
      w_active_q       <= 1'b0;
      wr_burst_len_q   <= 9'd0;
      wr_beats_rem_q   <= 9'd0;
      wr_is_row_last_q <= 1'b0;
      dma_wr_done_q    <= 1'b0;
    end else begin
      dma_rd_done_q <= 1'b0;
      dma_wr_done_q <= 1'b0;

      if (job_start) begin
        // Snapshot descriptors for this job
        job_m_q          <= job_dim_m;
        job_kt_q         <= start_kt;
        job_nt_q         <= start_nt;
        job_bias_wds_q   <= start_bias_wds;
        job_tail_wstrb_q <= calc_tail_wstrb(job_dim_n[2:0]);
        job_a_addr_q     <= job_a_addr;
        job_a_stride_q   <= job_a_stride;
        job_w_stride_q   <= job_w_stride;
        job_bias_addr_q  <= job_bias_addr;
        job_c_stride_q   <= job_c_stride;

        // Initialize read sequencer: Phase 1 = W rows (k = 0..K-1)
        rd_phase_q       <= RD_W;
        rd_txn_q         <= RT_PREP;
        rd_row_base_q    <= job_w_addr;
        rd_cur_addr_q    <= job_w_addr;
        rd_rows_rem_q    <= job_dim_k;
        rd_words_rem_q   <= start_nt;
        arvalid_q        <= 1'b0;

        // Initialize write sequencer: C rows (m = 0..M-1)
        wr_txn_q         <= WT_PREP;
        wr_row_base_q    <= job_c_addr;
        wr_cur_addr_q    <= job_c_addr;
        wr_rows_rem_q    <= job_dim_m;
        wr_words_rem_q   <= start_nt;
        awvalid_q        <= 1'b0;
        w_active_q       <= 1'b0;
      end else begin
        // ---------------------------------------------------------------------
        // Read Sequencer (rd_seq)
        // ---------------------------------------------------------------------
        case (rd_txn_q)
          RT_IDLE: begin
            arvalid_q <= 1'b0;
          end

          RT_PREP: begin
            if (rd_credit_ok) begin
              araddr_q       <= rd_cur_addr_q;
              arlen_q        <= rd_next_len_m1[7:0];
              arvalid_q      <= 1'b1;
              rd_burst_len_q <= rd_next_len;
              rd_beats_rem_q <= rd_next_len;
              rd_txn_q       <= RT_AR;
            end
          end

          RT_AR: begin
            if (arvalid_q && m_axi_arready) begin
              arvalid_q <= 1'b0;
              rd_txn_q  <= RT_R;
            end
          end

          RT_R: begin
            if (r_hs) begin
              if (rd_beats_rem_q == 9'd1) begin
                // Burst finished; advance within run, row, or phase
                if (rd_words_rem_q > {7'd0, rd_burst_len_q}) begin
                  rd_cur_addr_q  <= rd_cur_addr_q + rd_burst_bytes;
                  rd_words_rem_q <= rd_words_rem_q - {7'd0, rd_burst_len_q};
                  rd_txn_q       <= RT_PREP;
                end else begin
                  case (rd_phase_q)
                    RD_W: begin
                      if (rd_rows_rem_q == 16'd1) begin
                        // Finished all K weight rows -> transition to Bias
                        rd_phase_q     <= RD_BIAS;
                        rd_cur_addr_q  <= job_bias_addr_q;
                        rd_words_rem_q <= job_bias_wds_q;
                        rd_txn_q       <= RT_PREP;
                      end else begin
                        rd_rows_rem_q  <= rd_rows_rem_q - 16'd1;
                        rd_row_base_q  <= rd_next_w_row;
                        rd_cur_addr_q  <= rd_next_w_row;
                        rd_words_rem_q <= job_nt_q;
                        rd_txn_q       <= RT_PREP;
                      end
                    end

                    RD_BIAS: begin
                      // Finished Bias -> transition to A rows (m = 0..M-1)
                      rd_phase_q     <= RD_A;
                      rd_row_base_q  <= job_a_addr_q;
                      rd_cur_addr_q  <= job_a_addr_q;
                      rd_rows_rem_q  <= job_m_q;
                      rd_words_rem_q <= job_kt_q;
                      rd_txn_q       <= RT_PREP;
                    end

                    RD_A: begin
                      if (rd_rows_rem_q == 16'd1) begin
                        // Finished all M activation rows -> read complete
                        rd_phase_q    <= RD_IDLE;
                        rd_txn_q      <= RT_IDLE;
                        dma_rd_done_q <= 1'b1;
                      end else begin
                        rd_rows_rem_q  <= rd_rows_rem_q - 16'd1;
                        rd_row_base_q  <= rd_next_a_row;
                        rd_cur_addr_q  <= rd_next_a_row;
                        rd_words_rem_q <= job_kt_q;
                        rd_txn_q       <= RT_PREP;
                      end
                    end

                    default: begin
                      rd_phase_q <= RD_IDLE;
                      rd_txn_q   <= RT_IDLE;
                    end
                  endcase
                end
              end else begin
                rd_beats_rem_q <= rd_beats_rem_q - 9'd1;
              end
            end
          end

          default: begin
            rd_phase_q <= RD_IDLE;
            rd_txn_q   <= RT_IDLE;
            arvalid_q  <= 1'b0;
          end
        endcase

        // ---------------------------------------------------------------------
        // Write Sequencer (wr_seq)
        // ---------------------------------------------------------------------
        case (wr_txn_q)
          WT_IDLE: begin
            awvalid_q  <= 1'b0;
            w_active_q <= 1'b0;
          end

          WT_PREP: begin
            if (wr_credit_ok) begin
              awaddr_q         <= wr_cur_addr_q;
              awlen_q          <= wr_next_len_m1[7:0];
              awvalid_q        <= 1'b1;
              w_active_q       <= 1'b1;
              wr_burst_len_q   <= wr_next_len;
              wr_beats_rem_q   <= wr_next_len;
              wr_is_row_last_q <= (wr_words_rem_q == {7'd0, wr_next_len});
              wr_txn_q         <= WT_ACTIVE;
            end
          end

          WT_ACTIVE: begin
            // AW and W progress completely independently (AXI4 compliant)
            if (awvalid_q && m_axi_awready) begin
              awvalid_q <= 1'b0;
            end

            if (w_hs) begin
              if (w_last_beat) begin
                w_active_q <= 1'b0;
              end else begin
                wr_beats_rem_q <= wr_beats_rem_q - 9'd1;
              end
            end

            // Move to B wait once both AW handshake and WLAST handshake finish
            if (aw_done_now && w_done_now) begin
              wr_txn_q <= WT_B;
            end
          end

          WT_B: begin
            if (b_hs) begin
              if (wr_words_rem_q > {7'd0, wr_burst_len_q}) begin
                wr_cur_addr_q  <= wr_cur_addr_q + wr_burst_bytes;
                wr_words_rem_q <= wr_words_rem_q - {7'd0, wr_burst_len_q};
                wr_txn_q       <= WT_PREP;
              end else if (wr_rows_rem_q == 16'd1) begin
                // All M output rows written and acknowledged
                wr_txn_q      <= WT_IDLE;
                dma_wr_done_q <= 1'b1;
              end else begin
                wr_rows_rem_q  <= wr_rows_rem_q - 16'd1;
                wr_row_base_q  <= wr_next_c_row;
                wr_cur_addr_q  <= wr_next_c_row;
                wr_words_rem_q <= job_nt_q;
                wr_txn_q       <= WT_PREP;
              end
            end
          end

          default: begin
            wr_txn_q   <= WT_IDLE;
            awvalid_q  <= 1'b0;
            w_active_q <= 1'b0;
          end
        endcase
      end
    end
  end

  // ---------------------------------------------------------------------------
  // AXI4 Master Output Assignments
  // ---------------------------------------------------------------------------
  // Fixed AXI4 master attributes
  assign m_axi_awid    = {AXI_ID_W{1'b0}};
  assign m_axi_awaddr  = awaddr_q;
  assign m_axi_awlen   = awlen_q;
  assign m_axi_awsize  = AX_SIZE_VAL;
  assign m_axi_awburst = 2'b01; // INCR
  assign m_axi_awlock  = 1'b0;
  assign m_axi_awcache = 4'b0011;
  assign m_axi_awprot  = 3'b000;
  assign m_axi_awqos   = 4'b0000;
  assign m_axi_awvalid = awvalid_q;

  assign m_axi_wdata   = out_rdata;
  assign m_axi_wstrb   = (wr_is_row_last_q && w_last_beat) ? job_tail_wstrb_q : {(AXI_DATA_W/8){1'b1}};
  assign m_axi_wlast   = w_last_beat;
  assign m_axi_wvalid  = w_active_q && out_rvalid;

  assign m_axi_bready  = (wr_txn_q == WT_B);

  assign m_axi_arid    = {AXI_ID_W{1'b0}};
  assign m_axi_araddr  = araddr_q;
  assign m_axi_arlen   = arlen_q;
  assign m_axi_arsize  = AX_SIZE_VAL;
  assign m_axi_arburst = 2'b01; // INCR
  assign m_axi_arlock  = 1'b0;
  assign m_axi_arcache = 4'b0011;
  assign m_axi_arprot  = 3'b000;
  assign m_axi_arqos   = 4'b0000;
  assign m_axi_arvalid = arvalid_q;

  // RREADY does not depend on RVALID; IN FIFO wvalid does not depend on wready
  assign m_axi_rready  = rd_in_r_phase && in_wready;
  assign in_wdata      = m_axi_rdata;
  assign in_wvalid     = rd_in_r_phase && m_axi_rvalid;

  // OUT FIFO rready does not depend on out_rvalid
  assign out_rready    = w_active_q && m_axi_wready;

  // ---------------------------------------------------------------------------
  // CSR Status / Beat / Error Outputs
  // ---------------------------------------------------------------------------
  assign dma_rd_done      = dma_rd_done_q;
  assign dma_wr_done      = dma_wr_done_q;
  assign dma_rd_beat      = r_hs;
  assign dma_wr_beat      = w_hs;
  assign dma_rd_err_valid = r_hs && (m_axi_rresp != RESP_OKAY);
  assign dma_rd_err_resp  = m_axi_rresp;
  assign dma_rd_err_addr  = araddr_q;
  assign dma_wr_err_valid = b_hs && (m_axi_bresp != RESP_OKAY);
  assign dma_wr_err_resp  = m_axi_bresp;
  assign dma_wr_err_addr  = awaddr_q;

  // Consume intentionally unused input bits cleanly for lint
  wire _unused_ok = &{1'b0, m_axi_bid, m_axi_rid, m_axi_rlast,
                      start_dim_k_p7[2:0], start_dim_n_p7[2:0], start_dim_n_p1[0],
                      rd_next_len_m1[8], wr_next_len_m1[8]};

`ifdef FORMAL
  // Universal proof of calc_burst_len over all 512 page offsets and all rem_words >= 1
  (* anyconst *) wire [8:0]  f_any_addr_word;
  (* anyconst *) wire [15:0] f_any_rem_words;
  wire [8:0]                 f_any_len = calc_burst_len(f_any_addr_word, f_any_rem_words);
  wire [12:0]                f_any_end = {1'b0, f_any_addr_word, 3'b000} +
                                         {1'b0, f_any_len, 3'b000};

  always @(*) begin
    if (f_any_rem_words >= 16'd1) begin
      assert (f_any_len >= 9'd1);
      assert (f_any_len <= EFF_MAX_BURST_U9);
      assert ({7'd0, f_any_len} <= f_any_rem_words);
      assert (f_any_end <= 13'd4096);
      assert (({7'd0, f_any_len} == f_any_rem_words) ||
              (f_any_len == EFF_MAX_BURST_U9) ||
              (f_any_end == 13'd4096));
    end
  end

  // Internal FIFO credit contract and AW/W independence cover
  always @(posedge aclk) begin
    if (bus_rst_n) begin
      if (job_start) begin
        assume ((rd_txn_q == RT_IDLE) && (wr_txn_q == WT_IDLE));
      end
      if (w_active_q) begin
        assume (out_rvalid);
      end
      if (rd_txn_q == RT_R) begin
        assume (in_wready);
      end

      // Cover: W finishes BEFORE AW handshake (proves independent AW/W driving)
      cover (m_axi_awvalid && !m_axi_awready && !w_active_q && (wr_txn_q == WT_ACTIVE));
      // Cover: AW finishes BEFORE W handshake
      cover (!m_axi_awvalid && m_axi_wvalid && (wr_txn_q == WT_ACTIVE));
    end
  end
`endif

endmodule

`default_nettype wire
