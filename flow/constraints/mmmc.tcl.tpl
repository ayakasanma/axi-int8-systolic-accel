# =============================================================================
# flow/constraints/mmmc.tcl.tpl
# Cadence Innovus MMMC (Multi-Mode Multi-Corner) View Definition.
#
# Signoff Corners:
#   Setup: ss0p95v125c + Cmax (125 C) -> view_setup_ss_cmax
#   Hold : ff1p16vn40c + Cmin (-40 C) -> view_hold_ff_cmin
#
# Expects SAED32_* variables from saed32_paths.tcl and VT_MODE / FLOW_DIR from
# design.tcl to be loaded prior to `init_design`.
# =============================================================================

if {![info exists VT_MODE]}  { set VT_MODE "mix" }
if {![info exists FLOW_DIR]} { set FLOW_DIR [file normalize [file join [file dirname [info script]] ..]] }

set _ss_libs [list $SAED32_RVT_LIB_SS $SAED32_SRAM_LIB_SS]
set _ff_libs [list $SAED32_RVT_LIB_FF $SAED32_SRAM_LIB_FF]

if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} {
    lappend _ss_libs $SAED32_HVT_LIB_SS
    lappend _ff_libs $SAED32_HVT_LIB_FF
}
if {$VT_MODE eq "mix"} {
    lappend _ss_libs $SAED32_LVT_LIB_SS
    lappend _ff_libs $SAED32_LVT_LIB_FF
}

# 1. Library Sets (SS slow for setup, FF fast for hold)
create_library_set -name libset_ss -timing $_ss_libs
create_library_set -name libset_ff -timing $_ff_libs

# 2. RC Corners (Cmax for setup, Cmin for hold) — supports QRC tech OR capTable
if {[info exists SAED32_QRC_TECH] && $SAED32_QRC_TECH ne ""} {
    create_rc_corner -name rc_cmax -T 125 -qx_tech_file $SAED32_QRC_TECH
    create_rc_corner -name rc_cmin -T -40 -qx_tech_file $SAED32_QRC_TECH
} else {
    create_rc_corner -name rc_cmax -T 125 -cap_table $SAED32_CAP_CMAX
    create_rc_corner -name rc_cmin -T -40 -cap_table $SAED32_CAP_CMIN
}

# 3. Delay Corners
create_delay_corner -name dc_ss_cmax -library_set libset_ss -rc_corner rc_cmax
create_delay_corner -name dc_ff_cmin -library_set libset_ff -rc_corner rc_cmin

# 4. Constraint Mode (functional multi-clock SDC with D11 CDC bounds)
set _top_sdc [file join $FLOW_DIR constraints tpu_top.sdc]
create_constraint_mode -name cm_func -sdc_files [list $_top_sdc]

# 5. Analysis Views (MMMC Setup + Hold closure)
create_analysis_view -name view_setup_ss_cmax -constraint_mode cm_func -delay_corner dc_ss_cmax
create_analysis_view -name view_hold_ff_cmin  -constraint_mode cm_func -delay_corner dc_ff_cmin

set_analysis_view \
    -setup [list view_setup_ss_cmax] \
    -hold  [list view_hold_ff_cmin]
