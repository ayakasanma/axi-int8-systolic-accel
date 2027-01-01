# =============================================================================
# flow/pnr/innovus/floorplan_symmetric.tcl
# Experiment 1B (Innovus): Perimeter-symmetric placement of all 4 logical SRAM
# buffers (8 physical SRAM1RW512x32 macros) with inward-facing pins, explicit
# keepout halos ($SRAM_HALO um), and routing channels ($SRAM_CHANNEL um).
# =============================================================================

if {![info exists ::FLOW_INNOVUS_ENV_LOADED]} {
    set _inv_dir [file dirname [file normalize [info script]]]
    set FLOW_DIR [file normalize [file join $_inv_dir .. ..]]
    source [file join $FLOW_DIR scripts utils common.tcl]
    set STAGE "pnr"
    source [file join $FLOW_DIR config design.tcl]
    load_saed32_paths $FLOW_DIR
    set ::FLOW_INNOVUS_ENV_LOADED 1
}

flow_banner "Innovus Floorplan B — SYMMETRIC Perimeter 4-Buffer Placement"

floorPlan -site $SAED32_SITE_NAME -r $CORE_ASPECT $UTIL_TARGET \
    $CORE_MARGIN $CORE_MARGIN $CORE_MARGIN $CORE_MARGIN

set core_box [dbGet top.fPlan.coreBox]
if {[llength $core_box] == 4 && [string is double -strict [lindex $core_box 0]]} {
    lassign $core_box cx0 cy0 cx1 cy1
} else {
    set cx0 20.0; set cy0 20.0; set cx1 920.0; set cy1 920.0
}
set cw [expr {$cx1 - $cx0}]
set ch [expr {$cy1 - $cy0}]

set mw   140.0
set mh   90.0
set halo $SRAM_HALO
set chn  $SRAM_CHANNEL

set mid_x  [expr {$cx0 + 0.5 * $cw}]
set mid_y  [expr {$cy0 + 0.5 * $ch}]
set wgt_y  [expr {$cy1 - $mh - $halo}]
set west_x [expr {$cx0 + $halo}]
set east_x [expr {$cx1 - $mw - $halo}]

proc _innovus_sram_name {logical_path} {
    set parts [split $logical_path "/"]
    set leaf   [lindex $parts end]
    set parent [join [lrange $parts 0 end-1] "/"]
    set hit [dbGet -e top.insts.name "${parent}/*/${leaf}"]
    if {$hit ne "" && $hit ne "1"} { return [lindex $hit 0] }
    return $logical_path
}

# North: Wgt buffer (pins facing South via MX)
placeInstance [_innovus_sram_name u_core/u_wgt/u_sram_lo] [expr {$mid_x - $mw - 0.5 * $chn}] $wgt_y MX -fixed
placeInstance [_innovus_sram_name u_core/u_wgt/u_sram_hi] [expr {$mid_x + 0.5 * $chn}]       $wgt_y MX -fixed

# West: Act0 & Act1 ping-pong buffers (pins facing East via R0)
placeInstance [_innovus_sram_name u_core/u_act0/u_sram_hi] $west_x [expr {$mid_y + $mh + 1.5 * $chn}]       R0 -fixed
placeInstance [_innovus_sram_name u_core/u_act0/u_sram_lo] $west_x [expr {$mid_y + 0.5 * $chn}]             R0 -fixed
placeInstance [_innovus_sram_name u_core/u_act1/u_sram_hi] $west_x [expr {$mid_y - $mh - 0.5 * $chn}]       R0 -fixed
placeInstance [_innovus_sram_name u_core/u_act1/u_sram_lo] $west_x [expr {$mid_y - 2.0 * $mh - 1.5 * $chn}] R0 -fixed

# East: Out buffer (pins facing West via MY)
placeInstance [_innovus_sram_name u_core/u_out/u_sram_hi] $east_x [expr {$mid_y + 0.5 * $chn}]       MY -fixed
placeInstance [_innovus_sram_name u_core/u_out/u_sram_lo] $east_x [expr {$mid_y - $mh - 0.5 * $chn}] MY -fixed

set resolved_srams {}
foreach inst $SRAM_MACRO_INSTS {
    set rinst [_innovus_sram_name $inst]
    lappend resolved_srams $rinst
    addHaloToBlock [list $halo $halo $halo $halo] $rinst
}

# Power/Ground global connections, Core Ring, Macro Rings, M8/M9 Mesh, M1 Rails
globalNetConnect $PG_VDD_NET -type pgpin -pin VDD -inst * -override
globalNetConnect $PG_VSS_NET -type pgpin -pin VSS -inst * -override
globalNetConnect $PG_VDD_NET -type tiehi -inst *
globalNetConnect $PG_VSS_NET -type tielo -inst *

addRing -nets [list $PG_VDD_NET $PG_VSS_NET] -type core_rings \
    -layer [list top $PG_RING_H_LAYER bottom $PG_RING_H_LAYER left $PG_RING_V_LAYER right $PG_RING_V_LAYER] \
    -width 4.0 -spacing 2.0 -offset 2.0

selectInst $resolved_srams
addRing -nets [list $PG_VDD_NET $PG_VSS_NET] -type block_rings -around selected \
    -layer {top M7 bottom M7 left M8 right M8} -width 2.0 -spacing 1.0 -offset 1.5
deselectAll

addStripe -nets [list $PG_VDD_NET $PG_VSS_NET] -layer $PG_MESH_V_LAYER -direction vertical   -width 2.0 -spacing 2.0 -set_to_set_distance 32.0
addStripe -nets [list $PG_VDD_NET $PG_VSS_NET] -layer $PG_MESH_H_LAYER -direction horizontal -width 2.0 -spacing 2.0 -set_to_set_distance 32.0

sroute -connect {blockPin padPin padRing corePin floatingStripe} \
    -layerChangeRange {M1 M9} -blockPinTarget {nearestTarget} \
    -nets [list $PG_VDD_NET $PG_VSS_NET]
