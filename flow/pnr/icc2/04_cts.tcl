# =============================================================================
# flow/pnr/icc2/04_cts.tcl
# ICC2 Stage 4: Dual-Clock CTS with ICG Cells & Post-CTS MMMC Hold/Setup Closure.
#
# Key PD details:
#   - Separate skew groups for `aclk` (200 MHz) and `core_clk` (400 MHz) — never
#     balance across asynchronous domains.
#   - Clock NDR (double spacing on M3–M7) for SI/crosstalk immunity.
#   - Includes SAED32 ICG cells (`CGLPPRX2_RVT`, `CGLPPRX8_RVT`) in CTS refs.
#   - Switches to propagated clocks and re-enables `DELLN*` hold-delay cells
#     strictly for FF-corner hold closure (`func_ff_cmin`).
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

flow_banner "ICC2 Stage 04 — Dual-Clock CTS (aclk + core_clk) & Post-CTS MMMC Hold Opt"

# Clock tree Non-Default Rule (double spacing on M3–M7)
create_routing_rule clock_double_spacing \
    -spacings {M3 0.12 M4 0.12 M5 0.12 M6 0.12 M7 0.12} \
    -widths   {M3 0.112 M4 0.112 M5 0.112 M6 0.112 M7 0.112}

set_clock_routing_rules -net_type root     -rules clock_double_spacing -min_routing_layer M4 -max_routing_layer M7
set_clock_routing_rules -net_type internal -rules clock_double_spacing -min_routing_layer M3 -max_routing_layer M7
set_clock_routing_rules -net_type sink     -default_rule               -min_routing_layer M2 -max_routing_layer M5

# Allowed CTS buffers, inverters, and ICG cells
set cts_ref_list [concat $SAED32_CLK_BUFS $SAED32_CLK_INVS]
if {$ICG_EN} {
    set cts_ref_list [concat $cts_ref_list $SAED32_ICG_CELLS]
}
set_lib_cell_purpose -exclude cts [get_lib_cells -quiet */*]
foreach ref_name $cts_ref_list {
    set c [get_lib_cells -quiet "*/${ref_name}"]
    if {[sizeof_collection $c] > 0} {
        set_lib_cell_purpose -include cts $c
    }
}

# Target skew & max transition per clock domain
set_clock_tree_options -clocks [get_clocks aclk]     -target_skew 0.08
set_clock_tree_options -clocks [get_clocks core_clk] -target_skew 0.06
set_max_transition 0.12 -clock_path [all_clocks]

# Build & route dual clock trees
clock_opt -from build_clock -to route_clock

# Switch both scenarios to propagated clocks
foreach sc {func_ss_cmax func_ff_cmin} {
    current_scenario $sc
    set_propagated_clock [all_clocks]
}
current_scenario func_ss_cmax

# Re-enable SAED32 DELLN* delay cells strictly for FF-corner hold closure!
flow_enable_hold_delay_cells
set_app_options -name opt.hold.effort -value high
set_app_options -name time.remove_clock_reconvergence_pessimism -value true

# Post-CTS setup (SS/Cmax) + hold (FF/Cmin) optimization
clock_opt -from final_opto -to final_opto

redirect -file [file join $PNR_RPT_DIR 04_cts_clock_qor.rpt] { report_clock_qor -type summary; report_clock_qor -type local_skew }
redirect -file [file join $PNR_RPT_DIR 04_cts_qor.rpt]       { report_qor -summary }
redirect -file [file join $PNR_RPT_DIR 04_cts_timing.rpt]    { report_timing -scenarios func_ss_cmax -delay_type max -max_paths 10; report_timing -scenarios func_ff_cmin -delay_type min -max_paths 10 }

save_block -as "${TOP}:04_cts"
flow_info "ICC2 Stage 04 saved as ${TOP}:04_cts"
