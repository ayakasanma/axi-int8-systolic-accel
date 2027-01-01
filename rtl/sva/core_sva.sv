`default_nettype none

`ifndef SYNTHESIS
`ifndef __ICARUS__

// =============================================================================
// Concurrent SVA Protocol & Microarchitectural Invariant Checker for tpu_core
//   Bound into tpu_core for Verilator / VCS simulation (--assert).
//   Guarded by `ifndef SYNTHESIS and `ifndef __ICARUS__ per PROJECT.md D13.
// =============================================================================
module core_sva #(
  parameter int BUF_DEPTH = 512
) (
  input wire                         core_clk,
  input wire                         core_rst_n,
  input wire                         cfg_valid,
  input wire                         done_valid,
  input wire                         done_ready,
  input wire [95:0]                  done_data,
  input wire                         in_ready,
  input wire                         out_valid,
  input wire                         out_ready,
  input wire [63:0]                  out_data,
  input wire                         core_busy,
  input wire                         pingpong_en,
  input wire [1:0]                   out_full_q,
  input wire                         fill_act0_cs,
  input wire                         ctrl_act0_cs,
  input wire                         fill_act1_cs,
  input wire                         ctrl_act1_cs,
  input wire                         u_act1_cs,
  input wire                         fill_wgt_cs,
  input wire                         ctrl_wgt_cs,
  input wire                         ppu_out_valid,
  input wire [$clog2(BUF_DEPTH)-1:0] ppu_out_addr,
  input wire                         drain_rd_gnt,
  input wire [$clog2(BUF_DEPTH)-1:0] drain_rd_addr
);

  localparam int ADDR_W = $clog2(BUF_DEPTH);

  // 1. done_valid and done_data must remain stable until done_ready handshake
  property p_done_stable;
    @(posedge core_clk) disable iff (!core_rst_n)
    (done_valid && !done_ready) |=> (done_valid && $stable(done_data));
  endproperty
  a_done_stable: assert property (p_done_stable)
    else $error("[core_sva] done_valid/done_data unstable while waiting for done_ready");

  // 2. out_valid and out_data must remain stable until out_ready handshake
  property p_out_stable;
    @(posedge core_clk) disable iff (!core_rst_n)
    (out_valid && !out_ready) |=> (out_valid && $stable(out_data));
  endproperty
  a_out_stable: assert property (p_out_stable)
    else $error("[core_sva] out_valid/out_data unstable while waiting for out_ready");

  // 3. core_busy contract: high from accepting cfg_valid until done_valid && done_ready
  property p_cfg_sets_busy;
    @(posedge core_clk) disable iff (!core_rst_n)
    (!core_busy && cfg_valid) |=> core_busy;
  endproperty
  a_cfg_sets_busy: assert property (p_cfg_sets_busy)
    else $error("[core_sva] core_busy did not assert after accepting cfg_valid");

  property p_done_implies_busy;
    @(posedge core_clk) disable iff (!core_rst_n)
    done_valid |-> core_busy;
  endproperty
  a_done_implies_busy: assert property (p_done_implies_busy)
    else $error("[core_sva] done_valid asserted while core_busy is low");

  property p_done_clears_busy;
    @(posedge core_clk) disable iff (!core_rst_n)
    (done_valid && done_ready) |=> (!core_busy && !done_valid);
  endproperty
  a_done_clears_busy: assert property (p_done_clears_busy)
    else $error("[core_sva] core_busy/done_valid did not deassert after done handshake");

  // 4. done_valid only asserted AFTER the last C word has been accepted into OUT FIFO
  property p_no_done_while_out_valid;
    @(posedge core_clk) disable iff (!core_rst_n)
    done_valid |-> !out_valid;
  endproperty
  a_no_done_while_out_valid: assert property (p_no_done_while_out_valid)
    else $error("[core_sva] done_valid asserted while out_valid is still high");

  // 5. Idle outputs clean
  property p_idle_clean;
    @(posedge core_clk) disable iff (!core_rst_n)
    !core_busy |-> (!in_ready && !out_valid && !done_valid);
  endproperty
  a_idle_clean: assert property (p_idle_clean)
    else $error("[core_sva] core interface active while core_busy is low");

  // 6. Single-port SRAM mutual exclusion invariants
  property p_act0_no_conflict;
    @(posedge core_clk) disable iff (!core_rst_n)
    !(fill_act0_cs && ctrl_act0_cs);
  endproperty
  a_act0_no_conflict: assert property (p_act0_no_conflict)
    else $error("[core_sva] simultaneous write/read conflict on u_act0");

  property p_act1_no_conflict;
    @(posedge core_clk) disable iff (!core_rst_n)
    !(fill_act1_cs && ctrl_act1_cs);
  endproperty
  a_act1_no_conflict: assert property (p_act1_no_conflict)
    else $error("[core_sva] simultaneous write/read conflict on u_act1");

  property p_wgt_no_conflict;
    @(posedge core_clk) disable iff (!core_rst_n)
    !(fill_wgt_cs && ctrl_wgt_cs);
  endproperty
  a_wgt_no_conflict: assert property (p_wgt_no_conflict)
    else $error("[core_sva] simultaneous write/read conflict on u_wgt");

  property p_out_no_conflict;
    @(posedge core_clk) disable iff (!core_rst_n)
    !(ppu_out_valid && drain_rd_gnt);
  endproperty
  a_out_no_conflict: assert property (p_out_no_conflict)
    else $error("[core_sva] simultaneous write/read conflict on u_out");

  // 7. u_out ping-pong half ownership separation (never write full half / read empty half)
  property p_ppu_writes_free_half;
    @(posedge core_clk) disable iff (!core_rst_n)
    ppu_out_valid |-> !out_full_q[ppu_out_addr[ADDR_W-1]];
  endproperty
  a_ppu_writes_free_half: assert property (p_ppu_writes_free_half)
    else $error("[core_sva] PPU writing to a FULL u_out half");

  property p_drain_reads_full_half;
    @(posedge core_clk) disable iff (!core_rst_n)
    drain_rd_gnt |-> out_full_q[drain_rd_addr[ADDR_W-1]];
  endproperty
  a_drain_reads_full_half: assert property (p_drain_reads_full_half)
    else $error("[core_sva] out_drain reading from an EMPTY u_out half");

  // 8. When pingpong_en == 0, Act1 must never be accessed
  property p_no_act1_when_pingpong_off;
    @(posedge core_clk) disable iff (!core_rst_n)
    (core_busy && !pingpong_en) |-> !u_act1_cs;
  endproperty
  a_no_act1_when_pingpong_off: assert property (p_no_act1_when_pingpong_off)
    else $error("[core_sva] u_act1 accessed while pingpong_en == 0");

endmodule

bind tpu_core core_sva #(
  .BUF_DEPTH (BUF_DEPTH)
) u_core_sva (
  .core_clk      (core_clk),
  .core_rst_n    (core_rst_n),
  .cfg_valid     (cfg_valid),
  .done_valid    (done_valid),
  .done_ready    (done_ready),
  .done_data     (done_data),
  .in_ready      (in_ready),
  .out_valid     (out_valid),
  .out_ready     (out_ready),
  .out_data      (out_data),
  .core_busy     (core_busy),
  .pingpong_en   (pingpong_en),
  .out_full_q    (out_full_q),
  .fill_act0_cs  (fill_act0_cs),
  .ctrl_act0_cs  (ctrl_act0_cs),
  .fill_act1_cs  (fill_act1_cs),
  .ctrl_act1_cs  (ctrl_act1_cs),
  .u_act1_cs     (u_act1_cs),
  .fill_wgt_cs   (fill_wgt_cs),
  .ctrl_wgt_cs   (ctrl_wgt_cs),
  .ppu_out_valid (ppu_out_valid),
  .ppu_out_addr  (ppu_out_addr),
  .drain_rd_gnt  (drain_rd_gnt),
  .drain_rd_addr (drain_rd_addr)
);

`endif
`endif

`default_nettype wire
