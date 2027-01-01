# =============================================================================
# flow/scripts/day0/smoke_fm.tcl
# <1-minute Day-0 Formality sanity check:
#   - Verifies SAED32 RVT and SRAM .db technology libraries load cleanly
# Run on UIUC VM: fm_shell -f flow/scripts/day0/smoke_fm.tcl
# =============================================================================

set _script_dir [file dirname [file normalize [info script]]]
set FLOW_DIR    [file normalize [file join $_script_dir .. ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
load_saed32_paths $FLOW_DIR

flow_banner "Day-0 Smoke Check: Formality (SAED32 tech .db load)"

set_app_var synopsys_auto_setup true

require_file $SAED32_RVT_DB_SS  "RVT SS .db"
require_file $SAED32_SRAM_DB_SS "SRAM SS .db"

read_db -technology_library $SAED32_RVT_DB_SS
read_db -technology_library $SAED32_SRAM_DB_SS
if {$SAED32_HVT_DB_SS ne "" && [file exists $SAED32_HVT_DB_SS]} {
    read_db -technology_library $SAED32_HVT_DB_SS
}
if {$SAED32_LVT_DB_SS ne "" && [file exists $SAED32_LVT_DB_SS]} {
    read_db -technology_library $SAED32_LVT_DB_SS
}

flow_banner "Day-0 Formality Smoke Check COMPLETE"
quit
