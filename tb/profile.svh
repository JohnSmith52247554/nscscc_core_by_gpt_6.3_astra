// Bench-only monitor, called in the same always block as commit(). Sampling
// measuring before retirement yields exactly timer interval (A, B].
// Events in other pipeline stages are cycle-local and may include speculation.
longint unsigned one_issue, two_issue, three_issue, loop_issue, redirected, branch_count, wrong_npc;
longint unsigned d_stall, i_stall, md_stall, tlb_stall, ctrl_stall;
longint unsigned q_empty, deps, i_misses, d_misses, writebacks, pref_bus;
longint unsigned single_q, single_serial, single_branch, single_mem, single_dep;
longint unsigned uncached_stall, store_misses, cache_stall;
longint unsigned cond_branch, cond_misses, load_dep, squashed;
task automatic sample_issue;
    if (measuring) begin
        // The jump and comparison in a stream are checked against
        // their original instruction words. Count them once per
        // surviving iteration, even when a cache miss stalls M.
        if (dut.u_cpu.group_end) begin
            cond_branch++;
            branch_count++;
            if (dut.u_cpu.stream.direct) branch_count++;
        end
        if (dut.u_cpu.leave_stream) begin
            cond_misses++;
            wrong_npc++;
        end
        if (dut.u_cpu.update && dut.u_cpu.mv1 && dut.u_cpu.m0.branch &&
            dut.u_cpu.m1.branch && !dut.u_cpu.wrong0 && !dut.u_cpu.late_wrong)
            branch_count++;
        // Fused and adjacent load/branch pairs resolve against W.
        // M operands are still speculative for these comparisons.
        if (dut.u_cpu.late_valid) begin
            branch_count++;
            cond_branch++;
            if (dut.u_cpu.late_wrong) begin
                wrong_npc++;
                cond_misses++;
            end
        end
        if (dut.u_cpu.update && !dut.u_cpu.delayed && !dut.u_cpu.late_wrong) begin
            branch_count++;
            if (dut.u_cpu.resolved != dut.u_cpu.predicted) wrong_npc++;
            if (dut.u_cpu.branch_inst[31:26] >= 6'h16) begin
                cond_branch++;
                if (dut.u_cpu.resolved != dut.u_cpu.predicted) cond_misses++;
            end
        end
        if (dut.u_cpu.i_accept && dut.u_cpu.i_line) i_misses++;
        if (dut.u_cpu.d_accept && dut.u_cpu.d_line) begin
            if (dut.u_cpu.d_write) writebacks++;
            else begin
                d_misses++;
                if (dut.u_cpu.l1d.q_wr) store_misses++;
            end
        end
        if (dut.u_cpu.m_accept && dut.u_cpu.m_line && !dut.u_cpu.m_write) pref_bus++;

        // Exactly one main outcome per measured cycle. Secondary counts
        // break down D stalls, one-wide issue and load-related interlocks.
        if (dut.u_cpu.d_busy) begin
            d_stall++;
            if (dut.u_cpu.l1d.q_cmd != 0) cache_stall++;
            else if (!dut.u_cpu.l1d.q_cached) uncached_stall++;
        end else if (!dut.u_cpu.advance) begin
            if (dut.u_cpu.dvalid && dut.u_cpu.dwait) tlb_stall++;
            else if (dut.u_cpu.mv0 && dut.u_cpu.m0.md) md_stall++;
            else ctrl_stall++;
        end else if (dut.u_cpu.redirect) begin
            redirected++;
            if (dut.u_cpu.xv0) squashed++;
            if (dut.u_cpu.xv1) squashed++;
            if (dut.u_cpu.xv2) squashed++;
        end else if (dut.u_cpu.issue == 3) three_issue++;
        else if (dut.u_cpu.issue == 2) begin
            if (dut.u_cpu.repeating) loop_issue++;
            else two_issue++;
        end
        else if (dut.u_cpu.issue == 1) begin
            one_issue++;
            if (dut.u_cpu.qcount < 2) single_q++;
            else if (dut.u_cpu.q0.sys || dut.u_cpu.q1.sys ||
                     dut.u_cpu.q0.md || dut.u_cpu.q1.md) single_serial++;
            else if (dut.u_cpu.q0.branch) single_branch++;
            else if (dut.u_cpu.q0.mem && dut.u_cpu.q1.mem) single_mem++;
            else single_dep++;
        end else if (dut.u_cpu.qcount != 0) begin
            deps++;
            if ((dut.u_cpu.xv0 && dut.u_cpu.x0.mem && !dut.u_cpu.x0.store &&
                 dut.u_cpu.x0.dest != 0 &&
                 (dut.u_cpu.q0.ra == dut.u_cpu.x0.dest ||
                  dut.u_cpu.q0.rb == dut.u_cpu.x0.dest)) ||
                (dut.u_cpu.xv1 && dut.u_cpu.x1.mem && !dut.u_cpu.x1.store &&
                 dut.u_cpu.x1.dest != 0 &&
                 (dut.u_cpu.q0.ra == dut.u_cpu.x1.dest ||
                  dut.u_cpu.q0.rb == dut.u_cpu.x1.dest)) ||
                dut.u_cpu.l0.load_a || dut.u_cpu.l0.load_b) load_dep++;
        end else if (dut.u_cpu.i_busy) i_stall++;
        else if (dut.u_cpu.iwait) tlb_stall++;
        else q_empty++;
    end
endtask

task automatic finish_profile;
    if (measured_cycles != one_issue + two_issue + three_issue + loop_issue + redirected + d_stall
            + i_stall + md_stall + tlb_stall + ctrl_stall + q_empty + deps)
        $fatal(1, "Issue profile cycle count mismatch");
    if (one_issue != single_q + single_serial + single_branch + single_mem + single_dep)
        $fatal(1, "One-wide count mismatch");
    $display("\nISSUE single=%0d dual=%0d triple=%0d streaming=%0d redirect=%0d dbusy=%0d ibusy=%0d md=%0d tlb=%0d ctrl=%0d empty=%0d dep=%0d",
             one_issue,two_issue,three_issue,loop_issue,redirected,d_stall,i_stall,md_stall,tlb_stall,ctrl_stall,q_empty,deps);
    $display("ISSUE branches=%0d missed=%0d cond=%0d cond_missed=%0d squashed=%0d ld_dep=%0d",
             branch_count,wrong_npc,cond_branch,cond_misses,squashed,load_dep);
    $display("ISSUE i_miss=%0d d_miss=%0d st_miss=%0d wb=%0d bus_reads=%0d uncached=%0d maintenance=%0d",
             i_misses,d_misses,store_misses,writebacks,pref_bus,uncached_stall,cache_stall);
    $display("ISSUE solo_queue=%0d solo_serial=%0d solo_branch=%0d solo_mem=%0d solo_dep=%0d",
             single_q,single_serial,single_branch,single_mem,single_dep);
endtask
