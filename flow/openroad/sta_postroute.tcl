# =============================================================================
# flow/openroad/sta_postroute.tcl
# Standalone OpenSTA (`sta`) post-route signoff timing check on routed Verilog
# + OpenRCX-extracted SPEF for tpu_top (Nangate45 Open-Source Shadow Flow).
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set pdk_dir    [expr {[info exists ::env(NANGATE45_DIR)] ? $::env(NANGATE45_DIR) : "/opt/eda/pdk/nangate45"}]
set build_dir  [expr {[info exists ::env(BUILD_DIR)]     ? $::env(BUILD_DIR)     : [file join $script_dir build]}]
set fp_mode    [expr {[info exists ::env(FP_MODE)]       ? $::env(FP_MODE)       : "symmetric"}]
set run_dir    [file join $build_dir $fp_mode]

read_liberty [file join $pdk_dir lib NangateOpenCellLibrary_typical.lib]
read_liberty [file join $script_dir macros SRAM1RW512x32.lib]
read_verilog [file join $run_dir tpu_top_routed.v]
link_design tpu_top

read_sdc [file join $script_dir tpu_top_nangate45.sdc]
set_propagated_clock [all_clocks]
read_spef [file join $run_dir tpu_top.spef]

puts "============================================================================="
puts " Standalone OpenSTA Post-Route Signoff — tpu_top ($fp_mode | Nangate45)"
puts "============================================================================="
report_wns -max -digits 4
report_tns -max -digits 4
report_wns -min -digits 4
report_tns -min -digits 4
report_clock_skew -setup -digits 4
report_clock_skew -hold  -digits 4

puts "--- WORST SETUP PATH (core_clk) ---"
report_checks -path_delay max -to [get_clocks core_clk] -group_path_count 1 -digits 4
puts "--- WORST SETUP PATH (aclk) ---"
report_checks -path_delay max -to [get_clocks aclk]     -group_path_count 1 -digits 4
puts "--- WORST HOLD PATH (ALL) ---"
report_checks -path_delay min -group_path_count 1 -digits 4
puts "--- WORST CDC PATH (aclk -> core_clk) ---"
report_checks -path_delay max -from [get_clocks aclk]     -to [get_clocks core_clk] -group_path_count 1 -digits 4
puts "--- WORST CDC PATH (core_clk -> aclk) ---"
report_checks -path_delay max -from [get_clocks core_clk] -to [get_clocks aclk]     -group_path_count 1 -digits 4
puts "--- DESIGN RULE VIOLATIONS (SLEW / CAP / FANOUT) ---"
report_check_types -max_slew -max_capacitance -max_fanout -violators
exit
