# =============================================================================
# flow/constraints/cdc.sdc
# Dual-clock CDC constraints for tpu_top (aclk <-> core_clk) — Decision D11.
#
# CRITICAL DESIGN POINT (Decision D11):
#   We DELIBERATELY DO NOT use `set_clock_groups -asynchronous` between `aclk`
#   and `core_clk`!
#
#   Why? In both Synopsys (DC/ICC2/PrimeTime) and Cadence (Genus/Innovus/Tempus)
#   SDC exception precedence rules, `set_clock_groups -asynchronous` (and
#   full-path `set_false_path`) takes HIGHER precedence than `set_max_delay`.
#   Combining `set_clock_groups -asynchronous` with `set_max_delay` on Gray-code
#   FIFO pointers causes the tool to silently IGNORE the `set_max_delay` bound,
#   allowing arbitrary multi-cycle routing skew across Gray-code bits and
#   violating the single-bit-change invariant at the destination synchronizer!
#
#   Instead, we use:
#     1. Hold-only false paths (`set_false_path -hold`) between `aclk` and
#        `core_clk` (because asynchronous crossings have arbitrary phase).
#     2. Datapath-only `set_max_delay` bounds on every CDC crossing:
#        - Synopsys tools: `set_max_delay <val> -ignore_clock_latency ...`
#        - Cadence tools:  `set_max_delay <val> -datapath_only ...`
#     3. Gray-pointer bit-to-bit skew verification in PrimeTime via
#        `flow/sta/pt_cdc_skew.tcl` (replacing Xilinx/Vivado-only `set_bus_skew`).
#     4. `set_dont_touch` / `set_size_only` on synchronizer and Gray-pointer
#        registers (during syn/pnr) so DC `change_names` preserves these hooks.
#
#   Signoff check: `report_exceptions -ignored` MUST be empty, and
#   `check_timing -verbose` MUST report zero unconstrained endpoints.
# =============================================================================

if {![info exists BUS_MHZ]}  { set BUS_MHZ  200.0 }
if {![info exists CORE_MHZ]} { set CORE_MHZ 400.0 }
if {![info exists BUS_P]}    { set BUS_P    [expr {1000.0 / double($BUS_MHZ)}] }
if {![info exists CORE_P]}   { set CORE_P   [expr {1000.0 / double($CORE_MHZ)}] }
if {![info exists STAGE]}    { set STAGE    "syn" }

set MINP [expr {$BUS_P < $CORE_P ? $BUS_P : $CORE_P}]

# Tool-aware datapath-only max-delay helper
# Synopsys (DC/ICC2/PT): -ignore_clock_latency
# Cadence  (Innovus/Tempus): -datapath_only
proc cdc_max {from_obj to_obj val} {
    if {[info exists ::synopsys_program_name] && $::synopsys_program_name ne ""} {
        set_max_delay $val -ignore_clock_latency -from $from_obj -to $to_obj
    } else {
        set_max_delay $val -datapath_only -from $from_obj -to $to_obj
    }
}

# Safe wrapper: applies cdc_max only when both endpoint collections exist
# (prevents ignored-exception errors if an optional register is merged/absent)
proc cdc_max_cells {from_pat to_pat val} {
    set from_c [get_cells -quiet -hier -filter "full_name =~ $from_pat"]
    if {[sizeof_collection $from_c] == 0} {
        set from_c [get_cells -quiet $from_pat]
    }
    set to_c [get_cells -quiet -hier -filter "full_name =~ $to_pat"]
    if {[sizeof_collection $to_c] == 0} {
        set to_c [get_cells -quiet $to_pat]
    }
    if {[sizeof_collection $from_c] > 0 && [sizeof_collection $to_c] > 0} {
        cdc_max $from_c $to_c $val
    }
}

# -----------------------------------------------------------------------------
# 1. Hold-only false paths across the asynchronous clock boundary
# -----------------------------------------------------------------------------
set_false_path -hold -from [get_clocks aclk]     -to [get_clocks core_clk]
set_false_path -hold -from [get_clocks core_clk] -to [get_clocks aclk]

# -----------------------------------------------------------------------------
# 2. Catch-all cross-domain upper bounds (placed BEFORE cell-specific bounds;
#    cell-to-cell exceptions below override clock-to-clock defaults cleanly)
# -----------------------------------------------------------------------------
cdc_max [get_clocks aclk]     [get_clocks core_clk] [expr {2.0 * $CORE_P}]
cdc_max [get_clocks core_clk] [get_clocks aclk]     [expr {2.0 * $BUS_P}]

# -----------------------------------------------------------------------------
# 3. Gray-code Async FIFO pointer crossings (<= min(T_bus, T_core))
#    Guarantees max skew across all Gray bits is strictly < 1 destination cycle.
# -----------------------------------------------------------------------------
# IN FIFO (bus -> core data; pointers cross both directions)
cdc_max_cells "u_in_fifo/wptr_gray_q*" "u_in_fifo/u_sync_w2r/meta_q*" $MINP
cdc_max_cells "u_in_fifo/rptr_gray_q*" "u_in_fifo/u_sync_r2w/meta_q*" $MINP

# OUT FIFO (core -> bus data; pointers cross both directions)
cdc_max_cells "u_out_fifo/wptr_gray_q*" "u_out_fifo/u_sync_w2r/meta_q*" $MINP
cdc_max_cells "u_out_fifo/rptr_gray_q*" "u_out_fifo/u_sync_r2w/meta_q*" $MINP

# FIFO memory array read paths (quasi-static while entry is unread; 2 dest cycles)
set _in_mem  [get_cells -quiet u_in_fifo/mem*]
if {[sizeof_collection $_in_mem] > 0} {
    cdc_max $_in_mem [get_clocks core_clk] [expr {2.0 * $CORE_P}]
}
set _out_mem [get_cells -quiet u_out_fifo/mem*]
if {[sizeof_collection $_out_mem] > 0} {
    cdc_max $_out_mem [get_clocks aclk] [expr {2.0 * $BUS_P}]
}

# -----------------------------------------------------------------------------
# 4. Toggle Req/Ack CDC handshakes (u_cfg_cdc: bus->core, u_done_cdc: core->bus)
#    Control toggles <= min(T_bus, T_core); quasi-static data payload <= 2*T_dst
# -----------------------------------------------------------------------------
# Config snapshot crossing (aclk -> core_clk)
cdc_max_cells "u_cfg_cdc/req_tgl_q*" "u_cfg_cdc/u_req_sync/meta_q*" $MINP
cdc_max_cells "u_cfg_cdc/ack_tgl_q*" "u_cfg_cdc/u_ack_sync/meta_q*" $MINP
cdc_max_cells "u_cfg_cdc/data_q*"    "u_cfg_cdc/dst_data_q*"        [expr {2.0 * $CORE_P}]
# Also bound data_q -> core_clk if dst_data is captured directly in tpu_core
set _cfg_data [get_cells -quiet u_cfg_cdc/data_q*]
if {[sizeof_collection $_cfg_data] > 0} {
    cdc_max $_cfg_data [get_clocks core_clk] [expr {2.0 * $CORE_P}]
}

# Done + perf-counter crossing (core_clk -> aclk)
cdc_max_cells "u_done_cdc/req_tgl_q*" "u_done_cdc/u_req_sync/meta_q*" $MINP
cdc_max_cells "u_done_cdc/ack_tgl_q*" "u_done_cdc/u_ack_sync/meta_q*" $MINP
cdc_max_cells "u_done_cdc/data_q*"    "u_done_cdc/dst_data_q*"        [expr {2.0 * $BUS_P}]
set _done_data [get_cells -quiet u_done_cdc/data_q*]
if {[sizeof_collection $_done_data] > 0} {
    cdc_max $_done_data [get_clocks aclk] [expr {2.0 * $BUS_P}]
}

# -----------------------------------------------------------------------------
# 5. Single-bit status synchronizer (core_busy: core_clk -> aclk)
# -----------------------------------------------------------------------------
set _busy_meta [get_cells -quiet u_core_busy_sync/meta_q*]
if {[sizeof_collection $_busy_meta] > 0} {
    cdc_max [get_clocks core_clk] $_busy_meta $MINP
}

# -----------------------------------------------------------------------------
# 6. Synchronizer & Gray-pointer name preservation (DC / ICC2 only; skip in PT)
#    Prevents DC change_names or sequential merging from obscuring CDC hooks.
# -----------------------------------------------------------------------------
if {$STAGE ne "sta"} {
    set _preserve_sync_pats [list \
        u_rst_sync_bus/rst_meta_q* \
        u_rst_sync_bus/rst_sync_q* \
        u_rst_sync_core/rst_meta_q* \
        u_rst_sync_core/rst_sync_q* \
        u_cfg_cdc/u_req_sync/meta_q* \
        u_cfg_cdc/u_req_sync/sync_q* \
        u_cfg_cdc/u_ack_sync/meta_q* \
        u_cfg_cdc/u_ack_sync/sync_q* \
        u_done_cdc/u_req_sync/meta_q* \
        u_done_cdc/u_req_sync/sync_q* \
        u_done_cdc/u_ack_sync/meta_q* \
        u_done_cdc/u_ack_sync/sync_q* \
        u_in_fifo/u_sync_w2r/meta_q* \
        u_in_fifo/u_sync_w2r/sync_q* \
        u_in_fifo/u_sync_r2w/meta_q* \
        u_in_fifo/u_sync_r2w/sync_q* \
        u_out_fifo/u_sync_w2r/meta_q* \
        u_out_fifo/u_sync_w2r/sync_q* \
        u_out_fifo/u_sync_r2w/meta_q* \
        u_out_fifo/u_sync_r2w/sync_q* \
        u_core_busy_sync/meta_q* \
        u_core_busy_sync/sync_q* \
    ]
    set _preserve_src_pats [list \
        u_in_fifo/wptr_gray_q* \
        u_in_fifo/rptr_gray_q* \
        u_out_fifo/wptr_gray_q* \
        u_out_fifo/rptr_gray_q* \
        u_cfg_cdc/req_tgl_q* \
        u_cfg_cdc/ack_tgl_q* \
        u_done_cdc/req_tgl_q* \
        u_done_cdc/ack_tgl_q* \
    ]

    if {[info exists ::synopsys_program_name] && $::synopsys_program_name ne ""} {
        foreach pat $_preserve_sync_pats {
            set c [get_cells -quiet $pat]
            if {[sizeof_collection $c] > 0} {
                set_dont_touch $c true
            }
        }
        foreach pat $_preserve_src_pats {
            set c [get_cells -quiet $pat]
            if {[sizeof_collection $c] > 0} {
                set_size_only $c true
            }
        }
    } else {
        # Cadence Innovus/Genus preservation attribute
        foreach pat [concat $_preserve_sync_pats $_preserve_src_pats] {
            set c [get_cells -quiet $pat]
            if {[sizeof_collection $c] > 0} {
                set_dont_touch $c true
            }
        }
    }
}
