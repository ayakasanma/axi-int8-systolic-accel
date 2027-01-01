// =============================================================================
// async_fifo_formal.sv — SymbiYosys dual-clock formal wrapper for async_fifo
//
// Instantiates rst_sync per clock domain feeding async_fifo #(WIDTH=8, DEPTH=4)
// so both CDC and RDC startup ordering are proven across arbitrary wclk/rclk
// frequency ratios and phase alignments.
//
// Proves under multiclock (read_slang + clk2fflogic):
//   1. Gray pointer single-bit transitions on wptr_gray_q and rptr_gray_q.
//   2. No overflow / no underflow (true occupancy always in 0..DEPTH; pointers
//      frozen when full / empty).
//   3. Exact bounds & flag equivalence: wfree <= DEPTH, ravail <= DEPTH,
//      wready == (wfree > 0), rvalid == (ravail > 0).
//   4. DMA credit safety (pessimism):
//        wfree  <= DEPTH - true_used
//        ravail <= true_used
//   5. FIFO data ordering & integrity:
//        - Full shadow memory equivalence across all slots (FWFT rdata match)
//        - ZipCPU 2-value arbitrary-address ordering contract across wraparound
//   6. Cover: full, empty after wraparound, and >= DEPTH+2 pops.
// =============================================================================
`default_nettype none

module async_fifo_formal #(
  parameter int WIDTH = 8,
  parameter int DEPTH = 4
) (
  input  wire                    aresetn,
  input  wire                    wclk,
  input  wire                    wvalid,
  input  wire [WIDTH-1:0]        wdata,
  input  wire                    rclk,
  input  wire                    rready,
  input  wire [$clog2(DEPTH):0]  f_const_addr_in
);

  localparam int               ADDR_W  = $clog2(DEPTH);
  localparam int               PTR_W   = ADDR_W + 1;
  localparam logic [PTR_W-1:0] DEPTH_U = DEPTH[PTR_W-1:0];
  localparam logic [PTR_W-1:0] ONE_U   = {{ADDR_W{1'b0}}, 1'b1};

  wire              wrst_n;
  wire              rrst_n;
  wire              wready;
  wire [PTR_W-1:0]  wfree;
  wire [WIDTH-1:0]  rdata;
  wire              rvalid;
  wire [PTR_W-1:0]  ravail;

  rst_sync u_rst_w (
    .clk    (wclk),
    .arst_n (aresetn),
    .rst_n  (wrst_n)
  );

  rst_sync u_rst_r (
    .clk    (rclk),
    .arst_n (aresetn),
    .rst_n  (rrst_n)
  );

  async_fifo #(
    .WIDTH (WIDTH),
    .DEPTH (DEPTH)
  ) u_dut (
    .wclk   (wclk),
    .wrst_n (wrst_n),
    .wdata  (wdata),
    .wvalid (wvalid),
    .wready (wready),
    .wfree  (wfree),
    .rclk   (rclk),
    .rrst_n (rrst_n),
    .rdata  (rdata),
    .rvalid (rvalid),
    .rready (rready),
    .ravail (ravail)
  );

`ifdef FORMAL
  function automatic logic [PTR_W-1:0] f_bin2gray(input logic [PTR_W-1:0] b);
    begin
      f_bin2gray = b ^ (b >> 1);
    end
  endfunction

  function automatic logic [PTR_W-1:0] f_gray2bin(input logic [PTR_W-1:0] g);
    logic [PTR_W-1:0] b;
    integer           idx;
    begin
      b[PTR_W-1] = g[PTR_W-1];
      for (idx = PTR_W - 2; idx >= 0; idx = idx - 1) begin
        b[idx] = b[idx + 1] ^ g[idx];
      end
      f_gray2bin = b;
    end
  endfunction

  // Hold aresetn low until both clocks have ticked once so every flop starts reset.
  // Capture an arbitrary constant pointer f_const_addr_q on the initial wclk edge.
  logic             f_w_init_q     = 1'b0;
  logic             f_r_init_q     = 1'b0;
  logic [PTR_W-1:0] f_const_addr_q = '0;

  always_ff @(posedge wclk) begin
    if (!f_w_init_q) begin
      f_const_addr_q <= f_const_addr_in;
    end
    f_w_init_q <= 1'b1;
  end

  always_ff @(posedge rclk) begin
    f_r_init_q <= 1'b1;
  end

  wire              f_init_done       = f_w_init_q && f_r_init_q;
  wire [PTR_W-1:0]  f_const_addr      = f_const_addr_q;
  wire [PTR_W-1:0]  f_const_addr_next = f_const_addr_q + ONE_U;

  // Write-domain reference shadow memory, 2-value capture, and transition checks
  logic [WIDTH-1:0] f_shadow_mem [0:DEPTH-1];
  logic [WIDTH-1:0] f_val1_data_q;
  logic [WIDTH-1:0] f_val2_data_q;
  logic             f_w_past_q;
  logic             f_prev_wready_q;
  logic [PTR_W-1:0] f_prev_wbin_q;
  logic [PTR_W-1:0] f_prev_wgray_q;
  logic             f_saw_full_q;
  integer           f_sidx;

  always_ff @(posedge wclk or negedge wrst_n) begin
    if (!wrst_n) begin
      for (f_sidx = 0; f_sidx < DEPTH; f_sidx = f_sidx + 1) begin
        f_shadow_mem[f_sidx] <= '0;
      end
      f_val1_data_q   <= '0;
      f_val2_data_q   <= '0;
      f_w_past_q      <= 1'b0;
      f_prev_wready_q <= 1'b1;
      f_prev_wbin_q   <= '0;
      f_prev_wgray_q  <= '0;
      f_saw_full_q    <= 1'b0;
    end else begin
      if (f_w_past_q) begin
        // Gray single-bit transition on write pointer
        assert ($countones(u_dut.wptr_gray_q ^ f_prev_wgray_q) <= 1);
        // No overflow: write pointer stays frozen while full
        if (!f_prev_wready_q) begin
          assert (u_dut.wptr_bin_q  == f_prev_wbin_q);
          assert (u_dut.wptr_gray_q == f_prev_wgray_q);
        end
      end

      f_w_past_q      <= 1'b1;
      f_prev_wready_q <= wready;
      f_prev_wbin_q   <= u_dut.wptr_bin_q;
      f_prev_wgray_q  <= u_dut.wptr_gray_q;
      if (!wready) begin
        f_saw_full_q <= 1'b1;
      end

      if (wvalid && wready) begin
        f_shadow_mem[u_dut.wptr_bin_q[ADDR_W-1:0]] <= wdata;
        if (u_dut.wptr_bin_q == f_const_addr) begin
          f_val1_data_q <= wdata;
        end
        if (u_dut.wptr_bin_q == f_const_addr_next) begin
          f_val2_data_q <= wdata;
        end
      end
    end
  end

  // Read-domain transition checks & pop counter for wraparound cover
  logic             f_r_past_q;
  logic             f_prev_rvalid_q;
  logic [PTR_W-1:0] f_prev_rbin_q;
  logic [PTR_W-1:0] f_prev_rgray_q;
  logic [4:0]       f_pop_cnt_q;

  always_ff @(posedge rclk or negedge rrst_n) begin
    if (!rrst_n) begin
      f_r_past_q      <= 1'b0;
      f_prev_rvalid_q <= 1'b0;
      f_prev_rbin_q   <= '0;
      f_prev_rgray_q  <= '0;
      f_pop_cnt_q     <= 5'd0;
    end else begin
      if (f_r_past_q) begin
        // Gray single-bit transition on read pointer
        assert ($countones(u_dut.rptr_gray_q ^ f_prev_rgray_q) <= 1);
        // No underflow: read pointer stays frozen while empty
        if (!f_prev_rvalid_q) begin
          assert (u_dut.rptr_bin_q  == f_prev_rbin_q);
          assert (u_dut.rptr_gray_q == f_prev_rgray_q);
        end
      end

      f_r_past_q      <= 1'b1;
      f_prev_rvalid_q <= rvalid;
      f_prev_rbin_q   <= u_dut.rptr_bin_q;
      f_prev_rgray_q  <= u_dut.rptr_gray_q;
      if (rvalid && rready && (f_pop_cnt_q < 5'd31)) begin
        f_pop_cnt_q <= f_pop_cnt_q + 5'd1;
      end
    end
  end

  // Live DUT pointer chain (decoded to binary)
  wire [PTR_W-1:0] w_bin    = u_dut.wptr_bin_q;
  wire [PTR_W-1:0] w_gray   = u_dut.wptr_gray_q;
  wire [PTR_W-1:0] w_meta_b = f_gray2bin(u_dut.u_sync_w2r.meta_q);
  wire [PTR_W-1:0] w_sync_b = f_gray2bin(u_dut.u_sync_w2r.sync_q);

  wire [PTR_W-1:0] r_bin    = u_dut.rptr_bin_q;
  wire [PTR_W-1:0] r_gray   = u_dut.rptr_gray_q;
  wire [PTR_W-1:0] r_meta_b = f_gray2bin(u_dut.u_sync_r2w.meta_q);
  wire [PTR_W-1:0] r_sync_b = f_gray2bin(u_dut.u_sync_r2w.sync_q);

  wire [PTR_W-1:0] true_used = w_bin - r_bin;

  // Modular segment distances along the pointer chain:
  //   r_sync_b <= r_meta_b <= r_bin <= w_sync_b <= w_meta_b <= w_bin
  wire [PTR_W-1:0] d_rm_rs = r_meta_b - r_sync_b;
  wire [PTR_W-1:0] d_r_rm  = r_bin    - r_meta_b;
  wire [PTR_W-1:0] d_ws_r  = w_sync_b - r_bin;
  wire [PTR_W-1:0] d_wm_ws = w_meta_b - w_sync_b;
  wire [PTR_W-1:0] d_w_wm  = w_bin    - w_meta_b;
  wire [PTR_W-1:0] d_w_rs  = w_bin    - r_sync_b;

  // ZipCPU 2-value occupancy indicators
  wire [PTR_W-1:0] dist_a1    = f_const_addr      - r_bin;
  wire [PTR_W-1:0] dist_a2    = f_const_addr_next - r_bin;
  wire             a1_in_fifo = (dist_a1 < true_used);
  wire             a2_in_fifo = (dist_a2 < true_used);

  integer i;
  always_comb begin
    if (!f_init_done) begin
      assume (!aresetn);
    end else begin
      assume (aresetn);
    end

    if (f_init_done) begin
      // 1. Gray encoding integrity
      assert (w_gray == f_bin2gray(w_bin));
      assert (r_gray == f_bin2gray(r_bin));

      // Per-domain previous-cycle tracker inductive invariants
      if (wrst_n && f_w_past_q) begin
        assert (f_prev_wgray_q == f_bin2gray(f_prev_wbin_q));
        assert ((w_bin - f_prev_wbin_q) <= ONE_U);
        if (!f_prev_wready_q) begin
          assert (w_bin == f_prev_wbin_q);
        end
      end
      if (rrst_n && f_r_past_q) begin
        assert (f_prev_rgray_q == f_bin2gray(f_prev_rbin_q));
        assert ((r_bin - f_prev_rbin_q) <= ONE_U);
        if (!f_prev_rvalid_q) begin
          assert (r_bin == f_prev_rbin_q);
        end
      end

      // 2. Complete pointer-chain ordering & no overflow/underflow
      assert (d_rm_rs <= DEPTH_U);
      assert (d_r_rm  <= DEPTH_U);
      assert (d_ws_r  <= DEPTH_U);
      assert (d_wm_ws <= DEPTH_U);
      assert (d_w_wm  <= DEPTH_U);
      assert (true_used <= DEPTH_U);
      assert (d_w_rs <= DEPTH_U);
      assert (({2'b00, d_rm_rs} + {2'b00, d_r_rm} + {2'b00, d_ws_r} +
               {2'b00, d_wm_ws} + {2'b00, d_w_wm}) <= {2'b00, DEPTH_U});

      // Reset-domain monotonicity (safe across arbitrary wrst_n/rrst_n skew)
      if (!wrst_n) begin
        assert ((w_bin == '0) && (r_meta_b == '0) && (r_sync_b == '0) &&
                wready && (wfree == DEPTH_U) && !f_w_past_q);
      end else begin
        assert (u_rst_w.rst_meta_q);
      end
      if (!rrst_n) begin
        assert ((r_bin == '0) && (w_meta_b == '0) && (w_sync_b == '0) &&
                !rvalid && (ravail == '0) && !f_r_past_q);
      end else begin
        assert (u_rst_r.rst_meta_q);
      end

      // 3. Credit bounds, flag equivalence, and DMA credit safety (pessimism)
      assert (wfree  <= DEPTH_U);
      assert (ravail <= DEPTH_U);
      assert (wready == (wfree  > '0));
      assert (rvalid == (ravail > '0));
      assert (wfree  <= (DEPTH_U - d_w_rs));
      assert (wfree  <= (DEPTH_U - true_used));
      assert (ravail <= d_ws_r);
      assert (ravail <= true_used);

      // 4. Data integrity & strict FIFO ordering (shadow memory + 2-value contract)
      for (i = 0; i < DEPTH; i = i + 1) begin
        assert (u_dut.mem[i] == f_shadow_mem[i]);
      end
      if (rvalid) begin
        assert (rdata == f_shadow_mem[r_bin[ADDR_W-1:0]]);
      end
      if (a1_in_fifo) begin
        assert (u_dut.mem[f_const_addr[ADDR_W-1:0]] == f_val1_data_q);
        if (rvalid && (r_bin == f_const_addr)) begin
          assert (rdata == f_val1_data_q);
        end
      end
      if (a2_in_fifo) begin
        assert (u_dut.mem[f_const_addr_next[ADDR_W-1:0]] == f_val2_data_q);
        if (rvalid && (r_bin == f_const_addr_next)) begin
          assert (rdata == f_val2_data_q);
        end
      end

      // 5. Cover: full, empty, and full wraparound (> DEPTH pops after reaching full)
      cover (wrst_n && !wready);
      cover (f_saw_full_q && rrst_n && !rvalid && (f_pop_cnt_q >= (DEPTH + 2)));
    end
  end
`endif

endmodule

`default_nettype wire
