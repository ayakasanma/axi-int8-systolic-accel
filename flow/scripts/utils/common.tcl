# =============================================================================
# flow/scripts/utils/common.tcl
# Shared Tcl utilities for DC, Formality, ICC2, Innovus, PrimeTime, PT-PX.
# Compatible with Synopsys Tcl (tclsh 8.6), Cadence Tcl, and local tcl_lint.tcl.
# =============================================================================

proc flow_banner {title} {
    set bar "============================================================================="
    puts $bar
    puts "  $title"
    puts $bar
}

proc flow_info {msg} {
    puts "\[FLOW-INFO\] $msg"
}

proc flow_warn {msg} {
    puts "\[FLOW-WARN\] $msg"
}

proc flow_error {msg} {
    puts stderr "\[FLOW-ERROR\] $msg"
    if {[info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE} {
        puts "\[FLOW-LINT\] Suppressing exit on flow_error in lint mode: $msg"
        return
    }
    exit 1
}

proc get_env_or {var_name default_val} {
    if {[info exists ::env($var_name)] && $::env($var_name) ne ""} {
        return $::env($var_name)
    }
    return $default_val
}

proc ensure_dir {path} {
    if {[info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE} {
        return $path
    }
    if {![file isdirectory $path]} {
        file mkdir $path
    }
    return $path
}

proc require_var {var_name} {
    if {![uplevel 1 [list info exists $var_name]]} {
        flow_error "Required Tcl variable '$var_name' is not defined."
    }
    set val [uplevel 1 [list set $var_name]]
    if {$val eq ""} {
        flow_error "Required Tcl variable '$var_name' is empty."
    }
    return $val
}

proc require_file {path {desc "file"}} {
    if {[info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE} {
        if {$path eq ""} {
            flow_error "Empty path for required $desc"
        }
        return $path
    }
    if {$path eq "" || ![file exists $path]} {
        flow_error "Required $desc not found: '$path'"
    }
    return $path
}

proc is_synopsys_tool {} {
    if {[info exists ::synopsys_program_name] && $::synopsys_program_name ne ""} {
        return 1
    }
    return 0
}

proc get_tool_name {} {
    if {[info exists ::synopsys_program_name] && $::synopsys_program_name ne ""} {
        return $::synopsys_program_name
    }
    if {[info exists ::FLOW_TOOL_NAME] && $::FLOW_TOOL_NAME ne ""} {
        return $::FLOW_TOOL_NAME
    }
    return "cadence_or_generic"
}

proc load_saed32_paths {flow_dir} {
    set explicit [get_env_or SAED32_PATHS_TCL ""]
    if {$explicit ne ""} {
        flow_info "Loading SAED32 paths from SAED32_PATHS_TCL=$explicit"
        uplevel #0 [list source $explicit]
        return $explicit
    }
    set generated [file join $flow_dir config saed32_paths.tcl]
    if {[file exists $generated]} {
        flow_info "Loading Day-0 SAED32 paths: $generated"
        uplevel #0 [list source $generated]
        return $generated
    }
    set example [file join $flow_dir config saed32_paths.tcl.example]
    if {[info exists ::FLOW_LINT_MODE] && $::FLOW_LINT_MODE && [file exists $example]} {
        flow_info "Lint mode: loading reference schema $example"
        uplevel #0 [list source $example]
        return $example
    }
    flow_error "Missing $generated. Run 'flow/scripts/day0/day0_check.sh' on the UIUC VM first."
}

# Read a .f filelist (comments # or //, blank lines, relative paths resolved against repo_root).
# Falls back to canonical synthesizable RTL list if filelist does not yet exist.
proc flow_read_filelist {filelist_path repo_root} {
    set files {}
    if {[file exists $filelist_path]} {
        set fh [open $filelist_path r]
        while {[gets $fh line] >= 0} {
            set line [string trim $line]
            if {$line eq ""} continue
            if {[string match "#*" $line] || [string match "//*" $line]} continue
            # Skip compiler directives (+incdir+, +define+, -f) here; caller handles defines/incdirs
            if {[string match "+*" $line] || [string match "-*" $line]} continue
            if {[file pathtype $line] eq "relative"} {
                lappend files [file normalize [file join $repo_root $line]]
            } else {
                lappend files $line
            }
        }
        close $fh
        if {[llength $files] > 0} {
            return $files
        }
    }

    flow_warn "Filelist '$filelist_path' not found or empty; using canonical synthesizable RTL list."
    set canonical {
        rtl/pkg/tpu_pkg.sv
        rtl/cdc/sync_2ff.sv
        rtl/cdc/rst_sync.sv
        rtl/cdc/cdc_req_ack.sv
        rtl/cdc/async_fifo.sv
        rtl/mem/sram_sp.sv
        rtl/core/icg_cell.sv
        rtl/core/pe.sv
        rtl/core/skew_buf.sv
        rtl/core/deskew_buf.sv
        rtl/core/systolic_array.sv
        rtl/core/acc_buf.sv
        rtl/core/ppu.sv
        rtl/core/buf_fill.sv
        rtl/core/out_drain.sv
        rtl/core/tpu_ctrl.sv
        rtl/core/tpu_core.sv
        rtl/axi/axi4_lite_csr.sv
        rtl/axi/axi4_dma.sv
        rtl/axi/tpu_bus_side.sv
        rtl/top/tpu_top.sv
    }
    foreach rel $canonical {
        lappend files [file join $repo_root $rel]
    }
    return $files
}

# Resolve an SRAM macro cell across optional SV generate scopes (e.g.
# u_core/u_act0/u_sram_lo -> u_core/u_act0/gen_512x64/u_sram_lo)
proc resolve_sram_cell {logical_path} {
    set c [get_cells -quiet $logical_path]
    if {[sizeof_collection $c] > 0} {
        return $c
    }
    set parts [split $logical_path "/"]
    if {[llength $parts] >= 2} {
        set leaf   [lindex $parts end]
        set parent [join [lrange $parts 0 end-1] "/"]
        set c [get_cells -quiet "${parent}/*/${leaf}"]
        if {[sizeof_collection $c] > 0} {
            return $c
        }
        set c [get_cells -quiet -hier -filter "full_name =~ ${parent}/*${leaf}"]
        if {[sizeof_collection $c] > 0} {
            return $c
        }
    }
    return $c
}

proc flow_init_run_dirs {run_dir} {
    ensure_dir $run_dir
    ensure_dir [file join $run_dir logs]
    ensure_dir [file join $run_dir reports]
    ensure_dir [file join $run_dir outputs]
}
