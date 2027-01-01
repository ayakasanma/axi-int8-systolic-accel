// =============================================================================
// sync_2ff.sv — Parameterized 2-FF clock-domain-crossing synchronizer
//
// Normative SDC / dont_touch hook names:
//   - meta_q : first-stage metastability-catching flip-flop
//   - sync_q : second-stage synchronized output flip-flop
//
// Optional simulation-only metastability jitter (`ifdef CDC_JITTER, excluded
// under SYNTHESIS and FORMAL): injects deterministic pseudo-random 0-or-1
// destination-cycle delay before meta_q while preserving monotonic Gray-code
// sampling across arbitrary clock ratios.
// =============================================================================
`default_nettype none

module sync_2ff #(
  parameter int                 WIDTH   = 1,
  parameter logic [WIDTH-1:0]   RST_VAL = '0
) (
  input  wire             clk,
  input  wire             rst_n,
  input  wire [WIDTH-1:0] d,
  output wire [WIDTH-1:0] q
);

  logic [WIDTH-1:0] meta_d;
  logic [WIDTH-1:0] meta_q;
  logic [WIDTH-1:0] sync_q;

`ifdef CDC_JITTER
`ifndef SYNTHESIS
`ifndef FORMAL
  localparam logic [15:0] LFSR_SEED = (16'hACE1 ^ WIDTH[15:0]) | 16'h0001;

  logic [WIDTH-1:0] d_prev_q;
  logic [15:0]      lfsr_q;
  logic [WIDTH-1:0] d_diff;
  logic [WIDTH-1:0] d_jittered;
  integer           chg_cnt;
  integer           bit_idx;

  // Deterministic maximal-length 16-bit LFSR (x^16 + x^14 + x^13 + x^11 + 1)
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      d_prev_q <= RST_VAL;
      lfsr_q   <= LFSR_SEED;
    end else begin
      d_prev_q <= d;
      lfsr_q   <= {lfsr_q[14:0], lfsr_q[15] ^ lfsr_q[13] ^ lfsr_q[12] ^ lfsr_q[10]};
    end
  end

  always_comb begin
    d_diff  = d ^ d_prev_q;
    chg_cnt = 0;
    for (bit_idx = 0; bit_idx < WIDTH; bit_idx = bit_idx + 1) begin
      if (d_diff[bit_idx]) begin
        chg_cnt = chg_cnt + 1;
      end
    end

    if (chg_cnt > 1) begin
      // Fast-source Gray pointer advanced >1 step during one dst_clk period:
      // apply coherent 0-or-1 dst_clk cycle delay so sampled state stays on
      // the monotonic Gray trajectory without unphysical multi-cycle tearing.
      d_jittered = lfsr_q[0] ? d_prev_q : d;
    end else begin
      // Single-bit signal or <=1-bit Gray transition: per-bit 0/1-cycle delay.
      for (bit_idx = 0; bit_idx < WIDTH; bit_idx = bit_idx + 1) begin
        d_jittered[bit_idx] = lfsr_q[bit_idx % 16] ? d_prev_q[bit_idx] : d[bit_idx];
      end
    end
  end

  assign meta_d = d_jittered;
`else
  assign meta_d = d;
`endif
`else
  assign meta_d = d;
`endif
`else
  assign meta_d = d;
`endif

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      meta_q <= RST_VAL;
      sync_q <= RST_VAL;
    end else begin
      meta_q <= meta_d;
      sync_q <= meta_q;
    end
  end

  assign q = sync_q;

endmodule

`default_nettype wire
