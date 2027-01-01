// =============================================================================
// async_fifo.sv — Cummings Style #1 Gray-code asynchronous FIFO (FWFT)
//
// Features:
//   - Power-of-2 DEPTH >= 4, parameterized WIDTH
//   - First-Word Fall-Through (FWFT) read data: combinational mem[raddr]
//   - Registered full/empty flags and registered pessimistic credit counters
//     (wfree in write domain, ravail in read domain) maintaining the exact
//     invariants wready == (wfree > 0) and rvalid == (ravail > 0) on every cycle
//   - Reset-safe across arbitrary wrst_n/rrst_n deassertion skew
//
// Normative SDC hook names:
//   wptr_gray_q, rptr_gray_q, u_sync_w2r, u_sync_r2w, mem
// =============================================================================
`default_nettype none

module async_fifo #(
  parameter int WIDTH = 64,
  parameter int DEPTH = 32   // power of 2, >= 4
) (
  input  wire                     wclk,
  input  wire                     wrst_n,
  input  wire [WIDTH-1:0]         wdata,
  input  wire                     wvalid,
  output wire                     wready,  // !full
  output wire [$clog2(DEPTH):0]   wfree,   // pessimistic free slots (0..DEPTH)
  input  wire                     rclk,
  input  wire                     rrst_n,
  output wire [WIDTH-1:0]         rdata,   // FWFT: combinational mem[raddr]
  output wire                     rvalid,  // !empty
  input  wire                     rready,
  output wire [$clog2(DEPTH):0]   ravail   // pessimistic available words (0..DEPTH)
);

  localparam int                ADDR_W  = $clog2(DEPTH);
  localparam int                PTR_W   = ADDR_W + 1;
  localparam logic [PTR_W-1:0]  DEPTH_U = DEPTH[PTR_W-1:0];

  // Compile-time parameter sanity check (DEPTH must be power of 2 and >= 4)
  generate
    if ((DEPTH < 4) || ((DEPTH & (DEPTH - 1)) != 0)) begin : g_bad_depth
      INVALID_DEPTH_MUST_BE_POW2_GE_4 u_invalid_param();
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Gray <-> Binary conversion helpers
  // ---------------------------------------------------------------------------
  function automatic logic [PTR_W-1:0] bin2gray(input logic [PTR_W-1:0] b);
    begin
      bin2gray = b ^ (b >> 1);
    end
  endfunction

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

  // ---------------------------------------------------------------------------
  // Flop-based FIFO storage array (FWFT combinational read)
  // ---------------------------------------------------------------------------
  logic [WIDTH-1:0] mem [0:DEPTH-1];

  // ---------------------------------------------------------------------------
  // Write-domain signals
  // ---------------------------------------------------------------------------
  logic [PTR_W-1:0] wptr_bin_q;
  logic [PTR_W-1:0] wptr_gray_q;
  logic             wfull_q;
  logic [PTR_W-1:0] wfree_q;

  wire  [PTR_W-1:0] rptr_gray_sync;
  logic [PTR_W-1:0] rptr_bin_sync;
  logic [PTR_W-1:0] wptr_bin_next;
  logic [PTR_W-1:0] wptr_gray_next;
  logic             wfull_next;
  logic [PTR_W-1:0] wused_next;
  logic [PTR_W-1:0] wfree_next;
  wire              wpush;
  wire  [ADDR_W-1:0] waddr;

  // ---------------------------------------------------------------------------
  // Read-domain signals
  // ---------------------------------------------------------------------------
  logic [PTR_W-1:0] rptr_bin_q;
  logic [PTR_W-1:0] rptr_gray_q;
  logic             rempty_q;
  logic [PTR_W-1:0] ravail_q;

  wire  [PTR_W-1:0] wptr_gray_sync;
  logic [PTR_W-1:0] wptr_bin_sync;
  logic [PTR_W-1:0] rptr_bin_next;
  logic [PTR_W-1:0] rptr_gray_next;
  logic             rempty_next;
  logic [PTR_W-1:0] ravail_next;
  wire              rpop;
  wire  [ADDR_W-1:0] raddr;

  // ---------------------------------------------------------------------------
  // Cross-domain Gray pointer synchronizers
  // ---------------------------------------------------------------------------
  sync_2ff #(
    .WIDTH   (PTR_W),
    .RST_VAL ({PTR_W{1'b0}})
  ) u_sync_r2w (
    .clk   (wclk),
    .rst_n (wrst_n),
    .d     (rptr_gray_q),
    .q     (rptr_gray_sync)
  );

  sync_2ff #(
    .WIDTH   (PTR_W),
    .RST_VAL ({PTR_W{1'b0}})
  ) u_sync_w2r (
    .clk   (rclk),
    .rst_n (rrst_n),
    .d     (wptr_gray_q),
    .q     (wptr_gray_sync)
  );

  // ---------------------------------------------------------------------------
  // Write-domain logic
  // ---------------------------------------------------------------------------
  assign wready = !wfull_q;
  assign wfree  = wfree_q;
  assign wpush  = wvalid && !wfull_q;
  assign waddr  = wptr_bin_q[ADDR_W-1:0];

  always_comb begin
    rptr_bin_sync  = gray2bin(rptr_gray_sync);
    wptr_bin_next  = wptr_bin_q + {{ADDR_W{1'b0}}, wpush};
    wptr_gray_next = bin2gray(wptr_bin_next);
    wfull_next     = (wptr_gray_next == {~rptr_gray_sync[PTR_W-1:PTR_W-2],
                                          rptr_gray_sync[PTR_W-3:0]});
    wused_next     = wptr_bin_next - rptr_bin_sync;
    wfree_next     = DEPTH_U - wused_next;
  end

  integer mem_idx;
  always_ff @(posedge wclk or negedge wrst_n) begin
    if (!wrst_n) begin
      wptr_bin_q  <= '0;
      wptr_gray_q <= '0;
      wfull_q     <= 1'b0;
      wfree_q     <= DEPTH_U;
      for (mem_idx = 0; mem_idx < DEPTH; mem_idx = mem_idx + 1) begin
        mem[mem_idx] <= '0;
      end
    end else begin
      wptr_bin_q  <= wptr_bin_next;
      wptr_gray_q <= wptr_gray_next;
      wfull_q     <= wfull_next;
      wfree_q     <= wfree_next;
      if (wpush) begin
        mem[waddr] <= wdata;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Read-domain logic
  // ---------------------------------------------------------------------------
  assign rvalid = !rempty_q;
  assign ravail = ravail_q;
  assign rpop   = !rempty_q && rready;
  assign raddr  = rptr_bin_q[ADDR_W-1:0];
  assign rdata  = mem[raddr];

  always_comb begin
    wptr_bin_sync  = gray2bin(wptr_gray_sync);
    rptr_bin_next  = rptr_bin_q + {{ADDR_W{1'b0}}, rpop};
    rptr_gray_next = bin2gray(rptr_bin_next);
    rempty_next    = (rptr_gray_next == wptr_gray_sync);
    ravail_next    = wptr_bin_sync - rptr_bin_next;
  end

  always_ff @(posedge rclk or negedge rrst_n) begin
    if (!rrst_n) begin
      rptr_bin_q  <= '0;
      rptr_gray_q <= '0;
      rempty_q    <= 1'b1;
      ravail_q    <= '0;
    end else begin
      rptr_bin_q  <= rptr_bin_next;
      rptr_gray_q <= rptr_gray_next;
      rempty_q    <= rempty_next;
      ravail_q    <= ravail_next;
    end
  end

endmodule

`default_nettype wire
