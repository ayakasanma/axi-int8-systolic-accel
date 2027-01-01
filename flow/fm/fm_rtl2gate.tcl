# =============================================================================
# flow/fm/fm_rtl2gate.tcl
# Synopsys Formality Logic Equivalence Check (LEC): RTL vs Post-Synthesis Gate
#
# Uses the SVF guidance file emitted by dc_synth.tcl.
# Run on UIUC VM:
#   fm_shell -64bit -f flow/fm/fm_rtl2gate.tcl | tee flow/runs/<TAG>/logs/fm_syn.log
# =============================================================================

set _script_dir [file dirname [file normalize [info script]]]
set FLOW_DIR    [file normalize [file join $_script_dir ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
source [file join $FLOW_DIR config design.tcl]
load_saed32_paths $FLOW_DIR

flow_init_run_dirs $RUN_DIR
set RPT_DIR [file join $RUN_DIR reports fm_syn]
set OUT_DIR [file join $RUN_DIR outputs]
ensure_dir $RPT_DIR

set SVF_FILE  [get_env_or SVF_FILE  [file join $OUT_DIR "${TOP}_syn.svf"]]
set GATE_FILE [get_env_or GATE_FILE [file join $OUT_DIR "${TOP}_syn.v"]]

flow_banner "Formality LEC (RTL vs Post-Synth Gate): TOP=$TOP | VT=$VT_MODE | ICG=$ICG_EN"

set_app_var synopsys_auto_setup true
set_app_var hdlin_unresolved_modules black_box
set_app_var verification_failing_point_limit 50

# Load SVF guidance produced by DC
if {$SVF_FILE ne "" && [file exists $SVF_FILE]} {
    set_svf $SVF_FILE
} else {
    flow_warn "SVF file not found ($SVF_FILE); proceeding without SVF guidance."
}

# Load SAED32 standard-cell & SRAM technology .db files
require_file $SAED32_RVT_DB_SS  "RVT SS .db"
require_file $SAED32_SRAM_DB_SS "SRAM SS .db"

read_db -technology_library $SAED32_RVT_DB_SS
read_db -technology_library $SAED32_SRAM_DB_SS
if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} {
    require_file $SAED32_HVT_DB_SS "HVT SS .db"
    read_db -technology_library $SAED32_HVT_DB_SS
}
if {$VT_MODE eq "mix"} {
    require_file $SAED32_LVT_DB_SS "LVT SS .db"
    read_db -technology_library $SAED32_LVT_DB_SS
}

# Reference container (RTL)
set rtl_files [flow_read_filelist $RTL_FILELIST $REPO_ROOT]
set sv_defines [list SYNTHESIS]
if {$ICG_EN} {
    lappend sv_defines SAED32_CELLS
} else {
    lappend sv_defines ICG_AS_ENABLE
}

read_sverilog -container r -libname WORK -define $sv_defines $rtl_files
set_top r:/WORK/$TOP

# Implementation container (Post-Synth Gate Netlist)
require_file $GATE_FILE "post-synth gate netlist"
read_verilog -container i -libname WORK $GATE_FILE
set_top i:/WORK/$TOP

# Tie scan_enable low if DC synthesized a scan_enable port for ICG test control
set se_ports [find_ports -direction in i:/WORK/$TOP/*scan_enable*]
if {[llength $se_ports] > 0} {
    set_constant i:/WORK/$TOP/test_se 0
}

# Match & Verify
match
redirect -file [file join $RPT_DIR match.rpt]            { report_matched_points }
redirect -file [file join $RPT_DIR unmatched_points.rpt] { report_unmatched_points }

set verify_ok [verify]
redirect -file [file join $RPT_DIR verify.rpt]           { report_status; report_passing_points -summary }
redirect -file [file join $RPT_DIR failing_points.rpt]   { report_failing_points }

if {!$verify_ok && (![info exists ::FLOW_LINT_MODE] || !$::FLOW_LINT_MODE)} {
    flow_error "Formality RTL-vs-Gate verification FAILED! See $RPT_DIR/failing_points.rpt"
}

flow_banner "Formality RTL-vs-Gate LEC COMPLETE (status=$verify_ok)"
quit
