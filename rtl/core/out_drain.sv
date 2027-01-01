`default_nettype none

// =============================================================================
// Output Buffer Drain Engine (out_drain)
//   Reads completed M-blocks sequentially from u_out halves (h = 0, 1, 0, ...)
//   in row-major (r outer, nt inner) order through a skid FIFO onto the OUT
//   FIFO stream (out_valid / out_ready / out_data).
//   - Single-port u_out arbitration: issues rd_req when space is reserved in
//     the skid FIFO; arbiter in tpu_core grants rd_gnt whenever PPU is not
//     writing u_out. Zero combinational path from out_ready to SRAM ports.
//   - Asserts all_done ONLY after the last C word has been accepted
//     (out_valid && out_ready) into the OUT FIFO.
// =============================================================================
module out_drain #(
  parameter int ACC_ROWS   = 16,
  parameter int BUF_DEPTH  = 512,
  parameter int DATA_W     = 64,
  parameter int SKID_DEPTH = 4
) (
  input  wire                         clk,
  input  wire                         rst_n,
  // Job configuration handshake
  input  wire                         job_start,
  input  wire [15:0]                  cfg_dim_m,
  input  wire [15:0]                  cfg_dim_n,
  // Ping-pong Out buffer half status
  input  wire [1:0]                   out_full,
  output wire                         out_consume_done_en,
  output wire                         out_consume_done_sel,
  // Arbitrated read port to u_out SRAM
  output wire                         rd_req,
  input  wire                         rd_gnt,
  output wire [$clog2(BUF_DEPTH)-1:0] rd_addr,
  input  wire [DATA_W-1:0]            rd_rdata,
  // OUT FIFO write interface
  output wire [DATA_W-1:0]            out_data,
  output wire                         out_valid,
  input  wire                         out_ready,
  // High once every C word of the job has been accepted on out_valid && out_ready
  output wire                         all_done
);

  localparam int ADDR_W     = $clog2(BUF_DEPTH);
  localparam int HALF_DEPTH = BUF_DEPTH / 2;
  localparam int ROW_W      = $clog2(ACC_ROWS) + 1;
  localparam int SKID_PTR_W = $clog2(SKID_DEPTH);
  localparam int SKID_CNT_W = $clog2(SKID_DEPTH) + 1;

  localparam logic [15:0]           ACC_ROWS_U16  = ACC_ROWS[15:0];
  localparam logic [ROW_W-1:0]      ACC_ROWS_ROW  = ACC_ROWS[ROW_W-1:0];
  localparam logic [ADDR_W-1:0]     HALF_DEPTH_A  = HALF_DEPTH[ADDR_W-1:0];
  localparam logic [SKID_CNT_W-1:0] SKID_DEPTH_C  = SKID_DEPTH[SKID_CNT_W-1:0];

  typedef enum logic [1:0] {
    OD_IDLE  = 2'd0,
    OD_RUN   = 2'd1,
    OD_FLUSH = 2'd2,
    OD_DONE  = 2'd3
  } od_state_t;

  od_state_t state_q;

  logic [15:0]       rem_m_q;
  logic [ROW_W-1:0]  cur_rows_q;
  logic [13:0]       nt_q;
  logic              h_cons_q;

  logic [ROW_W-1:0]  r_cnt_q;
  logic [13:0]       nt_cnt_q;
  logic [ADDR_W-1:0] offset_q;
  logic              issued_block_done_q;

  logic              rd_inflight_q;
  logic              rd_inflight_last_q;

  // Skid buffer FIFO (registered output, zero comb path from out_ready to SRAM)
  logic [DATA_W-1:0]     skid_mem [0:SKID_DEPTH-1];
  logic [SKID_PTR_W-1:0] skid_wr_ptr_q;
  logic [SKID_PTR_W-1:0] skid_rd_ptr_q;
  logic [SKID_CNT_W-1:0] skid_cnt_q;

  wire [13:0] cfg_nt = 14'(({1'b0, cfg_dim_n} + 17'd7) >> 3);

  wire [SKID_CNT_W-1:0] reserved_slots =
      skid_cnt_q + {{(SKID_CNT_W-1){1'b0}}, rd_inflight_q};

  wire is_last_of_block =
      (r_cnt_q == (cur_rows_q - {{(ROW_W-1){1'b0}}, 1'b1})) &&
      (nt_cnt_q == (nt_q - 14'd1));

  wire [15:0] cur_rows_u16 = {{(16-ROW_W){1'b0}}, cur_rows_q};
  wire [15:0] rem_m_next   = rem_m_q - cur_rows_u16;

  wire skid_push = rd_inflight_q;
  wire skid_pop  = (skid_cnt_q != '0) && out_ready;

  // Outputs
  assign rd_req = (state_q == OD_RUN) &&
                  out_full[h_cons_q] &&
                  !issued_block_done_q &&
                  (reserved_slots < SKID_DEPTH_C);

  assign rd_addr = h_cons_q ? (offset_q + HALF_DEPTH_A) : offset_q;

  // Release Out[h_cons_q] as soon as its final SRAM word is captured into skid_mem
  assign out_consume_done_en  = rd_inflight_q && rd_inflight_last_q;
  assign out_consume_done_sel = h_cons_q;

  assign out_valid = (skid_cnt_q != '0);
  assign out_data  = skid_mem[skid_rd_ptr_q];
  assign all_done  = (state_q == OD_DONE);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state_q             <= OD_IDLE;
      rem_m_q             <= 16'd0;
      cur_rows_q          <= '0;
      nt_q                <= 14'd0;
      h_cons_q            <= 1'b0;
      r_cnt_q             <= '0;
      nt_cnt_q            <= 14'd0;
      offset_q            <= '0;
      issued_block_done_q <= 1'b0;
      rd_inflight_q       <= 1'b0;
      rd_inflight_last_q  <= 1'b0;
      skid_wr_ptr_q       <= '0;
      skid_rd_ptr_q       <= '0;
      skid_cnt_q          <= '0;
      for (int i = 0; i < SKID_DEPTH; i = i + 1) begin
        skid_mem[i] <= '0;
      end
    end else begin
      if (job_start) begin
        state_q             <= OD_RUN;
        rem_m_q             <= cfg_dim_m;
        cur_rows_q          <= (cfg_dim_m > ACC_ROWS_U16) ? ACC_ROWS_ROW : cfg_dim_m[ROW_W-1:0];
        nt_q                <= cfg_nt;
        h_cons_q            <= 1'b0;
        r_cnt_q             <= '0;
        nt_cnt_q            <= 14'd0;
        offset_q            <= '0;
        issued_block_done_q <= 1'b0;
        rd_inflight_q       <= 1'b0;
        rd_inflight_last_q  <= 1'b0;
        skid_wr_ptr_q       <= '0;
        skid_rd_ptr_q       <= '0;
        skid_cnt_q          <= '0;
      end else begin
        // Skid FIFO push / pop
        if (skid_push) begin
          skid_mem[skid_wr_ptr_q] <= rd_rdata;
          skid_wr_ptr_q           <= skid_wr_ptr_q + {{(SKID_PTR_W-1){1'b0}}, 1'b1};
        end
        if (skid_pop) begin
          skid_rd_ptr_q <= skid_rd_ptr_q + {{(SKID_PTR_W-1){1'b0}}, 1'b1};
        end
        if (skid_push && !skid_pop) begin
          skid_cnt_q <= skid_cnt_q + {{(SKID_CNT_W-1){1'b0}}, 1'b1};
        end else if (!skid_push && skid_pop) begin
          skid_cnt_q <= skid_cnt_q - {{(SKID_CNT_W-1){1'b0}}, 1'b1};
        end

        // Default: no read in flight on next cycle unless rd_gnt asserted now
        rd_inflight_q      <= rd_gnt;
        rd_inflight_last_q <= rd_gnt && is_last_of_block;

        unique case (state_q)
          OD_IDLE: begin
            // Wait for job_start
          end

          OD_RUN: begin
            if (rd_gnt) begin
              if (is_last_of_block) begin
                issued_block_done_q <= 1'b1;
              end else begin
                offset_q <= offset_q + {{(ADDR_W-1){1'b0}}, 1'b1};
                if (nt_cnt_q == (nt_q - 14'd1)) begin
                  nt_cnt_q <= 14'd0;
                  r_cnt_q  <= r_cnt_q + {{(ROW_W-1){1'b0}}, 1'b1};
                end else begin
                  nt_cnt_q <= nt_cnt_q + 14'd1;
                end
              end
            end

            // Block read completion (final word of h_cons_q captured into skid_mem)
            if (rd_inflight_q && rd_inflight_last_q) begin
              h_cons_q            <= ~h_cons_q;
              r_cnt_q             <= '0;
              nt_cnt_q            <= 14'd0;
              offset_q            <= '0;
              issued_block_done_q <= 1'b0;
              if (rem_m_next == 16'd0) begin
                state_q <= OD_FLUSH;
              end else begin
                rem_m_q    <= rem_m_next;
                cur_rows_q <= (rem_m_next > ACC_ROWS_U16) ? ACC_ROWS_ROW : rem_m_next[ROW_W-1:0];
              end
            end
          end

          OD_FLUSH: begin
            // Wait until the last word in skid_mem has been accepted on out_valid && out_ready
            if ((skid_cnt_q == {{(SKID_CNT_W-1){1'b0}}, 1'b1}) && out_ready) begin
              state_q <= OD_DONE;
            end
          end

          OD_DONE: begin
            // Hold all_done high until next job_start
          end

          default: state_q <= OD_IDLE;
        endcase
      end
    end
  end

endmodule

`default_nettype wire
