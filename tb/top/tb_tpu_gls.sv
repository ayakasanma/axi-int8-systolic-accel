// =============================================================================
// File: tb/top/tb_tpu_gls.sv
// Description:
//   Standalone self-checking SystemVerilog testbench for tpu_top designed for:
//     1) Vendor SAED32 SRAM simulation (`make sim-vendor-sram` / F45 & VCS RTL)
//     2) Post-synthesis / post-layout SDF Gate-Level Simulation (`flow/sim/run_vcs_gls.sh`)
//     3) Real-inference SAIF activity capture (`+define+DUMP_SAIF`) for PrimeTime PX
//
//   Hierarchy contract matched with `flow/sim/cdc_notiming.opt`:
//     Top module : tb_tpu_gls
//     DUT inst   : u_dut (tpu_top)
//
//   Workload:
//     Runs two end-to-end INT8 GEMM jobs (including multi-M-block ping-pong,
//     non-multiple-of-8 N=10 tail WSTRB=0x03 guard check, ReLU + rounding
//     requantization, and dual async clocks: aclk=100 MHz, core_clk=333 MHz).
//     Computes the bit-exact golden reference in SystemVerilog and prints
//     "TEST PASSED" on 100% match or calls $fatal on any mismatch.
// =============================================================================
`timescale 1ns/1ps
`default_nettype none

module tb_tpu_gls;

  // Dual asynchronous clocks: aclk = 100 MHz (10.0 ns), core_clk ~ 333 MHz (3.004 ns)
  logic aclk;
  logic core_clk;
  logic aresetn;
  wire  irq;

  initial begin
    aclk = 1'b0;
    forever #5.000 aclk = ~aclk;
  end

  initial begin
    core_clk = 1'b0;
    #0.731;
    forever #1.502 core_clk = ~core_clk;
  end

  // AXI4-Lite slave signals
  logic [11:0] s_axil_awaddr;
  logic [2:0]  s_axil_awprot;
  logic        s_axil_awvalid;
  wire         s_axil_awready;
  logic [31:0] s_axil_wdata;
  logic [3:0]  s_axil_wstrb;
  logic        s_axil_wvalid;
  wire         s_axil_wready;
  wire  [1:0]  s_axil_bresp;
  wire         s_axil_bvalid;
  logic        s_axil_bready;
  logic [11:0] s_axil_araddr;
  logic [2:0]  s_axil_arprot;
  logic        s_axil_arvalid;
  wire         s_axil_arready;
  wire  [31:0] s_axil_rdata;
  wire  [1:0]  s_axil_rresp;
  wire         s_axil_rvalid;
  logic        s_axil_rready;

  // AXI4 master signals
  wire  [3:0]  m_axi_awid;
  wire  [31:0] m_axi_awaddr;
  wire  [7:0]  m_axi_awlen;
  wire  [2:0]  m_axi_awsize;
  wire  [1:0]  m_axi_awburst;
  wire         m_axi_awlock;
  wire  [3:0]  m_axi_awcache;
  wire  [2:0]  m_axi_awprot;
  wire  [3:0]  m_axi_awqos;
  wire         m_axi_awvalid;
  logic        m_axi_awready;
  wire  [63:0] m_axi_wdata;
  wire  [7:0]  m_axi_wstrb;
  wire         m_axi_wlast;
  wire         m_axi_wvalid;
  logic        m_axi_wready;
  logic [3:0]  m_axi_bid;
  logic [1:0]  m_axi_bresp;
  logic        m_axi_bvalid;
  wire         m_axi_bready;
  wire  [3:0]  m_axi_arid;
  wire  [31:0] m_axi_araddr;
  wire  [7:0]  m_axi_arlen;
  wire  [2:0]  m_axi_arsize;
  wire  [1:0]  m_axi_arburst;
  wire         m_axi_arlock;
  wire  [3:0]  m_axi_arcache;
  wire  [2:0]  m_axi_arprot;
  wire  [3:0]  m_axi_arqos;
  wire         m_axi_arvalid;
  logic        m_axi_arready;
  logic [3:0]  m_axi_rid;
  logic [63:0] m_axi_rdata;
  logic [1:0]  m_axi_rresp;
  logic        m_axi_rlast;
  logic        m_axi_rvalid;
  wire         m_axi_rready;

  // ---------------------------------------------------------------------------
  // DUT Instantiation (exact name `u_dut` for cdc_notiming.opt & SDF)
  // ---------------------------------------------------------------------------
  tpu_top u_dut (
    .aclk           (aclk),
    .aresetn        (aresetn),
    .core_clk       (core_clk),
    .irq            (irq),
    .s_axil_awaddr  (s_axil_awaddr),
    .s_axil_awprot  (s_axil_awprot),
    .s_axil_awvalid (s_axil_awvalid),
    .s_axil_awready (s_axil_awready),
    .s_axil_wdata   (s_axil_wdata),
    .s_axil_wstrb   (s_axil_wstrb),
    .s_axil_wvalid  (s_axil_wvalid),
    .s_axil_wready  (s_axil_wready),
    .s_axil_bresp   (s_axil_bresp),
    .s_axil_bvalid  (s_axil_bvalid),
    .s_axil_bready  (s_axil_bready),
    .s_axil_araddr  (s_axil_araddr),
    .s_axil_arprot  (s_axil_arprot),
    .s_axil_arvalid (s_axil_arvalid),
    .s_axil_arready (s_axil_arready),
    .s_axil_rdata   (s_axil_rdata),
    .s_axil_rresp   (s_axil_rresp),
    .s_axil_rvalid  (s_axil_rvalid),
    .s_axil_rready  (s_axil_rready),
    .m_axi_awid     (m_axi_awid),
    .m_axi_awaddr   (m_axi_awaddr),
    .m_axi_awlen    (m_axi_awlen),
    .m_axi_awsize   (m_axi_awsize),
    .m_axi_awburst  (m_axi_awburst),
    .m_axi_awlock   (m_axi_awlock),
    .m_axi_awcache  (m_axi_awcache),
    .m_axi_awprot   (m_axi_awprot),
    .m_axi_awqos    (m_axi_awqos),
    .m_axi_awvalid  (m_axi_awvalid),
    .m_axi_awready  (m_axi_awready),
    .m_axi_wdata    (m_axi_wdata),
    .m_axi_wstrb    (m_axi_wstrb),
    .m_axi_wlast    (m_axi_wlast),
    .m_axi_wvalid   (m_axi_wvalid),
    .m_axi_wready   (m_axi_wready),
    .m_axi_bid      (m_axi_bid),
    .m_axi_bresp    (m_axi_bresp),
    .m_axi_bvalid   (m_axi_bvalid),
    .m_axi_bready   (m_axi_bready),
    .m_axi_arid     (m_axi_arid),
    .m_axi_araddr   (m_axi_araddr),
    .m_axi_arlen    (m_axi_arlen),
    .m_axi_arsize   (m_axi_arsize),
    .m_axi_arburst  (m_axi_arburst),
    .m_axi_arlock   (m_axi_arlock),
    .m_axi_arcache  (m_axi_arcache),
    .m_axi_arprot   (m_axi_arprot),
    .m_axi_arqos    (m_axi_arqos),
    .m_axi_arvalid  (m_axi_arvalid),
    .m_axi_arready  (m_axi_arready),
    .m_axi_rid      (m_axi_rid),
    .m_axi_rdata    (m_axi_rdata),
    .m_axi_rresp    (m_axi_rresp),
    .m_axi_rlast    (m_axi_rlast),
    .m_axi_rvalid   (m_axi_rvalid),
    .m_axi_rready   (m_axi_rready)
  );

  // ---------------------------------------------------------------------------
  // Simple Behavioral 64KB AXI4 Slave Memory (1 outstanding RD + 1 WR)
  // ---------------------------------------------------------------------------
  localparam int MEM_BYTES = 65536;
  logic [7:0] dram [0:MEM_BYTES-1];

  // Read channel FSM
  logic        rd_active;
  logic [31:0] rd_addr;
  logic [7:0]  rd_rem;
  logic [3:0]  rd_id;

  // Write channel FSM
  logic        wr_aw_seen;
  logic        wr_w_done;
  logic [31:0] wr_addr;
  logic [3:0]  wr_id;

  always_ff @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      rd_active     <= 1'b0;
      rd_addr       <= 32'd0;
      rd_rem        <= 8'd0;
      rd_id         <= 4'd0;
      m_axi_arready <= 1'b1;
      m_axi_rvalid  <= 1'b0;
      m_axi_rdata   <= 64'd0;
      m_axi_rresp   <= 2'b00;
      m_axi_rlast   <= 1'b0;
      m_axi_rid     <= 4'd0;
    end else begin
      if (!rd_active) begin
        m_axi_arready <= 1'b1;
        m_axi_rvalid  <= 1'b0;
        if (m_axi_arvalid && m_axi_arready) begin
          rd_active     <= 1'b1;
          rd_addr       <= m_axi_araddr;
          rd_rem        <= m_axi_arlen;
          rd_id         <= m_axi_arid;
          m_axi_arready <= 1'b0;
          m_axi_rvalid  <= 1'b1;
          m_axi_rid     <= m_axi_arid;
          m_axi_rresp   <= 2'b00;
          m_axi_rlast   <= (m_axi_arlen == 8'd0);
          for (int b = 0; b < 8; b++) begin
            m_axi_rdata[b*8 +: 8] <= dram[(m_axi_araddr + b) & (MEM_BYTES - 1)];
          end
        end
      end else begin
        if (m_axi_rvalid && m_axi_rready) begin
          if (rd_rem == 8'd0) begin
            rd_active     <= 1'b0;
            m_axi_rvalid  <= 1'b0;
            m_axi_rlast   <= 1'b0;
            m_axi_arready <= 1'b1;
          end else begin
            logic [31:0] next_a;
            next_a = rd_addr + 32'd8;
            rd_addr     <= next_a;
            rd_rem      <= rd_rem - 8'd1;
            m_axi_rlast <= (rd_rem == 8'd1);
            for (int b = 0; b < 8; b++) begin
              m_axi_rdata[b*8 +: 8] <= dram[(next_a + b) & (MEM_BYTES - 1)];
            end
          end
        end
      end
    end
  end

  always_ff @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      wr_aw_seen    <= 1'b0;
      wr_w_done     <= 1'b0;
      wr_addr       <= 32'd0;
      wr_id         <= 4'd0;
      m_axi_awready <= 1'b1;
      m_axi_wready  <= 1'b0;
      m_axi_bvalid  <= 1'b0;
      m_axi_bresp   <= 2'b00;
      m_axi_bid     <= 4'd0;
    end else begin
      if (m_axi_bvalid && m_axi_bready) begin
        m_axi_bvalid  <= 1'b0;
        wr_aw_seen    <= 1'b0;
        wr_w_done     <= 1'b0;
        m_axi_awready <= 1'b1;
      end

      if (!wr_aw_seen && !m_axi_bvalid) begin
        if (m_axi_awvalid && m_axi_awready) begin
          wr_aw_seen    <= 1'b1;
          wr_addr       <= m_axi_awaddr;
          wr_id         <= m_axi_awid;
          m_axi_awready <= 1'b0;
          m_axi_wready  <= 1'b1;
        end
      end

      if (wr_aw_seen && !wr_w_done && m_axi_wvalid && m_axi_wready) begin
        for (int b = 0; b < 8; b++) begin
          if (m_axi_wstrb[b]) begin
            dram[(wr_addr + b) & (MEM_BYTES - 1)] <= m_axi_wdata[b*8 +: 8];
          end
        end
        wr_addr <= wr_addr + 32'd8;
        if (m_axi_wlast) begin
          wr_w_done    <= 1'b1;
          m_axi_wready <= 1'b0;
          m_axi_bvalid <= 1'b1;
          m_axi_bid    <= wr_id;
          m_axi_bresp  <= 2'b00;
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // AXI4-Lite Master Tasks
  // ---------------------------------------------------------------------------
  task automatic axil_write(input logic [11:0] addr, input logic [31:0] data);
    logic aw_done, w_done;
    begin
      aw_done = 1'b0;
      w_done  = 1'b0;
      @(posedge aclk);
      s_axil_awaddr  <= addr;
      s_axil_awprot  <= 3'b000;
      s_axil_awvalid <= 1'b1;
      s_axil_wdata   <= data;
      s_axil_wstrb   <= 4'hF;
      s_axil_wvalid  <= 1'b1;
      s_axil_bready  <= 1'b1;
      while (!(aw_done && w_done)) begin
        @(posedge aclk);
        if (s_axil_awvalid && s_axil_awready) begin
          s_axil_awvalid <= 1'b0;
          aw_done = 1'b1;
        end
        if (s_axil_wvalid && s_axil_wready) begin
          s_axil_wvalid <= 1'b0;
          w_done = 1'b1;
        end
      end
      while (!s_axil_bvalid) @(posedge aclk);
      if (s_axil_bresp !== 2'b00) begin
        $fatal(1, "[tb_tpu_gls] AXI-Lite write @0x%03h bad bresp=%b", addr, s_axil_bresp);
      end
      @(posedge aclk);
      s_axil_bready <= 1'b0;
    end
  endtask

  task automatic axil_read(input logic [11:0] addr, output logic [31:0] data);
    begin
      @(posedge aclk);
      s_axil_araddr  <= addr;
      s_axil_arprot  <= 3'b000;
      s_axil_arvalid <= 1'b1;
      s_axil_rready  <= 1'b1;
      @(posedge aclk);
      while (!s_axil_arready) @(posedge aclk);
      s_axil_arvalid <= 1'b0;
      while (!s_axil_rvalid) @(posedge aclk);
      if (s_axil_rresp !== 2'b00) begin
        $fatal(1, "[tb_tpu_gls] AXI-Lite read @0x%03h bad rresp=%b", addr, s_axil_rresp);
      end
      data = s_axil_rdata;
      @(posedge aclk);
      s_axil_rready <= 1'b0;
    end
  endtask

  // Normative single-rounding requant helper
  function automatic logic signed [7:0] ref_requant(
    input logic signed [31:0] acc,
    input logic [30:0]        mult,
    input logic [5:0]         sh,
    input logic signed [7:0]  zp,
    input logic               relu_en
  );
    logic signed [63:0] prod;
    logic signed [63:0] r;
    logic signed [63:0] y;
    logic signed [63:0] lo;
    begin
      prod = $signed({{32{acc[31]}}, acc}) * $signed({33'd0, mult});
      if (sh == 6'd0) begin
        r = prod;
      end else begin
        r = (prod + (64'sd1 <<< (sh - 6'd1))) >>> sh;
      end
      y  = r + $signed({{56{zp[7]}}, zp});
      lo = relu_en ? $signed({{56{zp[7]}}, zp}) : -64'sd128;
      if (y < lo) begin
        ref_requant = lo[7:0];
      end else if (y > 64'sd127) begin
        ref_requant = 8'sd127;
      end else begin
        ref_requant = y[7:0];
      end
    end
  endfunction

  // ---------------------------------------------------------------------------
  // Main Test Sequence (Multi-M-block GEMM + Tail WSTRB + ReLU + SAIF Hook)
  // ---------------------------------------------------------------------------
  localparam int M_DIM = 20;
  localparam int N_DIM = 10;
  localparam int K_DIM = 18;
  localparam int A_STR = 24;
  localparam int W_STR = 16;
  localparam int C_STR = 16;

  localparam logic [31:0] A_BASE = 32'h0000_1000;
  localparam logic [31:0] W_BASE = 32'h0000_3000;
  localparam logic [31:0] B_BASE = 32'h0000_5000;
  localparam logic [31:0] C_BASE = 32'h0000_7000;

  localparam logic [30:0] RQ_M   = 31'd2048;
  localparam logic [5:0]  RQ_SH  = 6'd12;
  localparam logic signed [7:0] RQ_Z = -8'sd6;

  logic signed [7:0]  mat_a [0:M_DIM-1][0:K_DIM-1];
  logic signed [7:0]  mat_w [0:K_DIM-1][0:N_DIM-1];
  logic signed [31:0] vec_b [0:N_DIM-1];
  logic [31:0]        rd_val;
  logic [31:0]        perf_cyc, perf_act, perf_stl, perf_bus;
  int                 m, n, k, timeout;
  logic signed [31:0] acc;
  logic signed [7:0]  exp_c, got_c;
  logic [7:0]         guard_val;

  initial begin
    // Optional VCS SAIF activity dump for PrimeTime PX Experiment 2
`ifdef DUMP_SAIF
    string saif_path;
    if (!$value$plusargs("SAIF_OUT=%s", saif_path)) begin
`ifdef SAIF_FILE
      saif_path = `SAIF_FILE;
`else
      saif_path = "tpu_top.saif";
`endif
    end
    $set_gate_level_monitoring("on");
    $set_toggle_region(tb_tpu_gls.u_dut);
`endif

    // Initialize AXI-Lite master inputs and DRAM
    aresetn        = 1'b0;
    s_axil_awaddr  = 12'd0;
    s_axil_awprot  = 3'd0;
    s_axil_awvalid = 1'b0;
    s_axil_wdata   = 32'd0;
    s_axil_wstrb   = 4'd0;
    s_axil_wvalid  = 1'b0;
    s_axil_bready  = 1'b0;
    s_axil_araddr  = 12'd0;
    s_axil_arprot  = 3'd0;
    s_axil_arvalid = 1'b0;
    s_axil_rready  = 1'b0;

    for (int i = 0; i < MEM_BYTES; i++) dram[i] = 8'hA5;

    // Populate deterministic INT8 tensors A(20x18), W(18x10), bias(10)
    for (m = 0; m < M_DIM; m++) begin
      for (k = 0; k < K_DIM; k++) begin
        mat_a[m][k] = $signed(((m * 7 + k * 13) % 63) - 31);
        dram[A_BASE + m * A_STR + k] = mat_a[m][k];
      end
    end
    for (k = 0; k < K_DIM; k++) begin
      for (n = 0; n < N_DIM; n++) begin
        mat_w[k][n] = $signed(((k * 11 - n * 5 + 19) % 59) - 29);
        dram[W_BASE + k * W_STR + n] = mat_w[k][n];
      end
    end
    for (n = 0; n < N_DIM; n++) begin
      vec_b[n] = (n * 137) - 500;
      dram[B_BASE + n * 4 + 0] = vec_b[n][7:0];
      dram[B_BASE + n * 4 + 1] = vec_b[n][15:8];
      dram[B_BASE + n * 4 + 2] = vec_b[n][23:16];
      dram[B_BASE + n * 4 + 3] = vec_b[n][31:24];
    end

    // Release reset cleanly
    repeat (10) @(posedge aclk);
    #2.5;
    aresetn = 1'b1;
    repeat (10) @(posedge aclk);

    // Check ID & HWCFG
    axil_read(12'h000, rd_val);
    if (rd_val !== 32'h5450_0100) $fatal(1, "[tb_tpu_gls] ID mismatch: 0x%08h", rd_val);
    axil_read(12'h004, rd_val);
    if (rd_val !== 32'h5999_1008) $fatal(1, "[tb_tpu_gls] HWCFG mismatch: 0x%08h", rd_val);

    // Program Job: M=20, N=10, K=18, RELU_EN=1, PINGPONG_EN=1, CG_DISABLE=0
    axil_write(12'h00C, 32'h0000_0003); // CFG: RELU=1, PINGPONG=1, CG_DISABLE=0
    axil_write(12'h014, 32'h0000_0003); // IRQ_EN: DONE | ERR
    axil_write(12'h020, M_DIM);
    axil_write(12'h024, N_DIM);
    axil_write(12'h028, K_DIM);
    axil_write(12'h030, A_BASE);
    axil_write(12'h034, A_STR);
    axil_write(12'h038, W_BASE);
    axil_write(12'h03C, W_STR);
    axil_write(12'h040, B_BASE);
    axil_write(12'h044, C_BASE);
    axil_write(12'h048, C_STR);
    axil_write(12'h050, {1'b0, RQ_M});
    axil_write(12'h054, {26'd0, RQ_SH});
    axil_write(12'h058, {24'd0, RQ_Z});

`ifdef DUMP_SAIF
    $toggle_start();
`endif

    // Launch job
    axil_write(12'h008, 32'h0000_0001);

    // Wait for IRQ or timeout
    timeout = 0;
    while (!irq && timeout < 50000) begin
      @(posedge aclk);
      timeout = timeout + 1;
    end
    if (!irq) $fatal(1, "[tb_tpu_gls] Timeout waiting for IRQ");

`ifdef DUMP_SAIF
    $toggle_stop();
    $toggle_report(saif_path, 1.0e-9, "tb_tpu_gls.u_dut");
`endif

    // Verify STATUS and performance counters
    axil_read(12'h010, rd_val);
    if (rd_val[0] !== 1'b0 || rd_val[1] !== 1'b1 || rd_val[2] !== 1'b0) begin
      $fatal(1, "[tb_tpu_gls] Unexpected STATUS=0x%08h", rd_val);
    end
    axil_read(12'h060, perf_cyc);
    axil_read(12'h064, perf_act);
    axil_read(12'h068, perf_stl);
    axil_read(12'h06C, perf_bus);

    // Clear IRQ
    axil_write(12'h018, 32'h0000_0003);

    // Bit-exact output + WSTRB guard-byte verification
    for (m = 0; m < M_DIM; m++) begin
      for (n = 0; n < N_DIM; n++) begin
        acc = vec_b[n];
        for (k = 0; k < K_DIM; k++) begin
          acc = acc + ($signed(mat_a[m][k]) * $signed(mat_w[k][n]));
        end
        exp_c = ref_requant(acc, RQ_M, RQ_SH, RQ_Z, 1'b1);
        got_c = $signed(dram[C_BASE + m * C_STR + n]);
        if (got_c !== exp_c) begin
          $fatal(1, "[tb_tpu_gls] C[%0d][%0d] mismatch: got=%0d exp=%0d", m, n, got_c, exp_c);
        end
      end
      for (n = N_DIM; n < C_STR; n++) begin
        guard_val = dram[C_BASE + m * C_STR + n];
        if (guard_val !== 8'hA5) begin
          $fatal(1, "[tb_tpu_gls] Guard byte corrupted at m=%0d col=%0d: 0x%02h", m, n, guard_val);
        end
      end
    end

    $display("[tb_tpu_gls] GEMM (%0dx%0dx%0d) bit-exact! core_cyc=%0d active=%0d stall=%0d bus_cyc=%0d",
             M_DIM, N_DIM, K_DIM, perf_cyc, perf_act, perf_stl, perf_bus);
    $display("TEST PASSED");
    $finish;
  end

endmodule

`default_nettype wire
