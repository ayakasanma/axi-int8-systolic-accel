# =============================================================================
# flow/scripts/day0/smoke_pt.tcl
# <1-minute Day-0 PrimeTime sanity check:
#   - Writes a 3-cell SAED32 RVT netlist into /tmp and links it against RVT .db
#   - Verifies report_timing + set_max_delay -ignore_clock_latency syntax
# Run on UIUC VM: pt_shell -f flow/scripts/day0/smoke_pt.tcl
# =============================================================================

set _script_dir [file dirname [file normalize [info script]]]
set FLOW_DIR    [file normalize [file join $_script_dir .. ..]]

source [file join $FLOW_DIR scripts utils common.tcl]
load_saed32_paths $FLOW_DIR

flow_banner "Day-0 Smoke Check: PrimeTime (3-cell link + CDC syntax)"

require_file $SAED32_RVT_DB_SS "RVT SS .db"
set_app_var link_path [list * $SAED32_RVT_DB_SS]

set tmp_v [file join /tmp "smoke_pt_3cell_[pid].v"]
if {![info exists ::FLOW_LINT_MODE] || !$::FLOW_LINT_MODE} {
    set fh [open $tmp_v w]
    puts $fh "module smoke_pt_top (input clk1, input clk2, input d, output q);"
    puts $fh "  wire q1, n1;"
    puts $fh "  DFFX1_RVT  u_ff1 (.CLK(clk1), .D(d),  .Q(q1));"
    puts $fh "  NBUFFX4_RVT u_buf (.A(q1), .Y(n1));"
    puts $fh "  DFFX1_RVT  u_ff2 (.CLK(clk2), .D(n1), .Q(q));"
    puts $fh "endmodule"
    close $fh
}

read_verilog $tmp_v
current_design smoke_pt_top
link_design

create_clock -name clk1 -period 5.0 [get_ports clk1]
create_clock -name clk2 -period 2.5 [get_ports clk2]
set_false_path -hold -from [get_clocks clk1] -to [get_clocks clk2]
set_max_delay 2.5 -ignore_clock_latency -from [get_cells u_ff1] -to [get_cells u_ff2]

update_timing -full
report_timing -from [get_cells u_ff1] -to [get_cells u_ff2]
report_exceptions -ignored

if {![info exists ::FLOW_LINT_MODE] || !$::FLOW_LINT_MODE} {
    file delete -force $tmp_v
}

flow_banner "Day-0 PrimeTime Smoke Check COMPLETE"
quit
