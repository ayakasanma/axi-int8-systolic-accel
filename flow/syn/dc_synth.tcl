# =============================================================================
# flow/syn/dc_synth.tcl
# Synopsys Design Compiler synthesis script for tpu_top on SAED32.
#
# Supports Experiment 2 (Low-Power) & Experiment 3 (MMMC) knobs via env vars:
#   VT_MODE  = rvt_only | rvt_hvt | mix   (Multi-Vt: HVT/RVT/LVT)
#   ICG_EN   = 0 | 1                      (compile_ultra -gate_clock + SAED32 ICG)
#   BUS_MHZ  = 200.0                      (aclk target)
#   CORE_MHZ = 400.0 | 500.0              (core_clk target / stretch)
#   TAG      = <run tag>                  (outputs -> flow/runs/<TAG>/)
#
# Run on UIUC VM:
#   dc_shell -64bit -f flow/syn/dc_synth.tcl | tee flow/runs/<TAG>/logs/dc.log
# =============================================================================

set _script_dir [file dirname [file normalize [info script]]]
set FLOW_DIR    [file normalize [file join $_script_dir ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
set STAGE "syn"
set ::env(STAGE) "syn"
source [file join $FLOW_DIR config design.tcl]
load_saed32_paths $FLOW_DIR

flow_init_run_dirs $RUN_DIR
set RPT_DIR [file join $RUN_DIR reports syn]
set OUT_DIR [file join $RUN_DIR outputs]
ensure_dir $RPT_DIR
ensure_dir $OUT_DIR

flow_banner "Design Compiler Synthesis: TOP=$TOP | BUS=${BUS_MHZ}MHz | CORE=${CORE_MHZ}MHz | VT=$VT_MODE | ICG=$ICG_EN"

# -----------------------------------------------------------------------------
# 1. Library Configuration (Single-Vt vs Multi-Vt HVT/RVT/LVT + SRAM macro)
# -----------------------------------------------------------------------------
require_file $SAED32_RVT_DB_SS  "SAED32 RVT SS .db"
require_file $SAED32_SRAM_DB_SS "SAED32 SRAM SS .db"

set target_libs [list $SAED32_RVT_DB_SS]
if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} {
    require_file $SAED32_HVT_DB_SS "SAED32 HVT SS .db"
    lappend target_libs $SAED32_HVT_DB_SS
}
if {$VT_MODE eq "mix"} {
    require_file $SAED32_LVT_DB_SS "SAED32 LVT SS .db"
    lappend target_libs $SAED32_LVT_DB_SS
}

set_app_var search_path [concat . $FLOW_DIR $REPO_ROOT [file dirname $SAED32_RVT_DB_SS] [file dirname $SAED32_SRAM_DB_SS]]
set_app_var target_library $target_libs
set_app_var link_library   [concat * $target_libs [list $SAED32_SRAM_DB_SS]]
set_app_var symbol_library ""

# Synthesis naming & Formality SVF tracking
set_app_var verilogout_no_tri true
set_app_var hdlin_enable_hier_map true
set_app_var hdlin_preserve_sequential all
set_svf [file join $OUT_DIR "${TOP}_syn.svf"]

# -----------------------------------------------------------------------------
# 2. Read & Elaborate SystemVerilog RTL
# -----------------------------------------------------------------------------
set rtl_files [flow_read_filelist $RTL_FILELIST $REPO_ROOT]
flow_info "Reading [llength $rtl_files] synthesizable RTL files (filelist: $RTL_FILELIST)"

# Define SYNTHESIS; select SAED32 CGLPPRX2_RVT explicit ICG when ICG_EN=1,
# or behavioral clock-enable flops (ICG_AS_ENABLE) when ICG_EN=0 for Exp 2 baseline.
set sv_defines [list SYNTHESIS]
if {$ICG_EN} {
    lappend sv_defines SAED32_CELLS
} else {
    lappend sv_defines ICG_AS_ENABLE
}

define_design_lib WORK -path [file join $RUN_DIR work_dc]
analyze -format sverilog -define $sv_defines $rtl_files
elaborate $TOP -architecture verilog -library WORK
current_design $TOP
link

# Explicitly tag threshold_voltage_group attributes on linked libraries for Multi-Vt reporting
set rvt_lib_obj [get_libs -quiet *rvt*]
if {[sizeof_collection $rvt_lib_obj] > 0} {
    set_attribute $rvt_lib_obj default_threshold_voltage_group RVT -type string
}
if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} {
    set hvt_lib_obj [get_libs -quiet *hvt*]
    if {[sizeof_collection $hvt_lib_obj] > 0} {
        set_attribute $hvt_lib_obj default_threshold_voltage_group HVT -type string
    }
}
if {$VT_MODE eq "mix"} {
    set lvt_lib_obj [get_libs -quiet *lvt*]
    if {[sizeof_collection $lvt_lib_obj] > 0} {
        set_attribute $lvt_lib_obj default_threshold_voltage_group LVT -type string
    }
}

# Structural check before constraints
redirect -file [file join $RPT_DIR check_design.rpt] { check_design -summary; check_design }

# -----------------------------------------------------------------------------
# 3. Dont-Use Policy, SRAM Macro Protection, and Multi-Clock SDC
# -----------------------------------------------------------------------------
source [file join $FLOW_DIR config dont_use.tcl]
source [file join $FLOW_DIR constraints tpu_top.sdc]

# Protect all 8 physical SRAM1RW512x32 macros from synthesis modification
# (resolve_sram_cell handles both direct and sram_sp gen_512x64/gen_256x64 scopes)
foreach sram_inst $SRAM_MACRO_INSTS {
    set sram_c [resolve_sram_cell $sram_inst]
    if {[sizeof_collection $sram_c] > 0} {
        set_dont_touch $sram_c true
    } else {
        flow_warn "SRAM instance '$sram_inst' not matched yet (verify hierarchy after M4)."
    }
}

# Preserve explicit icg_cell wrappers when ICG_EN=1
if {$ICG_EN} {
    set icg_insts [get_cells -quiet -hier *u_icg*]
    if {[sizeof_collection $icg_insts] > 0} {
        set_dont_touch $icg_insts true
    }
}

# Verify constraints & exceptions prior to compile
redirect -file [file join $RPT_DIR check_timing.rpt]       { check_timing -verbose }
redirect -file [file join $RPT_DIR exceptions_ignored.rpt] { report_exceptions -ignored }

# -----------------------------------------------------------------------------
# 4. Low-Power Optimization (Multi-Vt + Clock Gating Style)
# -----------------------------------------------------------------------------
if {$VT_MODE eq "rvt_hvt" || $VT_MODE eq "mix"} {
    set_leakage_optimization true
}
if {$VT_MODE eq "mix"} {
    # Cap LVT usage so timing-critical paths get LVT while non-critical paths stay HVT/RVT
    set_multi_vth_constraint -lvth_groups {LVT} -lvth_percentage $LVT_MAX_PCT -cost cell_count
}

if {$ICG_EN} {
    flow_info "Enabling integrated latch-based clock gating (compile_ultra -gate_clock)"
    set_clock_gating_style \
        -sequential_cell latch \
        -positive_edge_logic {integrated} \
        -control_point before \
        -control_signal scan_enable \
        -minimum_bitwidth 4 \
        -max_fanout 32
    compile_ultra -gate_clock -no_autoungroup
} else {
    flow_info "ICG disabled (Exp 2 baseline: compile_ultra without -gate_clock)"
    compile_ultra -no_autoungroup
}

# Incremental optimization pass for clean setup & leakage recovery
if {$ICG_EN} {
    compile_ultra -incremental -gate_clock -no_autoungroup
} else {
    compile_ultra -incremental -no_autoungroup
}

# -----------------------------------------------------------------------------
# 5. Verilog Naming Rules & Outputs
# -----------------------------------------------------------------------------
change_names -rules verilog -hierarchy

write -format verilog -hierarchy -output [file join $OUT_DIR "${TOP}_syn.v"]
write -format ddc     -hierarchy -output [file join $OUT_DIR "${TOP}_syn.ddc"]
write_sdc -nosplit                       [file join $OUT_DIR "${TOP}_syn.sdc"]
write_sdf -version 2.1                   [file join $OUT_DIR "${TOP}_syn.sdf"]
set_svf -off

# -----------------------------------------------------------------------------
# 6. QoR, Area, Timing, Power, Clock-Gating, and Multi-Vt Reports
# -----------------------------------------------------------------------------
redirect -file [file join $RPT_DIR qor.rpt]          { report_qor }
redirect -file [file join $RPT_DIR area.rpt]         { report_area -nosplit }
redirect -file [file join $RPT_DIR area_hier.rpt]    { report_area -hierarchy -nosplit }
redirect -file [file join $RPT_DIR timing_setup.rpt] { report_timing -delay_type max -max_paths 25 -nworst 1 -input_pins -nets -transition_time -capacitance -nosplit }
redirect -file [file join $RPT_DIR timing_hold.rpt]  { report_timing -delay_type min -max_paths 25 -nworst 1 -input_pins -nets -nosplit }
redirect -file [file join $RPT_DIR power.rpt]        { report_power -hierarchy -nosplit }
redirect -file [file join $RPT_DIR clock_gating.rpt] { report_clock_gating -verbose -nosplit }
redirect -file [file join $RPT_DIR vth.rpt]          { report_threshold_voltage_group -nosplit }
redirect -file [file join $RPT_DIR ref.rpt]          { report_reference -nosplit }

flow_banner "Design Compiler Synthesis COMPLETE -> $OUT_DIR/${TOP}_syn.v"
quit
