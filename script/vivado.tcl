# Called from the staged ChipLab run_vivado directory by vivado.sh.
lassign $argv action mhz bench
source create_project.tcl
proc check_project {} {
    foreach {run strategy} {synth_1 Flow_PerfOptimized_high impl_1 Performance_Explore} {
        if {[get_property STRATEGY [get_runs $run]] ne $strategy} {
            error "Unexpected strategy for $run"
        }
    }
    if {[get_property TOP [current_fileset]] ne "soc_top"} { error "Unexpected top" }
    if {[get_property PART [current_project]] ne "xc7a200tfbg676-2"} { error "Unexpected part" }
    if {[get_property CONFIG.CLKOUT2_REQUESTED_OUT_FREQ [get_ips clk_pll]] != 100.0} {
        error "System clock must remain at 100 MHz"
    }
}
check_project
report_ip_status -file ip_status.rpt
foreach ip [get_ips] {
    if {[get_property IS_LOCKED $ip]} { error "Locked IP: $ip" }
}
if {$action eq "crossbar"} {
    generate_target simulation [get_ips axi_crossbar_2x3]
    exit
}

# This is the only clocking IP setting customized by the entrant.
set_property CONFIG.CLKOUT1_REQUESTED_OUT_FREQ $mhz [get_ips clk_pll]
check_project
# Clocking Wizard can change the achieved system frequency while leaving
# CLKOUT2_REQUESTED_OUT_FREQ at 100. Check its generated model as well.
set fp [open ../../../chip/soc_demo/nscscc-team/xilinx_ip/clk_pll/clk_pll.xci r]
set pll [read $fp]
close $fp
if {[regexp {"C_CLKOUT1_ACTUAL_FREQ"[^\n]*"value": "([0-9.]+)"} $pll _ sys_actual] &&
    $sys_actual != 100.0} {
    error "Clock Wizard would change sys_clk to $sys_actual MHz. Choose another CPU frequency."
}
update_compile_order -fileset sources_1
if {$action eq "project"} { exit }
if {$action eq "impl"} {
    launch_runs impl_1 -to_step write_bitstream -jobs 6
    wait_on_run impl_1
    if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
        error "Implementation incomplete: [get_property STATUS [get_runs impl_1]]"
    }
    open_run impl_1
    check_project
    report_timing_summary -delay_type min_max -report_unconstrained -file timing_summary.rpt
    report_timing -max_paths 20 -nworst 2 -file critical_paths.rpt
    report_utilization -hierarchical -file utilization.rpt
    report_clocks -file clocks.rpt
    report_route_status -file route_status.rpt
    set cpu_period [get_property PERIOD [get_clocks cpu_clk]]
    set sys_period [get_property PERIOD [get_clocks sys_clk]]
    set wns [get_property SLACK [get_timing_paths -delay_type max -max_paths 1]]
    set whs [get_property SLACK [get_timing_paths -delay_type min -max_paths 1]]
    set fp [open ../../../timing.csv w]
    puts $fp "requested_mhz,cpu_period_ns,cpu_mhz,sys_period_ns,wns_ns,whs_ns"
    puts $fp "$mhz,$cpu_period,[expr {1000.0/$cpu_period}],$sys_period,$wns,$whs"
    close $fp
    if {$sys_period != 10.0} { error "Unexpected system frequency" }
    if {![string is double -strict $wns] || $wns <= 0.0 ||
        ![string is double -strict $whs] || $whs < 0.0} {
        error "Timing failed: WNS $wns ns, WHS $whs ns"
    }
    exit
}

# xelab standalone runs the official tb_top without a GUI or Tcl socket.
# It accepts the same pristine images as the interactive ChipLab scripts.
set_property -name xsim.elaborate.xelab.more_options -value { -standalone} -objects [get_filesets sim_1]
launch_simulation -scripts_only
exit
