// Hooks run in the same active event and program order as nscscc_tb.commit().
// Hash (PC,instruction) inside (start,stop], including non-register writes.
longint unsigned path_hash = 64'hcbf29ce484222325;
longint unsigned rd_req, wr_req, rd_bytes, wr_bytes, r_counted, r_wait, b_counted, b_wait;
longint unsigned ar_at[16][16], aw_at[16][16];
bit read_first[16], ar_mem[16][16], aw_mem[16][16];
int ar_head[16], ar_tail[16], aw_head[16], aw_tail[16];

task automatic sample_bus;
    int id, slot;
    // Track all requests across boundaries. SRAM latency covers transactions
    // launched and first responded to inside a single measurement segment.
    if (dut.cpu_arvalid && dut.cpu_arready) begin
        id = int'(dut.cpu_arid);
        slot = ar_tail[id] % 16;
        ar_at[id][slot] = cycles;
        ar_mem[id][slot] = dut.cpu_araddr[31:20] == 12'h1c0;
        ar_tail[id]++;
        if (ar_tail[id] - ar_head[id] > 16) $fatal(1, "AR queue full");
        if (measuring && ar_mem[id][slot]) begin
            rd_req++;
            rd_bytes += (64'(dut.cpu_arlen)+1) << dut.cpu_arsize;
        end
    end
    if (dut.cpu_rvalid && dut.cpu_rready) begin
        id = int'(dut.cpu_rid);
        if (ar_head[id] == ar_tail[id]) $fatal(1, "R without AR");
        slot = ar_head[id] % 16;
        if (measuring && !read_first[id] && ar_mem[id][slot] && ar_at[id][slot] > start_cycles) begin
            r_counted++;
            r_wait += cycles-ar_at[id][slot];
        end
        read_first[id] = !dut.cpu_rlast;
        if (dut.cpu_rlast) ar_head[id]++;
    end
    if (dut.cpu_awvalid && dut.cpu_awready) begin
        id = int'(dut.cpu_awid);
        slot = aw_tail[id] % 16;
        aw_at[id][slot] = cycles;
        aw_mem[id][slot] = dut.cpu_awaddr[31:20] == 12'h1c0;
        aw_tail[id]++;
        if (aw_tail[id] - aw_head[id] > 16) $fatal(1, "AW queue full");
        if (measuring && aw_mem[id][slot]) begin
            wr_req++;
            wr_bytes += (64'(dut.cpu_awlen)+1) << dut.cpu_awsize;
        end
    end
    if (dut.cpu_bvalid && dut.cpu_bready) begin
        id = int'(dut.cpu_bid);
        if (aw_head[id] == aw_tail[id]) $fatal(1, "B without AW");
        slot = aw_head[id] % 16;
        if (measuring && aw_mem[id][slot] && aw_at[id][slot] > start_cycles) begin
            b_counted++;
            b_wait += cycles-aw_at[id][slot];
        end
        aw_head[id]++;
    end
endtask

task automatic finish_compare;
    if ($test$plusargs("check_cr2") && dut.u_confreg.cr2 != 32'h600d600d)
        $fatal(1, "Program verification failed: CR2=%08x", dut.u_confreg.cr2);
    $display("\nBUS path=%0d soc_ticks=%0d rd_req=%0d wr_req=%0d rd_bytes=%0d wr_bytes=%0d r_count=%0d r_wait=%0d b_count=%0d b_wait=%0d",
             path_hash,timer_sum,rd_req,wr_req,rd_bytes,wr_bytes,r_counted,r_wait,b_counted,b_wait);
endtask
