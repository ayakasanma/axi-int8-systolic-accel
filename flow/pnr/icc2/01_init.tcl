# =============================================================================
# flow/pnr/icc2/01_init.tcl
# ICC2 Stage 1: NDM Library Creation, Post-Synth Netlist Read, MCMM Setup.
#
# Configures dual-corner MCMM (Decision D8 + Experiment 3):
#   - Scenario `func_ss_cmax` : ss0p95v125c + Cmax  (setup active, leakage active)
#   - Scenario `func_ff_cmin` : ff1p16vn40c + Cmin  (hold active)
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

flow_banner "ICC2 Stage 01 — Init & MCMM Setup (TOP=$TOP | VT=$VT_MODE | FP=$FP_MODE)"

# Reference NDM libraries (RVT + SRAM mandatory; HVT/LVT per VT_MODE)
require_file $SAED32_TECH_TF   "SAED32 Milkyway/ICC2 tech file (.tf)"
require_file $SAED32_RVT_NDM   "SAED32 RVT NDM"
require_file $SAED32_SRAM_NDM  "SAED32 SRAM NDM"
require_file $SAED32_TLUP_CMAX "SAED32 Cmax TLUPlus"
require_file $SAED32_TLUP_CMIN "SAED32 Cmin TLUPlus"
require_file $SAED32_TLUP_MAP  "SAED32 TLUPlus layer map"

set ref_ndms [list $SAED32_RVT_NDM $SAED32_SRAM_NDM]
if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} {
    require_file $SAED32_HVT_NDM "SAED32 HVT NDM"
    lappend ref_ndms $SAED32_HVT_NDM
}
if {$VT_MODE eq "mix"} {
    require_file $SAED32_LVT_NDM "SAED32 LVT NDM"
    lappend ref_ndms $SAED32_LVT_NDM
}

# Recreate design library cleanly
if {[file exists $NDM_LIB] && (![info exists ::FLOW_LINT_MODE] || !$::FLOW_LINT_MODE)} {
    file delete -force $NDM_LIB
}
create_lib $NDM_LIB -technology $SAED32_TECH_TF -ref_libs $ref_ndms

# Read post-synthesis Verilog netlist
set SYN_NET [get_env_or SYN_NET [file join $OUT_DIR "${TOP}_syn.v"]]
require_file $SYN_NET "post-synthesis Verilog netlist"
read_verilog -top $TOP $SYN_NET
current_block $TOP
link_block

# Routing layer directions (SAED32 1P9M: odd H, even V)
set_attribute [get_layers {M1 M3 M5 M7 M9}] routing_direction horizontal
set_attribute [get_layers {M2 M4 M6 M8}]    routing_direction vertical
set_ignored_layers -min_routing_layer $MIN_ROUTING_LAYER -max_routing_layer $MAX_ROUTING_LAYER

# Read TLUPlus parasitic tech models (Cmax for setup, Cmin for hold)
read_parasitic_tech -tlup $SAED32_TLUP_CMAX -layermap $SAED32_TLUP_MAP -name Cmax
read_parasitic_tech -tlup $SAED32_TLUP_CMIN -layermap $SAED32_TLUP_MAP -name Cmin

# Configure MCMM Modes / Corners / Scenarios
remove_scenarios -all
remove_modes     -all
remove_corners   -all

create_mode func
create_corner corner_ss_cmax
create_corner corner_ff_cmin

# Parasitic tech & operating conditions per corner
set_parasitic_parameters -corners corner_ss_cmax -early_spec Cmax -late_spec Cmax
set_parasitic_parameters -corners corner_ff_cmin -early_spec Cmin -late_spec Cmin

set_process_number  0.99  -corners corner_ss_cmax
set_voltage         0.95  -corners corner_ss_cmax -object_list [get_supply_nets -quiet $PG_VDD_NET]
set_temperature     125   -corners corner_ss_cmax

set_process_number  1.01  -corners corner_ff_cmin
set_voltage         1.16  -corners corner_ff_cmin -object_list [get_supply_nets -quiet $PG_VDD_NET]
set_temperature     -40   -corners corner_ff_cmin

create_scenario -name func_ss_cmax -mode func -corner corner_ss_cmax
create_scenario -name func_ff_cmin -mode func -corner corner_ff_cmin

# Apply shared multi-clock + D11 CDC constraints to both scenarios
foreach sc {func_ss_cmax func_ff_cmin} {
    current_scenario $sc
    source [file join $FLOW_DIR constraints tpu_top.sdc]
}

# Activate setup+leakage on SS/Cmax, hold on FF/Cmin
set_scenario_status func_ss_cmax -active true -setup true  -hold false -leakage_power true  -dynamic_power true  -max_transition true -max_capacitance true
set_scenario_status func_ff_cmin -active true -setup false -hold true  -leakage_power false -dynamic_power false -max_transition false -max_capacitance false

current_scenario func_ss_cmax

# Apply SAED32 dont_use policy (DELLN* excluded until CTS/hold stage)
source [file join $FLOW_DIR config dont_use.tcl]

# Verify timing setup & zero ignored exceptions before floorplanning
redirect -file [file join $PNR_RPT_DIR 01_check_timing.rpt]       { check_timing -verbose }
redirect -file [file join $PNR_RPT_DIR 01_exceptions_ignored.rpt] { report_exceptions -ignored }

save_block -as "${TOP}:01_init"
flow_info "ICC2 Stage 01 saved as ${TOP}:01_init"
