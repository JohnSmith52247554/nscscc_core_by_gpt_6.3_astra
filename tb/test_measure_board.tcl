# Hardware-free tests. Replace the programmer and pass deterministic values to
# Vivado VIO commands. No FPGA access, including when run under Vivado Tcl.
set argv {}
source [file join [file dirname [info script]] .. script measure_board.tcl]
set scratch [file normalize [file join [pwd] "VIO test [pid]"]]
set ::nscscc::root $scratch
set programmed {}
set mode pass
set transactions 0
proc ::board::program {core serial} {
    if {$serial ne "example"} {error "Missing serial"}
    set ::cpu $core
    lappend ::programmed $core
    set ::index 0
    return fpga
}
namespace eval ::nscscc {
    proc after {ms} {}
    proc get_hw_vios {option device} {
        if {$option ne "-of_objects" || $device ne "fpga"} {error "Unexpected device"}
        return hw_vio_1
    }
    proc get_hw_probes {option handle filter condition} {
        return [lindex $condition 2]
    }
    proc set_property {prop value pin} {
        set ::drive($pin) $value
    }
    proc commit_hw_vio {pin} {
        if {$pin eq "switch_vio"} {
            scan $::drive($pin) %x ::sw
        } elseif {$::drive($pin)} {
            incr ::transactions
            incr ::index
            if {$::sw != 127-$::index} {error "Bad switch selection"}
        }
    }
    proc refresh_hw_vio {handle} {}
    proc get_property {prop pin} {
        if {$pin eq "led_rg0_OBUF"} {return [expr {$::mode eq "fail" ? 2 : 1}]}
        if {$pin eq "led_rg1_OBUF"} {return 1}
        if {$pin ne "num_data"} {error "Wrong probe"}
        if {$::mode eq "stale"} {return 1234}
        if {$::sw & 128} {return FFFF_0001}
        set value [expr {($::index + 10) * 100000}]
        if {$::cpu eq "openla500"} {
            set value [expr {$value * ($::index <= 10 ? 2 : 8)}]
        }
        return [format %08X $value]
    }
}
proc run_test {dir} {
    file mkdir $dir
    foreach file {ours.bit openla500.bit ours.ltx openla500.ltx} {
        close [open [file join $dir $file] w]
    }
    set mean [::nscscc::compare example]
    if {abs($mean - 4.0) > 1e-8 || $::transactions != 40 ||
        $::programmed ne "openla500 ours"} {error "Bad pair sequence or geometric mean"}
    set csv [glob [file join $dir results-* speedup.csv]]
    set f [open [lindex $csv 0] r]
    set rows [split [string trim [read $f]] \n]
    close $f
    if {[llength $rows] != 22 || [lindex $rows end] ne "geomean,,,4.000000000"} {
        error "Bad CSV output"
    }
    foreach {::mode expect} {fail *Self-check* stale *reliably*} {
        set ::index 0
        if {![catch {::nscscc::run_case 1} msg] || ![string match $expect $msg]} {
            error "Did not detect $::mode ($msg)"
        }
    }
    puts "PASS VIO pair test, 40 switch selections, geometric mean, LED failure and stale display"
}
if {[file exists $scratch]} {error "Scratch directory in use"}
set rc [catch {run_test $scratch} msg opts]
file delete -force $scratch
if {$rc} {return -options $opts $msg}
