`default_nettype none

// =============================================================================
// Compute Core Top-Level (tpu_core) — core_clk domain only
//   Instantiates the 4 logical single-port SRAM buffers with exact normative
//   instance names required by M5 SDC / floorplan scripts:
//     u_act0, u_act1, u_wgt, u_out  (sram_sp #(.DEPTH(BUF_DEPTH), .WIDTH(64)))
//   Connects buf_fill, tpu_ctrl, systolic_array, acc_buf, ppu, and out_drain.
// =============================================================================
module tpu_core #(
  parameter int ACC_ROWS  = 16,
  parameter int BUF_DEPTH = 512
) (
  input  wire        core_clk,
  input  wire        core_rst_n,
  input  wire        cfg_valid,
  input  wire [95:0] cfg_data,
  output wire        done_valid,
  input  wire        done_ready,
  output wire [95:0] done_data,
  input  wire [63:0] in_data,
  input  wire        in_valid,
  output wire        in_ready,
  output wire [63:0] out_data,
  output wire        out_valid,
  input  wire        out_ready,
  output wire        core_busy
);

  import tpu_pkg::*;

  localparam int ADDR_W     = $clog2(BUF_DEPTH);
  localparam int ROW_IDX_W  = $clog2(ACC_ROWS);
  localparam int NVAL_W     = $clog2(ARRAY_DIM) + 1;
  localparam int WROW_W     = $clog2(ARRAY_DIM);

  // Packed sideband metadata widths
  //   Array meta: {row_idx, kt_first, kt_last, out_addr, n_valid, last_row}
  //   PPU meta:   {out_addr, n_valid, last_row}
  localparam int PPU_META_W = ADDR_W + NVAL_W + 1;
  localparam int ARR_META_W = ROW_IDX_W + 2 + PPU_META_W;

  // ---------------------------------------------------------------------------
  // Ping-pong buffer full flags (act_full[1:0], out_full[1:0])
  // ---------------------------------------------------------------------------
  logic [1:0] act_full_q;
  logic [1:0] out_full_q;

  wire job_start;
  wire act_fill_done_en,    act_fill_done_sel;
  wire act_consume_done_en, act_consume_done_sel;
  wire out_fill_done_en,    out_fill_done_sel;
  wire out_consume_done_en, out_consume_done_sel;

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      act_full_q <= 2'b00;
      out_full_q <= 2'b00;
    end else if (job_start) begin
      act_full_q <= 2'b00;
      out_full_q <= 2'b00;
    end else begin
      if (act_fill_done_en) begin
        act_full_q[act_fill_done_sel] <= 1'b1;
      end
      if (act_consume_done_en) begin
        act_full_q[act_consume_done_sel] <= 1'b0;
      end
      if (out_fill_done_en) begin
        out_full_q[out_fill_done_sel] <= 1'b1;
      end
      if (out_consume_done_en) begin
        out_full_q[out_consume_done_sel] <= 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Internal interconnect wires
  // ---------------------------------------------------------------------------
  wire [15:0] cfg_dim_m_raw, cfg_dim_n_raw, cfg_dim_k_raw;
  wire        cfg_pingpong_raw;
  wire [30:0] rq_mult;
  wire [5:0]  rq_shift;
  wire signed [7:0] rq_zp;
  wire        relu_en;
  wire        pingpong_en;
  wire        cg_disable;
  wire        wgt_ready;
  wire        drain_all_done;

  // buf_fill SRAM write interfaces
  wire              fill_wgt_cs,  fill_wgt_we;
  wire [ADDR_W-1:0] fill_wgt_addr;
  wire [63:0]       fill_wgt_wdata;

  wire              fill_act0_cs, fill_act0_we;
  wire [ADDR_W-1:0] fill_act0_addr;
  wire [63:0]       fill_act0_wdata;

  wire              fill_act1_cs, fill_act1_we;
  wire [ADDR_W-1:0] fill_act1_addr;
  wire [63:0]       fill_act1_wdata;

  // tpu_ctrl SRAM read interfaces
  wire              ctrl_wgt_cs;
  wire [ADDR_W-1:0] ctrl_wgt_addr;
  wire              ctrl_act0_cs;
  wire [ADDR_W-1:0] ctrl_act0_addr;
  wire              ctrl_act1_cs;
  wire [ADDR_W-1:0] ctrl_act1_addr;
  wire              act_rd_sel_d1;

  // Logical SRAM port signals
  wire              u_act0_cs, u_act0_we;
  wire [ADDR_W-1:0] u_act0_addr;
  wire [63:0]       u_act0_wdata, u_act0_rdata;

  wire              u_act1_cs, u_act1_we;
  wire [ADDR_W-1:0] u_act1_addr;
  wire [63:0]       u_act1_wdata, u_act1_rdata;

  wire              u_wgt_cs, u_wgt_we;
  wire [ADDR_W-1:0] u_wgt_addr;
  wire [63:0]       u_wgt_wdata, u_wgt_rdata;

  wire              u_out_cs, u_out_we;
  wire [ADDR_W-1:0] u_out_addr;
  wire [63:0]       u_out_wdata, u_out_rdata;

  // Systolic array, accumulator, PPU, and drain interconnect
  wire                           array_busy;
  wire [NVAL_W-1:0]              n_valid;
  wire                           wl_en;
  wire [WROW_W-1:0]              wl_row;
  wire [63:0]                    wl_data;

  wire                           arr_in_valid;
  wire [ROW_IDX_W-1:0]           arr_in_row_idx;
  wire                           arr_in_kt_first;
  wire                           arr_in_kt_last;
  wire                           arr_in_last_row;
  wire [ADDR_W-1:0]              arr_in_out_addr;
  wire [NVAL_W-1:0]              arr_in_n_valid;
  wire [ARR_META_W-1:0]          arr_in_meta;
  wire [63:0]                    arr_in_act;

  wire                           arr_out_valid;
  wire [ARR_META_W-1:0]          arr_out_meta;
  wire [ARRAY_DIM*PSUM_W-1:0]    arr_out_psum;
  wire [ROW_IDX_W-1:0]           arr_out_row_idx;
  wire                           arr_out_kt_first;
  wire                           arr_out_kt_last;
  wire [PPU_META_W-1:0]          arr_out_ppu_meta;
  wire                           arr_out_last_row;

  wire [ARRAY_DIM*ACC_W-1:0]     tile_bias;

  wire                           acc_out_valid;
  wire [PPU_META_W-1:0]          acc_out_meta;
  wire [ARRAY_DIM*ACC_W-1:0]     acc_out_acc;
  wire [ADDR_W-1:0]              acc_out_addr;
  wire [NVAL_W-1:0]              acc_out_n_valid;
  wire                           acc_out_last;

  wire                           ppu_out_valid;
  wire [ADDR_W-1:0]              ppu_out_addr;
  wire                           ppu_out_last;
  wire [63:0]                    ppu_out_data;

  wire                           drain_rd_req;
  wire                           drain_rd_gnt;
  wire [ADDR_W-1:0]              drain_rd_addr;

  // Pack / unpack sideband metadata
  assign arr_in_meta = {
    arr_in_row_idx,
    arr_in_kt_first,
    arr_in_kt_last,
    arr_in_out_addr,
    arr_in_n_valid,
    arr_in_last_row
  };

  assign {
    arr_out_row_idx,
    arr_out_kt_first,
    arr_out_kt_last,
    arr_out_ppu_meta
  } = arr_out_meta;

  assign arr_out_last_row = arr_out_ppu_meta[0];

  assign {
    acc_out_addr,
    acc_out_n_valid,
    acc_out_last
  } = acc_out_meta;

  assign arr_in_act = act_rd_sel_d1 ? u_act1_rdata : u_act0_rdata;

  // ---------------------------------------------------------------------------
  // Single-port SRAM muxing / arbitration
  //   - u_act0, u_act1, u_wgt: mutually exclusive by construction (ping-pong
  //     full flags and wgt_ready handshake)
  //   - u_out: PPU write has strict priority; out_drain reads on idle cycles
  // ---------------------------------------------------------------------------
  assign u_act0_cs    = fill_act0_cs || ctrl_act0_cs;
  assign u_act0_we    = fill_act0_we;
  assign u_act0_addr  = fill_act0_cs ? fill_act0_addr : ctrl_act0_addr;
  assign u_act0_wdata = fill_act0_wdata;

  assign u_act1_cs    = fill_act1_cs || ctrl_act1_cs;
  assign u_act1_we    = fill_act1_we;
  assign u_act1_addr  = fill_act1_cs ? fill_act1_addr : ctrl_act1_addr;
  assign u_act1_wdata = fill_act1_wdata;

  assign u_wgt_cs     = fill_wgt_cs || ctrl_wgt_cs;
  assign u_wgt_we     = fill_wgt_we;
  assign u_wgt_addr   = fill_wgt_cs ? fill_wgt_addr : ctrl_wgt_addr;
  assign u_wgt_wdata  = fill_wgt_wdata;

  assign drain_rd_gnt = drain_rd_req && !ppu_out_valid;
  assign u_out_cs     = ppu_out_valid || drain_rd_gnt;
  assign u_out_we     = ppu_out_valid;
  assign u_out_addr   = ppu_out_valid ? ppu_out_addr : drain_rd_addr;
  assign u_out_wdata  = ppu_out_data;

  // ---------------------------------------------------------------------------
  // 4 Logical Single-Port SRAM Buffers (exact names for M5 SDC/floorplan)
  // ---------------------------------------------------------------------------
  sram_sp #(
    .DEPTH (BUF_DEPTH),
    .WIDTH (DATA_W)
  ) u_act0 (
    .clk   (core_clk),
    .cs    (u_act0_cs),
    .we    (u_act0_we),
    .addr  (u_act0_addr),
    .wdata (u_act0_wdata),
    .rdata (u_act0_rdata)
  );

  sram_sp #(
    .DEPTH (BUF_DEPTH),
    .WIDTH (DATA_W)
  ) u_act1 (
    .clk   (core_clk),
    .cs    (u_act1_cs),
    .we    (u_act1_we),
    .addr  (u_act1_addr),
    .wdata (u_act1_wdata),
    .rdata (u_act1_rdata)
  );

  sram_sp #(
    .DEPTH (BUF_DEPTH),
    .WIDTH (DATA_W)
  ) u_wgt (
    .clk   (core_clk),
    .cs    (u_wgt_cs),
    .we    (u_wgt_we),
    .addr  (u_wgt_addr),
    .wdata (u_wgt_wdata),
    .rdata (u_wgt_rdata)
  );

  sram_sp #(
    .DEPTH (BUF_DEPTH),
    .WIDTH (DATA_W)
  ) u_out (
    .clk   (core_clk),
    .cs    (u_out_cs),
    .we    (u_out_we),
    .addr  (u_out_addr),
    .wdata (u_out_wdata),
    .rdata (u_out_rdata)
  );

  // ---------------------------------------------------------------------------
  // Sub-block instantiations
  // ---------------------------------------------------------------------------
  tpu_ctrl #(
    .ACC_ROWS  (ACC_ROWS),
    .BUF_DEPTH (BUF_DEPTH),
    .ARRAY_DIM (ARRAY_DIM),
    .DATA_W    (DATA_W),
    .ACC_W     (ACC_W)
  ) u_ctrl (
    .clk                  (core_clk),
    .rst_n                (core_rst_n),
    .cfg_valid            (cfg_valid),
    .cfg_data             (cfg_data),
    .done_valid           (done_valid),
    .done_ready           (done_ready),
    .done_data            (done_data),
    .core_busy            (core_busy),
    .job_start            (job_start),
    .cfg_dim_m_raw        (cfg_dim_m_raw),
    .cfg_dim_n_raw        (cfg_dim_n_raw),
    .cfg_dim_k_raw        (cfg_dim_k_raw),
    .cfg_pingpong_raw     (cfg_pingpong_raw),
    .rq_mult              (rq_mult),
    .rq_shift             (rq_shift),
    .rq_zp                (rq_zp),
    .relu_en              (relu_en),
    .pingpong_en          (pingpong_en),
    .cg_disable           (cg_disable),
    .wgt_ready            (wgt_ready),
    .act_full             (act_full_q),
    .out_full             (out_full_q),
    .drain_all_done       (drain_all_done),
    .act_consume_done_en  (act_consume_done_en),
    .act_consume_done_sel (act_consume_done_sel),
    .out_fill_done_en     (out_fill_done_en),
    .out_fill_done_sel    (out_fill_done_sel),
    .wgt_rd_cs            (ctrl_wgt_cs),
    .wgt_rd_addr          (ctrl_wgt_addr),
    .wgt_rd_rdata         (u_wgt_rdata),
    .act0_rd_cs           (ctrl_act0_cs),
    .act0_rd_addr         (ctrl_act0_addr),
    .act1_rd_cs           (ctrl_act1_cs),
    .act1_rd_addr         (ctrl_act1_addr),
    .act_rd_sel_d1        (act_rd_sel_d1),
    .array_busy           (array_busy),
    .n_valid              (n_valid),
    .wl_en                (wl_en),
    .wl_row               (wl_row),
    .wl_data              (wl_data),
    .arr_in_valid         (arr_in_valid),
    .arr_in_row_idx       (arr_in_row_idx),
    .arr_in_kt_first      (arr_in_kt_first),
    .arr_in_kt_last       (arr_in_kt_last),
    .arr_in_last_row      (arr_in_last_row),
    .arr_in_out_addr      (arr_in_out_addr),
    .arr_in_n_valid       (arr_in_n_valid),
    .tile_bias            (tile_bias),
    .arr_out_valid        (arr_out_valid),
    .arr_out_last_row     (arr_out_last_row),
    .ppu_out_valid        (ppu_out_valid),
    .ppu_out_last         (ppu_out_last)
  );

  buf_fill #(
    .ACC_ROWS  (ACC_ROWS),
    .BUF_DEPTH (BUF_DEPTH),
    .DATA_W    (DATA_W)
  ) u_buf_fill (
    .clk               (core_clk),
    .rst_n             (core_rst_n),
    .job_start         (job_start),
    .cfg_dim_m         (cfg_dim_m_raw),
    .cfg_dim_n         (cfg_dim_n_raw),
    .cfg_dim_k         (cfg_dim_k_raw),
    .cfg_pingpong_en   (cfg_pingpong_raw),
    .in_data           (in_data),
    .in_valid          (in_valid),
    .in_ready          (in_ready),
    .act_full          (act_full_q),
    .wgt_ready         (wgt_ready),
    .act_fill_done_en  (act_fill_done_en),
    .act_fill_done_sel (act_fill_done_sel),
    .wgt_cs            (fill_wgt_cs),
    .wgt_we            (fill_wgt_we),
    .wgt_addr          (fill_wgt_addr),
    .wgt_wdata         (fill_wgt_wdata),
    .act0_cs           (fill_act0_cs),
    .act0_we           (fill_act0_we),
    .act0_addr         (fill_act0_addr),
    .act0_wdata        (fill_act0_wdata),
    .act1_cs           (fill_act1_cs),
    .act1_we           (fill_act1_we),
    .act1_addr         (fill_act1_addr),
    .act1_wdata        (fill_act1_wdata)
  );

  systolic_array #(
    .ARRAY_DIM (ARRAY_DIM),
    .ELEM_W    (ELEM_W),
    .PSUM_W    (PSUM_W),
    .META_W    (ARR_META_W)
  ) u_array (
    .clk        (core_clk),
    .rst_n      (core_rst_n),
    .array_busy (array_busy),
    .n_valid    (n_valid),
    .cg_disable (cg_disable),
    .wl_en      (wl_en),
    .wl_row     (wl_row),
    .wl_data    (wl_data),
    .in_valid   (arr_in_valid),
    .in_meta    (arr_in_meta),
    .a_in       (arr_in_act),
    .out_valid  (arr_out_valid),
    .out_meta   (arr_out_meta),
    .p_out      (arr_out_psum)
  );

  acc_buf #(
    .ACC_ROWS  (ACC_ROWS),
    .ARRAY_DIM (ARRAY_DIM),
    .PSUM_W    (PSUM_W),
    .ACC_W     (ACC_W),
    .META_W    (PPU_META_W)
  ) u_acc (
    .clk         (core_clk),
    .rst_n       (core_rst_n),
    .cg_disable  (cg_disable),
    .in_valid    (arr_out_valid),
    .in_row_idx  (arr_out_row_idx),
    .in_kt_first (arr_out_kt_first),
    .in_kt_last  (arr_out_kt_last),
    .in_meta     (arr_out_ppu_meta),
    .in_psum     (arr_out_psum),
    .bias        (tile_bias),
    .out_valid   (acc_out_valid),
    .out_meta    (acc_out_meta),
    .out_acc     (acc_out_acc)
  );

  ppu #(
    .ARRAY_DIM  (ARRAY_DIM),
    .ACC_W      (ACC_W),
    .ELEM_W     (ELEM_W),
    .OUT_ADDR_W (ADDR_W)
  ) u_ppu (
    .clk         (core_clk),
    .rst_n       (core_rst_n),
    .cg_disable  (cg_disable),
    .rq_mult     (rq_mult),
    .rq_shift    (rq_shift),
    .rq_zp       (rq_zp),
    .relu_en     (relu_en),
    .in_valid    (acc_out_valid),
    .in_out_addr (acc_out_addr),
    .in_n_valid  (acc_out_n_valid),
    .in_last     (acc_out_last),
    .in_acc      (acc_out_acc),
    .out_valid   (ppu_out_valid),
    .out_addr    (ppu_out_addr),
    .out_last    (ppu_out_last),
    .out_data    (ppu_out_data)
  );

  out_drain #(
    .ACC_ROWS  (ACC_ROWS),
    .BUF_DEPTH (BUF_DEPTH),
    .DATA_W    (DATA_W)
  ) u_out_drain (
    .clk                  (core_clk),
    .rst_n                (core_rst_n),
    .job_start            (job_start),
    .cfg_dim_m            (cfg_dim_m_raw),
    .cfg_dim_n            (cfg_dim_n_raw),
    .out_full             (out_full_q),
    .out_consume_done_en  (out_consume_done_en),
    .out_consume_done_sel (out_consume_done_sel),
    .rd_req               (drain_rd_req),
    .rd_gnt               (drain_rd_gnt),
    .rd_addr              (drain_rd_addr),
    .rd_rdata             (u_out_rdata),
    .out_data             (out_data),
    .out_valid            (out_valid),
    .out_ready            (out_ready),
    .all_done             (drain_all_done)
  );

  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_pingpong_en = pingpong_en;
  /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
