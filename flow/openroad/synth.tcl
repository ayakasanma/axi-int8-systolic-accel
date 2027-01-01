# =============================================================================
# flow/openroad/synth.tcl
# Yosys (read_slang) Gate-Level Synthesis of tpu_top onto Nangate45 Open PDK.
#
# HONESTY NOTICE (Decision D15):
#   Open-Source PDK Shadow Flow (Nangate45 + synthetic SRAM1RW512x32 macro).
#   NOT SAED32 / Design Compiler commercial synthesis.
# =============================================================================

yosys -import

set script_dir [file dirname [file normalize [info script]]]
set repo_root  [file normalize [file join $script_dir .. ..]]
set pdk_dir    [expr {[info exists ::env(NANGATE45_DIR)] ? $::env(NANGATE45_DIR) : "/opt/eda/pdk/nangate45"}]
set build_dir  [expr {[info exists ::env(BUILD_DIR)]     ? $::env(BUILD_DIR)     : [file join $script_dir build]}]
set abc_d_ps   [expr {[info exists ::env(ABC_DELAY_PS)]  ? $::env(ABC_DELAY_PS)  : 2800}]

file mkdir $build_dir

set lib_stdcell [file join $pdk_dir lib NangateOpenCellLibrary_typical.lib]
set lib_sram    [file join $script_dir macros SRAM1RW512x32.lib]
set sram_bb_sv  [file join $script_dir macros SRAM1RW512x32_bb.sv]
set icg_sv      [file join $script_dir rtl icg_cell_nangate45.sv]
set adders_v    [file join $pdk_dir cells_adders.v]

if {![file exists $lib_stdcell]} {
    error "Nangate45 liberty not found at $lib_stdcell"
}
if {![file exists $lib_sram] || ![file exists $sram_bb_sv]} {
    error "Synthetic SRAM1RW512x32 collateral missing in [file join $script_dir macros]. Run gen_sram_macro.py first."
}

# Build synthesizable RTL list from rtl/filelist_synth.f, substituting our
# Nangate45 CLKGATETST_X2 wrapper for behavioral rtl/core/icg_cell.sv.
set filelist_path [file join $repo_root rtl filelist_synth.f]
set fh [open $filelist_path r]
set rtl_files [list $sram_bb_sv $icg_sv]
while {[gets $fh line] >= 0} {
    set trimmed [string trim $line]
    if {$trimmed eq "" || [string match "//*" $trimmed] || [string match "#*" $trimmed]} {
        continue
    }
    if {$trimmed eq "rtl/core/icg_cell.sv"} {
        continue
    }
    lappend rtl_files [file join $repo_root $trimmed]
}
close $fh

# Provide a tiny blackbox for the unused generate-branch SRAM1RW256x32 so slang elaborates cleanly
set sram256_bb [file join $build_dir sram256_bb.sv]
set fbb [open $sram256_bb w]
puts $fbb "(* blackbox *) module SRAM1RW256x32 (input wire \[7:0\] A, input wire CE, input wire WEB, input wire OEB, input wire CSB, input wire \[31:0\] I, output wire \[31:0\] O); endmodule"
close $fbb
lappend rtl_files $sram256_bb

# Read Liberty files for technology mapping & area/timing stats
read_liberty -lib $lib_stdcell
read_liberty -lib $lib_sram

# Elaborate SystemVerilog-2017 via Yosys-slang frontend
eval read_slang -DSYNTHESIS --top tpu_top $rtl_files

# Check hierarchy and preserve CDC synchronizers / Gray pointers / SRAM / ICG
hierarchy -check -top tpu_top

# Protect CDC synchronizer & Gray-pointer flops from aggressive merging/renaming
setattr -set keep 1 tpu_top/u_rst_sync_bus
setattr -set keep 1 tpu_top/u_rst_sync_core
setattr -set keep 1 tpu_top/u_core_busy_sync

# Run synthesis: flatten with clean hierarchical names (u_core.u_act0...)
# Keep -noabc initially so we can map adders + DFFs + ABC with Nangate45 target delay
synth -top tpu_top -flatten -noabc

# Map full/half adders onto Nangate45 FA_X1 / HA_X1 before ABC
if {[file exists $adders_v]} {
    extract_fa -fa -v
    techmap -map $adders_v
    opt -fast
}

# Map flip-flops onto Nangate45 library
dfflibmap -liberty $lib_stdcell

# Map combinational logic with ABC targeting core clock (exclude hard-to-route cells per ORFS config.mk)
abc -liberty $lib_stdcell \
    -D $abc_d_ps \
    -dont_use TAPCELL_X1 \
    -dont_use FILLCELL_X1 \
    -dont_use AOI211_X1 \
    -dont_use OAI211_X1 \
    -dont_use CLKGATE_X1 \
    -dont_use CLKGATE_X2 \
    -dont_use CLKGATE_X4 \
    -dont_use CLKGATE_X8 \
    -dont_use CLKGATETST_X1 \
    -dont_use CLKGATETST_X2 \
    -dont_use CLKGATETST_X4 \
    -dont_use CLKGATETST_X8 \
    -dont_use DLH_X1 \
    -dont_use DLH_X2 \
    -dont_use DLL_X1 \
    -dont_use DLL_X2 \
    -dont_use LOGIC0_X1 \
    -dont_use LOGIC1_X1

# Replace remaining 1'b0 / 1'b1 tie constants with Nangate45 LOGIC0_X1 / LOGIC1_X1
hilomap -hicell LOGIC1_X1 Z -locell LOGIC0_X1 Z

# Eliminate any dangling wires/assigns and insert buffers for direct port-to-port wires
setundef -zero
opt_clean -purge
insbuf -buf BUF_X1 A Z
opt_clean -purge

# Structural integrity check
check -assert

# Emit synthesis statistics (stdcell + SRAM macro areas)
tee -o [file join $build_dir synth_stat.txt] stat -liberty $lib_stdcell -liberty $lib_sram

# Write gate-level netlist for OpenROAD
set out_v [file join $build_dir tpu_top_mapped.v]
write_verilog -noattr -noexpr -nohex -nodec $out_v
puts "\[SYNTH\] Wrote mapped Nangate45 netlist: $out_v"
