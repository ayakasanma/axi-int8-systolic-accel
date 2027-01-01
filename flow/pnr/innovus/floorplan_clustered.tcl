# =============================================================================
# flow/pnr/innovus/floorplan_clustered.tcl
# Experiment 1A (Innovus): Naive clustered placement of all 8 SRAM1RW512x32
# macros in the North-West corner with uniform R0 orientation and minimal halo.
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

flow_banner "Innovus Floorplan A — CLUSTERED 8-Macro Baseline"

floorPlan -site $SAED32_SITE_NAME -r $CORE_ASPECT $UTIL_TARGET \
    $CORE_MARGIN $CORE_MARGIN $CORE_MARGIN $CORE_MARGIN

# Derive core box (with lint-safe fallback)
set core_box [dbGet top.fPlan.coreBox]
if {[llength $core_box] == 4 && [string is double -strict [lindex $core_box 0]]} {
    lassign $core_box cx0 cy0 cx1 cy1
} else {
    set cx0 20.0; set cy0 20.0; set cx1 920.0; set cy1 920.0
}

set mw 140.0
set mh 90.0
set gap 4.0
set halo 2.0

proc _innovus_sram_name {logical_path} {
    set parts [split $logical_path "/"]
    set leaf   [lindex $parts end]
    set parent [join [lrange $parts 0 end-1] "/"]
    set hit [dbGet -e top.insts.name "${parent}/*/${leaf}"]
    if {$hit ne "" && $hit ne "1"} { return [lindex $hit 0] }
    return $logical_path
}

set idx 0
set resolved_srams {}
foreach inst $SRAM_MACRO_INSTS {
    set rinst [_innovus_sram_name $inst]
    lappend resolved_srams $rinst
    set col [expr {$idx % 4}]
    set row [expr {$idx / 4}]
    set mx  [expr {$cx0 + 4.0 + $col * ($mw + $gap)}]
    set my  [expr {$cy1 - ($row + 1) * $mh - $row * $gap - 4.0}]
    placeInstance $rinst $mx $my R0 -fixed
    addHaloToBlock [list $halo $halo $halo $halo] $rinst
    incr idx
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
