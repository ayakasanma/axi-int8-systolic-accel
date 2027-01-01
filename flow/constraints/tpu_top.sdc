# =============================================================================
# flow/constraints/tpu_top.sdc
# Master multi-clock SDC for tpu_top (Dual-Clock AXI4 INT8 Systolic Accelerator).
# Shared across Design Compiler (STAGE=syn), ICC2/Innovus (STAGE=pnr), and
# PrimeTime STA (STAGE=sta).
#
# Exact top-level ports (per PROJECT.md interface contract):
#   Clocks/Reset : aclk, core_clk, aresetn
#   Interrupt    : irq (aclk domain)
#   AXI4-Lite    : s_axil_* (aclk domain)
#   AXI4 Master  : m_axi_*  (aclk domain)
# =============================================================================

# Standalone defaults if sourced outside design.tcl
if {![info exists BUS_MHZ]}          { set BUS_MHZ          200.0 }
if {![info exists CORE_MHZ]}         { set CORE_MHZ         400.0 }
if {![info exists STAGE]}            { set STAGE            "syn" }
if {![info exists CLK_UNCERT_SETUP]} { set CLK_UNCERT_SETUP 0.10 }
if {![info exists CLK_UNCERT_HOLD]}  { set CLK_UNCERT_HOLD  0.05 }
if {![info exists CLK_TRANS_PRECTS]} { set CLK_TRANS_PRECTS 0.10 }
if {![info exists IO_DELAY_FRAC]}    { set IO_DELAY_FRAC    0.35 }
if {![info exists OUTPUT_LOAD_PF]}   { set OUTPUT_LOAD_PF   0.015 }
if {![info exists MAX_TRANS_NS]}     { set MAX_TRANS_NS     0.25 }
if {![info exists MAX_FANOUT]}       { set MAX_FANOUT       32 }
if {![info exists SAED32_DRIVE_CELL]} { set SAED32_DRIVE_CELL "NBUFFX4_RVT" }
if {![info exists SAED32_DRIVE_PIN]}  { set SAED32_DRIVE_PIN  "Y" }

set BUS_P  [expr {1000.0 / double($BUS_MHZ)}]
set CORE_P [expr {1000.0 / double($CORE_MHZ)}]
set BUS_IO_DLY [expr {$IO_DELAY_FRAC * $BUS_P}]

# -----------------------------------------------------------------------------
# 1. Primary Clocks
# -----------------------------------------------------------------------------
create_clock -name aclk     -period $BUS_P  [get_ports aclk]
create_clock -name core_clk -period $CORE_P [get_ports core_clk]

# Clock uncertainty (jitter + OCV margin)
set_clock_uncertainty -setup $CLK_UNCERT_SETUP [all_clocks]
set_clock_uncertainty -hold  $CLK_UNCERT_HOLD  [all_clocks]

# Pre-CTS ideal clock transition vs Post-CTS/Signoff propagated clock
if {$STAGE eq "syn" || $STAGE eq "pnr"} {
    set_clock_transition $CLK_TRANS_PRECTS [all_clocks]
    set_clock_latency -source 0.15 [all_clocks]
} elseif {$STAGE eq "sta"} {
    set_propagated_clock [all_clocks]
}
# Note: during STAGE=pnr, ICC2 (04_cts.tcl) / Innovus switch to propagated clocks at CTS.

# -----------------------------------------------------------------------------
# 2. Reset False Path (async assert; sync deassert in u_rst_sync_bus / _core)
# -----------------------------------------------------------------------------
set_false_path -from [get_ports aresetn]

# -----------------------------------------------------------------------------
# 3. Bus-Domain I/O Delays (all AXI4-Lite, AXI4 Master, and IRQ ports -> aclk)
# -----------------------------------------------------------------------------
set bus_in_ports [get_ports -quiet { \
    s_axil_awaddr* s_axil_awprot* s_axil_awvalid \
    s_axil_wdata*  s_axil_wstrb*  s_axil_wvalid \
    s_axil_bready \
    s_axil_araddr* s_axil_arprot* s_axil_arvalid \
    s_axil_rready \
    m_axi_awready \
    m_axi_wready \
    m_axi_bid* m_axi_bresp* m_axi_bvalid \
    m_axi_arready \
    m_axi_rid* m_axi_rdata* m_axi_rresp* m_axi_rlast m_axi_rvalid \
}]

set bus_out_ports [get_ports -quiet { \
    irq \
    s_axil_awready \
    s_axil_wready \
    s_axil_bresp* s_axil_bvalid \
    s_axil_arready \
    s_axil_rdata* s_axil_rresp* s_axil_rvalid \
    m_axi_awid* m_axi_awaddr* m_axi_awlen* m_axi_awsize* m_axi_awburst* \
    m_axi_awlock m_axi_awcache* m_axi_awprot* m_axi_awqos* m_axi_awvalid \
    m_axi_wdata* m_axi_wstrb* m_axi_wlast m_axi_wvalid \
    m_axi_bready \
    m_axi_arid* m_axi_araddr* m_axi_arlen* m_axi_arsize* m_axi_arburst* \
    m_axi_arlock m_axi_arcache* m_axi_arprot* m_axi_arqos* m_axi_arvalid \
    m_axi_rready \
}]

if {[sizeof_collection $bus_in_ports] > 0} {
    set_input_delay  -clock aclk -max $BUS_IO_DLY                  $bus_in_ports
    set_input_delay  -clock aclk -min [expr {0.10 * $BUS_P}]       $bus_in_ports
}
if {[sizeof_collection $bus_out_ports] > 0} {
    set_output_delay -clock aclk -max $BUS_IO_DLY                  $bus_out_ports
    set_output_delay -clock aclk -min [expr {-0.05 * $BUS_P}]      $bus_out_ports
}

# -----------------------------------------------------------------------------
# 4. Driving Cell, Output Load, and Design Rule Constraints (DRC)
# -----------------------------------------------------------------------------
set non_clk_inputs [remove_from_collection [all_inputs] [get_ports {aclk core_clk aresetn}]]
if {[sizeof_collection $non_clk_inputs] > 0} {
    set_driving_cell -lib_cell $SAED32_DRIVE_CELL -pin $SAED32_DRIVE_PIN $non_clk_inputs
}
set_load $OUTPUT_LOAD_PF [all_outputs]

set_max_transition $MAX_TRANS_NS [current_design]
set_max_fanout     $MAX_FANOUT   [current_design]

# -----------------------------------------------------------------------------
# 5. Path Groups (separate bus_clk, core_clk, and I/O paths for optimization)
# -----------------------------------------------------------------------------
if {[info exists ::synopsys_program_name] && $::synopsys_program_name ne ""} {
    group_path -name reg2reg_bus  -from [get_clocks aclk]     -to [get_clocks aclk]     -weight 2
    group_path -name reg2reg_core -from [get_clocks core_clk] -to [get_clocks core_clk] -weight 5
    group_path -name in2reg       -from $non_clk_inputs
    group_path -name reg2out      -to   [all_outputs]
}

# -----------------------------------------------------------------------------
# 6. Dual-Clock CDC Constraints (Decision D11 — NO set_clock_groups -asynchronous)
# -----------------------------------------------------------------------------
set _sdc_dir [file dirname [file normalize [info script]]]
source [file join $_sdc_dir cdc.sdc]
