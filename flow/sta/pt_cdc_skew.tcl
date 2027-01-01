# =============================================================================
# flow/sta/pt_cdc_skew.tcl
# Custom PrimeTime Gray-Pointer Bit-to-Bit Skew Verification (Decision D11).
#
# Why a custom PrimeTime script instead of `set_bus_skew`?
#   `set_bus_skew` is a Xilinx/Vivado-specific FPGA constraint — it does NOT
#   exist in Synopsys PrimeTime or Design Compiler.
#   Per Decision D11, we bound every Gray-pointer bit with `set_max_delay
#   -ignore_clock_latency <= min(T_bus, T_core)` in `cdc.sdc`, and then run
#   this signoff check in PrimeTime to verify BOTH:
#     (a) max_arrival(bit_i)               <= 1.0 * min(T_bus, T_core)
#     (b) max_arrival - min_arrival (skew) <= 0.5 * min(T_bus, T_core)
#   across all bits of every Gray-pointer crossing!
#
# Can be sourced by pt_sta.tcl or executed standalone inside pt_shell.
# =============================================================================

if {![info exists BUS_MHZ]}  { set BUS_MHZ  200.0 }
if {![info exists CORE_MHZ]} { set CORE_MHZ 400.0 }
if {![info exists STA_RPT_DIR]} {
    set _sta_dir [file dirname [file normalize [info script]]]
    set FLOW_DIR [file normalize [file join $_sta_dir ..]]
    if {[info procs flow_info] eq ""} {
        source [file join $FLOW_DIR scripts utils common.tcl]
    }
    set STA_RPT_DIR [file join $FLOW_DIR runs default reports sta]
    ensure_dir $STA_RPT_DIR
}

set _bus_p  [expr {1000.0 / double($BUS_MHZ)}]
set _core_p [expr {1000.0 / double($CORE_MHZ)}]
set _min_p  [expr {$_bus_p < $_core_p ? $_bus_p : $_core_p}]
set _max_delay_limit $_min_p
set _max_skew_limit  [expr {0.5 * $_min_p}]

set gray_buses [list \
    [list "u_in_fifo_w2r"  "u_in_fifo/wptr_gray_q*"  "u_in_fifo/u_sync_w2r/meta_q*"] \
    [list "u_in_fifo_r2w"  "u_in_fifo/rptr_gray_q*"  "u_in_fifo/u_sync_r2w/meta_q*"] \
    [list "u_out_fifo_w2r" "u_out_fifo/wptr_gray_q*" "u_out_fifo/u_sync_w2r/meta_q*"] \
    [list "u_out_fifo_r2w" "u_out_fifo/rptr_gray_q*" "u_out_fifo/u_sync_r2w/meta_q*"] \
]

set skew_rpt_file [file join $STA_RPT_DIR cdc_skew.rpt]
set overall_pass 1
set report_lines [list \
    "=============================================================================" \
    "  PrimeTime Gray-Pointer CDC Bit-to-Bit Skew Report (Decision D11)" \
    [format "  T_bus=%.3f ns | T_core=%.3f ns | MINP=%.3f ns | SkewLimit=%.3f ns" $_bus_p $_core_p $_min_p $_max_skew_limit] \
    "=============================================================================" \
    [format "%-18s %5s %10s %10s %10s %10s %8s" "CDC_BUS" "BITS" "MIN_NS" "MAX_NS" "SKEW_NS" "LIMIT_NS" "STATUS"] \
    "-----------------------------------------------------------------------------" \
]

foreach entry $gray_buses {
    lassign $entry bus_name src_pat dst_pat
    set dst_cells [get_cells -quiet -hier -filter "full_name =~ $dst_pat"]
    if {[sizeof_collection $dst_cells] == 0} {
        set dst_cells [get_cells -quiet $dst_pat]
    }
    set src_cells [get_cells -quiet -hier -filter "full_name =~ $src_pat"]
    if {[sizeof_collection $src_cells] == 0} {
        set src_cells [get_cells -quiet $src_pat]
    }

    set min_arr 1e9
    set max_arr -1e9
    set n_bits  0

    foreach_in_collection dcell $dst_cells {
        set cname [get_object_name $dcell]
        set dpin  [get_pins -quiet "${cname}/D"]
        if {[sizeof_collection $dpin] == 0} {
            set dpin $dcell
        }
        set paths [get_timing_paths -from $src_cells -to $dpin -max_paths 1 -nworst 1 -delay_type max]
        if {[sizeof_collection $paths] > 0} {
            set arr [get_attribute -quiet $paths arrival]
            if {[string is double -strict $arr]} {
                if {$arr < $min_arr} { set min_arr $arr }
                if {$arr > $max_arr} { set max_arr $arr }
                incr n_bits
            }
        }
    }

    if {$n_bits == 0} {
        set bus_status "NO_PATHS"
        set overall_pass 0
        lappend report_lines [format "%-18s %5d %10s %10s %10s %10.3f %8s" \
            $bus_name 0 "N/A" "N/A" "N/A" $_max_skew_limit $bus_status]
    } else {
        set skew [expr {$max_arr - $min_arr}]
        if {$skew <= $_max_skew_limit && $max_arr <= $_max_delay_limit} {
            set bus_status "PASS"
        } else {
            set bus_status "FAIL"
            set overall_pass 0
        }
        lappend report_lines [format "%-18s %5d %10.4f %10.4f %10.4f %10.4f %8s" \
            $bus_name $n_bits $min_arr $max_arr $skew $_max_skew_limit $bus_status]
    }
}

lappend report_lines "-----------------------------------------------------------------------------"
if {$overall_pass} {
    lappend report_lines "CDC_SKEW_STATUS: PASS"
} else {
    lappend report_lines "CDC_SKEW_STATUS: FAIL"
}

if {![info exists ::FLOW_LINT_MODE] || !$::FLOW_LINT_MODE} {
    set fh [open $skew_rpt_file w]
    foreach line $report_lines {
        puts $fh $line
        puts $line
    }
    close $fh
} else {
    foreach line $report_lines { puts $line }
}
