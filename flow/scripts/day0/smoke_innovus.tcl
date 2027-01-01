# =============================================================================
# flow/scripts/day0/smoke_innovus.tcl
# <1-minute Day-0 Cadence Innovus LEF & tech-collateral sanity check:
#   - Checks whether Cadence tech.lef + SAED32 cell/SRAM LEFs load cleanly
#   - Catches the known SAED32 BUSBITCHARS "_<>" issue early!
# Run on UIUC VM: innovus -no_gui -batch -files flow/scripts/day0/smoke_innovus.tcl
# =============================================================================

set _script_dir [file dirname [file normalize [info script]]]
set FLOW_DIR    [file normalize [file join $_script_dir .. ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
load_saed32_paths $FLOW_DIR

flow_banner "Day-0 Smoke Check: Innovus (tech.lef + cell/SRAM LEF load)"

set lef_list {}
if {$SAED32_TECH_LEF ne ""} {
    require_file $SAED32_TECH_LEF "Cadence tech.lef"
    lappend lef_list $SAED32_TECH_LEF
} else {
    flow_warn "SAED32_TECH_LEF is empty — if RVT LEF lacks LAYER definitions, Innovus will fail (use PNR_TOOL=icc2!)."
}

require_file $SAED32_RVT_LEF  "RVT LEF"
require_file $SAED32_SRAM_LEF "SRAM LEF"
lappend lef_list $SAED32_RVT_LEF $SAED32_SRAM_LEF

set init_lef_file $lef_list
read_physical -lef $lef_list

flow_banner "Day-0 Innovus Smoke Check COMPLETE"
exit
