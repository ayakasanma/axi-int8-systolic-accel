# =============================================================================
# flow/scripts/day0/smoke_dc.tcl
# <1-minute Day-0 Design Compiler sanity check:
#   - Verifies SAED32 RVT/HVT/LVT/SRAM .db libraries load cleanly
#   - Confirms ICG cell (CGLPPRX2_RVT) and SRAM macro (SRAM1RW512x32) exist
# Run on UIUC VM: dc_shell -f flow/scripts/day0/smoke_dc.tcl
# =============================================================================

set _script_dir [file dirname [file normalize [info script]]]
set FLOW_DIR    [file normalize [file join $_script_dir .. ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
load_saed32_paths $FLOW_DIR

flow_banner "Day-0 Smoke Check: Design Compiler (SAED32 .db + ICG + SRAM)"

require_file $SAED32_RVT_DB_SS  "RVT SS .db"
require_file $SAED32_SRAM_DB_SS "SRAM SS .db"

set _libs [list $SAED32_RVT_DB_SS $SAED32_SRAM_DB_SS]
if {$SAED32_HVT_DB_SS ne "" && [file exists $SAED32_HVT_DB_SS]} { lappend _libs $SAED32_HVT_DB_SS }
if {$SAED32_LVT_DB_SS ne "" && [file exists $SAED32_LVT_DB_SS]} { lappend _libs $SAED32_LVT_DB_SS }

set_app_var target_library [list $SAED32_RVT_DB_SS]
set_app_var link_library   [concat * $_libs]

foreach db $_libs {
    flow_info "Reading .db: $db"
    read_db $db
}

list_libs

set icg_cells [get_lib_cells -quiet */CGLPPRX2_RVT]
if {[sizeof_collection $icg_cells] > 0} {
    flow_info "ICG cell CGLPPRX2_RVT found."
    report_lib -cells $icg_cells
} else {
    flow_warn "CGLPPRX2_RVT not found — inspect available CGL* cells:"
    get_lib_cells -quiet */CGL*
}

set sram_cells [get_lib_cells -quiet "*/${SAED32_SRAM_MACRO}"]
if {[sizeof_collection $sram_cells] > 0} {
    flow_info "SRAM macro ${SAED32_SRAM_MACRO} found."
    report_lib -cells $sram_cells
} else {
    flow_warn "${SAED32_SRAM_MACRO} not found — check available SRAM1RW* cells."
}

flow_banner "Day-0 DC Smoke Check COMPLETE"
quit
