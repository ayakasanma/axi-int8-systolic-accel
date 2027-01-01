# =============================================================================
# flow/pnr/innovus/run_innovus.tcl
# Conditional Cadence Innovus PnR Flow (Decision D8 Alternative to ICC2).
#
# IMPORTANT PRECONDITION (Survey 3 §1.2):
#   Stock Synopsys SAED32 EDK does NOT ship Cadence `tech.lef` or `.cap`/QRC
#   extraction decks. This script validates Day-0 Cadence collateral upfront
#   and directs you to `PNR_TOOL=icc2` (primary native SAED32 flow) if missing.
#
# Run on UIUC VM (only if Day-0 reports Cadence collateral OK):
#   innovus -no_gui -batch -files flow/pnr/innovus/run_innovus.tcl \
#     | tee flow/runs/<TAG>/logs/innovus.log
# =============================================================================

set _inv_dir [file dirname [file normalize [info script]]]
set FLOW_DIR [file normalize [file join $_inv_dir .. ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
set STAGE "pnr"
set ::env(STAGE) "pnr"
source [file join $FLOW_DIR config design.tcl]
load_saed32_paths $FLOW_DIR

flow_init_run_dirs $RUN_DIR
set PNR_RPT_DIR [file join $RUN_DIR reports pnr]
set OUT_DIR     [file join $RUN_DIR outputs]
ensure_dir $PNR_RPT_DIR
set ::FLOW_INNOVUS_ENV_LOADED 1

flow_banner "Cadence Innovus PnR Flow: TOP=$TOP | FP_MODE=$FP_MODE | VT=$VT_MODE | ICG=$ICG_EN"

# -----------------------------------------------------------------------------
# 1. Day-0 Cadence Collateral Precondition Check
# -----------------------------------------------------------------------------
set missing_cad {}
if {$SAED32_TECH_LEF eq ""} { lappend missing_cad "SAED32_TECH_LEF (Cadence tech.lef)" }
if {$SAED32_QRC_TECH eq "" && ($SAED32_CAP_CMAX eq "" || $SAED32_CAP_CMIN eq "")} {
    lappend missing_cad "SAED32_QRC_TECH or SAED32_CAP_{CMAX,CMIN}"
}
if {[llength $missing_cad] > 0} {
    set msg "Missing Cadence SAED32 collateral: [join $missing_cad {, }]. Use primary Synopsys ICC2 flow (PNR_TOOL=icc2) or build campus tech.lef/captables per docs/flow.md."
    if {[info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE} {
        flow_warn "Lint mode: $msg"
    } else {
        flow_error $msg
    }
}

# -----------------------------------------------------------------------------
# 2. MMMC + Physical LEF + Post-Synth Netlist Import
# -----------------------------------------------------------------------------
set SYN_NET [get_env_or SYN_NET [file join $OUT_DIR "${TOP}_syn.v"]]
require_file $SYN_NET "post-synthesis Verilog netlist"

set lef_files [list $SAED32_TECH_LEF $SAED32_RVT_LEF $SAED32_SRAM_LEF]
if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} { lappend lef_files $SAED32_HVT_LEF }
if {$VT_MODE eq "mix"}                          { lappend lef_files $SAED32_LVT_LEF }

set init_design_uniquify 1
set init_verilog         [list $SYN_NET]
set init_top_cell        $TOP
set init_lef_file        $lef_files
set init_mmmc_file       [file join $FLOW_DIR constraints mmmc.tcl.tpl]
set init_pwr_net         $PG_VDD_NET
set init_gnd_net         $PG_VSS_NET

init_design

# Apply SAED32 dont_use policy (DELLN* disabled until post-CTS hold stage)
source [file join $FLOW_DIR config dont_use.tcl]

setDesignMode -process 32
setMaxRouteLayer 7
setNanoRouteMode -routeTopRoutingLayer 7
setNanoRouteMode -routeBottomRoutingLayer 2

# -----------------------------------------------------------------------------
# 3. Experiment 1 Floorplan (clustered vs symmetric)
# -----------------------------------------------------------------------------
if {$FP_MODE eq "clustered"} {
    source [file join $_inv_dir floorplan_clustered.tcl]
} else {
    source [file join $_inv_dir floorplan_symmetric.tcl]
}

# -----------------------------------------------------------------------------
# 4. Placement & Pre-CTS Opt
# -----------------------------------------------------------------------------
setPlaceMode -place_global_cong_effort high
place_opt_design -out_dir $PNR_RPT_DIR -prefix 03_place

# -----------------------------------------------------------------------------
# 5. Dual-Clock CTS (CCOpt) with SAED32 ICG Cells + Post-CTS Hold Closure
# -----------------------------------------------------------------------------
set_ccopt_property buffer_cells       $SAED32_CLK_BUFS
set_ccopt_property inverter_cells     $SAED32_CLK_INVS
if {$ICG_EN} {
    set_ccopt_property clock_gating_cells $SAED32_ICG_CELLS
}
set_ccopt_property target_skew        0.06
set_ccopt_property target_max_trans   0.12

create_ccopt_clock_tree_spec
ccopt_design -outDir $PNR_RPT_DIR -prefix 04_cts

# Re-enable DELLN* delay cells for FF-corner hold closure
flow_enable_hold_delay_cells
optDesign -postCTS -setup -outDir $PNR_RPT_DIR -prefix 04_postcts_setup
optDesign -postCTS -hold  -outDir $PNR_RPT_DIR -prefix 04_postcts_hold

# -----------------------------------------------------------------------------
# 6. NanoRoute + Post-Route MMMC Setup/Hold Closure
# -----------------------------------------------------------------------------
setNanoRouteMode -drouteFixAntenna true
setNanoRouteMode -routeWithTimingDriven true
setNanoRouteMode -routeWithSiDriven true
routeDesign

setAnalysisMode -analysisType onChipVariation -cppr both
optDesign -postRoute -setup -hold -outDir $PNR_RPT_DIR -prefix 05_postroute

# -----------------------------------------------------------------------------
# 7. Fillers, Verification & Collateral Export
# -----------------------------------------------------------------------------
addFiller -cell $SAED32_FILLER_CELLS -prefix FILL

verify_drc            -report [file join $PNR_RPT_DIR drc.rpt]
verifyConnectivity    -report [file join $PNR_RPT_DIR lvs.rpt]
verifyProcessAntenna  -report [file join $PNR_RPT_DIR antenna.rpt]

summaryReport -noHtml -outfile [file join $PNR_RPT_DIR qor.rpt]
report_timing -max_paths 25 -late  > [file join $PNR_RPT_DIR timing_ss.rpt]
report_timing -max_paths 25 -early > [file join $PNR_RPT_DIR timing_ff.rpt]
report_area                        > [file join $PNR_RPT_DIR area.rpt]

# Export post-route signoff files matching ICC2 naming contract
saveNetlist -excludeLeafCell -excludeCellInst $SAED32_FILLER_CELLS [file join $OUT_DIR "${TOP}_pnr.v"]
saveNetlist -includePowerGround                                    [file join $OUT_DIR "${TOP}_pnr_pg.v"]
defOut -floorplan -netlist -routing                                [file join $OUT_DIR "${TOP}_pnr.def"]

rcOut -rc_corner rc_cmax -spef [file join $OUT_DIR "${TOP}_pnr.Cmax.spef"]
rcOut -rc_corner rc_cmin -spef [file join $OUT_DIR "${TOP}_pnr.Cmin.spef"]

write_sdf -view view_setup_ss_cmax [file join $OUT_DIR "${TOP}_pnr_ss.sdf"]
write_sdf -view view_hold_ff_cmin  [file join $OUT_DIR "${TOP}_pnr_ff.sdf"]

set merge_gds {}
foreach g [list $SAED32_RVT_GDS $SAED32_HVT_GDS $SAED32_LVT_GDS $SAED32_SRAM_GDS] {
    if {$g ne "" && ([file exists $g] || ([info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE))} {
        lappend merge_gds $g
    }
}
if {$SAED32_CADENCE_GDS_MAP ne "" && [llength $merge_gds] > 0} {
    streamOut [file join $OUT_DIR "${TOP}_pnr.gds"] -mapFile $SAED32_CADENCE_GDS_MAP -merge $merge_gds -uniquifyCellNames
} else {
    streamOut [file join $OUT_DIR "${TOP}_pnr_unmerged.gds"] -uniquifyCellNames
}

saveDesign [file join $RUN_DIR work_innovus "${TOP}_finish.enc"]
flow_banner "Innovus PnR COMPLETE -> $OUT_DIR/${TOP}_pnr.{v,def,spef,sdf,gds}"
exit
