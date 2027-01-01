`default_nettype none

// =============================================================================
// Post-Processing Unit (PPU): 8 parallel lanes, 4-stage stall-free pipeline
//   Normative fixed-point requantization (survey_2 §4.2, D4):
//     prod = int64(acc) * int64(uint64(rq_mult))        [Stage 1-2: 32x16 + 32x15]
//     r    = (sh==0) ? prod : (prod + (1<<(sh-1)))>>>sh [Stage 3: round-half-up +inf]
//     y    = r + sext64(rq_zp)                          [Stage 4: +zp, ReLU, clamp]
//     lo   = relu_en ? sext64(rq_zp) : -128 ; hi = 127
//     C    = (c < n_valid) ? int8(clamp(y, lo, hi)) : 8'h00
// =============================================================================
module ppu #(
  parameter int ARRAY_DIM  = 8,
  parameter int ACC_W      = 32,
  parameter int ELEM_W     = 8,
  parameter int OUT_ADDR_W = 9
) (
  input  wire                        clk,
  input  wire                        rst_n,
  input  wire                        cg_disable,
  // Job-level requantization config (quasi-static during active job)
  input  wire [30:0]                 rq_mult,
  input  wire [5:0]                  rq_shift,
  input  wire signed [7:0]           rq_zp,
  input  wire                        relu_en,
  // Input from acc_buf
  input  wire                        in_valid,
  input  wire [OUT_ADDR_W-1:0]       in_out_addr,
  input  wire [$clog2(ARRAY_DIM):0]  in_n_valid,
  input  wire                        in_last,
  input  wire [ARRAY_DIM*ACC_W-1:0]  in_acc,
  // Output to u_out SRAM write port
  output wire                        out_valid,
  output wire [OUT_ADDR_W-1:0]       out_addr,
  output wire                        out_last,
  output wire [ARRAY_DIM*ELEM_W-1:0] out_data
);

  localparam int NVAL_W = $clog2(ARRAY_DIM) + 1;

  // Valid & control flags stay on ungated clk so out_valid always clears cleanly
  logic s1_valid_q, s2_valid_q, s3_valid_q, out_valid_q;
  logic s1_last_q,  s2_last_q,  s3_last_q,  out_last_q;
  logic [OUT_ADDR_W-1:0] s1_addr_q, s2_addr_q, s3_addr_q, out_addr_q;
  logic [NVAL_W-1:0]     s1_nval_q, s2_nval_q, s3_nval_q;

  // ICG for heavy 8-lane 64-bit datapath flops (~2000 FFs)
  wire ppu_dp_en = in_valid || s1_valid_q || s2_valid_q || s3_valid_q || cg_disable;
  wire gclk_ppu;

  icg_cell u_icg_ppu (
    .clk  (clk),
    .en   (ppu_dp_en),
    .te   (1'b0),
    .gclk (gclk_ppu)
  );

  // Shared rounding / clamping constants
  wire [5:0]         sh_m1     = (rq_shift == 6'd0) ? 6'd0 : (rq_shift - 6'd1);
  wire signed [63:0] rnd_const = (rq_shift == 6'd0) ? 64'sd0 : (64'sd1 <<< sh_m1);
  wire signed [63:0] zp_ext    = {{56{rq_zp[7]}}, rq_zp};
  wire signed [63:0] lo_lim    = relu_en ? zp_ext : -64'sd128;
  wire signed [63:0] hi_lim    = 64'sd127;

  // Per-lane 4-stage pipeline generated cleanly for full tool portability
  wire [ARRAY_DIM*ELEM_W-1:0] out_data_lanes;

  genvar gc;
  generate
    for (gc = 0; gc < ARRAY_DIM; gc = gc + 1) begin : gen_lane
      localparam logic [NVAL_W-1:0] COL_IDX = gc[NVAL_W-1:0];

      logic signed [48:0] s1_plo_q;
      logic signed [47:0] s1_phi_q;
      logic signed [63:0] s2_prod_q;
      logic signed [63:0] s3_r_q;
      logic [ELEM_W-1:0]  out_byte_q;

      // Stage 1 combinational: exact split 32b signed * (16b lo + 15b hi)
      wire signed [ACC_W-1:0] acc_s  = signed'(in_acc[gc*ACC_W +: ACC_W]);
      wire signed [48:0]      acc_49 = {{17{acc_s[ACC_W-1]}}, acc_s};
      wire signed [48:0]      mlo_49 = signed'({33'd0, rq_mult[15:0]});
      wire signed [47:0]      acc_48 = {{16{acc_s[ACC_W-1]}}, acc_s};
      wire signed [47:0]      mhi_48 = signed'({33'd0, rq_mult[30:16]});
      wire signed [48:0]      s1_plo_c = acc_49 * mlo_49;
      wire signed [47:0]      s1_phi_c = acc_48 * mhi_48;

      // Stage 2 combinational: exact 64-bit signed product
      wire signed [63:0] plo_ext   = {{15{s1_plo_q[48]}}, s1_plo_q};
      wire signed [63:0] phi_sh    = signed'({s1_phi_q, 16'd0});
      wire signed [63:0] s2_prod_c = plo_ext + phi_sh;

      // Stage 3 combinational: round-half-up (toward +inf) + arithmetic right shift
      wire signed [63:0] sum_rnd = s2_prod_q + rnd_const;
      wire signed [63:0] s3_r_c  = (rq_shift == 6'd0) ? s2_prod_q : (sum_rnd >>> rq_shift);

      // Stage 4 combinational: add zero-point, ReLU floor / INT8 clamp, lane mask
      wire signed [63:0] y_val = s3_r_q + zp_ext;
      logic [ELEM_W-1:0] q_byte;
      always_comb begin
        if (y_val < lo_lim) begin
          q_byte = lo_lim[7:0];
        end else if (y_val > hi_lim) begin
          q_byte = 8'h7f;
        end else begin
          q_byte = y_val[7:0];
        end
      end
      wire [ELEM_W-1:0] s4_byte_c = (COL_IDX < s3_nval_q) ? q_byte : 8'h00;

      always_ff @(posedge gclk_ppu or negedge rst_n) begin
        if (!rst_n) begin
          s1_plo_q   <= '0;
          s1_phi_q   <= '0;
          s2_prod_q  <= '0;
          s3_r_q     <= '0;
          out_byte_q <= '0;
        end else begin
`ifdef ICG_AS_ENABLE
          if (ppu_dp_en) begin
            s1_plo_q   <= s1_plo_c;
            s1_phi_q   <= s1_phi_c;
            s2_prod_q  <= s2_prod_c;
            s3_r_q     <= s3_r_c;
            out_byte_q <= s4_byte_c;
          end
`else
          s1_plo_q   <= s1_plo_c;
          s1_phi_q   <= s1_phi_c;
          s2_prod_q  <= s2_prod_c;
          s3_r_q     <= s3_r_c;
          out_byte_q <= s4_byte_c;
`endif
        end
      end

      assign out_data_lanes[gc*ELEM_W +: ELEM_W] = out_byte_q;
    end
  endgenerate

  // Control / valid pipeline on ungated clk
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s1_valid_q  <= 1'b0;
      s2_valid_q  <= 1'b0;
      s3_valid_q  <= 1'b0;
      out_valid_q <= 1'b0;
      s1_last_q   <= 1'b0;
      s2_last_q   <= 1'b0;
      s3_last_q   <= 1'b0;
      out_last_q  <= 1'b0;
      s1_addr_q   <= '0;
      s2_addr_q   <= '0;
      s3_addr_q   <= '0;
      out_addr_q  <= '0;
      s1_nval_q   <= '0;
      s2_nval_q   <= '0;
      s3_nval_q   <= '0;
    end else begin
      s1_valid_q  <= in_valid;
      s1_last_q   <= in_last;
      s1_addr_q   <= in_out_addr;
      s1_nval_q   <= in_n_valid;

      s2_valid_q  <= s1_valid_q;
      s2_last_q   <= s1_last_q;
      s2_addr_q   <= s1_addr_q;
      s2_nval_q   <= s1_nval_q;

      s3_valid_q  <= s2_valid_q;
      s3_last_q   <= s2_last_q;
      s3_addr_q   <= s2_addr_q;
      s3_nval_q   <= s2_nval_q;

      out_valid_q <= s3_valid_q;
      out_last_q  <= s3_last_q;
      out_addr_q  <= s3_addr_q;
    end
  end

  assign out_valid = out_valid_q;
  assign out_addr  = out_addr_q;
  assign out_last  = out_last_q;
  assign out_data  = out_data_lanes;

endmodule

`default_nettype wire
