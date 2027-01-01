// =============================================================================
// cdc_req_ack_formal.sv — SymbiYosys dual-clock formal wrapper for cdc_req_ack
//
// Instantiates rst_sync per clock domain (proving RDC startup safety across
// arbitrary src_clk/dst_clk frequency ratios and phase relationships).
//
// Proves under multiclock (read_slang + clk2fflogic):
//   1. Payload register data_q remains strictly stable while in flight.
//   2. No lost transfers and no duplicate/spurious dst_valid pulses.
//   3. Exact data match on every dst_valid pulse.
//   4. dst_valid is strictly a 1-cycle dst_clk pulse.
//   5. Cover: >= 2 back-to-back handshakes with distinct non-zero payloads.
// =============================================================================
`default_nettype none

module cdc_req_ack_formal #(
  parameter int WIDTH = 8
) (
  input  wire             aresetn,
  input  wire             src_clk,
  input  wire             src_valid,
  input  wire [WIDTH-1:0] src_data,
  input  wire             dst_clk
);

  wire             src_rst_n;
  wire             dst_rst_n;
  wire             src_ready;
  wire             dst_valid;
  wire [WIDTH-1:0] dst_data;

  rst_sync u_rst_src (
    .clk    (src_clk),
    .arst_n (aresetn),
    .rst_n  (src_rst_n)
  );

  rst_sync u_rst_dst (
    .clk    (dst_clk),
    .arst_n (aresetn),
    .rst_n  (dst_rst_n)
  );

  cdc_req_ack #(
    .WIDTH (WIDTH)
  ) u_dut (
    .src_clk   (src_clk),
    .src_rst_n (src_rst_n),
    .src_valid (src_valid),
    .src_ready (src_ready),
    .src_data  (src_data),
    .dst_clk   (dst_clk),
    .dst_rst_n (dst_rst_n),
    .dst_valid (dst_valid),
    .dst_data  (dst_data)
  );

`ifdef FORMAL
  // Hold aresetn asserted until both domains have seen at least 1 clock edge,
  // then release aresetn so src_rst_n and dst_rst_n deassert independently
  // according to arbitrary src_clk/dst_clk schedules.
  logic f_s_init_q = 1'b0;
  logic f_d_init_q = 1'b0;

  always_ff @(posedge src_clk) f_s_init_q <= 1'b1;
  always_ff @(posedge dst_clk) f_d_init_q <= 1'b1;

  wire f_init_done = f_s_init_q && f_d_init_q;

  // Source-domain scoreboard
  logic [3:0]       f_tx_cnt_q;
  logic [WIDTH-1:0] f_sent_data_q;
  logic             f_prev_inflight_q;
  logic             f_prev_req_q;
  logic [WIDTH-1:0] f_prev_data_q;

  always_ff @(posedge src_clk or negedge src_rst_n) begin
    if (!src_rst_n) begin
      f_tx_cnt_q        <= 4'd0;
      f_sent_data_q     <= '0;
      f_prev_inflight_q <= 1'b0;
      f_prev_req_q      <= 1'b0;
      f_prev_data_q     <= '0;
    end else begin
      // Check stability over the cycle that just ended
      if (f_prev_inflight_q) begin
        assert (u_dut.data_q == f_prev_data_q);
        assert (u_dut.req_tgl_q == f_prev_req_q);
      end

      f_prev_inflight_q <= (u_dut.req_tgl_q != u_dut.ack_tgl_sync);
      f_prev_req_q      <= u_dut.req_tgl_q;
      f_prev_data_q     <= u_dut.data_q;

      if (src_valid && src_ready) begin
        f_tx_cnt_q    <= f_tx_cnt_q + 4'd1;
        f_sent_data_q <= src_data;
      end
    end
  end

  // Destination-domain scoreboard
  logic [3:0]       f_rx_cnt_q;
  logic [WIDTH-1:0] f_cap_exp_q;
  logic [WIDTH-1:0] f_first_rx_q;
  logic             f_prev_dvalid_q;

  always_ff @(posedge dst_clk or negedge dst_rst_n) begin
    if (!dst_rst_n) begin
      f_rx_cnt_q      <= 4'd0;
      f_cap_exp_q     <= '0;
      f_first_rx_q    <= '0;
      f_prev_dvalid_q <= 1'b0;
    end else begin
      // Strictly 1-cycle dst_valid pulse
      if (f_prev_dvalid_q) begin
        assert (!dst_valid);
      end
      f_prev_dvalid_q <= dst_valid;

      // Exact payload match on dst_valid
      if (dst_valid) begin
        assert (dst_data == f_cap_exp_q);
        if (f_rx_cnt_q == 4'd1) begin
          f_first_rx_q <= dst_data;
        end
      end

      // Capture expected payload at exact dst_fire edge (when data_q is frozen)
      if (u_dut.dst_fire) begin
        assert (u_dut.req_tgl_q != u_dut.ack_tgl_q);
        assert (u_dut.data_q == f_sent_data_q);
        f_rx_cnt_q  <= f_rx_cnt_q + 4'd1;
        f_cap_exp_q <= f_sent_data_q;
      end
    end
  end

  // 6-stage toggle ring wires
  wire w_req   = u_dut.req_tgl_q;
  wire w_req_m = u_dut.u_req_sync.meta_q;
  wire w_req_s = u_dut.u_req_sync.sync_q;
  wire w_ack   = u_dut.ack_tgl_q;
  wire w_ack_m = u_dut.u_ack_sync.meta_q;
  wire w_ack_s = u_dut.u_ack_sync.sync_q;

  always_comb begin
    if (!f_init_done) begin
      assume (!aresetn);
    end else begin
      assume (aresetn);
    end

    if (f_init_done) begin
      // Complete 6-stage toggle-ring inductive invariant (at most 1 wave in flight)
      if (w_req != w_ack) begin
        // Request wave propagating src -> dst; ack side is caught up to w_ack
        assert (w_ack_m == w_ack);
        assert (w_ack_s == w_ack);
        if (w_req_s == w_req) begin
          assert (w_req_m == w_req);
        end
        // Payload register holds the exact sent payload while pending
        assert (u_dut.data_q == f_sent_data_q);
      end else begin
        // Idle or ack wave returning dst -> src; req side is caught up to w_req
        assert (w_req_m == w_req);
        assert (w_req_s == w_req);
        if (w_ack_s == w_ack) begin
          assert (w_ack_m == w_ack);
        end
      end

      // Reset-domain monotonicity
      if (!src_rst_n) begin
        assert (!w_req && !w_ack_m && !w_ack_s && (f_tx_cnt_q == 4'd0));
      end
      if (!dst_rst_n) begin
        assert (!w_ack && !w_req_m && !w_req_s && !dst_valid && (f_rx_cnt_q == 4'd0));
      end

      // Exact transfer conservation: zero lost, zero duplicate transfers
      assert (f_tx_cnt_q == (f_rx_cnt_q + {3'd0, (w_req != w_ack)}));

      // Inductive invariants for 1-cycle dst_valid pulse & src stability
      if (dst_valid) begin
        assert (w_req_s == w_ack);
        assert (!f_prev_dvalid_q);
        assert (dst_data == f_cap_exp_q);
      end
      if (f_prev_inflight_q && src_rst_n) begin
        assert (u_dut.data_q == f_prev_data_q);
        assert (w_req == f_prev_req_q);
      end
      // rst_sync inductive stage invariants (aresetn == 1 after init)
      if (src_rst_n) assert (u_rst_src.rst_meta_q);
      if (dst_rst_n) assert (u_rst_dst.rst_meta_q);

      // Cover >= 2 completed handshakes with distinct non-zero payloads
      cover (dst_valid && (f_rx_cnt_q == 4'd2) &&
             (f_first_rx_q != '0) && (dst_data != '0) &&
             (dst_data != f_first_rx_q));
    end
  end
`endif

endmodule

`default_nettype wire
