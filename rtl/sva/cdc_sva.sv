// =============================================================================
// cdc_sva.sv — Concurrent SVA checkers and binds for M2 CDC/RDC primitives
//
// Guarded with `ifndef SYNTHESIS and `ifndef __ICARUS__ per PROJECT.md D13:
//   - Verilator 5.055+ (--assert): compiles and actively executes all checks.
//   - Icarus Verilog: skips concurrent SVA gracefully.
//   - Synthesis / Yosys: excluded via SYNTHESIS.
//   - Formal proofs (SBY): live in formal/cdc/ using procedural `ifdef FORMAL.
// =============================================================================
`ifndef SYNTHESIS
`ifndef __ICARUS__

`default_nettype none

/* verilator lint_off DECLFILENAME */
// -----------------------------------------------------------------------------
// async_fifo concurrent SVA checker
// -----------------------------------------------------------------------------
module async_fifo_sva #(
  parameter int DEPTH = 32
) (
  input  wire                     wclk,
  input  wire                     wrst_n,
  input  wire                     wvalid,
  input  wire                     wready,
  input  wire [$clog2(DEPTH):0]   wfree,
  input  wire [$clog2(DEPTH):0]   wptr_bin_q,
  input  wire [$clog2(DEPTH):0]   wptr_gray_q,
  input  wire [$clog2(DEPTH):0]   rptr_gray_sync,

  input  wire                     rclk,
  input  wire                     rrst_n,
  input  wire                     rvalid,
  input  wire                     rready,
  input  wire [$clog2(DEPTH):0]   ravail,
  input  wire [$clog2(DEPTH):0]   rptr_bin_q,
  input  wire [$clog2(DEPTH):0]   rptr_gray_q,
  input  wire [$clog2(DEPTH):0]   wptr_gray_sync
);

  localparam int               ADDR_W  = $clog2(DEPTH);
  localparam int               PTR_W   = ADDR_W + 1;
  localparam logic [PTR_W-1:0] DEPTH_U = DEPTH[PTR_W-1:0];
  localparam logic [PTR_W-1:0] ONE_U   = {{ADDR_W{1'b0}}, 1'b1};

  function automatic logic [PTR_W-1:0] gray2bin(input logic [PTR_W-1:0] g);
    logic [PTR_W-1:0] b;
    integer           idx;
    begin
      b[PTR_W-1] = g[PTR_W-1];
      for (idx = PTR_W - 2; idx >= 0; idx = idx - 1) begin
        b[idx] = b[idx + 1] ^ g[idx];
      end
      gray2bin = b;
    end
  endfunction

  logic             w_past_valid;
  logic [PTR_W-1:0] rptr_bin_sync;
  logic [PTR_W-1:0] rptr_bin_sync_prev;
  logic [PTR_W-1:0] r_sync_delta;
  logic [PTR_W-1:0] true_used_w;

  logic             r_past_valid;
  logic [PTR_W-1:0] wptr_bin_sync;
  logic [PTR_W-1:0] wptr_bin_sync_prev;
  logic [PTR_W-1:0] w_sync_delta;
  logic [PTR_W-1:0] true_used_r;

  assign rptr_bin_sync = gray2bin(rptr_gray_sync);
  assign wptr_bin_sync = gray2bin(wptr_gray_sync);
  assign r_sync_delta  = rptr_bin_sync - rptr_bin_sync_prev;
  assign w_sync_delta  = wptr_bin_sync - wptr_bin_sync_prev;
  assign true_used_w   = wptr_bin_q - rptr_bin_q;
  assign true_used_r   = wptr_bin_q - rptr_bin_q;

  always_ff @(posedge wclk or negedge wrst_n) begin
    if (!wrst_n) begin
      w_past_valid       <= 1'b0;
      rptr_bin_sync_prev <= '0;
    end else begin
      w_past_valid       <= 1'b1;
      rptr_bin_sync_prev <= rptr_bin_sync;
    end
  end

  always_ff @(posedge rclk or negedge rrst_n) begin
    if (!rrst_n) begin
      r_past_valid       <= 1'b0;
      wptr_bin_sync_prev <= '0;
    end else begin
      r_past_valid       <= 1'b1;
      wptr_bin_sync_prev <= wptr_bin_sync;
    end
  end

  // Gray encoding integrity
  a_wptr_gray_enc: assert property (
    @(posedge wclk) disable iff (!wrst_n)
    wptr_gray_q == (wptr_bin_q ^ (wptr_bin_q >> 1))
  ) else $error("async_fifo_sva: wptr_gray_q does not match bin2gray(wptr_bin_q)");

  a_rptr_gray_enc: assert property (
    @(posedge rclk) disable iff (!rrst_n)
    rptr_gray_q == (rptr_bin_q ^ (rptr_bin_q >> 1))
  ) else $error("async_fifo_sva: rptr_gray_q does not match bin2gray(rptr_bin_q)");

  // Gray single-bit transition on source pointers
  a_wptr_gray_1bit: assert property (
    @(posedge wclk) disable iff (!wrst_n)
    w_past_valid |-> ($countones(wptr_gray_q ^ $past(wptr_gray_q)) <= 1)
  ) else $error("async_fifo_sva: wptr_gray_q changed by >1 bit");

  a_rptr_gray_1bit: assert property (
    @(posedge rclk) disable iff (!rrst_n)
    r_past_valid |-> ($countones(rptr_gray_q ^ $past(rptr_gray_q)) <= 1)
  ) else $error("async_fifo_sva: rptr_gray_q changed by >1 bit");

  // Synced Gray pointer monotonicity & 1-bit transition when advancing <=1 step
  a_rptr_sync_monotonic: assert property (
    @(posedge wclk) disable iff (!wrst_n)
    w_past_valid |-> (r_sync_delta <= DEPTH_U)
  ) else $error("async_fifo_sva: rptr_gray_sync moved backward or exceeded DEPTH");

  a_rptr_sync_gray_1bit: assert property (
    @(posedge wclk) disable iff (!wrst_n)
    (w_past_valid && (r_sync_delta <= ONE_U)) |->
      ($countones(rptr_gray_sync ^ $past(rptr_gray_sync)) <= 1)
  ) else $error("async_fifo_sva: rptr_gray_sync changed by >1 bit on <=1 binary step");

  a_wptr_sync_monotonic: assert property (
    @(posedge rclk) disable iff (!rrst_n)
    r_past_valid |-> (w_sync_delta <= DEPTH_U)
  ) else $error("async_fifo_sva: wptr_gray_sync moved backward or exceeded DEPTH");

  a_wptr_sync_gray_1bit: assert property (
    @(posedge rclk) disable iff (!rrst_n)
    (r_past_valid && (w_sync_delta <= ONE_U)) |->
      ($countones(wptr_gray_sync ^ $past(wptr_gray_sync)) <= 1)
  ) else $error("async_fifo_sva: wptr_gray_sync changed by >1 bit on <=1 binary step");

  // No overflow / underflow (pointers frozen when full / empty)
  a_no_overflow: assert property (
    @(posedge wclk) disable iff (!wrst_n)
    (!wready) |=> ($stable(wptr_bin_q) && $stable(wptr_gray_q))
  ) else $error("async_fifo_sva: write pointer advanced while full (overflow)");

  a_no_underflow: assert property (
    @(posedge rclk) disable iff (!rrst_n)
    (!rvalid) |=> ($stable(rptr_bin_q) && $stable(rptr_gray_q))
  ) else $error("async_fifo_sva: read pointer advanced while empty (underflow)");

  // Credit bounds and exact flag equivalence
  a_wfree_bound: assert property (
    @(posedge wclk) disable iff (!wrst_n)
    wfree <= DEPTH_U
  ) else $error("async_fifo_sva: wfree exceeded DEPTH");

  a_ravail_bound: assert property (
    @(posedge rclk) disable iff (!rrst_n)
    ravail <= DEPTH_U
  ) else $error("async_fifo_sva: ravail exceeded DEPTH");

  a_wready_equiv: assert property (
    @(posedge wclk) disable iff (!wrst_n)
    wready == (wfree > '0)
  ) else $error("async_fifo_sva: wready != (wfree > 0)");

  a_rvalid_equiv: assert property (
    @(posedge rclk) disable iff (!rrst_n)
    rvalid == (ravail > '0)
  ) else $error("async_fifo_sva: rvalid != (ravail > 0)");

  // Cross-domain true occupancy & pessimistic credit checks (DMA safety)
  a_true_occ_and_wfree_pess: assert property (
    @(posedge wclk) disable iff (!wrst_n || !rrst_n)
    (true_used_w <= DEPTH_U) && (wfree <= (DEPTH_U - true_used_w))
  ) else $error("async_fifo_sva: true occupancy overflow or wfree overestimated");

  a_true_occ_and_ravail_pess: assert property (
    @(posedge rclk) disable iff (!wrst_n || !rrst_n)
    (true_used_r <= DEPTH_U) && (ravail <= true_used_r)
  ) else $error("async_fifo_sva: true occupancy underflow or ravail overestimated");

  // Functional coverage hooks
  c_full:      cover property (@(posedge wclk) disable iff (!wrst_n) !wready);
  c_empty:     cover property (@(posedge rclk) disable iff (!rrst_n) !rvalid);
  c_wpush:     cover property (@(posedge wclk) disable iff (!wrst_n) wvalid && wready);
  c_rpop:      cover property (@(posedge rclk) disable iff (!rrst_n) rvalid && rready);
  c_wptr_wrap: cover property (@(posedge wclk) disable iff (!wrst_n)
                               w_past_valid && (wptr_bin_q[ADDR_W] != $past(wptr_bin_q[ADDR_W])));
  c_rptr_wrap: cover property (@(posedge rclk) disable iff (!rrst_n)
                               r_past_valid && (rptr_bin_q[ADDR_W] != $past(rptr_bin_q[ADDR_W])));

endmodule

// -----------------------------------------------------------------------------
// cdc_req_ack concurrent SVA checker
// -----------------------------------------------------------------------------
module cdc_req_ack_sva #(
  parameter int WIDTH = 96
) (
  input  wire             src_clk,
  input  wire             src_rst_n,
  input  wire             src_valid,
  input  wire             src_ready,
  input  wire [WIDTH-1:0] src_data,
  input  wire [WIDTH-1:0] data_q,
  input  wire             req_tgl_q,
  input  wire             ack_tgl_sync,

  input  wire             dst_clk,
  input  wire             dst_rst_n,
  input  wire             dst_valid,
  input  wire [WIDTH-1:0] dst_data,
  input  wire             req_tgl_sync,
  input  wire             ack_tgl_q
);

  // src_ready reflects idle toggle state
  a_src_ready_def: assert property (
    @(posedge src_clk) disable iff (!src_rst_n)
    src_ready == (req_tgl_q == ack_tgl_sync)
  ) else $error("cdc_req_ack_sva: src_ready != (req_tgl_q == ack_tgl_sync)");

  // Payload register data_q and req_tgl_q held strictly stable while in flight
  a_data_stable_inflight: assert property (
    @(posedge src_clk) disable iff (!src_rst_n)
    (req_tgl_q != ack_tgl_sync) |=> ($stable(data_q) && $stable(req_tgl_q))
  ) else $error("cdc_req_ack_sva: data_q or req_tgl_q changed while in flight");

  // Accepted source transfer latches data_q and toggles req_tgl_q
  a_src_accept: assert property (
    @(posedge src_clk) disable iff (!src_rst_n)
    (src_valid && src_ready) |=> ((req_tgl_q != $past(req_tgl_q)) && (data_q == $past(src_data)))
  ) else $error("cdc_req_ack_sva: source accept failed to toggle req_tgl_q or latch src_data");

  // Destination valid is strictly a 1-cycle pulse
  a_dst_valid_pulse: assert property (
    @(posedge dst_clk) disable iff (!dst_rst_n)
    dst_valid |=> !dst_valid
  ) else $error("cdc_req_ack_sva: dst_valid asserted for >1 consecutive dst_clk cycle");

  // Destination captures exact quasi-static data_q and acknowledges toggle
  a_dst_capture_match: assert property (
    @(posedge dst_clk) disable iff (!dst_rst_n || !src_rst_n)
    (req_tgl_sync != ack_tgl_q) |=>
      (dst_valid && (dst_data == $past(data_q)) && (ack_tgl_q == $past(req_tgl_sync)))
  ) else $error("cdc_req_ack_sva: destination capture mismatch");

  // Coverage
  c_src_fire:  cover property (@(posedge src_clk) disable iff (!src_rst_n) src_valid && src_ready);
  c_dst_valid: cover property (@(posedge dst_clk) disable iff (!dst_rst_n) dst_valid);

endmodule

// -----------------------------------------------------------------------------
// rst_sync concurrent SVA checker
// -----------------------------------------------------------------------------
module rst_sync_sva (
  input  wire clk,
  input  wire arst_n,
  input  wire rst_n,
  input  wire rst_meta_q
);

  logic past_valid;

  always_ff @(posedge clk or negedge arst_n) begin
    if (!arst_n) begin
      past_valid <= 1'b0;
    end else begin
      past_valid <= 1'b1;
    end
  end

  // While arst_n is low, synchronized reset must be asserted low
  a_rst_low_when_arst: assert property (
    @(posedge clk) (!arst_n) |-> (!rst_n)
  ) else $error("rst_sync_sva: rst_n high while arst_n is low");

  // rst_n cannot deassert if stage-1 meta flop was low on the preceding clock
  a_rst_2ff_stage: assert property (
    @(posedge clk) (!rst_meta_q) |=> (!rst_n)
  ) else $error("rst_sync_sva: rst_n deasserted without 2-FF stage delay");

  // Rising edge of rst_n requires arst_n high across consecutive clock edges
  a_rst_sync_rise: assert property (
    @(posedge clk)
    (past_valid && $rose(rst_n)) |-> (arst_n && $past(arst_n) && $past(rst_meta_q))
  ) else $error("rst_sync_sva: rst_n rose prematurely");

  c_rst_deassert: cover property (@(posedge clk) past_valid && $rose(rst_n));

endmodule

// -----------------------------------------------------------------------------
// Automatic binds to M2 CDC/RDC primitives
// -----------------------------------------------------------------------------
bind async_fifo async_fifo_sva #(
  .DEPTH (DEPTH)
) u_async_fifo_sva (
  .wclk           (wclk),
  .wrst_n         (wrst_n),
  .wvalid         (wvalid),
  .wready         (wready),
  .wfree          (wfree),
  .wptr_bin_q     (wptr_bin_q),
  .wptr_gray_q    (wptr_gray_q),
  .rptr_gray_sync (rptr_gray_sync),
  .rclk           (rclk),
  .rrst_n         (rrst_n),
  .rvalid         (rvalid),
  .rready         (rready),
  .ravail         (ravail),
  .rptr_bin_q     (rptr_bin_q),
  .rptr_gray_q    (rptr_gray_q),
  .wptr_gray_sync (wptr_gray_sync)
);

bind cdc_req_ack cdc_req_ack_sva #(
  .WIDTH (WIDTH)
) u_cdc_req_ack_sva (
  .src_clk      (src_clk),
  .src_rst_n    (src_rst_n),
  .src_valid    (src_valid),
  .src_ready    (src_ready),
  .src_data     (src_data),
  .data_q       (data_q),
  .req_tgl_q    (req_tgl_q),
  .ack_tgl_sync (ack_tgl_sync),
  .dst_clk      (dst_clk),
  .dst_rst_n    (dst_rst_n),
  .dst_valid    (dst_valid),
  .dst_data     (dst_data),
  .req_tgl_sync (req_tgl_sync),
  .ack_tgl_q    (ack_tgl_q)
);

bind rst_sync rst_sync_sva u_rst_sync_sva (
  .clk        (clk),
  .arst_n     (arst_n),
  .rst_n      (rst_n),
  .rst_meta_q (rst_meta_q)
);
/* verilator lint_on DECLFILENAME */

`default_nettype wire

`endif // __ICARUS__
`endif // SYNTHESIS
