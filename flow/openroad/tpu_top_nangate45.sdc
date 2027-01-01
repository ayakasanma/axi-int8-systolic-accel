# =============================================================================
# flow/openroad/tpu_top_nangate45.sdc
# Dual-clock SDC for tpu_top on Nangate45 Open-Source PDK Shadow Flow (D11/D15).
#
# CRITICAL DESIGN POINT (Decision D11):
#   NO `set_clock_groups -asynchronous` between aclk and core_clk!
#   Instead we use:
#     1. Hold-only false paths across the async clock boundary
#     2. `set_max_delay -ignore_clock_latency` (OpenSTA / Synopsys datapath-only
#        bound) on every CDC crossing (<= min(T_aclk, T_core) for Gray pointers
#        and toggle handshakes; <= 2*T_dst for quasi-static payloads/FIFO RAM).
#
# HONESTY NOTICE (Decision D15):
#   Nangate45 45nm typical corner (1.10V, 25C) shadow target:
#     aclk     = 200 MHz (5.0 ns)
#     core_clk = 250 MHz (4.0 ns)   [override via CORE_PERIOD env var if desired]
#   Library units: time = 1ns, capacitance = 1fF.
# =============================================================================

set aclk_period [expr {[info exists ::env(ACLK_PERIOD)] ? double($::env(ACLK_PERIOD)) : 5.0}]
set core_period [expr {[info exists ::env(CORE_PERIOD)] ? double($::env(CORE_PERIOD)) : 4.0}]
set min_period  [expr {$aclk_period < $core_period ? $aclk_period : $core_period}]

# -----------------------------------------------------------------------------
# 1. Primary Clocks
# -----------------------------------------------------------------------------
create_clock -name aclk     -period $aclk_period [get_ports aclk]
create_clock -name core_clk -period $core_period [get_ports core_clk]

set_clock_uncertainty -setup 0.12 [all_clocks]
set_clock_uncertainty -hold  0.06 [all_clocks]
set_clock_transition 0.10 [all_clocks]

# -----------------------------------------------------------------------------
# 2. Async Reset False Path (async assert; sync deassert in rst_sync)
# -----------------------------------------------------------------------------
set_false_path -from [get_ports aresetn]

# -----------------------------------------------------------------------------
# 3. Bus-Domain I/O Delays (AXI4-Lite, AXI4 Master, IRQ -> aclk)
# -----------------------------------------------------------------------------
set io_max_dly [expr {0.30 * $aclk_period}]
set io_min_dly [expr {0.05 * $aclk_period}]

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

if {[llength $bus_in_ports] > 0} {
    set_input_delay  -clock aclk -max $io_max_dly $bus_in_ports
    set_input_delay  -clock aclk -min $io_min_dly $bus_in_ports
}
if {[llength $bus_out_ports] > 0} {
    set_output_delay -clock aclk -max $io_max_dly $bus_out_ports
    set_output_delay -clock aclk -min [expr {-0.05 * $aclk_period}] $bus_out_ports
}

# -----------------------------------------------------------------------------
# 4. Driving Cell, Output Load (15 fF in Nangate45 fF units), and DRCs
# -----------------------------------------------------------------------------
if {[llength $bus_in_ports] > 0} {
    set_driving_cell -lib_cell BUF_X4 -pin Z $bus_in_ports
}
set_load 15.0 [all_outputs]

set_max_transition 0.25 [current_design]
set_max_fanout     32   [current_design]

# -----------------------------------------------------------------------------
# 5. Dual-Clock CDC Constraints (Decision D11 — NO set_clock_groups -asynchronous)
#    Helper resolves destination synchronizer FFs from Yosys-flattened net names
#    (e.g. u_in_fifo.u_sync_w2r.meta_q[*]) so every single CDC bit is bounded!
# -----------------------------------------------------------------------------
proc _ff_cells_from_q_nets {net_pat} {
    set nets [get_nets -quiet $net_pat]
    if {[llength $nets] == 0} {
        return {}
    }
    set drv_pins [get_pins -quiet -of_objects $nets -filter "direction == output"]
    if {[llength $drv_pins] == 0} {
        return {}
    }
    return [get_cells -quiet -of_objects $drv_pins]
}

# 5a. Hold-only false paths across the async clock boundary
set_false_path -hold -from [get_clocks aclk]     -to [get_clocks core_clk]
set_false_path -hold -from [get_clocks core_clk] -to [get_clocks aclk]

# 5b. Catch-all datapath-only bounds for quasi-static CDC data/FIFO memory paths
#     (applied BEFORE specific Gray/toggle bounds below, which override cleanly)
set_max_delay -ignore_clock_latency -from [get_clocks aclk]     -to [get_clocks core_clk] [expr {2.0 * $core_period}]
set_max_delay -ignore_clock_latency -from [get_clocks core_clk] -to [get_clocks aclk]     [expr {2.0 * $aclk_period}]

# 5c. Strict <= min(T_aclk, T_core) bounds on Gray-code FIFO pointers & toggles
foreach {src_clk dst_net_pat} {
    aclk     "u_in_fifo.u_sync_w2r.meta_q*"
    core_clk "u_in_fifo.u_sync_r2w.meta_q*"
    core_clk "u_out_fifo.u_sync_w2r.meta_q*"
    aclk     "u_out_fifo.u_sync_r2w.meta_q*"
    aclk     "u_cfg_cdc.u_req_sync.meta_q*"
    core_clk "u_cfg_cdc.u_ack_sync.meta_q*"
    core_clk "u_done_cdc.u_req_sync.meta_q*"
    aclk     "u_done_cdc.u_ack_sync.meta_q*"
    core_clk "u_core_busy_sync.meta_q*"
} {
    set dst_ffs [_ff_cells_from_q_nets $dst_net_pat]
    if {[llength $dst_ffs] > 0} {
        set_max_delay -ignore_clock_latency -from [get_clocks $src_clk] -to $dst_ffs $min_period
    }
}
