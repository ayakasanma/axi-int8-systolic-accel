# =============================================================================
# flow/pnr/icc2/03_place.tcl
# ICC2 Stage 3: Congestion-Driven & Multi-Vt Leakage-Aware Placement (`place_opt`).
# =============================================================================

if {![info exists ::FLOW_ICC2_ENV_LOADED]} {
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
}

flow_banner "ICC2 Stage 03 — Placement & Pre-CTS Opt (VT=$VT_MODE | FP=$FP_MODE)"

# Placement & congestion optimization options
set_app_options -name place.coarse.continue_on_missing_scandef -value true
set_app_options -name place_opt.flow.enable_ccd                 -value false
set_app_options -name place.coarse.congestion_driven_max_util   -value 0.85
set_app_options -name place_opt.congestion.effort               -value high
set_app_options -name opt.power.mode                            -value leakage
set_app_options -name opt.common.max_fanout                     -value $MAX_FANOUT

if {$VT_MODE eq "mix"} {
    set_app_options -name opt.power.leakage_type -value average
}

# Preserve CDC synchronizer cells close together (minimize inter-stage wire delay)
foreach sync_pat {u_rst_sync_bus u_rst_sync_core u_cfg_cdc/u_req_sync u_cfg_cdc/u_ack_sync u_done_cdc/u_req_sync u_done_cdc/u_ack_sync u_in_fifo/u_sync_w2r u_in_fifo/u_sync_r2w u_out_fifo/u_sync_w2r u_out_fifo/u_sync_r2w u_core_busy_sync} {
    set pair [get_cells -quiet -hier "${sync_pat}/*"]
    if {[sizeof_collection $pair] > 1} {
        create_rp_group -name "rp_[string map {/ _} $sync_pat]" -columns 2 -rows 1
    }
}

place_opt

redirect -file [file join $PNR_RPT_DIR 03_place_qor.rpt]        { report_qor -summary }
redirect -file [file join $PNR_RPT_DIR 03_place_congestion.rpt] { report_congestion -rerun_global_router }
redirect -file [file join $PNR_RPT_DIR 03_place_util.rpt]       { report_utilization }

save_block -as "${TOP}:03_place"
flow_info "ICC2 Stage 03 saved as ${TOP}:03_place"
