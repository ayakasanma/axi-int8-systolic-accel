# =============================================================================
# flow/pnr/icc2/05_route.tcl
# ICC2 Stage 5: Detailed Routing, Antenna Fixing, SI-Aware Post-Route Setup &
# Hold Closure (`route_auto` + `route_opt`).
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

flow_banner "ICC2 Stage 05 — Routing, Antenna & Post-Route MMMC Closure (FP=$FP_MODE)"

# Load SAED32 antenna rules if present
if {$SAED32_ANTENNA_TCL ne "" && ([file exists $SAED32_ANTENNA_TCL] || ([info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE))} {
    flow_info "Loading SAED32 antenna rules: $SAED32_ANTENNA_TCL"
    if {![info exists ::FLOW_LINT_MODE] || !$::FLOW_LINT_MODE} {
        source $SAED32_ANTENNA_TCL
    }
    set_app_options -name route.detail.antenna -value true
}

# Routing options: timing-driven, crosstalk-driven, double-via insertion
set_app_options -name route.global.timing_driven       -value true
set_app_options -name route.track.timing_driven        -value true
set_app_options -name route.detail.timing_driven       -value true
set_app_options -name route.track.crosstalk_driven     -value true
set_app_options -name time.si_enable_analysis          -value true
set_app_options -name route_opt.flow.xtalk_reduction   -value true
set_app_options -name opt.hold.effort                  -value high

# Global + track + detail routing
route_auto -max_detail_route_iterations 40

# Post-route MMMC setup + hold + SI + leakage optimization
route_opt
route_opt -incremental

# Experiment 1 key metrics: post-route WNS, wirelength, congestion overflow %, DRC
redirect -file [file join $PNR_RPT_DIR qor.rpt]        { report_qor -summary; report_qor }
redirect -file [file join $PNR_RPT_DIR routing.rpt]    { report_design -routing }
redirect -file [file join $PNR_RPT_DIR congestion.rpt] { report_congestion }
redirect -file [file join $PNR_RPT_DIR timing_ss.rpt]  { report_timing -scenarios func_ss_cmax -delay_type max -max_paths 25 -input_pins -nets -transition_time -capacitance -nosplit }
redirect -file [file join $PNR_RPT_DIR timing_ff.rpt]  { report_timing -scenarios func_ff_cmin -delay_type min -max_paths 25 -input_pins -nets -nosplit }
redirect -file [file join $PNR_RPT_DIR vth.rpt]        { report_threshold_voltage_group -nosplit }

save_block -as "${TOP}:05_route"
flow_info "ICC2 Stage 05 saved as ${TOP}:05_route"
