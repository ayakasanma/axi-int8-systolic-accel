`default_nettype none

package tpu_pkg;

  // Core architectural constants
  localparam int ARRAY_DIM = 8;
  localparam int DATA_W    = 64;
  localparam int ELEM_W    = 8;
  localparam int PSUM_W    = 20;
  localparam int ACC_W     = 32;

  // cfg_data[95:0] bit-field layout (normative contract with M2/M3/M4)
  localparam int CFG_M_LSB        = 0;
  localparam int CFG_M_MSB        = 15;
  localparam int CFG_N_LSB        = 16;
  localparam int CFG_N_MSB        = 31;
  localparam int CFG_K_LSB        = 32;
  localparam int CFG_K_MSB        = 47;
  localparam int CFG_RQ_MULT_LSB  = 48;
  localparam int CFG_RQ_MULT_MSB  = 78;
  localparam int CFG_RQ_SHIFT_LSB = 79;
  localparam int CFG_RQ_SHIFT_MSB = 84;
  localparam int CFG_RQ_ZP_LSB    = 85;
  localparam int CFG_RQ_ZP_MSB    = 92;
  localparam int CFG_RELU_EN_BIT  = 93;
  localparam int CFG_PP_EN_BIT    = 94;
  localparam int CFG_CG_DIS_BIT   = 95;

  // done_data[95:0] bit-field layout (normative contract with M2/M3/M4)
  localparam int DONE_CYCLES_LSB  = 0;
  localparam int DONE_CYCLES_MSB  = 31;
  localparam int DONE_ACTIVE_LSB  = 32;
  localparam int DONE_ACTIVE_MSB  = 63;
  localparam int DONE_STALL_LSB   = 64;
  localparam int DONE_STALL_MSB   = 95;

endpackage

`default_nettype wire
