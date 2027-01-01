# =============================================================================
# flow/openroad/pdn_nangate45.tcl
# Power Distribution Network (PDN) for tpu_top on Nangate45 Open-Source PDK.
#
# Architecture:
#   - Core PG Ring : metal7 (H) + metal8 (V) around core boundary
#   - Stdcell Grid : metal1 followpins -> metal4 (V) -> metal7 (H) -> metal8 (V ring)
#   - Macro Grid 1 : R0/R180/MX/MY SRAM1RW512x32 (M4 V pins -> M5 H -> M6 V -> M7 H)
#   - Macro Grid 2 : R90/R270/MXR90/MYR90 SRAM1RW512x32 (M4 H pins -> M6 V -> M7 H)
# =============================================================================

add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {^VDD$} -power
add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {^VDDPE$}
add_global_connection -net {VDD} -inst_pattern {.*} -pin_pattern {^VDDCE$}
add_global_connection -net {VSS} -inst_pattern {.*} -pin_pattern {^VSS$} -ground
add_global_connection -net {VSS} -inst_pattern {.*} -pin_pattern {^VSSE$}
global_connect

set_voltage_domain -name {CORE} -power {VDD} -ground {VSS}

# Standard-cell grid + core ring (metal7 H / metal8 V)
define_pdn_grid -name {grid} -voltage_domains {CORE}
add_pdn_ring -grid {grid} -layers {metal7 metal8} \
    -widths {3.2 3.2} -spacings {1.6 1.6} -core_offsets {4.0 4.0}
add_pdn_stripe -grid {grid} -layer {metal1} -width {0.17} -pitch {2.4} -offset {0} -followpins
add_pdn_stripe -grid {grid} -layer {metal4} -width {0.48} -pitch {56.0} -offset {2.0}
add_pdn_stripe -grid {grid} -layer {metal7} -width {1.40} -pitch {30.0} -offset {2.0} -extend_to_core_ring
add_pdn_stripe -grid {grid} -layer {metal8} -width {1.40} -pitch {56.0} -offset {6.0} -extend_to_core_ring
add_pdn_connect -grid {grid} -layers {metal1 metal4}
add_pdn_connect -grid {grid} -layers {metal4 metal7}
add_pdn_connect -grid {grid} -layers {metal7 metal8}

# Macro grid 1: non-rotated SRAMs (R0, R180, MX, MY) — vertical metal4 PG stripes
define_pdn_grid -name {CORE_macro_grid_1} -voltage_domains {CORE} -macro \
    -orient {R0 R180 MX MY} -halo {2.0 2.0 2.0 2.0} -default
add_pdn_stripe -grid {CORE_macro_grid_1} -layer {metal5} -width {0.93} -pitch {10.0} -offset {2.0}
add_pdn_stripe -grid {CORE_macro_grid_1} -layer {metal6} -width {0.93} -pitch {10.0} -offset {2.0}
add_pdn_connect -grid {CORE_macro_grid_1} -layers {metal4 metal5}
add_pdn_connect -grid {CORE_macro_grid_1} -layers {metal5 metal6}
add_pdn_connect -grid {CORE_macro_grid_1} -layers {metal6 metal7}

# Macro grid 2: rotated SRAMs (R90, R270, MXR90, MYR90) — horizontal metal4 PG stripes
define_pdn_grid -name {CORE_macro_grid_2} -voltage_domains {CORE} -macro \
    -orient {R90 R270 MXR90 MYR90} -halo {2.0 2.0 2.0 2.0} -default
add_pdn_stripe -grid {CORE_macro_grid_2} -layer {metal6} -width {0.93} -pitch {20.0} -offset {2.0}
add_pdn_connect -grid {CORE_macro_grid_2} -layers {metal4 metal6}
add_pdn_connect -grid {CORE_macro_grid_2} -layers {metal6 metal7}

pdngen
