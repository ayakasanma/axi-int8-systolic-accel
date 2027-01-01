# =============================================================================
# flow/config/design.tcl
# Central design knobs & canonical hierarchy contracts for tpu_top.
# Every parameter can be overridden via environment variables from flow/Makefile
# or the Experiments 1-3 driver scripts.
# =============================================================================

set _this_dir [file dirname [file normalize [info script]]]
set FLOW_DIR  [file normalize [file join $_this_dir ..]]
set REPO_ROOT [get_env_or REPO_ROOT [file normalize [file join $FLOW_DIR ..]]]

# --- Top-level identity ---
set TOP          [get_env_or TOP "tpu_top"]
set RTL_FILELIST [get_env_or RTL_FILELIST [file join $REPO_ROOT rtl filelist_synth.f]]

# --- Clock frequency targets (MHz) — Decision D3 ---
# Bus domain (aclk): 200 MHz (5.0 ns) synthesis/signoff target
# Core domain (core_clk): 400 MHz (2.5 ns) target; 500 MHz (2.0 ns) stretch
set BUS_MHZ      [expr {double([get_env_or BUS_MHZ  200.0])}]
set CORE_MHZ     [expr {double([get_env_or CORE_MHZ 400.0])}]

# --- Experiment 2 knobs (Low-Power: ICG + Multi-Vt) ---
# VT_MODE: rvt_only | rvt_hvt | mix (HVT + RVT + LVT)
set VT_MODE      [get_env_or VT_MODE "mix"]
set LVT_MAX_PCT  [expr {int([get_env_or LVT_MAX_PCT 15])}]
# ICG_EN: 1 (compile_ultra -gate_clock + SAED32 CGLPPRX2_RVT) | 0 (no ICG)
set ICG_EN       [expr {int([get_env_or ICG_EN 1])}]

# --- Experiment 1 knobs (Floorplan A vs B) ---
# FP_MODE: clustered (A: naive clustered macros) | symmetric (B: perimeter-symmetric)
set FP_MODE      [get_env_or FP_MODE "symmetric"]
set UTIL_TARGET  [expr {double([get_env_or UTIL_TARGET 0.60])}]
set CORE_ASPECT  [expr {double([get_env_or CORE_ASPECT 1.0])}]
set CORE_MARGIN  [expr {double([get_env_or CORE_MARGIN 18.0])}]
set SRAM_HALO    [expr {double([get_env_or SRAM_HALO 8.0])}]
set SRAM_CHANNEL [expr {double([get_env_or SRAM_CHANNEL 22.0])}]

# --- Flow stage & corner context ---
# STAGE: syn | pnr | sta
set STAGE        [get_env_or STAGE "syn"]
# CORNER: ss (setup) | ff (hold) | tt (typical)
set CORNER       [get_env_or CORNER "ss"]
set TAG          [get_env_or TAG "default"]
set RUN_DIR      [get_env_or RUN_DIR [file join $FLOW_DIR runs $TAG]]

# --- Clocking / I/O margin parameters ---
set CLK_UNCERT_SETUP [expr {double([get_env_or CLK_UNCERT_SETUP 0.10])}]
set CLK_UNCERT_HOLD  [expr {double([get_env_or CLK_UNCERT_HOLD  0.05])}]
set CLK_TRANS_PRECTS [expr {double([get_env_or CLK_TRANS_PRECTS 0.10])}]
set IO_DELAY_FRAC    [expr {double([get_env_or IO_DELAY_FRAC    0.35])}]
set OUTPUT_LOAD_PF   [expr {double([get_env_or OUTPUT_LOAD_PF   0.015])}]
set MAX_TRANS_NS     [expr {double([get_env_or MAX_TRANS_NS     0.25])}]
set MAX_FANOUT       [expr {int([get_env_or MAX_FANOUT          32])}]

# --- Power / Ground net names (SAED32 standard) ---
set PG_VDD_NET "VDD"
set PG_VSS_NET "VSS"

# --- Routing layer bounds (SAED32 1P9M: M1/3/5/7/9 H, M2/4/6/8 V) ---
set MIN_ROUTING_LAYER "M2"
set MAX_ROUTING_LAYER "M7"
set PG_RING_V_LAYER   "M8"
set PG_RING_H_LAYER   "M9"
set PG_MESH_V_LAYER   "M8"
set PG_MESH_H_LAYER   "M9"

# --- Canonical RTL hierarchy paths (MUST match M1/M2/M3/M4 contracts verbatim!) ---
# 8 physical SRAM1RW512x32 instances forming the 4 logical 64-bit buffers
set SRAM_MACRO_INSTS [list \
    u_core/u_act0/u_sram_lo \
    u_core/u_act0/u_sram_hi \
    u_core/u_act1/u_sram_lo \
    u_core/u_act1/u_sram_hi \
    u_core/u_wgt/u_sram_lo  \
    u_core/u_wgt/u_sram_hi  \
    u_core/u_out/u_sram_lo  \
    u_core/u_out/u_sram_hi  \
]

# CDC synchronizer cells that MUST preserve names across DC change_names & PnR
set CDC_SYNC_PATTERNS [list \
    u_rst_sync_bus/rst_meta_q* \
    u_rst_sync_bus/rst_sync_q* \
    u_rst_sync_core/rst_meta_q* \
    u_rst_sync_core/rst_sync_q* \
    u_cfg_cdc/u_req_sync/meta_q* \
    u_cfg_cdc/u_req_sync/sync_q* \
    u_cfg_cdc/u_ack_sync/meta_q* \
    u_cfg_cdc/u_ack_sync/sync_q* \
    u_done_cdc/u_req_sync/meta_q* \
    u_done_cdc/u_req_sync/sync_q* \
    u_done_cdc/u_ack_sync/meta_q* \
    u_done_cdc/u_ack_sync/sync_q* \
    u_in_fifo/u_sync_w2r/meta_q* \
    u_in_fifo/u_sync_w2r/sync_q* \
    u_in_fifo/u_sync_r2w/meta_q* \
    u_in_fifo/u_sync_r2w/sync_q* \
    u_out_fifo/u_sync_w2r/meta_q* \
    u_out_fifo/u_sync_w2r/sync_q* \
    u_out_fifo/u_sync_r2w/meta_q* \
    u_out_fifo/u_sync_r2w/sync_q* \
    u_core_busy_sync/meta_q* \
    u_core_busy_sync/sync_q* \
]

# CDC source registers referenced by SDC set_max_delay hooks
set CDC_SRC_PATTERNS [list \
    u_in_fifo/wptr_gray_q* \
    u_in_fifo/rptr_gray_q* \
    u_out_fifo/wptr_gray_q* \
    u_out_fifo/rptr_gray_q* \
    u_cfg_cdc/req_tgl_q* \
    u_cfg_cdc/ack_tgl_q* \
    u_cfg_cdc/data_q* \
    u_done_cdc/req_tgl_q* \
    u_done_cdc/ack_tgl_q* \
    u_done_cdc/data_q* \
]

# Validate enum knobs early
if {$VT_MODE ni {rvt_only rvt_hvt mix}} {
    flow_error "Invalid VT_MODE='$VT_MODE' (expected: rvt_only | rvt_hvt | mix)"
}
if {$FP_MODE ni {clustered symmetric}} {
    flow_error "Invalid FP_MODE='$FP_MODE' (expected: clustered | symmetric)"
}
if {$STAGE ni {syn pnr sta}} {
    flow_error "Invalid STAGE='$STAGE' (expected: syn | pnr | sta)"
}
if {$CORNER ni {ss ff tt}} {
    flow_error "Invalid CORNER='$CORNER' (expected: ss | ff | tt)"
}
