# Windows: vivado -mode batch -source measure_board.tcl -tclargs both
# GUI: source {D:/nscscc/measure_board.tcl}
#      ::nscscc::compare
# ChipLab nscscc-team, allbench, active-low switch inputs. No flash writes.
namespace eval ::board { variable library_mode 1 }
source [file join [file dirname [info script]] program_board.tcl]

namespace eval ::nscscc {
    variable root [file normalize [file dirname [info script]]]
    variable names {
        bitcount bubble_sort coremark crc32 dhrystone quick_sort select_sort
        sha stream_copy stringsearch fireye_A0 fireye_B2 fireye_C0 fireye_D1
        fireye_I2 inner_product lookup_table loop_induction my_memcmp minmax_sequence
    }
}

proc ::nscscc::attach {device} {
    variable vio
    variable pin
    set vio [get_hw_vios -of_objects $device]
    if {[llength $vio] != 1} { error "Expected one ChipLab VIO on $device" }
    foreach name {switch_vio resetn_vio led_rg0_OBUF led_rg1_OBUF num_data} {
        set pin($name) [get_hw_probes -of_objects $vio -filter "NAME == $name"]
        if {[llength $pin($name)] != 1} {
            error "Missing or ambiguous VIO probe $name. Check the matching .ltx file."
        }
    }
}

proc ::nscscc::drive {name value} {
    variable pin
    set_property OUTPUT_VALUE $value $pin($name)
    commit_hw_vio $pin($name)
}

proc ::nscscc::read_pin {name} {
    variable pin
    set value [string map {_ {}} [get_property INPUT_VALUE $pin($name)]]
    if {![regexp -nocase {^(0x)?([0-9a-f]{1,8})$} $value _ prefix digits]} {
        error "Bad hexadecimal input on $name: $value"
    }
    scan $digits %llx n
    return $n
}

proc ::nscscc::read_count {} {
    variable vio
    refresh_hw_vio $vio
    if {[read_pin led_rg0_OBUF] != 1 || [read_pin led_rg1_OBUF] != 1} {
        error "Benchmark lost its PASS indication"
    }
    set n [read_pin num_data]
    if {$n == 0} { error "Zero timer value" }
    return $n
}

proc ::nscscc::run_case {index} {
    variable vio
    # The DIP position is inverted on the board. Bit 7 low displays CR1.
    set sw [expr {127 - $index}]
    drive switch_vio [format %02X $sw]
    after 100
    drive resetn_vio 0
    after 1000
    drive resetn_vio 1
    set deadline [expr {[clock milliseconds] + 60000}]
    while {1} {
        after 100
        refresh_hw_vio $vio
        set a [read_pin led_rg0_OBUF]
        set b [read_pin led_rg1_OBUF]
        if {$a && $b} {
            if {$a != 1 || $b != 1} { error "Self-check failed (LED_RG0=$a, LED_RG1=$b)" }
            break
        }
        if {[clock milliseconds] > $deadline} { error "Timeout waiting for benchmark $index" }
    }
    # The software writes its LEDs *before* returning to the display loop.
    after 500
    set soc [read_count]
    drive switch_vio [format %02X [expr {$sw | 128}]]
    after 500
    set cpu [read_count]
    drive switch_vio [format %02X $sw]
    after 500
    if {[read_count] != $soc || $soc == $cpu} {
        error "Display did not switch reliably between CR1 and CR0"
    }
    return [list $soc $cpu]
}

proc ::nscscc::compare {{serial ""}} {
    variable root
    variable names
    foreach core {openla500 ours} {
        foreach ext {bit ltx} {
            if {![file isfile [file join $root $core.$ext]]} { error "Missing $core.$ext" }
        }
    }
    set out [file join $root results-[clock format [clock seconds] -format %Y%m%d-%H%M%S]]
    file mkdir $out
    puts "Results: $out"
    foreach core {openla500 ours} {
        set f [open [file join $out $core.csv] {WRONLY CREAT EXCL}]
        set failed [catch {
            puts $f "id,bench,soc_ticks,cpu_ticks,soc_hex,cpu_hex"
            attach [::board::program $core $serial]
            set i 0
            foreach name $names {
                incr i
                puts "Testing $core $i/20 $name"
                lassign [run_case $i] soc cpu
                set ticks($core,$name) $soc
                puts $f [format "%d,%s,%s,%s,0x%08X,0x%08X" $i $name $soc $cpu $soc $cpu]
                flush $f
                puts "PASS $name  SoC=$soc  CPU=$cpu"
            }
        } msg opts]
        close $f
        if {$failed} { return -options $opts $msg }
    }

    # Both CR1 counters run at 100 MHz. The times already include CPU frequency.
    set f [open [file join $out speedup.csv] {WRONLY CREAT EXCL}]
    puts $f "bench,openla500_soc_ticks,ours_soc_ticks,speedup"
    set sum 0.0
    foreach name $names {
        set ref $ticks(openla500,$name)
        set ours $ticks(ours,$name)
        set ratio [expr {double($ref) / $ours}]
        set sum [expr {$sum + log($ratio)}]
        puts $f [format "%s,%s,%s,%.9f" $name $ref $ours $ratio]
        puts [format "%-18s %.6fx" $name $ratio]
    }
    set mean [expr {exp($sum / [llength $names])}]
    puts $f [format "geomean,,,%.9f" $mean]
    close $f
    puts [format "20/20 paired tests passed. Geometric mean speedup: %.6fx" $mean]
    puts "CSV files: $out"
    return $mean
}

if {[info exists ::argv] && [lindex $::argv 0] eq "both"} {
    if {[llength $::argv] > 2} { error "Usage: -tclargs both ?target-serial?" }
    ::nscscc::compare [lindex $::argv 1]
}
