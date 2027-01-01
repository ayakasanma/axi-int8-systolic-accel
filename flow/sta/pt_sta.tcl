# =============================================================================
# flow/sta/pt_sta.tcl
# Synopsys PrimeTime Post-Route SPEF MMMC Signoff STA (Experiment 3).
#
# Run once per signoff corner on UIUC VM:
#   CORNER=ss pt_shell -f flow/sta/pt_sta.tcl   (ss0p95v125c + Cmax -> Setup)
#   CORNER=ff pt_shell -f flow/sta/pt_sta.tcl   (ff1p16vn40c + Cmin -> Hold)
#
# Signoff targets (Experiment 3):
#   - 0 Setup violations (SS/Cmax)
#   - 0 Hold violations  (FF/Cmin)
#   - 0 Max-Transition & 0 Max-Capacitance violations
#   - 0 Ignored SDC exceptions (verifies Decision D11 CDC bounds are active!)
#   - PASS on custom Gray-pointer bit-to-bit skew check (pt_cdc_skew.tcl)
# =============================================================================

set _sta_dir [file dirname [file normalize [info script]]]
set FLOW_DIR [file normalize [file join $_sta_dir ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
set STAGE "sta"
set ::env(STAGE) "sta"
source [file join $FLOW_DIR config design.tcl]
load_saed32_paths $FLOW_DIR

flow_init_run_dirs $RUN_DIR
set STA_RPT_DIR [file join $RUN_DIR reports "sta_${CORNER}"]
set OUT_DIR     [file join $RUN_DIR outputs]
ensure_dir $STA_RPT_DIR

flow_banner "PrimeTime Signoff STA: TOP=$TOP | CORNER=$CORNER | VT=$VT_MODE | BUS=${BUS_MHZ}MHz | CORE=${CORE_MHZ}MHz"

# -----------------------------------------------------------------------------
# 1. Corner-Specific Library & SPEF Selection
# -----------------------------------------------------------------------------
if {$CORNER eq "ss"} {
    set rvt_db  $SAED32_RVT_DB_SS
    set hvt_db  $SAED32_HVT_DB_SS
    set lvt_db  $SAED32_LVT_DB_SS
    set sram_db $SAED32_SRAM_DB_SS
    set spef_cands [list \
        [file join $OUT_DIR "${TOP}_pnr.corner_ss_cmax.spef"] \
        [file join $OUT_DIR "${TOP}_pnr.Cmax.spef"] \
        [file join $OUT_DIR "${TOP}_pnr.spef"] \
    ]
} elseif {$CORNER eq "ff"} {
    set rvt_db  $SAED32_RVT_DB_FF
    set hvt_db  $SAED32_HVT_DB_FF
    set lvt_db  $SAED32_LVT_DB_FF
    set sram_db $SAED32_SRAM_DB_FF
    set spef_cands [list \
        [file join $OUT_DIR "${TOP}_pnr.corner_ff_cmin.spef"] \
        [file join $OUT_DIR "${TOP}_pnr.Cmin.spef"] \
        [file join $OUT_DIR "${TOP}_pnr.spef"] \
    ]
} else {
    set rvt_db  $SAED32_RVT_DB_TT
    set hvt_db  $SAED32_HVT_DB_TT
    set lvt_db  $SAED32_LVT_DB_TT
    set sram_db $SAED32_SRAM_DB_TT
    set spef_cands [list \
        [file join $OUT_DIR "${TOP}_pnr.corner_ss_cmax.spef"] \
        [file join $OUT_DIR "${TOP}_pnr.Cmax.spef"] \
        [file join $OUT_DIR "${TOP}_pnr.spef"] \
    ]
}

set spef_default [lindex $spef_cands 0]
foreach _cand $spef_cands {
    if {[file exists $_cand]} {
        set spef_default $_cand
        break
    }
}

require_file $rvt_db  "SAED32 RVT ($CORNER) .db"
require_file $sram_db "SAED32 SRAM ($CORNER) .db"

set link_libs [list $rvt_db $sram_db]
if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} {
    require_file $hvt_db "SAED32 HVT ($CORNER) .db"
    lappend link_libs $hvt_db
}
if {$VT_MODE eq "mix"} {
    require_file $lvt_db "SAED32 LVT ($CORNER) .db"
    lappend link_libs $lvt_db
}

set_app_var search_path [concat . $FLOW_DIR $OUT_DIR]
set_app_var link_path   [concat * $link_libs]

# Enable CRPR and SI/crosstalk signoff analysis
set_app_var timing_remove_clock_reconvergence_pessimism true
set_app_var si_enable_analysis true
set_app_var timing_report_unconstrained_paths true

# -----------------------------------------------------------------------------
# 2. Read Post-Route Netlist, SPEF Parasitics, and Multi-Clock SDC
# -----------------------------------------------------------------------------
set PNR_NET   [get_env_or PNR_NET   [file join $OUT_DIR "${TOP}_pnr.v"]]
set SPEF_FILE [get_env_or SPEF_FILE $spef_default]

require_file $PNR_NET   "post-route Verilog netlist"
require_file $SPEF_FILE "post-route SPEF ($CORNER)"

read_verilog $PNR_NET
current_design $TOP
link_design

read_parasitics -keep_capacitive_coupling $SPEF_FILE
redirect -file [file join $STA_RPT_DIR parasitics.rpt] { report_annotated_parasitics -check }

source [file join $FLOW_DIR constraints tpu_top.sdc]
set_propagated_clock [all_clocks]

update_timing -full

# -----------------------------------------------------------------------------
# 3. Comprehensive Signoff Reports + Custom CDC Gray-Pointer Skew Check
# -----------------------------------------------------------------------------
redirect -file [file join $STA_RPT_DIR qor.rpt]                  { report_qor }
redirect -file [file join $STA_RPT_DIR constraints_all_viol.rpt] { report_constraint -all_violators -nosplit }
redirect -file [file join $STA_RPT_DIR timing_setup.rpt]         { report_timing -delay_type max -max_paths 30 -nworst 1 -input_pins -nets -transition_time -capacitance -crosstalk_delta -nosplit }
redirect -file [file join $STA_RPT_DIR timing_hold.rpt]          { report_timing -delay_type min -max_paths 30 -nworst 1 -input_pins -nets -transition_time -capacitance -crosstalk_delta -nosplit }
redirect -file [file join $STA_RPT_DIR max_tran.rpt]             { report_constraint -max_transition -all_violators -nosplit }
redirect -file [file join $STA_RPT_DIR max_cap.rpt]              { report_constraint -max_capacitance -all_violators -nosplit }
redirect -file [file join $STA_RPT_DIR check_timing.rpt]         { check_timing -verbose }
redirect -file [file join $STA_RPT_DIR exceptions_ignored.rpt]   { report_exceptions -ignored }
redirect -file [file join $STA_RPT_DIR analysis_coverage.rpt]    { report_analysis_coverage }
redirect -file [file join $STA_RPT_DIR clock_timing.rpt]         { report_clock_timing -type skew; report_clock_timing -type latency }

# Run custom Gray-pointer bit-to-bit skew verification (Decision D11)
source [file join $_sta_dir pt_cdc_skew.tcl]

flow_banner "PrimeTime Signoff STA ($CORNER) COMPLETE -> $STA_RPT_DIR"
quit
