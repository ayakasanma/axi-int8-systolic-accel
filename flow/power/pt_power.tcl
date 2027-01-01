# =============================================================================
# flow/power/pt_power.tcl
# Synopsys PrimeTime PX Post-Route SPEF + Real-Inference SAIF Power Analysis
# (Experiment 2: Pure RVT No-ICG vs ICG + Multi-Vt HVT/RVT/LVT).
#
# Run on UIUC VM:
#   SAIF_FILE=flow/runs/<TAG>/outputs/tpu_top_pnr_max.saif \
#     pt_shell -f flow/power/pt_power.tcl | tee flow/runs/<TAG>/logs/pt_power.log
# =============================================================================

set _pwr_dir [file dirname [file normalize [info script]]]
set FLOW_DIR [file normalize [file join $_pwr_dir ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
set STAGE "sta"
set ::env(STAGE) "sta"
source [file join $FLOW_DIR config design.tcl]
load_saed32_paths $FLOW_DIR

flow_init_run_dirs $RUN_DIR
set PWR_RPT_DIR [file join $RUN_DIR reports power]
set OUT_DIR     [file join $RUN_DIR outputs]
ensure_dir $PWR_RPT_DIR

flow_banner "PrimeTime PX Post-Route SAIF Power Analysis: TOP=$TOP | VT=$VT_MODE | ICG=$ICG_EN"

# Enable PrimeTime PX power analysis engine
set_app_var power_enable_analysis true
set_app_var power_analysis_mode   averaged

# Use TT typical (or SS if specified via CORNER=ss) for power measurement
if {$CORNER eq "tt" && $SAED32_RVT_DB_TT ne "" && ([file exists $SAED32_RVT_DB_TT] || ([info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE))} {
    set rvt_db  $SAED32_RVT_DB_TT
    set hvt_db  $SAED32_HVT_DB_TT
    set lvt_db  $SAED32_LVT_DB_TT
    set sram_db $SAED32_SRAM_DB_TT
} else {
    set rvt_db  $SAED32_RVT_DB_SS
    set hvt_db  $SAED32_HVT_DB_SS
    set lvt_db  $SAED32_LVT_DB_SS
    set sram_db $SAED32_SRAM_DB_SS
}

require_file $rvt_db  "SAED32 RVT .db"
require_file $sram_db "SAED32 SRAM .db"

set link_libs [list $rvt_db $sram_db]
if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} {
    require_file $hvt_db "SAED32 HVT .db"
    lappend link_libs $hvt_db
}
if {$VT_MODE eq "mix"} {
    require_file $lvt_db "SAED32 LVT .db"
    lappend link_libs $lvt_db
}

set_app_var search_path [concat . $FLOW_DIR $OUT_DIR]
set_app_var link_path   [concat * $link_libs]

# Tag Vt groups for report_threshold_voltage_group
set PNR_NET         [get_env_or PNR_NET         [file join $OUT_DIR "${TOP}_pnr.v"]]
set _pwr_spef_def   [file join $OUT_DIR "${TOP}_pnr.corner_ss_cmax.spef"]
foreach _cand [list \
    [file join $OUT_DIR "${TOP}_pnr.corner_ss_cmax.spef"] \
    [file join $OUT_DIR "${TOP}_pnr.Cmax.spef"] \
    [file join $OUT_DIR "${TOP}_pnr.spef"] \
] {
    if {[file exists $_cand]} {
        set _pwr_spef_def $_cand
        break
    }
}
set SPEF_FILE       [get_env_or SPEF_FILE       $_pwr_spef_def]
set SAIF_FILE       [get_env_or SAIF_FILE       [file join $OUT_DIR "${TOP}_pnr_max.saif"]]
set SAIF_STRIP_PATH [get_env_or SAIF_STRIP_PATH "tb_tpu_gls/u_dut"]

require_file $PNR_NET   "post-route Verilog netlist"
require_file $SPEF_FILE "post-route SPEF"
require_file $SAIF_FILE "real-inference SAIF toggle file"

read_verilog $PNR_NET
current_design $TOP
link_design

# Ensure Vt group labels exist on libraries for Vt share report
set _rvt_l [get_libs -quiet *rvt*]
if {[sizeof_collection $_rvt_l] > 0} { set_attribute $_rvt_l default_threshold_voltage_group RVT -type string }
set _hvt_l [get_libs -quiet *hvt*]
if {[sizeof_collection $_hvt_l] > 0} { set_attribute $_hvt_l default_threshold_voltage_group HVT -type string }
set _lvt_l [get_libs -quiet *lvt*]
if {[sizeof_collection $_lvt_l] > 0} { set_attribute $_lvt_l default_threshold_voltage_group LVT -type string }

read_parasitics -keep_capacitive_coupling $SPEF_FILE
source [file join $FLOW_DIR constraints tpu_top.sdc]
set_propagated_clock [all_clocks]

# Annotate real-inference switching activity from VCS post-layout GLS
read_saif $SAIF_FILE -strip_path $SAIF_STRIP_PATH

update_timing -full
check_power
update_power

# Experiment 2 Reports: Total, Leakage vs Dynamic, Clock/Reg Groups, Hierarchy, Vt Share
redirect -file [file join $PWR_RPT_DIR power_summary.rpt]   { report_power -nosplit }
redirect -file [file join $PWR_RPT_DIR power_hier.rpt]      { report_power -hierarchy -levels 4 -nosplit }
redirect -file [file join $PWR_RPT_DIR power_groups.rpt]    { report_power -groups {clock_network register combinational memory black_box} -nosplit }
redirect -file [file join $PWR_RPT_DIR saif_annotation.rpt] { report_switching_activity -list_not_annotated -coverage }
redirect -file [file join $PWR_RPT_DIR vth.rpt]             { report_threshold_voltage_group -nosplit }
redirect -file [file join $PWR_RPT_DIR clock_gating.rpt]    { report_clock_gating -nosplit }

flow_banner "PrimeTime PX SAIF Power Analysis COMPLETE -> $PWR_RPT_DIR"
quit
