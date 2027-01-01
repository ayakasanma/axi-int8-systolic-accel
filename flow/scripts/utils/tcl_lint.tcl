#!/usr/bin/env tclsh
# =============================================================================
# flow/scripts/utils/tcl_lint.tcl
# Local offline static + runtime stub lint harness for ALL commercial .tcl /
# .sdc / .tcl.tpl scripts under flow/ (excluding flow/openroad/).
#
# What it catches locally WITHOUT commercial EDA binaries:
#   1. Unbalanced braces / brackets / quotes (`info complete` static check)
#   2. Undefined Tcl variables (`can't read "VAR": no such variable`)
#   3. Wrong `# args` to project helper procs (`cdc_max`, `flow_banner`, etc.)
#   4. Broken `expr` / `format` / list operations
#   5. Code INSIDE `redirect` blocks and `foreach_in_collection` loops (executed!)
#   6. Both Synopsys (`::synopsys_program_name` set) and Cadence tool branches!
#
# Usage:
#   tclsh flow/scripts/utils/tcl_lint.tcl
#   tclsh flow/scripts/utils/tcl_lint.tcl --tool cadence flow/constraints/cdc.sdc
#   tclsh flow/scripts/utils/tcl_lint.tcl --env FP_MODE=clustered flow/pnr/icc2/02_floorplan.tcl
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set flow_dir   [file normalize [file join $script_dir .. ..]]
set repo_root  [file normalize [file join $flow_dir ..]]

set tool_mode "auto"
set env_overrides {}
set target_files {}

for {set i 0} {$i < [llength $argv]} {incr i} {
    set arg [lindex $argv $i]
    if {$arg eq "--tool"} {
        incr i
        set tool_mode [lindex $argv $i]
    } elseif {$arg eq "--env"} {
        incr i
        lappend env_overrides [lindex $argv $i]
    } elseif {$arg eq "-h" || $arg eq "--help"} {
        puts "Usage: tclsh tcl_lint.tcl \[--tool auto|synopsys|cadence\] \[--env K=V\] \[files...\]"
        exit 0
    } else {
        lappend target_files $arg
    }
}

# Recursive file finder (pure Tcl; excludes openroad/ and tcl_lint.tcl itself)
proc find_flow_tcl_files {dir} {
    set results {}
    foreach item [lsort [glob -nocomplain -directory $dir *]] {
        set base [file tail $item]
        if {[file isdirectory $item]} {
            if {$base in {openroad runs reports logs tests __pycache__}} {
                continue
            }
            set results [concat $results [find_flow_tcl_files $item]]
        } else {
            if {$base eq "tcl_lint.tcl"} continue
            if {[string match "*.tcl" $base] || [string match "*.sdc" $base] || [string match "*.tcl.tpl" $base]} {
                lappend results $item
            }
        }
    }
    return $results
}

if {[llength $target_files] == 0} {
    set target_files [find_flow_tcl_files $flow_dir]
}

proc infer_tool_prog {filepath mode} {
    if {$mode eq "cadence"} {
        return [list "" "innovus"]
    }
    if {$mode eq "synopsys"} {
        return [list "dc_shell" "dc_shell"]
    }
    # auto mode: pick matching tool identity per directory
    if {[string match "*/pnr/innovus/*" $filepath] || [string match "*innovus*" $filepath] || [string match "*mmmc.tcl.tpl" $filepath]} {
        return [list "" "innovus"]
    }
    if {[string match "*/pnr/icc2/*" $filepath]} {
        return [list "icc2_shell" "icc2_shell"]
    }
    if {[string match "*/sta/*" $filepath] || [string match "*/power/*" $filepath] || [string match "*smoke_pt*" $filepath]} {
        return [list "pt_shell" "pt_shell"]
    }
    if {[string match "*/fm/*" $filepath] || [string match "*smoke_fm*" $filepath]} {
        return [list "fm_shell" "fm_shell"]
    }
    return [list "dc_shell" "dc_shell"]
}

proc lint_one_file {filepath tool_mode env_overrides flow_dir repo_root} {
    set norm [file normalize $filepath]
    if {![file exists $norm]} {
        return [list 0 "File not found: $norm" 0]
    }

    # Phase 1: Static completeness check (unmatched braces / quotes / brackets)
    set fh [open $norm r]
    set content [read $fh]
    close $fh
    if {![info complete $content]} {
        return [list 0 "Static syntax error: unbalanced braces, quotes, or brackets" 0]
    }

    # Phase 2: Execute inside an isolated child interpreter with EDA stubs
    set ci [interp create]
    try {
        lassign [infer_tool_prog $norm $tool_mode] snps_prog flow_tool

        $ci eval [list set ::FLOW_LINT_MODE 1]
        $ci eval [list set ::FLOW_TOOL_NAME $flow_tool]
        if {$snps_prog ne ""} {
            $ci eval [list set ::synopsys_program_name $snps_prog]
        }
        $ci eval {set ::LINT_EDA_CMDS {}}

        # Populate environment variables
        $ci eval [list set ::env(REPO_ROOT) $repo_root]
        $ci eval [list set ::env(SAED32_PATHS_TCL) [file join $flow_dir config saed32_paths.tcl.example]]
        $ci eval [list set ::env(RUN_DIR) [file join /tmp flow_lint_run]]
        foreach kv $env_overrides {
            set eq_idx [string first "=" $kv]
            if {$eq_idx > 0} {
                set k [string range $kv 0 [expr {$eq_idx - 1}]]
                set v [string range $kv [expr {$eq_idx + 1}] end]
                $ci eval [list set ::env($k) $v]
            }
        }

        # Install realistic EDA command stubs that still execute Tcl sub-blocks
        $ci eval {
            proc _lint_rec {cmd} { lappend ::LINT_EDA_CMDS $cmd }

            # Mock collections return 2 elements so sizeof_collection > 0 and loops run!
            foreach _c {
                get_cells get_ports get_clocks get_pins get_nets get_libs
                get_lib_cells get_layers get_supply_nets get_timing_paths
                all_clocks all_inputs all_outputs remove_from_collection
                add_to_collection current_design current_block
            } {
                proc $_c {args} [format {_lint_rec %s; return [list __mock_0 __mock_1]} $_c]
            }

            proc sizeof_collection {col} {
                _lint_rec sizeof_collection
                return [llength $col]
            }

            proc get_object_name {obj} {
                _lint_rec get_object_name
                return $obj
            }

            proc foreach_in_collection {var col body} {
                _lint_rec foreach_in_collection
                uplevel 1 [list foreach $var $col $body]
            }

            proc get_attribute {args} {
                _lint_rec get_attribute
                set attr [lindex $args end]
                if {$attr eq "arrival"}   { return 0.45 }
                if {$attr eq "core_area"} { return [list [list 20.0 20.0] [list 920.0 920.0]] }
                if {$attr eq "width"}     { return 140.0 }
                if {$attr eq "height"}    { return 90.0 }
                return "1.0"
            }

            proc dbGet {args} {
                _lint_rec dbGet
                if {[string match "*coreBox*" [join $args " "]]} {
                    return [list 20.0 20.0 920.0 920.0]
                }
                return "1"
            }

            proc verify {args} {
                _lint_rec verify
                return 1
            }

            proc find_ports {args} {
                _lint_rec find_ports
                return [list test_se]
            }

            # Execute body inside `redirect -file <f> { body }` so undefined vars inside reports are caught!
            proc redirect {args} {
                _lint_rec redirect
                set body [lindex $args end]
                if {$body ne ""} {
                    uplevel 1 $body
                }
                return ""
            }

            # Cleanly intercept `quit` and `exit` inside commercial tool scripts
            proc quit {args} {
                _lint_rec quit
                return -code error -errorcode FLOW_LINT_QUIT "lint-quit"
            }
            proc exit {args} {
                _lint_rec exit
                return -code error -errorcode FLOW_LINT_QUIT "lint-exit"
            }

            # Unknown dispatcher: accepts commercial EDA commands (never hides real Tcl var/expr errors)
            proc unknown {cmd args} {
                # Reject obvious Tcl typos that start with '$' or empty
                if {$cmd eq "" || [string index $cmd 0] eq "$"} {
                    return -code error "Invalid command name: $cmd"
                }
                _lint_rec $cmd
                return ""
            }
        }

        # For standalone config/constraint fragments that expect common.tcl / saed32_paths.tcl
        # from their parent driver, load minimal context cleanly.
        set base [file tail $norm]
        if {$base in {dont_use.tcl design.tcl mmmc.tcl.tpl} || [string match "*.sdc" $base]} {
            $ci eval [list source [file join $flow_dir scripts utils common.tcl]]
            if {$base in {dont_use.tcl mmmc.tcl.tpl}} {
                $ci eval [list source [file join $flow_dir config saed32_paths.tcl.example]]
            }
        }

        set rc [catch {$ci eval [list source $norm]} err opts]
        if {$rc != 0} {
            set ecode [dict get $opts -errorcode]
            if {$ecode ne "FLOW_LINT_QUIT"} {
                return [list 0 $err 0]
            }
        }
        set ncmds [llength [$ci eval {lsort -unique $::LINT_EDA_CMDS}]]
        return [list 1 "OK" $ncmds]
    } finally {
        interp delete $ci
    }
}

set total 0
set failed 0

foreach f $target_files {
    incr total
    lassign [lint_one_file $f $tool_mode $env_overrides $flow_dir $repo_root] ok msg ncmds
    if {$ok} {
        puts [format "  \[LINT_OK\]   %-55s (eda_cmds=%d)" $f $ncmds]
    } else {
        incr failed
        puts stderr [format "  \[LINT_FAIL\] %-55s -> %s" $f $msg]
    }
}

puts "-----------------------------------------------------------------------------"
puts [format "tcl_lint summary: %d checked, %d passed, %d failed (tool=%s)" $total [expr {$total - $failed}] $failed $tool_mode]
if {$failed > 0} {
    exit 1
}
exit 0
