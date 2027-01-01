// =============================================================================
// rst_sync_formal.sv — SymbiYosys formal wrapper for rst_sync
//
// Proves under multiclock (read_slang + clk2fflogic):
//   1. Asynchronous assertion: whenever arst_n == 0, rst_n == 0 immediately
//      (even between clk rising edges).
//   2. Exact 2-FF synchronous deassertion: rst_n stays 0 until arst_n has been
//      sampled high on 2 consecutive posedge clk edges.
//   3. Cover: deassertion, async assertion while clk low, and re-recovery.
// =============================================================================
`default_nettype none

module rst_sync_formal (
  input  wire clk,
  input  wire arst_n
);

  wire rst_n;

  rst_sync u_dut (
    .clk    (clk),
    .arst_n (arst_n),
    .rst_n  (rst_n)
  );

`ifdef FORMAL
  // Hold initial reset until first posedge clk so all async-reset FFs initialize
  logic f_init_q = 1'b0;
  always_ff @(posedge clk) begin
    f_init_q <= 1'b1;
  end

  // Reference 2-cycle synchronous-deassert / async-assert counter on same clk/arst_n
  logic [1:0] f_hi_cnt_q;
  always_ff @(posedge clk or negedge arst_n) begin
    if (!arst_n) begin
      f_hi_cnt_q <= 2'd0;
    end else if (f_hi_cnt_q < 2'd2) begin
      f_hi_cnt_q <= f_hi_cnt_q + 2'd1;
    end
  end

  // Coverage history flags
  logic f_saw_high_q  = 1'b0;
  logic f_saw_relow_q = 1'b0;
  always_ff @(posedge clk) begin
    if (rst_n) begin
      f_saw_high_q <= 1'b1;
    end
    if (f_saw_high_q && !rst_n) begin
      f_saw_relow_q <= 1'b1;
    end
  end

  always_comb begin
    if (!f_init_q) begin
      assume (!arst_n);
    end

    if (f_init_q) begin
      // Reachable-state invariant for 2-bit counter + stage-1/stage-2 equivalence
      assert (f_hi_cnt_q <= 2'd2);
      assert (u_dut.rst_meta_q == (f_hi_cnt_q >= 2'd1));
      assert (rst_n == (f_hi_cnt_q == 2'd2));

      // Explicit asynchronous assertion check (evaluated on every global step,
      // including when clk is low or constant)
      if (!arst_n) begin
        assert (!rst_n);
      end

      // Cover normal deassertion, async assertion while clk==0, and re-recovery
      cover (rst_n);
      cover (f_saw_high_q && !arst_n && !clk && !rst_n);
      cover (f_saw_relow_q && rst_n);
    end
  end
`endif

endmodule

`default_nettype wire
