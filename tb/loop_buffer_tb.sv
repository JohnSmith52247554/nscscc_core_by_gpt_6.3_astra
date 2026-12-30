// Run real LA32R instructions through the AXI port. The reference model
// steps through every architectural instruction, including folded branches.
// +shape=0/1/2 places no B, a B before memory, or a B after memory.
// +store=0/1 chooses a sentinel load or an induction-variable store.
// +timing=0 runs normally. Values 1 through 4 interrupt the first replayed
// iteration, the last iteration, the exit redirect, or the middle of a run.
// Value 5 ends a load loop at the last word of a speculative RAM window.
module loop_buffer_tb;
    bit aclk, aresetn;
    always #5 aclk = ~aclk;
    wire [3:0] arid,awid,wid,wstrb;
    wire [7:0] arlen,awlen;
    wire [31:0] araddr,awaddr,wdata;
    wire arvalid,awvalid,wvalid,rready,bready,wlast;
    bit [3:0] rid,bid;
    bit arready,awready,wready,rvalid,bvalid,rlast;
    bit [31:0] rdata;
    bit [7:0] intrpt;
    core_top dut(.break_point(1'b0),.infor_flag(1'b0),.reg_num(5'd0),
      .arburst(),.arlock(),.arcache(),.arprot(),.arsize(),.awsize(),.awburst(),
      .awlock(),.awcache(),.awprot(),.rresp(2'd0),.bresp(2'd0),.ws_valid(),
      .rf_rdata(),.debug0_wb_pc(),.debug0_wb_rf_wen(),.debug0_wb_rf_wnum(),
      .debug0_wb_rf_wdata(),.*);
    localparam logic [31:0] BASE=32'h1c00_0000, HANDLER=BASE+'h300;
    localparam logic [31:0] IBAR=32'h3872_8000, ERTN=32'h0648_3800;
    localparam int N=64, HEAD=16;
    bit [31:0] rom[0:1023], ram[0:1023], shadow[0:1023], regs[0:31];
    bit [31:0] first_addr, exit_pc, done_pc, expected_pc=BASE, return_pc;
    int shape, store, timing, cycles, retired, groups, tests, exits, traps, replays;
    int coincidences, rejected, mem_ops;
    bit injected, in_handler, done, was_exit;
    function automatic bit [31:0] addi(input int d,a,k);
        return 32'h0280_0000 | ((k&4095)<<10) | (a<<5) | d;
    endfunction
    task automatic make_program;
        int i,j;
        first_addr=timing==5 ? 32'h1000_0000-N*4 : 32'h0800_0000;
        for (i=0;i<1024;i++) begin
            rom[i]=32'h5000_0000;
            ram[i]=32'hd000_0001+i;
        end
        ram[((first_addr>>2)+N-1)&1023]=0;
        for (i=0;i<1024;i++) shadow[i]=ram[i];
        rom[0]=32'h1400_000a | (BASE>>7);
        rom[1]=addi(10,10,'h300);
        rom[2]=32'h0400_302a; // csrwr r10, EENTRY
        rom[3]=addi(11,0,4);
        rom[4]=32'h0400_102b; // csrwr r11, ECFG
        rom[5]=addi(12,0,'hac);
        rom[6]=32'h0400_002c; // DA, cached instruction/data, IE
        rom[7]=32'h1400_0004 | ((timing==5 ? 32'h1000_0000 : first_addr)>>7);
        rom[8]=addi(4,4,timing==5 ? -N*4 : 0);
        rom[9]=addi(6,4,N*4);
        rom[10]=addi(13,0,0);
        for (i=11;i<HEAD;i++) rom[i]=32'h0340_0000;
        i=HEAD;
        rom[i]=addi(4,4,4); i++;
        // Force each optional B to skip a trap into the next real operation.
        for (j=1;j<=2;j++) begin
            if (shape==j) begin
                rom[i]=32'h5000_0800; i++;
                rom[i]=32'h002a_0000; i++;
            end
            if (j==1) begin
                // Store the new pointer or read the old pointer's word.
                rom[i]=store!=0 ? 32'h29bf_f084 : 32'h28bf_f085;
                i++;
            end
        end
        rom[i]=32'h5c00_0000 | (((HEAD-i)&65535)<<10) | (store!=0 ? 134 : 160);
        i++;
        exit_pc=BASE+4*i;
        rom[i]=32'h28bf_f088; i++; // ld.w r8, r4, -4
        rom[i]=32'h28bf_e089; i++; // ld.w r9, r4, -8
        rom[i]=IBAR; i++;
        done_pc=BASE+4*i;
        rom[i]=addi(15,0,1);
        rom['hc0]=addi(13,13,1);
        rom['hc1]=32'h0400_180e; // csrrd r14, ERA
        rom['hc2]=ERTN;
    endtask

    task automatic step(input bit [31:0] pc, ins, input bit [4:0] dest,
                        input bit [31:0] actual);
        bit [4:0] rd;
        bit [31:0] x,z,addr,result;
        if (pc!=expected_pc || ins!=rom[pc[11:2]])
            $fatal(1,"retire #%0d got %h at %h expected %h at %h",
                   retired,ins,pc,rom[expected_pc[11:2]],expected_pc);
        retired++;
        expected_pc=pc+4;
        rd=ins[4:0];
        x=regs[ins[9:5]];
        z=regs[rd];
        addr=x+{{20{ins[21]}},ins[21:10]};
        result=0;
        if (ins==ERTN) begin
            if (!in_handler) $fatal(1,"unexpected ERTN");
            in_handler=0;
            expected_pc=return_pc;
            rd=0;
        end else if (ins==IBAR) rd=0;
        else if (ins==32'h0400_180e) result=return_pc;
        else if (ins==32'h0400_002c) result=8;
        else if (ins==32'h0400_302a || ins==32'h0400_102b) result=0;
        else if (ins[31:25]==7'h0a) result={ins[24:5],12'b0};
        else if (ins[31:26]==6'h14) begin
            expected_pc=pc+{{4{ins[9]}},ins[9:0],ins[25:10],2'b00};
            rd=0;
        end else if (ins[31:26]==6'h17) begin
            tests++;
            if (x!=z) expected_pc=pc+{{14{ins[25]}},ins[25:10],2'b00};
            rd=0;
        end else case (ins[31:22])
            10'h00a: result=addr;
            10'h00d: result=x&{20'b0,ins[21:10]};
            10'h0a2,10'h0a6: begin
                if (pc<exit_pc) begin
                    if (addr!=first_addr+mem_ops*4) $fatal(1,"wrong iteration address");
                    mem_ops++;
                end
                if (ins[31:22]==10'h0a2) result=shadow[addr[11:2]];
                else begin shadow[addr[11:2]]=z; rd=0; end
            end
            default: $fatal(1,"unexpected opcode %h at %h",ins,pc);
        endcase
        if (rd!=dest || (rd!=0 && actual!=result))
            $fatal(1,"%h wrote r%0d=%h expected r%0d=%h",pc,dest,actual,rd,result);
        if (rd!=0) regs[rd]=result;
        if (pc==done_pc) done=1;
    endtask

    bit [31:0] ra,wa;
    int nr,nw;
    bit reply;
    initial begin
        void'($value$plusargs("shape=%d",shape));
        void'($value$plusargs("store=%d",store));
        void'($value$plusargs("timing=%d",timing));
        $display("loop shape=%0d store=%0d timing=%0d",shape,store,timing);
        make_program();
        repeat (8) @(negedge aclk);
        aresetn=1;
        while (!done) begin
            // Drive only external pins. Keep the interrupt asserted until
            // the core takes it, so a squashed iteration cannot consume it.
            if (!injected) case (timing)
                1: injected=dut.repeating && dut.mv0;
                2: injected=store!=0 ? (dut.repeating && dut.mv0 && dut.mr0==first_addr+4*N)
                                      : (dut.read_exit && dut.mv0);
                3: injected=was_exit;
                4: injected=dut.group_end && groups>=3 && !dut.leave_stream;
                default: injected=0;
            endcase
            intrpt={7'd0,injected && traps==0};
            arready=nr==0 && cycles%5!=2;
            awready=nw==0 && !reply;
            rvalid=nr>0 && cycles%3!=0;
            rlast=nr==1;
            rdata=ra>=BASE ? rom[ra[11:2]] : ram[ra[11:2]];
            wready=nw>0 && cycles%4!=1;
            bvalid=reply;
            @(posedge aclk);
            if (dut.retire1 && !dut.retire0) $fatal(1,"retirement hole");
            if (dut.retire0) step(dut.pc0,dut.ins0,dut.w0.dest,dut.w0.value);
            if (dut.middle_jump) step(dut.stream.jump.pc,dut.stream.jump.inst,0,0);
            if (dut.retire1) step(dut.pc1,dut.ins1,dut.w1.dest,dut.w1.value);
            if (dut.final_jump) step(dut.stream.jump.pc,dut.stream.jump.inst,0,0);
            if (dut.group_end) begin
                step(dut.stream.test.pc,dut.stream.test.inst,0,0);
                groups++;
                if (dut.stream.direct!=(shape!=0) || dut.stream.first_jump!=(shape==1) ||
                    dut.stream.load!=(store==0)) $fatal(1,"wrong trace shape");
            end
            if (dut.retire2) step(dut.pc2,dut.ins2,dut.w2.dest,dut.w2.value);
            if (dut.exc) begin
                if (dut.ecode!=0 || !injected || traps!=0 || dut.epc!=expected_pc)
                    $fatal(1,"trap code=%0d epc=%h expected=%h",dut.ecode,dut.epc,expected_pc);
                if ((timing==3 || (timing==2 && store==0)) && dut.epc!=exit_pc)
                    $fatal(1,"interrupt must resume after completed loop");
                return_pc=expected_pc;
                expected_pc=HANDLER;
                in_handler=1;
                traps++;
            end
            if (was_exit && (!dut.redirect || dut.redirect_pc!=exit_pc))
                $fatal(1,"missing exit redirect to %h",exit_pc);
            was_exit=dut.leave_stream;
            if (was_exit) exits++;
            if (dut.replay_stream) replays++;
            if (dut.reject_stream) rejected++;
            if (dut.read_exit && dut.reject_stream) coincidences++;
            if (arvalid && arready) begin ra=araddr; nr=int'(arlen)+1; rid=arid; end
            if (rvalid && rready) begin nr--; ra+=4; end
            if (awvalid && awready) begin wa=awaddr; nw=int'(awlen)+1; bid=awid; end
            if (wvalid && wready) begin
                if (wid!=bid || wlast!=(nw==1)) $fatal(1,"AXI write framing");
                for (int i=0;i<4;i++) if (wstrb[i]) ram[wa[11:2]][i*8+:8]=wdata[i*8+:8];
                nw--; wa+=4; reply=(nw==0);
            end
            if (bvalid && bready) reply=0;
            if (++cycles>30000) $fatal(1,"timeout pc=%h groups=%0d exits=%0d",expected_pc,groups,exits);
            @(negedge aclk);
        end
        if (groups==0 || tests!=N || mem_ops!=N || regs[4]!=first_addr+4*N || in_handler)
            $fatal(1,"incomplete loop groups=%0d tests=%0d memory=%0d",groups,tests,mem_ops);
        if (timing>=1 && timing<=4) begin
            if (traps!=1 || regs[13]!=1 || regs[14]!=return_pc) $fatal(1,"missing IRQ/ERTN");
        end else if (traps!=0) $fatal(1,"unexpected interrupt");
        if (store==0 && (timing==2 || timing==5) && coincidences!=1)
            $fatal(1,"missing read_exit/reject_stream collision");
        if ((timing==0 || timing==3 || timing==5 || (timing==2 && store==0)) && exits!=1)
            $fatal(1,"missing stream exit");
        if ((timing==1 || timing==4 || (timing==2 && store!=0)) && replays==0)
            $fatal(1,"missing interrupted iteration replay");
        for (int i=0;i<1024;i++) if (ram[i]!=shadow[i]) $fatal(1,"RAM mismatch at %0d",i);
        $display("PASS retired=%0d groups=%0d exits=%0d replays=%0d reject=%0d collision=%0d traps=%0d",
                 retired,groups,exits,replays,rejected,coincidences,traps);
        $finish;
    end
endmodule
