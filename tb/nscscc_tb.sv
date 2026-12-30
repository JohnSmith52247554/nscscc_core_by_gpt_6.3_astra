`timescale 1ns/1ps
`include "soc_config.vh"

module nscscc_tb;
    bit clk, resetn;
    logic [7:0] switches;
    always #5 clk = !clk;
    soc_top #(.SIMULATION(1'b1)) dut (
        .resetn_fpga(resetn), .clk(clk), .switch_fpga(switches),
        .btn_key_row(4'b0), .btn_step_fpga(2'b11)
    );

    string image, trace_file;
    int fd, trace_fd, axi_fd, size;
    longint unsigned max_cycles, trace_start;
    logic [31:0] timer_pc, call_pc, word;
    task automatic flush_traces;
        if (trace_fd != 0) $fflush(trace_fd);
        if (axi_fd != 0) $fflush(axi_fd);
    endtask
    initial begin
        // DDR initialization is not driven in ChipLab's SRAM generate branch.
        force dut.ddr_data_init = 1'b1;
        if (!$value$plusargs("switch=%x", switches)) switches = 8'hff;
        if (!$value$plusargs("image=%s", image)) $fatal(1, "No image");
        if (!$value$plusargs("max_cycles=%d", max_cycles)) max_cycles = 100000000;
        if (!$value$plusargs("trace_start=%d", trace_start)) trace_start = 0;
        if ($value$plusargs("trace=%s", trace_file)) begin
            trace_fd = $fopen(trace_file, "w");
            if (trace_fd == 0) $fatal(1, "Trace file open failed");
        end
        if ($value$plusargs("axi=%s", trace_file)) begin
            axi_fd = $fopen(trace_file, "w");
            if (axi_fd == 0) $fatal(1, "AXI log open failed");
        end
`ifdef RUN_PERF_TEST
        if (!$value$plusargs("timer_pc=%x", timer_pc)) $fatal(1, "No timer PC");
        if (!$value$plusargs("call_pc=%x", call_pc)) $fatal(1, "No get_count call PC");
`endif
        fd = $fopen(image, "rb");
        if (fd == 0) $fatal(1, "Image open failed");
        for (int i = 0; i < 262144; i++) begin
            word = 0;
            size = $fread(word, fd);
            dut.sim_ram.u_axi_ram.u_fpga_sram.BRAM[i] = {<<8{word}};
        end
        if ($fread(word, fd) != 0) $fatal(1, "Image exceeds 1 MiB");
        $fclose(fd);
        #2000 resetn = 1;
    end

    logic [31:0] previous_num;
    int points;
`ifdef RUN_PERF_TEST
    // The shared timer routine is also called by get_clock_count inside some
    // workloads. Only get_count's own call arms the next committed load.
    bit armed;
    logic [31:0] timer_last, timer_start, timer_sum;
    int timer_reads, reads_at_call;
`endif
    always @(posedge clk) if (dut.sys_resetn) begin
        if (dut.APB_DEV.uart0.PSEL && dut.APB_DEV.uart0.PENABLE &&
            dut.APB_DEV.uart0.PWRITE && dut.APB_DEV.uart0.PADDR[7:0] == 8'he0)
            $write("%c", dut.APB_DEV.uart0.PWDATA[7:0]);
`ifdef RUN_FUNC_TEST
        if (dut.num_data != previous_num && dut.u_confreg.num_monitor) begin
            points++;
            flush_traces();
            if (dut.num_data != {points[7:0], 16'h0, points[7:0]})
                $fatal(1, "Functional test %0d failed, NUM=%08x", points, dut.num_data);
            $display("Number 8'd%02d Functional Test Point PASS!!!", points);
            $fflush();
        end
        previous_num = dut.num_data;
`else
        if (dut.conf_rvalid && dut.conf_rready && dut.u_confreg.buf_addr[15:0] == 16'he000) begin
            timer_last = dut.conf_rdata;
            timer_reads++;
        end
`endif
    end

    longint unsigned cycles, retired, start_cycles, start_retired;
    longint unsigned measured_cycles, measured_ins;
    int segments;
    bit measuring, completed;
    logic [31:0] last_pc;

    // Observe committed instructions in program order, including branches and stores.
    // The difference between two cumulative samples counts (start, stop].
    task automatic commit(input logic [31:0] pc, ins);
        retired++;
        last_pc = pc;
        if (trace_fd != 0 && cycles >= trace_start)
            $fdisplay(trace_fd, "%0d %08x %08x %08x %x %0d %08x",
                      cycles, pc, ins, dut.debug_wb_pc, dut.debug_wb_rf_wen,
                      dut.debug_wb_rf_wnum, dut.debug_wb_rf_wdata);
`ifdef RUN_PERF_TEST
        if (pc == call_pc) begin
            if (armed || ins[31:26] != 6'h15) $fatal(1, "Unexpected get_count call");
            armed = 1;
            reads_at_call = timer_reads;
        end
        if (armed && pc == timer_pc) begin
            if (ins != 32'h2880032c || timer_reads != reads_at_call + 1) begin
                flush_traces();
                $fatal(1, "Timer load %08x had %0d AXI reads", ins, timer_reads - reads_at_call);
            end
            armed = 0;
            if (measuring) begin
                measured_cycles += cycles - start_cycles;
                measured_ins += retired - start_retired;
                timer_sum += timer_last - timer_start;
                segments++;
            end else begin
                start_retired = retired;
                start_cycles = cycles;
                timer_start = timer_last;
            end
            measuring = !measuring;
        end
`endif
        if (pc == 32'h1c000200) completed = 1;
    endtask

    always @(posedge dut.cpu_clk) if (dut.cpu_resetn) begin
        cycles++;
        if (axi_fd != 0 && cycles >= trace_start) begin
            if (dut.cpu_arvalid && dut.cpu_arready)
                $fdisplay(axi_fd, "%0d AR %x %08x len=%0d", cycles, dut.cpu_arid, dut.cpu_araddr, dut.cpu_arlen);
            if (dut.cpu_rvalid && dut.cpu_rready)
                $fdisplay(axi_fd, "%0d R %x %08x last=%b", cycles, dut.cpu_rid, dut.cpu_rdata, dut.cpu_rlast);
            if (dut.cpu_awvalid && dut.cpu_awready)
                $fdisplay(axi_fd, "%0d AW %x %08x len=%0d", cycles, dut.cpu_awid, dut.cpu_awaddr, dut.cpu_awlen);
            if (dut.cpu_wvalid && dut.cpu_wready)
                $fdisplay(axi_fd, "%0d W %x %08x strb=%x last=%b", cycles, dut.cpu_wid, dut.cpu_wdata, dut.cpu_wstrb, dut.cpu_wlast);
            if (dut.cpu_bvalid && dut.cpu_bready) $fdisplay(axi_fd, "%0d B %x", cycles, dut.cpu_bid);
        end
        if (dut.u_cpu.retire0) commit(dut.u_cpu.pc0, dut.u_cpu.ins0);
        if (dut.u_cpu.middle_jump) commit(dut.u_cpu.stream.jump.pc,dut.u_cpu.stream.jump.inst);
        if (dut.u_cpu.retire1) commit(dut.u_cpu.pc1, dut.u_cpu.ins1);
        if (dut.u_cpu.final_jump) commit(dut.u_cpu.stream.jump.pc,dut.u_cpu.stream.jump.inst);
        if (dut.u_cpu.group_end) commit(dut.u_cpu.stream.test.pc,dut.u_cpu.stream.test.inst);
        if (dut.u_cpu.retire2) commit(dut.u_cpu.pc2, dut.u_cpu.ins2);
        if (completed) begin
            flush_traces();
`ifdef RUN_FUNC_TEST
            if (points != 58 || dut.num_data != 32'h3a00003a)
                $fatal(1, "Only %0d points, NUM=%08x", points, dut.num_data);
`else
            if (armed || measuring || segments == 0 || measured_cycles == 0 || measured_ins == 0)
                $fatal(1, "Incomplete measurement");
            if (timer_sum != dut.u_confreg.cr1)
                $fatal(1, "Timer mismatch: reads=%0d, segments=%0d, timer=%x, CR1=%x",
                       timer_reads, segments, timer_sum, dut.u_confreg.cr1);
`endif
            $display("\nRESULT segments=%0d instructions=%0d cycles=%0d total_cycles=%0d total_retired=%0d",
                     segments, measured_ins, measured_cycles, cycles, retired);
            $finish;
        end
        if (cycles >= max_cycles) begin
            flush_traces();
            $fatal(1, "Timeout at %0d, last_pc=%08x retired=%0d", cycles, last_pc, retired);
        end
    end
    initial begin
        #10000;
        if (!dut.cpu_resetn) $fatal(1, "CPU stuck in reset");
    end
endmodule
