// Generate small integer programs and compare all retirement lanes, in
// order, against a sequential model. Random AXI stalls include the last beat.
module pipeline_tb;
    bit aclk, aresetn;
    always #5 aclk = ~aclk;
    wire [3:0] arid,awid,wid,wstrb;
    wire [7:0] arlen,awlen;
    wire [31:0] araddr,awaddr,wdata;
    wire arvalid,awvalid,wvalid,rready,bready,wlast;
    bit [3:0] rid,bid;
    bit arready,awready,wready,rvalid,bvalid,rlast;
    bit [31:0] rdata;
    core_top dut(.intrpt(8'd0),.break_point(1'b0),.infor_flag(1'b0),.reg_num(5'd0),
      .arburst(),.arlock(),.arcache(),.arprot(),.arsize(),.awsize(),.awburst(),
      .awlock(),.awcache(),.awprot(),.rresp(2'd0),.bresp(2'd0),.ws_valid(),
      .rf_rdata(),.debug0_wb_pc(),.debug0_wb_rf_wen(),.debug0_wb_rf_wnum(),
      .debug0_wb_rf_wdata(),.*);

    localparam int N=32768;
    localparam logic [31:0] BASE=32'h1c00_0000, DATA=32'h0800_0000;
    localparam logic [31:0] BARRIER=32'h3872_8000, END_PC=BASE+N*4;
    bit [31:0] rom[0:N+15],ram[0:N-1],shadow[0:N-1],regs[0:31];
    integer cycles=0, retired=0, dual=0, triple=0, reads=0, writes=0;
    bit [31:0] next_pc=BASE;
    integer same_line=0, cross_line=0, cross_page=0, annul_ale=0;
    integer result_compare=0, late_store=0, recovered=0, paired_off=0, mulh=0;
    task automatic make_program;
        bit [31:0] dest, a, b, base, delta, kind;
        for (int i=0; i<N; i++) begin
            ram[i]=$urandom;
            shadow[i]=ram[i];
        end
        // Direct addressing, cacheable instruction and data accesses.
        rom[0]=32'h0282_a002;
        rom[1]=32'h0400_0022;
        for (int i=1; i<=8; i++) begin
            rom[1+i]=32'h1400_0000 | (($urandom & 32'hfffff) << 5) | i;
            rom[9+i]=32'h1400_0000 | ((DATA+((i-1)<<14))>>7) | (i+8);
        end
        for (int i=18; i<N-5; i++) begin
            dest=$urandom_range(8,1);
            a=$urandom_range(8);
            b=$urandom_range(8);
            base=$urandom_range(16,9);
            // Eight bases map to identical cache indices in four ways.
            delta=$urandom_range(127);
            kind=$urandom_range(25);
            case (kind)
                0,1: rom[i]=32'h0010_0000 | (b<<10) | (a<<5) | dest;
                2: rom[i]=32'h0011_0000 | (b<<10) | (a<<5) | dest;
                3: rom[i]=32'h0015_8000 | (b<<10) | (a<<5) | dest;
                4: rom[i]=32'h0017_0000 | (b<<10) | (a<<5) | dest;
                5: rom[i]=32'h0018_0000 | (b<<10) | (a<<5) | dest;
                6,7: rom[i]=32'h001c_0000 | (b<<10) | (a<<5) | dest;
                8: rom[i]=32'h0280_0000 | (($urandom & 4095)<<10) | (a<<5) | dest;
                9,10: rom[i]=32'h2880_0000 | ((delta&124)<<10) | (base<<5) | dest;
                11: rom[i]=32'h2800_0000 | (delta<<10) | (base<<5) | dest;
                12: rom[i]=32'h2a40_0000 | ((delta&126)<<10) | (base<<5) | dest;
                13,14: rom[i]=32'h2980_0000 | ((delta&124)<<10) | (base<<5) | dest;
                15: rom[i]=32'h2900_0000 | (delta<<10) | (base<<5) | dest;
                16: rom[i]=32'h2940_0000 | ((delta&126)<<10) | (base<<5) | dest;
                17: rom[i]=32'h5800_0c00 | (a<<5) | dest;
                18: rom[i]=32'h5c00_0800 | (a<<5) | dest;
                20,21: rom[i]=32'h001c_8000 | (b<<10) | (a<<5) | dest;
                22,23: rom[i]=32'h001d_0000 | (b<<10) | (a<<5) | dest;
                24: rom[i]=32'h0020_0000 | (b<<10) | (a<<5) | dest;
                25: rom[i]=32'h0021_8000 | (b<<10) | (a<<5) | dest;
                19: rom[i]=32'h6000_1000 | (a<<5) | dest;
            endcase
        end
        // Concentrate dependencies at all four instruction alignments.
        // Branches see two loads, partial overwrites and negative operands.
        // The skipped store would damage RAM on an incorrect cancellation.
        for (int i=18; i<2048; i+=13) begin
            delta=($urandom_range(14)<<2);
            base=$urandom_range(16,9)<<5;
            kind=$urandom_range(5);
            rom[i+0] = 32'h2880_0001 | base | (delta<<10);
            rom[i+1] = 32'h2880_0002 | base | ((delta+4)<<10);
            rom[i+2] = (32'h5800_0822 + (kind<<26));
            rom[i+3] = 32'h2980_0001 | base | (delta<<10);
            rom[i+4] = 32'h2800_0003 | base | ((delta+1)<<10);
            rom[i+5] = 32'h2940_0003 | base | ((delta+6)<<10);
            rom[i+6] = 32'h2880_0004 | base | (delta<<10);
            rom[i+7] = 32'h001c_0885; // mul.w r5, r4, r2
            rom[i+8] = 32'h0280_0011 | base | (delta<<10);
            rom[i+9] = 32'h2880_0226; // ld.w r6, r17, 0
            rom[i+10]= 32'h5c00_08c4; // bne r6, r4, +8
            rom[i+11]= 32'h2980_0005 | base | ((delta+4)<<10);
            rom[i+12]= 32'h0010_10c7;
        end
        // Exercise line and page crossings with a pair whose displacements
        // alone would permit a dual read. Both pairs exercise the independent
        // second port. The skipped load is deliberately misaligned.
        for (int i=2060; i<4070; i+=17) begin
            base=$urandom_range(16,9)<<5;
            rom[i+0] = 32'h0280_1011 | base;  // r17 = base + 4
            rom[i+1] = 32'h029f_f012 | base;  // r18 = base + 2044
            rom[i+2] = 32'h029f_f252;         // r18 += 2044
            rom[i+3] = 32'h0340_0000;
            rom[i+4] = 32'h2880_e224;         // r4 = [base + 60]
            rom[i+5] = 32'h2880_f225;         // r5 = [base + 64]
            rom[i+6] = 32'h0010_1486;
            rom[i+7] = 32'h0340_0000;
            rom[i+8] = 32'h2880_1247;         // r7 = [base + 4092]
            rom[i+9] = 32'h2880_2248;         // r8 = [base + 4096]
            rom[i+10]= 32'h3872_0000;         // DBAR leaves the branch in slot zero
            rom[i+11]= 32'h5800_0884;         // beq r4,r4,+8
            rom[i+12]= 32'h2880_0627;         // must never fault
            // Alternate a single skipped load and an entire read pair.
            // The pair scheduler can keep two reads behind the branch.
            rom[i+13]= i[0] ? (32'h2880_0003 | base) : 32'h0340_0000;
            rom[i+14]= 32'h2880_1003 | base;  // WAW, younger value wins
            rom[i+15]= 32'h0010_0c66;
            rom[i+16]= 32'h2980_2006 | base;
        end
        // Re-enter the same branch targets with unpredictable data.
        // Back edges exercise sign extension. The two loads use opposite
        // displacements and both additions must retire even on an overlap.
        // No forward branch in the random prefix may skip loop setup.
        for (int j=4093; j<4096; j++) rom[j]=32'h0340_0000;
        rom[4096]=32'h0284_0012; // r18 = 256
        rom[4097]=32'h0280_0131; // r17 = r9
        rom[4098]=32'h2880_0226; // r6 = [r17]
        rom[4099]=32'h6000_08c0; // blt r6,r0,+8
        rom[4100]=32'h0015_98e7; // xor r7,r7,r6
        rom[4101]=32'h0280_1231; // r17 += 4
        rom[4102]=32'h28bf_f224; // r4 = [r17 - 4]
        rom[4103]=32'h02bf_f233; // r19 = r17 - 4
        rom[4104]=32'h2880_1265; // r5 = [r19 + 4]
        rom[4105]=32'h001c_94c2; // mulh.w r2,r6,r5
        rom[4106]=32'h001d_1043; // mulh.wu r3,r2,r4
        rom[4107]=32'h0010_0c42;
        rom[4108]=32'h02bf_fe52; // r18 -= 1
        rom[4109]=32'h5fff_d640; // bne r18,r0,-44
        rom[4110]=BARRIER;
        // DIV.W and MUL.W share the low two bits of the operation code.
        // Only MUL.W may combine with a dependent add. Vary the position
        // of the divide within each four-instruction fetch block.
        for (int i=4111; i<4151; i+=5) begin
            rom[i+0]=32'h0280_1c01; // r1 = 7
            rom[i+1]=32'h02bf_ec02; // r2 = -5
            rom[i+2]=32'h0020_0825; // r5 = r1 / r2
            rom[i+3]=32'h0010_00a5; // r5 = r5 + r0
            rom[i+4]=32'h0010_04a5; // r5 = r5 + r1
        end
        for (int i=N-5; i<N-1; i++) rom[i]=32'h0340_0000;
        rom[N-1]=BARRIER;
        for (int i=N; i<N+16; i++) rom[i]=32'h5000_0000;
    endtask

    task automatic check_retire(input bit [31:0] pc, ins, input bit [4:0] dest,
                                input bit [31:0] actual);
        bit [31:0] x,y,z,result,addr,word,imm,mask;
        bit [63:0] full_product;
        bit [4:0] rd,offset;
        bit jump;
        if (pc!=next_pc || ins!=rom[(pc-BASE)>>2])
            $fatal(1,"retired %h at %h, expected PC %h",ins,pc,next_pc);
        if (pc==END_PC) begin
            for (int i=0; i<N; i++) if (ram[i]!=shadow[i])
                $fatal(1,"RAM mismatch at word %0d, got %h expected %h",i,ram[i],shadow[i]);
            $display("coverage dual_load=%0d line_dual=%0d page_dual=%0d annul_ale=%0d late_cmp=%0d late_store=%0d recovered=%0d paired_off=%0d mulh=%0d",
                     same_line,cross_line,cross_page,annul_ale,result_compare,late_store,recovered,paired_off,mulh);
            if (triple==0 || same_line==0 || cross_line==0 || cross_page==0 || annul_ale==0 ||
                result_compare==0 || late_store==0 || recovered==0 || paired_off==0 || mulh==0) $fatal(1,"missing coverage");
            $display("pipeline PASS cycles=%0d retired=%0d pairs=%0d triples=%0d AR=%0d AW=%0d",
                     cycles,retired,dual,triple,reads,writes);
            $finish;
        end else begin
            retired++;
            rd=ins[4:0];
            x=regs[ins[9:5]];
            y=regs[ins[14:10]];
            z=regs[rd];
            imm={{20{ins[21]}},ins[21:10]};
            addr=x+imm;
            offset={addr[1:0],3'b0};
            word=shadow[addr[16:2]] >> offset;
            result=0;
            mask=0;
            jump=0;
            if (ins==BARRIER || ins==32'h3872_0000) rd=0;
            else if (ins==32'h0400_0022) result=8;
            else if (ins[31:25]==7'h0a) result={ins[24:5],12'd0};
            else if (ins[31:26]>=6'h16) begin
                case (ins[31:26])
                    6'h16: jump=x==z;
                    6'h17: jump=x!=z;
                    6'h18: jump=$signed(x)<$signed(z);
                    6'h19: jump=$signed(x)>=$signed(z);
                    6'h1a: jump=x<z;
                    6'h1b: jump=x>=z;
                    default: $fatal(1,"unmodeled branch %h",ins);
                endcase
                rd=0;
            end else case(ins[31:22])
                10'h00a: result=x+imm;
                10'h00d: result=x & {20'd0,ins[21:10]};
                10'h0a2: result=word;
                10'h0a0: result={{24{word[7]}},word[7:0]};
                10'h0a9: result=word & 65535;
                10'h0a4: mask=255;
                10'h0a5: mask=65535;
                10'h0a6: mask='1;
                default: case(ins[31:15])
                    17'h020: result=x+y;
                    17'h022: result=x-y;
                    17'h02b: result=x^y;
                    17'h02e: result=x<<y[4:0];
                    17'h030: result=$signed(x)>>>y[4:0];
                    17'h038: result=x*y;
                    17'h039: begin
                        full_product=$signed(x)*$signed(y);
                        result=full_product[63:32];
                    end
                    17'h03a: begin
                        full_product=x*y;
                        result=full_product[63:32];
                    end
                    17'h040: if (y==0) result='1; else if (x==32'h8000_0000 && y=='1) result=x; else result=$signed(x)/$signed(y);
                    17'h043: result=y==0 ? x : x%y;
                    default: $fatal(1,"unmodeled %h",ins);
                endcase
            endcase
            if (mask!=0) begin
                shadow[addr[16:2]]=(shadow[addr[16:2]] & ~(mask<<offset)) | ((z&mask)<<offset);
                rd=0;
            end
            if (dest!=rd || (rd!=0 && actual!=result))
                $fatal(1,"%h %h wrote r%0d=%h expected r%0d=%h A=%h B=%h",pc,ins,dest,actual,rd,result,x,y);
            if (rd!=0) regs[rd]=result;
            next_pc=pc+(jump ? {{14{ins[25]}},ins[25:10],2'b0} : 32'd4);
        end
    endtask

    bit [31:0] ra,wa;
    int nr=0,nw=0;
    bit reply;
    initial begin
        make_program();
        repeat (8) @(negedge aclk);
        aresetn=1;
        forever begin
            arready=nr==0 && $urandom_range(4)!=0;
            awready=nw==0 && !reply && $urandom_range(4)!=0;
            rvalid=nr>0 && $urandom_range(3)!=0;
            rlast=nr==1;
            rdata=ra>=BASE ? rom[(ra-BASE)>>2] : ram[ra[16:2]];
            wready=nw>0 && $urandom_range(3)!=0;
            bvalid=reply && $urandom_range(3)!=0;
            @(posedge aclk);
            if (dut.priv.exc || (dut.retire2 && !dut.retire1) || (dut.retire1 && !dut.retire0)) $fatal(1,"invalid retirement");
            if (dut.commit && !dut.late_wrong) begin
                if (dut.dual_access) begin
                    if (dut.dva[31:12]!=dut.address2[31:12]) cross_page++;
                    else if (dut.dva[11:6]!=dut.address2[11:6]) cross_line++;
                    else same_line++;
                end
                if (dut.mv1 && dut.m1.mem && dut.annul_memory &&
                    dut.m1.inst[31:22]==10'ha2 && (|dut.dva[1:0])) annul_ale++;
                if (dut.mstore) late_store++;
            end
            if (dut.late_valid) result_compare++;
            if (dut.rec_hit) recovered++;
            if (dut.xv1 && dut.x_address_pair && dut.x1.imm!=0 && dut.advance) paired_off++;
            if (dut.retire0 && (dut.ins0[31:15]==17'h039 || dut.ins0[31:15]==17'h03a)) mulh++;
            if (dut.retire0) check_retire(dut.pc0,dut.ins0,dut.w0.dest,dut.w0.value);
            if (dut.middle_jump) check_retire(dut.stream.jump.pc,dut.stream.jump.inst,0,0);
            if (dut.retire1) begin
                dual++;
                check_retire(dut.pc1,dut.ins1,dut.w1.dest,dut.w1.value);
            end
            if (dut.retire2) begin
                triple++;
                check_retire(dut.pc2,dut.ins2,dut.w2.dest,dut.w2.value);
            end
            if (dut.final_jump) check_retire(dut.stream.jump.pc,dut.stream.jump.inst,0,0);
            if (dut.group_end) check_retire(dut.stream.test.pc,dut.stream.test.inst,0,0);
            if (arvalid && arready) begin
                ra=araddr; nr=int'(arlen)+1; rid=arid; reads++;
            end
            if (rvalid && rready) begin nr--; ra+=4; end
            if (awvalid && awready) begin
                wa=awaddr; nw=int'(awlen)+1; bid=awid; writes++;
            end
            if (wvalid && wready) begin
                if (wid!=bid || wlast!=(nw==1)) $fatal(1,"AXI write framing");
                for (int i=0; i<4; i++)
                    if (wstrb[i]) ram[wa[16:2]][i*8+:8]=wdata[i*8+:8];
                nw--; wa+=4; reply=(nw==0);
            end
            if (bvalid && bready) reply=0;
            if (++cycles>2000000) $fatal(1,"timeout");
            @(negedge aclk);
        end
    end
endmodule
