# =============================================================================
# flow/config/dont_use.tcl
# Standard-cell usability rules for SAED32 across DC, ICC2, and Innovus.
#
# Rules:
#   1. Exclude specialty power-domain / level-shifter sub-cells (*_ulvl*, *_dlvl*, *_pg*).
#   2. Exclude hold-fixing delay cells (DELLN*) during synthesis & setup opt so DC
#      never wastes area/power on delay buffers; ICC2/Innovus re-enable them for
#      post-CTS / post-route hold closure via flow_enable_hold_delay_cells.
#   3. Exclude scan-only / isolation / retention / headless fillers from logic opt.
#   4. Allow TIEH/TIEL during optimization/finishing and SHFILL* only for filler step.
# =============================================================================

proc apply_saed32_dont_use {{allow_hold_delay 0}} {
    set exclude_patterns [list \
        */*_ulvl* \
        */*_dlvl* \
        */*_pg* \
        */LSUP* \
        */LSDN* \
        */ISOL* \
        */HEAD* \
        */FOOT* \
        */SHFILL* \
        */DCAP* \
    ]
    if {!$allow_hold_delay} {
        lappend exclude_patterns */DELLN*
    }

    set tool [get_tool_name]
    flow_info "Applying SAED32 dont_use policy (tool=$tool, allow_hold_delay=$allow_hold_delay)"

    if {[is_synopsys_tool]} {
        if {$tool eq "icc2_shell"} {
            foreach pat $exclude_patterns {
                set cells [get_lib_cells -quiet $pat]
                if {[sizeof_collection $cells] > 0} {
                    set_lib_cell_purpose -exclude all $cells
                }
            }
            # Enable tie cells for optimization
            set ties [get_lib_cells -quiet {*/TIEH* */TIEL*}]
            if {[sizeof_collection $ties] > 0} {
                set_lib_cell_purpose -include optimization $ties
            }
            # Enable hold delay cells strictly for hold fixing if requested
            if {$allow_hold_delay} {
                set dels [get_lib_cells -quiet */DELLN*]
                if {[sizeof_collection $dels] > 0} {
                    set_lib_cell_purpose -exclude optimization $dels
                    set_lib_cell_purpose -include hold $dels
                }
            }
        } else {
            # dc_shell / pt_shell
            foreach pat $exclude_patterns {
                set cells [get_lib_cells -quiet $pat]
                if {[sizeof_collection $cells] > 0} {
                    set_dont_use $cells
                }
            }
        }
    } else {
        # Cadence Innovus / Genus
        set cad_patterns [list *_ulvl* *_dlvl* *_pg* LSUP* LSDN* ISOL* HEAD* FOOT* SHFILL* DCAP*]
        if {!$allow_hold_delay} {
            lappend cad_patterns DELLN*
        }
        foreach pat $cad_patterns {
            setDontUse $pat true
        }
        if {$allow_hold_delay} {
            setDontUse DELLN* false
        }
    }
}

proc flow_enable_hold_delay_cells {} {
    apply_saed32_dont_use 1
}

# Apply default synthesis/pre-CTS policy when sourced directly
apply_saed32_dont_use 0
