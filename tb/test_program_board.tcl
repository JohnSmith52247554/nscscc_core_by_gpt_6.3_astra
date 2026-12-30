# tclsh tb/test_program_board.tcl
# Offline Vivado mock. No device, hardware service or Vivado session needed.
if {[llength [info commands program_hw_devices]]} { error "Use standalone tclsh" }
set root [file dirname [file dirname [file normalize [info script]]]]
set script [file join $root script program_board.tcl]
set bin [file join $root chiplab software examples nscscc_perf obj allbench inst_data.bin]
set fd [open $bin rb]
set image [read $fd]
close $fd
set mockdir [file join $root build "mock board [pid]-[clock microseconds]"]
if {[file exists $mockdir]} { error "Directory already exists ($mockdir)" }
file mkdir $mockdir

proc check {condition} {
    if {![uplevel 1 [list expr $condition]]} { error "Failed check ($condition)" }
}
proc fails {script pattern} {
    if {![catch {uplevel 1 $script} message] || ![string match $pattern $message]} {
        error "Expected $pattern, got ($message)"
    }
}

set servers {}
set targets {localhost/xilinx_tcf/Digilent/1234}
set devices {xc7a200t_0}
set opened 0
set programmed {}
set fault ""
proc open_hw_manager {args} {}
proc get_hw_servers {args} { return $::servers }
proc connect_hw_server {} { check {$::servers eq ""}; set ::servers localhost }
proc current_hw_server {s} { check {$s eq "localhost"} }
proc get_hw_targets {args} { return $::targets }
proc current_hw_target {t} { check {$t eq [lindex $::targets 0]} }
proc open_hw_target {t} { check {!$::opened}; set ::opened 1 }
proc get_hw_devices {args} { check {$::opened}; return $::devices }
proc current_hw_device {d} { check {$d eq "xc7a200t_0"} }
proc get_property {key object} {
    switch $key {
        NAME { return $object }
        IS_OPENED { return $::opened }
        STATUS.BRESP - STATUS.RRESP { return OKAY }
        default { error "Unexpected property $key" }
    }
}
proc set_property {key value device} { set ::prop($key) $value }
proc program_hw_devices {device} {
    set cpu [file rootname [file tail $::prop(PROGRAM.FILE)]]
    check {$::prop(PROBES.FILE) eq [file join $::mockdir $cpu.ltx]}
    check {$::prop(FULL_PROBES.FILE) eq $::prop(PROBES.FILE)}
    lappend ::programmed $cpu
    set ::held 0
    set ::written 0
    set ::verified 0
}
proc refresh_hw_device {device} {}
proc get_hw_axis {args} { return hw_axi_1 }
proc reset_hw_axi {axi} { check {$axi eq "hw_axi_1"} }
proc create_hw_axi_txn {name axi args} {
    check {![info exists ::txn]}
    set ::txn $name
    array set ::opt $args
}
proc get_hw_axi_txns {name} { check {$name eq $::txn}; return $name }
proc delete_hw_axi_txn {name} { check {$name eq $::txn}; unset ::txn ::opt }
proc run_hw_axi {name} {
    global image opt written verified held report fault
    if {$opt(-address) in {80000000 40000000}} {
        check {$opt(-type) eq "write" && $opt(-len) == 1 && $opt(-data) eq "00000000"}
        if {$opt(-address) eq "80000000"} {
            check {!$held && !$written}
            set held 1
        } else {
            check {$held && $verified == [string length $image]}
            set held 0
        }
        return
    }
    scan $opt(-address) %x address
    set offset [expr {$address - 0x1c000000}]
    set size [expr {4 * $opt(-len)}]
    check {$held && $offset % 1024 == 0 && $size == min(1024, [string length $image] - $offset)}
    # Reconstruct Vivado's packed -data independently by reversing the entire
    # byte array, then split it back into address-ordered words for -w 4.
    binary scan [string range $image $offset [expr {$offset+$size-1}]] H* hex
    set bytes [lreverse [regexp -all -inline .. $hex]]
    set words [regexp -all -inline ........ [join $bytes ""]]
    if {$opt(-type) eq "write"} {
        check {$offset == $written && [string equal -nocase $opt(-data) [join $words _]]}
        incr written $size
    } else {
        check {$verified == $offset && $written == [string length $image]}
        set report ""
        foreach word [lreverse $words] {
            if {$address == 0x1c000404 && $fault eq "corrupt"} { set word deadbeef }
            append report [format "%08x  %s\r\n" $address $word]
            incr address 4
        }
        incr verified $size
    }
}
proc report_hw_axi_txn {args} {
    check {$args eq [list -w 4 -t x4 $::txn]}
    return $::report
}

set failed [catch {
    file copy $script $mockdir
    set packaged [file join $mockdir program_board.tcl]
    file copy $bin $mockdir
    foreach file {ours.bit ours.ltx openla500.bit openla500.ltx} {
        set fd [open [file join $mockdir $file] w]
        puts $fd mock
        close $fd
    }
    set argv {ours}
    source $packaged
    check {$programmed eq "ours" && !$held && ![info exists txn]}
    namespace eval ::board { variable library_mode 1 }
    source $packaged
    lappend targets localhost/xilinx_tcf/Digilent/5678
    fails {::board::program openla500} "*Specify one JTAG serial*"
    fails {::board::program missing} "*Choose ours*"
    set d [::board::program openla500 1234]
    check {$d eq "xc7a200t_0" && $programmed eq "ours openla500" && !$held}
    set fault corrupt
    fails {::board::program ours 1234} "*DDR mismatch at 0x1C000404*"
    check {$held && ![info exists txn]}
    puts "PASS - path with spaces, two CPU selections, reset, 480 bursts, full verify and corrupt readback"
} result opts]
file delete -force $mockdir
if {$failed} { return -options $opts $result }
