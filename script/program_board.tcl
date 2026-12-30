# ChipLab nscscc-team, xc7a200tfbg676-2. Volatile FPGA + DDR3 programming.
# From the Vivado command prompt:
#   vivado -mode batch -source program_board.tcl -tclargs ours
#   vivado -mode batch -source program_board.tcl -tclargs openla500
# In the Vivado Tcl Console:
#   source {D:/LA32R Board/program_board.tcl}
#   ::board::program ours
# Append the JTAG target serial number when several cables are present.
# Library users can set ::board::library_mode to 1 before sourcing.

namespace eval ::board {
    variable directory [file dirname [file normalize [info script]]]
}

proc ::board::one {items what} {
    if {[llength $items] != 1} {
        error "Expected exactly one $what, found [llength $items] ($items)"
    }
    return [lindex $items 0]
}

proc ::board::connect {serial} {
    # Preserve an existing GUI session and its hardware server.
    open_hw_manager -quiet
    if {![llength [get_hw_servers -quiet]]} { connect_hw_server }
    set server [one [get_hw_servers] "connected hardware server"]
    current_hw_server $server
    set targets [get_hw_targets -of_objects $server]
    set matches {}
    foreach target $targets {
        if {$serial eq "" || [file tail [get_property NAME $target]] eq $serial} {
            lappend matches $target
        }
    }
    if {[llength $matches] != 1} {
        error "Specify one JTAG serial after the CPU name. Available targets ($targets)"
    }
    set target [lindex $matches 0]
    current_hw_target $target
    if {![get_property IS_OPENED $target]} { open_hw_target $target }
    set device [one [get_hw_devices -of_objects $target -filter {PART == "xc7a200t"}] \
                    "xc7a200t on $target"]
    current_hw_device $device
    puts "Selected $target / $device"
    return $device
}

# Read one 32-bit word per line of report_hw_axi_txn. Check each reported
# address so that reversed words or swapped bytes cannot pass verification.
proc ::board::read_words {txn address count} {
    set report [report_hw_axi_txn -w 4 -t x4 $txn]
    set pairs [string map {_ {} : { }} $report]
    if {[llength $pairs] != 2 * $count} {
        error "Unexpected AXI read format at [format 0x%08X $address] ([string range $report 0 80])"
    }
    set words {}
    foreach {addr word} $pairs {
        if {![regexp -nocase {^(?:0x)?[0-9a-f]+$} $addr] ||
            ![regexp -nocase {^(?:0x)?[0-9a-f]{1,8}$} $word] ||
            [scan $addr %x actual] != 1 || $actual != $address} {
            error "Bad AXI read at [format 0x%08X $address] ($addr $word)"
        }
        scan $word %x value
        lappend words [format %08X [expr {$value & 0xffffffff}]]
        incr address 4
    }
    return $words
}

# AXI words are in increasing memory address order throughout this script.
# Vivado's -data concatenation puts the lowest address in the rightmost word.
proc ::board::transfer {axi address count {words {}}} {
    set addr [format %08X $address]
    set name chiplab_[pid]
    if {[llength $words]} {
        set status STATUS.BRESP
        create_hw_axi_txn $name $axi -address $addr -type write -len $count \
            -data [join [lreverse $words] _]
    } else {
        set status STATUS.RRESP
        create_hw_axi_txn $name $axi -address $addr -type read -len $count
    }
    set txn [get_hw_axi_txns $name]
    set failed [catch {
        run_hw_axi $txn
        set response [get_property $status $axi]
        if {$response ne "OKAY"} { error "$status=$response" }
        if {![llength $words]} { set words [read_words $txn $address $count] }
    } message]
    delete_hw_axi_txn $txn
    if {$failed} { error "AXI transaction at 0x$addr failed ($message)" }
    return $words
}

proc ::board::read32 {device address} {
    set axi [one [get_hw_axis -of_objects $device] "JTAG AXI master"]
    scan [transfer $axi $address 1] %x value
    return [expr {$value & 0xffffffff}]
}

proc ::board::load_ddr {axi image} {
    # jtag_axi_wrap.v decodes these two *write addresses* to hold and
    # release the CPU. On failure never start an unverified program.
    transfer $axi 0x80000000 1 00000000
    set size [string length $image]
    foreach phase {Write Verify} {
        # 256 AXI4 beats per burst, aligned so no burst crosses 4 KiB.
        for {set off 0} {$off < $size} {incr off 1024} {
            set address [expr {0x1c000000 + $off}]
            binary scan [string range $image $off [expr {$off + 1023}]] i* values
            set words {}
            foreach value $values {
                lappend words [format %08X [expr {$value & 0xffffffff}]]
            }
            set count [llength $words]
            if {$phase eq "Write"} {
                transfer $axi $address $count $words
            } else {
                set actual [transfer $axi $address $count]
                foreach want $words got $actual {
                    if {$want ne $got} {
                        error [format "DDR mismatch at 0x%08X, expected %s, read %s. CPU held in reset." \
                                   $address $want $got]
                    }
                    incr address 4
                }
            }
            if {($off % 65536) == 0 || $off + 1024 >= $size} {
                puts "$phase [expr {$off + 4 * $count}] / $size bytes"
            }
        }
    }
    transfer $axi 0x40000000 1 00000000
}

proc ::board::program {cpu {serial ""}} {
    variable directory
    if {$cpu ni {ours openla500}} { error "Choose ours or openla500" }
    set bit [file join $directory $cpu.bit]
    set ltx [file join $directory $cpu.ltx]
    set bin [file join $directory inst_data.bin]
    foreach path [list $bit $ltx $bin] {
        if {![file isfile $path] || ![file readable $path] || ![file size $path]} {
            error "Missing, empty or unreadable file ($path)"
        }
    }
    set fd [open $bin rb]
    set failed [catch {read $fd} image]
    close $fd
    if {$failed} { error $image }
    if {[string length $image] != 491224} {
        error "Expected the supplied 491224-byte ChipLab allbench image ($bin)"
    }

    set device [connect $serial]
    puts "Programming $bit"
    set_property PROBES.FILE $ltx $device
    set_property FULL_PROBES.FILE $ltx $device
    set_property PROGRAM.FILE $bit $device
    program_hw_devices $device
    after 1000
    refresh_hw_device $device
    set axi [one [get_hw_axis -of_objects $device] "JTAG AXI master"]
    reset_hw_axi $axi
    load_ddr $axi $image
    puts "Allbench verified, $cpu released. Select 1-20 on the rightmost five switches and press RESET."
    return $device
}

if {![info exists ::board::library_mode] || !$::board::library_mode} {
    if {[info exists ::argv] && [llength $::argv]} {
        ::board::program {*}$::argv
    } else {
        puts "Ready. Run ::board::program ours or ::board::program openla500"
    }
}
