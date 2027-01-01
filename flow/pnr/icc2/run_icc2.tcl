# =============================================================================
# flow/pnr/icc2/run_icc2.tcl
# Master ICC2 PnR Driver (Stages 01 -> 06) for tpu_top on SAED32.
#
# Run on UIUC VM:
#   icc2_shell -f flow/pnr/icc2/run_icc2.tcl | tee flow/runs/<TAG>/logs/icc2.log
# =============================================================================

set _icc2_dir [file dirname [file normalize [info script]]]
set FLOW_DIR  [file normalize [file join $_icc2_dir .. ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
set STAGE "pnr"
set ::env(STAGE) "pnr"
source [file join $FLOW_DIR config design.tcl]
load_saed32_paths $FLOW_DIR

flow_init_run_dirs $RUN_DIR
set PNR_RPT_DIR [file join $RUN_DIR reports pnr]
set OUT_DIR     [file join $RUN_DIR outputs]
set NDM_LIB     [file join $RUN_DIR work_icc2 "${TOP}.nlib"]
ensure_dir $PNR_RPT_DIR
ensure_dir [file join $RUN_DIR work_icc2]
set ::FLOW_ICC2_ENV_LOADED 1

flow_banner "ICC2 Full PnR Flow: TOP=$TOP | FP_MODE=$FP_MODE | VT=$VT_MODE | ICG=$ICG_EN"

foreach stage_tcl {01_init.tcl 02_floorplan.tcl 03_place.tcl 04_cts.tcl 05_route.tcl 06_finish.tcl} {
    set t0 [clock seconds]
    source [file join $_icc2_dir $stage_tcl]
    set dt [expr {[clock seconds] - $t0}]
    flow_info "Completed $stage_tcl in ${dt}s"
}

quit
