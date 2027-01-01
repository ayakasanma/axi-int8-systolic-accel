# =============================================================================
# flow/pnr/icc2/06_finish.tcl
# ICC2 Stage 6: Tie Cells, Fillers, Signoff Checks (Route / LVS / ICV DRC),
# and Export of Post-Route Netlist, DEF, SPEF (Cmax/Cmin), SDF (SS/FF), GDSII.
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

flow_banner "ICC2 Stage 06 — Finish, Signoff Checks & Collateral Export"

# 1. Insert Tie Cells & Standard-Cell Fillers
add_tie_cells -tie_high_lib_cells [get_lib_cells -quiet */TIEH_RVT] \
              -tie_low_lib_cells  [get_lib_cells -quiet */TIEL_RVT] \
              -max_fanout 16

create_stdcell_fillers -lib_cells $SAED32_FILLER_CELLS
connect_pg_net -automatic
remove_stdcell_fillers_with_violation

# 2. Internal Physical & Connectivity Signoff Checks
redirect -file [file join $PNR_RPT_DIR drc.rpt] { check_routes }
redirect -file [file join $PNR_RPT_DIR lvs.rpt] { check_lvs -checks {short open} -max_errors 500 }

if {$SAED32_ICV_DRC_RS ne "" && ([file exists $SAED32_ICV_DRC_RS] || ([info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE))} {
    flow_info "Running ICC2 integrated ICV signoff DRC: $SAED32_ICV_DRC_RS"
    set_app_options -name signoff.check_drc.runset -value $SAED32_ICV_DRC_RS
    redirect -file [file join $PNR_RPT_DIR icv_signoff_drc.rpt] { signoff_check_drc -run_dir [file join $RUN_DIR work_icv_icc2] }
} else {
    flow_warn "SAED32_ICV_DRC_RS missing; skipped integrated signoff_check_drc."
}

# 3. Export Post-Route Signoff Deliverables
# Logical Verilog netlist (exclude physical filler cells for Formality & VCS GLS)
write_verilog -exclude {scalar_wire_declarations leaf_module_declarations pg_objects end_cap_cells well_tap_cells filler_cells pad_spacer_cells physical_only_cells cover_cells} \
    [file join $OUT_DIR "${TOP}_pnr.v"]

# Full physical Verilog netlist (for standalone LVS if deck is available)
write_verilog -include {all} [file join $OUT_DIR "${TOP}_pnr_pg.v"]

# DEF
write_def [file join $OUT_DIR "${TOP}_pnr.def"]

# Per-corner SPEF parasitics (Cmax for SS setup, Cmin for FF hold)
write_parasitics -output [file join $OUT_DIR "${TOP}_pnr"] -format spef -compress no

# Per-corner SDF for VCS min/max post-layout GLS
current_scenario func_ss_cmax
write_sdf -version 2.1 [file join $OUT_DIR "${TOP}_pnr_ss.sdf"]
current_scenario func_ff_cmin
write_sdf -version 2.1 [file join $OUT_DIR "${TOP}_pnr_ff.sdf"]
current_scenario func_ss_cmax

# Merged GDSII (standard cells + SRAM macros)
set merge_gds {}
foreach g [list $SAED32_RVT_GDS $SAED32_HVT_GDS $SAED32_LVT_GDS $SAED32_SRAM_GDS] {
    if {$g ne "" && ([file exists $g] || ([info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE))} {
        lappend merge_gds $g
    }
}
if {$SAED32_GDSOUT_MAP ne "" && [llength $merge_gds] > 0} {
    write_gds -layer_map $SAED32_GDSOUT_MAP -merge_files $merge_gds \
        -keep_data_type -fill include -hierarchy all \
        [file join $OUT_DIR "${TOP}_pnr.gds"]
} else {
    write_gds -keep_data_type -fill include -hierarchy all \
        [file join $OUT_DIR "${TOP}_pnr_unmerged.gds"]
}

# Final summary reports
redirect -file [file join $PNR_RPT_DIR area.rpt]  { report_area -nosplit }
redirect -file [file join $PNR_RPT_DIR power.rpt] { report_power -nosplit }

save_block -as "${TOP}:06_finish"
save_lib
flow_banner "ICC2 PnR COMPLETE -> $OUT_DIR/${TOP}_pnr.{v,def,spef,sdf,gds}"
