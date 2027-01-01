# =============================================================================
# flow/openroad/run_pnr.tcl
# End-to-End OpenROAD RTL-to-DEF/SPEF PnR Flow for tpu_top on Nangate45.
#
# Executes Controlled Experiment 1 (Open-Source PDK Shadow Analogue, D15):
#   FP_MODE=clustered : All 8 SRAM1RW512x32 macros tightly clustered in the
#                       North-West corner (4x2, orientation MY facing West/wall,
#                       minimal 2.80 um halo & 12.60 um channel).
#   FP_MODE=symmetric : All 8 SRAM1RW512x32 macros placed perimeter-symmetrically
#                       around the central systolic array:
#                         - West  : u_act0 (lo/hi) + u_act1 (lo/hi), R0 (pins East)
#                         - North : u_wgt  (lo/hi), R270 (pins South)
#                         - East  : u_out  (lo/hi), MY   (pins West)
#                       with 8.40 um keepout halos and generous 28-48 um channels.
#
# IDENTICAL between Variant A & Variant B:
#   - Synthesized netlist (tpu_top_mapped.v)
#   - Die area (904.40 x 904.40 um) & Core area (851.20 x 851.20 um)
#   - I/O pin placement (AXI4/AXI-Lite/IRQ/aclk/aresetn on South, core_clk on North)
#   - PDN grid, SDC constraints, placement/CTS/routing flow parameters.
#
# Optional checkpoint control:
#   STAGE_MODE=all (default) | place_cts | route_finish
# =============================================================================

set t_start [clock seconds]

set script_dir [file dirname [file normalize [info script]]]
set pdk_dir    [expr {[info exists ::env(NANGATE45_DIR)] ? $::env(NANGATE45_DIR) : "/opt/eda/pdk/nangate45"}]
set build_dir  [expr {[info exists ::env(BUILD_DIR)]     ? $::env(BUILD_DIR)     : [file join $script_dir build]}]
set fp_mode    [expr {[info exists ::env(FP_MODE)]       ? $::env(FP_MODE)       : "symmetric"}]
set stage_mode [expr {[info exists ::env(STAGE_MODE)]    ? $::env(STAGE_MODE)    : "all"}]
set dr_iters   [expr {[info exists ::env(DR_END_ITER)]   ? int($::env(DR_END_ITER)) : 12}]

if {$fp_mode ne "clustered" && $fp_mode ne "symmetric"} {
    error "Invalid FP_MODE='$fp_mode' (expected 'clustered' or 'symmetric')"
}

set run_dir [file join $build_dir $fp_mode]
file mkdir $run_dir

puts "============================================================================="
puts " OpenROAD Shadow PnR — tpu_top | PDK=Nangate45 | FP_MODE=$fp_mode | STAGE=$stage_mode"
puts "============================================================================="

proc snap_x {x} { return [expr {round($x / 0.19) * 0.19}] }
proc snap_y {y} { return [expr {round($y / 1.40) * 1.40}] }

# Always read Liberty first (needed for both fresh init and ODB resume)
read_liberty [file join $pdk_dir lib NangateOpenCellLibrary_typical.lib]
read_liberty [file join $script_dir macros SRAM1RW512x32.lib]

if {$stage_mode eq "all" || $stage_mode eq "place_cts"} {
    # -------------------------------------------------------------------------
    # 1. Read Tech/StdCell/Macro LEF + Mapped Verilog + SDC
    # -------------------------------------------------------------------------
    read_lef [file join $pdk_dir lef NangateOpenCellLibrary.tech.lef]
    read_lef [file join $pdk_dir lef NangateOpenCellLibrary.macro.mod.lef]
    read_lef [file join $script_dir macros SRAM1RW512x32.lef]

    read_verilog [file join $build_dir tpu_top_mapped.v]
    link_design tpu_top

    read_sdc [file join $script_dir tpu_top_nangate45.sdc]
    set_dont_use {TAPCELL_X1 FILLCELL_X1 AOI211_X1 OAI211_X1}

    set sram_cnt [llength [get_cells -filter "ref_name == SRAM1RW512x32"]]
    set icg_cnt  [llength [get_cells -filter "ref_name == CLKGATETST_X2"]]
    puts "\[PNR-$fp_mode\] Linked tpu_top: SRAM1RW512x32=$sram_cnt, CLKGATETST_X2=$icg_cnt"
    if {$sram_cnt != 8} { error "Expected 8 SRAM1RW512x32 macros, found $sram_cnt" }
    if {$icg_cnt != 19} { error "Expected 19 CLKGATETST_X2 ICG cells, found $icg_cnt" }

    # -------------------------------------------------------------------------
    # 2. Initialize IDENTICAL Die / Core Floorplan (904.40 x 904.40 um die)
    # -------------------------------------------------------------------------
    set die_lx   0.00; set die_ly   0.00; set die_ux 904.40; set die_uy 904.40
    set core_lx 26.60; set core_ly 26.60; set core_ux 877.80; set core_uy 877.80

    initialize_floorplan \
        -die_area  [list $die_lx $die_ly $die_ux $die_uy] \
        -core_area [list $core_lx $core_ly $core_ux $core_uy] \
        -site FreePDK45_38x28_10R_NP_162NW_34O

    source [file join $pdk_dir make_tracks.tcl]

    # -------------------------------------------------------------------------
    # 3. Experiment 1 Macro Placement (SRAM1RW512x32: 79.800 x 159.600 um)
    # -------------------------------------------------------------------------
    set block [ord::get_db_block]
    set dbu   [$block getDbUnitsPerMicron]

    proc place_odb_macro {inst_name x y orient} {
        global block dbu
        set inst [$block findInst $inst_name]
        if {$inst eq "NULL"} {
            error "Macro instance '$inst_name' not found in OpenDB block!"
        }
        $inst setOrient $orient
        $inst setLocation [expr {int(round($x * $dbu))}] [expr {int(round($y * $dbu))}]
        $inst setPlacementStatus FIRM
        set bb [$inst getBBox]
        puts [format "  MACRO %-38s %-4s bbox=(%6.2f,%6.2f)-(%6.2f,%6.2f)" \
            $inst_name $orient \
            [expr {[$bb xMin] / double($dbu)}] [expr {[$bb yMin] / double($dbu)}] \
            [expr {[$bb xMax] / double($dbu)}] [expr {[$bb yMax] / double($dbu)}]]
    }

    set mw  79.80
    set mh 159.60

    if {$fp_mode eq "clustered"} {
        puts "\[PNR-clustered\] Placing 8 SRAM macros in tight 4x2 NW cluster (MY, halo=2.80 um, gap=12.60 um)"
        set halo_x 2.85
        set halo_y 2.80
        set gap_x 12.73
        set gap_y 12.60

        set ordered_srams {
            u_core.u_act0.gen_512x64.u_sram_lo
            u_core.u_act0.gen_512x64.u_sram_hi
            u_core.u_act1.gen_512x64.u_sram_lo
            u_core.u_act1.gen_512x64.u_sram_hi
            u_core.u_wgt.gen_512x64.u_sram_lo
            u_core.u_wgt.gen_512x64.u_sram_hi
            u_core.u_out.gen_512x64.u_sram_lo
            u_core.u_out.gen_512x64.u_sram_hi
        }

        set idx 0
        foreach inst $ordered_srams {
            set col [expr {$idx % 4}]
            set row [expr {$idx / 4}]
            set mx [snap_x [expr {$core_lx + 11.40 + $col * ($mw + $gap_x)}]]
            set my [snap_y [expr {$core_uy - 11.20 - ($row + 1) * $mh - $row * $gap_y}]]
            place_odb_macro $inst $mx $my MY
            incr idx
        }
    } else {
        puts "\[PNR-symmetric\] Placing 8 SRAM macros perimeter-symmetrically (pins inward, halo=8.40 um)"
        set halo_x 8.55
        set halo_y 8.40

        set wx [snap_x [expr {$core_lx + 11.40}]]
        set y_act1_lo [snap_y [expr {$core_ly + 28.00}]]
        set y_act1_hi [snap_y [expr {$y_act1_lo + $mh + 28.00}]]
        set y_act0_lo [snap_y [expr {$y_act1_hi + $mh + 47.60}]]
        set y_act0_hi [snap_y [expr {$y_act0_lo + $mh + 28.00}]]

        place_odb_macro u_core.u_act1.gen_512x64.u_sram_lo $wx $y_act1_lo R0
        place_odb_macro u_core.u_act1.gen_512x64.u_sram_hi $wx $y_act1_hi R0
        place_odb_macro u_core.u_act0.gen_512x64.u_sram_lo $wx $y_act0_lo R0
        place_odb_macro u_core.u_act0.gen_512x64.u_sram_hi $wx $y_act0_hi R0

        set wy [snap_y [expr {$core_uy - 11.20 - $mw}]]
        set mid_x [expr {0.5 * ($core_lx + $core_ux)}]
        set wgt_chn 42.00
        set x_wgt_lo [snap_x [expr {$mid_x - $mh - 0.5 * $wgt_chn}]]
        set x_wgt_hi [snap_x [expr {$mid_x + 0.5 * $wgt_chn}]]

        place_odb_macro u_core.u_wgt.gen_512x64.u_sram_lo $x_wgt_lo $wy R270
        place_odb_macro u_core.u_wgt.gen_512x64.u_sram_hi $x_wgt_hi $wy R270

        set ex [snap_x [expr {$core_ux - 11.40 - $mw}]]
        set y_out_lo $y_act1_hi
        set y_out_hi $y_act0_lo

        place_odb_macro u_core.u_out.gen_512x64.u_sram_lo $ex $y_out_lo MY
        place_odb_macro u_core.u_out.gen_512x64.u_sram_hi $ex $y_out_hi MY
    }

    # -------------------------------------------------------------------------
    # 4. I/O Pin Placement (IDENTICAL across Variant A & Variant B)
    # -------------------------------------------------------------------------
    set bus_pin_names {}
    foreach p [get_ports -quiet {aclk aresetn irq s_axil_* m_axi_*}] {
        lappend bus_pin_names [get_full_name $p]
    }
    set_io_pin_constraint -pin_names $bus_pin_names -region bottom:*
    set_io_pin_constraint -pin_names {core_clk}     -region top:*
    place_pins -hor_layers metal5 -ver_layers metal6 -corner_avoidance 20.0 -min_distance 1

    cut_rows -halo_width_x $halo_x -halo_width_y $halo_y

    # -------------------------------------------------------------------------
    # 5. Tapcells + PDN (Core Ring + M1/M4/M7/M8 Mesh + Macro Grids)
    # -------------------------------------------------------------------------
    tapcell -distance 120 -tapcell_master TAPCELL_X1 -endcap_master TAPCELL_X1
    source [file join $script_dir pdn_nangate45.tcl]
    write_db [file join $run_dir 01_floorplan.odb]

    # -------------------------------------------------------------------------
    # 6. Global Placement + Pre-CTS Design Repair + Detailed Placement
    # -------------------------------------------------------------------------
    source [file join $pdk_dir setRC.tcl]
    set_routing_layers -signal metal2-metal10 -clock metal4-metal10
    set_global_routing_layer_adjustment metal2-metal3 0.5
    set_global_routing_layer_adjustment metal4-metal10 0.25

    global_placement -routability_driven -density 0.52

    estimate_parasitics -placement
    repair_design

    detailed_placement
    check_placement -verbose
    write_db [file join $run_dir 02_placed.odb]

    # -------------------------------------------------------------------------
    # 7. Clock Tree Synthesis (TritonCTS) + Post-CTS Setup/Hold Repair
    # -------------------------------------------------------------------------
    clock_tree_synthesis \
        -buf_list {CLKBUF_X1 CLKBUF_X2 CLKBUF_X3} \
        -root_buf CLKBUF_X3 \
        -sink_clustering_enable \
        -obstruction_aware

    set_propagated_clock [all_clocks]
    repair_clock_nets

    detailed_placement
    estimate_parasitics -placement

    puts "=== POST-CTS PRE-REPAIR TIMING ($fp_mode) ==="
    report_wns -max -digits 3
    report_tns -max -digits 3
    report_wns -min -digits 3
    report_tns -min -digits 3
    report_checks -path_delay max -group_path_count 2 -digits 3

    repair_timing -setup -hold -max_buffer_percent 15 -max_utilization 80

    detailed_placement
    check_placement -verbose

    puts "=== POST-CTS POST-REPAIR TIMING ($fp_mode) ==="
    report_wns -max -digits 3
    report_tns -max -digits 3
    report_wns -min -digits 3
    report_tns -min -digits 3

    write_db [file join $run_dir 03_cts.odb]
    set t_cts [clock seconds]
    puts "\[PNR-$fp_mode\] Stage place_cts finished in [expr {$t_cts - $t_start}]s"
}

if {$stage_mode eq "route_finish"} {
    read_db  [file join $run_dir 03_cts.odb]
    read_sdc [file join $script_dir tpu_top_nangate45.sdc]
    set_propagated_clock [all_clocks]
    set_dont_use {TAPCELL_X1 FILLCELL_X1 AOI211_X1 OAI211_X1}
    source [file join $pdk_dir setRC.tcl]
    set_routing_layers -signal metal2-metal10 -clock metal4-metal10
    set_global_routing_layer_adjustment metal2-metal3 0.5
    set_global_routing_layer_adjustment metal4-metal10 0.25
}

if {$stage_mode eq "all" || $stage_mode eq "route_finish"} {
    # -------------------------------------------------------------------------
    # 8. Global Routing (with congestion report)
    # -------------------------------------------------------------------------
    global_route \
        -congestion_iterations 60 \
        -congestion_report_file [file join $run_dir congestion.rpt] \
        -allow_congestion \
        -verbose

    estimate_parasitics -global_routing
    puts "=== POST-GRT TIMING ($fp_mode) ==="
    report_wns -max -digits 3
    report_tns -max -digits 3
    report_wns -min -digits 3
    report_tns -min -digits 3

    # Post-GRT incremental timing repair + incremental GRT
    repair_timing -setup -hold -max_buffer_percent 10 -max_utilization 85
    detailed_placement
    global_route -start_incremental
    global_route -end_incremental -congestion_iterations 40 -allow_congestion -verbose

    # -------------------------------------------------------------------------
    # 9. Detailed Routing (TritonRoute) + Filler Placement
    # -------------------------------------------------------------------------
    detailed_route \
        -output_drc  [file join $run_dir drt_drc.rpt] \
        -output_maze [file join $run_dir drt_maze.log] \
        -droute_end_iter $dr_iters \
        -verbose 1

    filler_placement {FILLCELL_X32 FILLCELL_X16 FILLCELL_X8 FILLCELL_X4 FILLCELL_X2 FILLCELL_X1}
    check_placement

    # -------------------------------------------------------------------------
    # 10. Real OpenRCX 3D Parasitic Extraction (SPEF) + Post-Route STA Reports
    # -------------------------------------------------------------------------
    extract_parasitics -ext_model_file [file join $pdk_dir rcx_patterns.rules]
    write_spef [file join $run_dir tpu_top.spef]
    read_spef  [file join $run_dir tpu_top.spef]

    write_db      [file join $run_dir 04_routed.odb]
    write_def     [file join $run_dir tpu_top_routed.def]
    write_verilog [file join $run_dir tpu_top_routed.v]

    set t_end [clock seconds]
    set elapsed [expr {$t_end - $t_start}]

    puts "============================================================================="
    puts " POST-ROUTE METRICS SUMMARY ($fp_mode) — Elapsed: ${elapsed}s"
    puts "============================================================================="
    puts "--- DESIGN AREA ---"
    report_design_area

    puts "--- WIRE LENGTH (DETAILED ROUTE) ---"
    report_wire_length -detailed_route -summary

    puts "--- SETUP TIMING (MAX) ---"
    report_wns -max -digits 4
    report_tns -max -digits 4
    report_checks -path_delay max -group_path_count 3 -fields {slew cap input_pins}

    puts "--- WORST SETUP PATH (core_clk) ---"
    report_checks -path_delay max -to [get_clocks core_clk] -group_path_count 1 -digits 4
    puts "--- WORST SETUP PATH (aclk) ---"
    report_checks -path_delay max -to [get_clocks aclk]     -group_path_count 1 -digits 4

    puts "--- HOLD TIMING (MIN) ---"
    report_wns -min -digits 4
    report_tns -min -digits 4
    report_checks -path_delay min -group_path_count 3 -fields {slew cap input_pins}

    puts "--- CLOCK SKEW ---"
    report_clock_skew -setup -digits 4
    report_clock_skew -hold  -digits 4

    puts "--- POWER ESTIMATE (DEFAULT ACTIVITY) ---"
    report_power

    puts "--- CDC TIMING CHECK (D11: aclk <-> core_clk max_delay paths) ---"
    report_checks -path_delay max -from [get_clocks aclk]     -to [get_clocks core_clk] -group_path_count 1 -digits 4
    report_checks -path_delay max -from [get_clocks core_clk] -to [get_clocks aclk]     -group_path_count 1 -digits 4

    set total_insts [llength [get_cells *]]
    set sram_final  [llength [get_cells -filter "ref_name == SRAM1RW512x32"]]
    set icg_final   [llength [get_cells -filter "ref_name == CLKGATETST_X2"]]
    set fill_final  [llength [get_cells -filter "ref_name =~ FILLCELL_*"]]
    set tap_final   [llength [get_cells -filter "ref_name == TAPCELL_X1"]]
    set logic_final [expr {$total_insts - $sram_final - $fill_final - $tap_final}]
    puts [format "METRIC_SUMMARY mode=%s elapsed_s=%d total_insts=%d logic_stdcells=%d srams=%d icgs=%d fillers=%d tapcells=%d" \
        $fp_mode $elapsed $total_insts $logic_final $sram_final $icg_final $fill_final $tap_final]

    puts "\[PNR-$fp_mode\] COMPLETE!"
}
