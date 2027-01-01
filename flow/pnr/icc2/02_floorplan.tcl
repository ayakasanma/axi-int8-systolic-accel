# =============================================================================
# flow/pnr/icc2/02_floorplan.tcl
# ICC2 Stage 2: Die/Core Init, I/O Pin Placement, Experiment 1 SRAM Macro
# Floorplan (FP_MODE=clustered vs FP_MODE=symmetric), Halos, and PG Network.
#
# Experiment 1 controlled A/B switch:
#   FP_MODE=clustered  -> Naive corner clustering of all 8 SRAM1RW512x32 macros,
#                         uniform R0 orientation, minimal 2 um keepout.
#   FP_MODE=symmetric  -> Perimeter-symmetric placement of the 4 logical buffers
#                         (Act0, Act1 on West; Wgt on North; Out on East) with
#                         pins facing inward toward the central 8x8 PE array,
#                         explicit keepout halos ($SRAM_HALO um) and routing
#                         channels ($SRAM_CHANNEL um).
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

flow_banner "ICC2 Stage 02 — Floorplan & PG Network (FP_MODE=$FP_MODE | UTIL=$UTIL_TARGET)"

# -----------------------------------------------------------------------------
# 1. Initialize Core / Die Boundary
# -----------------------------------------------------------------------------
initialize_floorplan \
    -core_utilization $UTIL_TARGET \
    -side_ratio [list 1 $CORE_ASPECT] \
    -core_offset [list $CORE_MARGIN $CORE_MARGIN $CORE_MARGIN $CORE_MARGIN] \
    -site_def $SAED32_SITE_NAME

# Query core bounding box cleanly (with fallback geometry for offline Tcl lint)
set core_bbox [get_attribute -quiet [current_block] core_area]
if {[llength $core_bbox] == 2 && [llength [lindex $core_bbox 0]] == 2} {
    set cx0 [expr {double([lindex [lindex $core_bbox 0] 0])}]
    set cy0 [expr {double([lindex [lindex $core_bbox 0] 1])}]
    set cx1 [expr {double([lindex [lindex $core_bbox 1] 0])}]
    set cy1 [expr {double([lindex [lindex $core_bbox 1] 1])}]
} elseif {[llength $core_bbox] == 4} {
    set cx0 [expr {double([lindex $core_bbox 0])}]
    set cy0 [expr {double([lindex $core_bbox 1])}]
    set cx1 [expr {double([lindex $core_bbox 2])}]
    set cy1 [expr {double([lindex $core_bbox 3])}]
} else {
    set cx0 20.0; set cy0 20.0; set cx1 920.0; set cy1 920.0
}
set cw [expr {$cx1 - $cx0}]
set ch [expr {$cy1 - $cy0}]
flow_info "Core box: ($cx0, $cy0) -> ($cx1, $cy1) \[${cw} x ${ch} um\]"

# Query representative SRAM macro dimensions (fallback 140x90 um for lint)
set _ref_m [resolve_sram_cell [lindex $SRAM_MACRO_INSTS 0]]
set mw 140.0
set mh 90.0
if {[sizeof_collection $_ref_m] > 0} {
    set _w [get_attribute -quiet $_ref_m width]
    set _h [get_attribute -quiet $_ref_m height]
    if {[string is double -strict $_w] && $_w > 0.0} { set mw [expr {double($_w)}] }
    if {[string is double -strict $_h] && $_h > 0.0} { set mh [expr {double($_h)}] }
}
flow_info "Representative SRAM macro dimensions: ${mw} x ${mh} um"

# -----------------------------------------------------------------------------
# 2. Pin Placement Constraints (bus domain on South/West, core_clk on North)
# -----------------------------------------------------------------------------
set_block_pin_constraints -self \
    -allowed_layers {M3 M4 M5 M6} \
    -pin_spacing 2

set bus_ports [get_ports -quiet {aclk aresetn irq s_axil_* m_axi_*}]
if {[sizeof_collection $bus_ports] > 0} {
    set_individual_pin_constraints -ports $bus_ports -sides {4} -allowed_layers {M4 M6}
}
set core_clk_port [get_ports -quiet {core_clk}]
if {[sizeof_collection $core_clk_port] > 0} {
    set_individual_pin_constraints -ports $core_clk_port -sides {2} -allowed_layers {M4 M6}
}
place_pins -self

# -----------------------------------------------------------------------------
# 3. Experiment 1 Macro Placement: FP_MODE=clustered vs FP_MODE=symmetric
# -----------------------------------------------------------------------------
proc _place_sram_macro {inst_name x y orient halo} {
    set c [resolve_sram_cell $inst_name]
    if {[sizeof_collection $c] == 0} {
        flow_warn "SRAM instance '$inst_name' not found during floorplan."
        return
    }
    set_cell_location -coordinates [list $x $y] -orientation $orient -fixed $c
    create_keepout_margin -type hard -outer [list $halo $halo $halo $halo] $c
}

if {$FP_MODE eq "clustered"} {
    flow_info "Experiment 1A (CLUSTERED): Packing all 8 SRAM macros in North-West cluster (R0, halo=2um)"
    set gap 4.0
    set halo 2.0
    set idx 0
    foreach inst $SRAM_MACRO_INSTS {
        set col [expr {$idx % 4}]
        set row [expr {$idx / 4}]
        set mx  [expr {$cx0 + 4.0 + $col * ($mw + $gap)}]
        set my  [expr {$cy1 - ($row + 1) * $mh - $row * $gap - 4.0}]
        _place_sram_macro $inst $mx $my "R0" $halo
        incr idx
    }
} else {
    flow_info "Experiment 1B (SYMMETRIC): Perimeter-symmetric 4-buffer placement, inward pins, halo=${SRAM_HALO}um, channel=${SRAM_CHANNEL}um"
    set halo $SRAM_HALO
    set chn  $SRAM_CHANNEL

    # North perimeter: Wgt buffer (u_wgt lo/hi), pins facing South (MX) toward PE array
    set wgt_y  [expr {$cy1 - $mh - $halo}]
    set mid_x  [expr {$cx0 + 0.5 * $cw}]
    _place_sram_macro u_core/u_wgt/u_sram_lo [expr {$mid_x - $mw - 0.5 * $chn}] $wgt_y "MX" $halo
    _place_sram_macro u_core/u_wgt/u_sram_hi [expr {$mid_x + 0.5 * $chn}]       $wgt_y "MX" $halo

    # West perimeter: Act0 (upper-west) & Act1 (lower-west) ping-pong buffers,
    # pins facing East (R0) directly into systolic array left-side skew buffers
    set west_x [expr {$cx0 + $halo}]
    set mid_y  [expr {$cy0 + 0.5 * $ch}]
    _place_sram_macro u_core/u_act0/u_sram_hi $west_x [expr {$mid_y + $mh + 1.5 * $chn}] "R0" $halo
    _place_sram_macro u_core/u_act0/u_sram_lo $west_x [expr {$mid_y + 0.5 * $chn}]       "R0" $halo
    _place_sram_macro u_core/u_act1/u_sram_hi $west_x [expr {$mid_y - $mh - 0.5 * $chn}] "R0" $halo
    _place_sram_macro u_core/u_act1/u_sram_lo $west_x [expr {$mid_y - 2.0 * $mh - 1.5 * $chn}] "R0" $halo

    # East perimeter: Out buffer (u_out lo/hi), pins facing West (MY) toward PPU & de-skew
    set east_x [expr {$cx1 - $mw - $halo}]
    _place_sram_macro u_core/u_out/u_sram_hi $east_x [expr {$mid_y + 0.5 * $chn}]        "MY" $halo
    _place_sram_macro u_core/u_out/u_sram_lo $east_x [expr {$mid_y - $mh - 0.5 * $chn}]  "MY" $halo

    # Soft placement bounds: keep u_bus near South AXI I/O edge, u_core/u_array central
    set bus_cells [get_cells -quiet -hier u_bus/*]
    if {[sizeof_collection $bus_cells] > 0} {
        create_bound -name bound_bus_side -type soft \
            -boundary [list [list [expr {$cx0 + $mw + $chn}] $cy0] [list [expr {$cx1 - $mw - $chn}] [expr {$cy0 + 0.25 * $ch}]]] \
            $bus_cells
    }
    set arr_cells [get_cells -quiet -hier u_core/u_array/*]
    if {[sizeof_collection $arr_cells] > 0} {
        create_bound -name bound_pe_array -type soft \
            -boundary [list [list [expr {$cx0 + $mw + $chn}] [expr {$cy0 + 0.28 * $ch}]] [list [expr {$cx1 - $mw - $chn}] [expr {$cy1 - $mh - $chn}]]] \
            $arr_cells
    }
}

# -----------------------------------------------------------------------------
# 4. Power & Ground Network (Core Ring + Per-Macro Rings + M8/M9 Mesh + M1 Rails)
# -----------------------------------------------------------------------------
create_net -power  $PG_VDD_NET
create_net -ground $PG_VSS_NET
connect_pg_net -net $PG_VDD_NET [get_pins -quiet -hierarchical "*/VDD"]
connect_pg_net -net $PG_VSS_NET [get_pins -quiet -hierarchical "*/VSS"]
connect_pg_net -automatic

# Core ring pattern on M8 (V) / M9 (H)
create_pg_ring_pattern core_ring_pat \
    -horizontal_layer $PG_RING_H_LAYER -horizontal_width 4.0 -horizontal_spacing 2.0 \
    -vertical_layer   $PG_RING_V_LAYER -vertical_width   4.0 -vertical_spacing   2.0 \
    -corner_bridge true
set_pg_strategy strat_core_ring -core \
    -pattern [list [list name core_ring_pat] [list nets [list $PG_VDD_NET $PG_VSS_NET]] [list offset {2.0 2.0}]]

# Dedicated per-macro PG rings around all 8 SRAM1RW512x32 instances
set sram_col [get_cells -quiet -hier -filter "is_hard_macro == true"]
if {[sizeof_collection $sram_col] == 0} {
    set sram_col [get_cells -quiet -hier "*u_sram_*"]
}
if {[sizeof_collection $sram_col] > 0} {
    create_pg_ring_pattern macro_ring_pat \
        -horizontal_layer M7 -horizontal_width 2.0 -horizontal_spacing 1.0 \
        -vertical_layer   M8 -vertical_width   2.0 -vertical_spacing   1.0 \
        -corner_bridge true
    set_pg_strategy strat_macro_rings -macros $sram_col \
        -pattern [list [list name macro_ring_pat] [list nets [list $PG_VDD_NET $PG_VSS_NET]] [list offset {1.5 1.5}]]
}

# M8/M9 core power mesh
create_pg_mesh_pattern pg_mesh_pat \
    -layers [list \
        [list [list vertical_layer $PG_MESH_V_LAYER]   [list width 2.0] [list pitch 32.0] [list spacing interleaving]] \
        [list [list horizontal_layer $PG_MESH_H_LAYER] [list width 2.0] [list pitch 32.0] [list spacing interleaving]] \
    ]
set_pg_strategy strat_pg_mesh -core \
    -pattern [list [list name pg_mesh_pat] [list nets [list $PG_VDD_NET $PG_VSS_NET]]] \
    -extension {{stop: outermost_ring}}

# M1 standard-cell follow-pin rails
create_pg_std_cell_conn_pattern stdcell_rail_pat -layers {M1} -rail_width 0.12
set_pg_strategy strat_stdcell_rails -core \
    -pattern [list [list name stdcell_rail_pat] [list nets [list $PG_VDD_NET $PG_VSS_NET]]]

compile_pg -strategies {strat_core_ring strat_macro_rings strat_pg_mesh strat_stdcell_rails}
check_pg_drc
check_pg_connectivity

redirect -file [file join $PNR_RPT_DIR 02_floorplan.rpt] { report_utilization; report_design -floorplan }

save_block -as "${TOP}:02_floorplan"
flow_info "ICC2 Stage 02 saved as ${TOP}:02_floorplan (FP_MODE=$FP_MODE)"
