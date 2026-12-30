// Run with script/unit.sh privileged
module privileged_tb #(parameter bit SERIALIZED=0);
    bit clk, resetn, store, commit, exc;
    bit [7:0] intrpt;
    bit [5:0] ecode;
    bit [8:0] esubcode;
    bit [31:0] iva, dva, inst, rj, rd, epc, badv;
    wire [31:0] ipa, dpa, csr_result, trap_pc;
    wire [6:0] ifault, dfault;
    bit ivalid = 1, dvalid = 1;
    wire iwait, dwait;
    wire icached, dcached, irq, user_mode, llbit;

    wire idirect,ddirect;
    wire [7:0] page_map, cache_map, low_map;
    privileged #(.SERIALIZED(SERIALIZED), .PIPE_TLB_WRITE(SERIALIZED)) dut(.*);
    task automatic tick;
        #2 clk = 1;
        #2 clk = 0;
        #1;
    endtask
    task automatic execute(input logic [31:0] opcode);
        inst = opcode;
        if (SERIALIZED) tick();
        commit = 1;
        tick();
        commit = 0;
    endtask
    task automatic write(input logic [13:0] addr, input logic [31:0] data);
        rd = data;
        execute({8'h04,addr,5'd1,5'd2});
    endtask
    task automatic check(input logic [13:0] addr, input logic [31:0] expected);
        inst = {8'h04,addr,5'd0,5'd2};
        if (SERIALIZED) tick();
        #1;
        if (csr_result !== expected)
            $fatal(1,"CSR %h reads %h, expected %h", addr, csr_result, expected);
    endtask
    task automatic settle;
        #1;
        repeat (3) if (iwait || dwait) tick();
        if (iwait || dwait) $fatal(1, "translation took more than three cycles");
    endtask
    initial begin
        tick();
        resetn = 1;
        check(0, 8);
        iva = 'ha000_0020;
        dva = 'h8200_0001;
        write('h180, 'ha000_0011);
        write('h181, 'h8000_0001);
        write('h0, 'h10);
        if (iwait || dwait || ipa != 'h20 || !icached || |ifault || dpa != 'h0200_0001 || dcached || |dfault)
            $fatal(1,"DMW");
        write('h0, 'h13);
        settle();
        if (!user_mode || ifault != 'h7f || dfault != 'h7f)
            $fatal(1,"kernel DMW must not match PLV3");
        // Exercise PLV3 using a high virtual address, as in ChipLab n72.
        write('h180, 'ha000_0019);
        write('h181, 'h8000_0009);
        if (iwait || dwait || ipa != 'h20 || !icached || |ifault || dpa != 'h0200_0001 || dcached || |dfault)
            $fatal(1,"PLV3 DMW");
        iva = 'ha000_0022;
        #1;
        if (ifault != 'h48) $fatal(1,"ADEF");
        write('h0, 'h10);
        write('h19, 'h0123_4fff);
        write('h1a, 'h1234_5fff);
        write('h88, 'h1c00_107f);
        write('hc, 'ha020_0080);
        write('h18, 'h12);
        write('h10, 'h0c00_0000);
        write('h0, 'h17);
        iva = 'h0012_3000;
        dva = 'h0012_4456;
        #1;
        if (!iwait || !dwait) $fatal(1, "TLB request did not stall");
        tick();
        if (!iwait || !dwait) $fatal(1, "TLB match stage");
        tick();
        if (!iwait || !dwait) $fatal(1, "TLB selection stage");
        tick();
        if (iwait || dwait) $fatal(1, "TLB result not ready");
        if (ifault != 'h7f || dfault != 'h7f || !user_mode) $fatal(1,"TLB miss");
        exc = 1;
        epc = iva;
        badv = iva;
        ecode = 63;
        #1;
        if (trap_pc != 'h1c00_1040) $fatal(1,"refill vector");
        tick();
        exc = 0;
        check('h0, 8);
        check('h1, 7);
        check('h11,'h0012_2000);
        check('h1b,'h0123_4000);
        if (trap_pc != epc) $fatal(1,"ERA");
        write('h12, 'h0008_001f);
        write('h13, 'h0009_001d);
        execute('h06483400); // paired mapping written by TLBFILL
        write('h10, 'h0c00_0001);
        write('h11, 'h0012_4000);
        write('h12, 'h000a_0013);
        write('h13, 0);
        execute('h06483000);
        execute('h06483800);
        check(0, 'h17);
        settle();
        if (|ifault || ipa != 'h0090_0000 || !icached) $fatal(1,"odd page");
        if (dfault != 'h47) $fatal(1,"PPI");
        dvalid = 0;
        ivalid = 0;
        repeat (4) begin
            tick();
            if (iwait || dwait || ipa != 'h0090_0000 || dfault != 'h47)
                $fatal(1,"result not held");
        end
        dva = 'h0012_2000;
        repeat (4) begin
            tick();
            if (!dwait || iwait) $fatal(1,"disabled lookup");
        end
        ivalid = 1;
        dvalid = 1;
        tick();
        // Overwrite the D-side request while still in flight.

        iva = 'h0012_5000;
        dva = 'h0012_5004;
        #1;
        settle();
        if (ifault != 'h43 || dfault != 'h41) $fatal(1,"PIF/PIL");
        store = 1;
        #1;
        settle();
        if (dfault != 'h42) $fatal(1,"PIS");
        store = 0;
        iva = 'h0012_3000;
        dva = 'h0012_2456;
        #1;
        settle();
        if (|dfault || dpa != 'h0080_0456 || !dcached) $fatal(1,"even page");
        dva = 'h0012_3456;
        store = 1;
        #1;
        settle();
        if (dfault != 'h44) $fatal(1,"PME");
        exc = 1;
        epc = iva;
        badv = dva;
        ecode = 4;
        #1;
        if (trap_pc != 'ha020_0080) $fatal(1,"trap vector");
        tick();
        exc = 0;
        check(0, 'h10);
        check('h7, dva);
        check('h5, 'h0004_0000);
        write('h18, 'h123);
        execute('h06482800);
        check('h10, 'h8c00_0001);
        write('h18, 'h12);
        execute('h06482800);
        check('h10, 'h0c00_0000);
        rj = 'h12;
        rd = dva;
        execute('h06498005); // invalidate this pair in current ASID
        execute('h06482c00);
        check('h10, 'h8000_0000);
        check('h12, 0);
        write('h10, 'h1500_001f);
        write('h11, 'h00c0_0000);
        write('h12, 'h0020_0053);
        write('h13, 'h0040_0053);
        execute('h06483000);
        iva = 'h00c1_2340;
        dva = 'h00f0_0400;
        // Start both translations during the TLBWR redirect. CHECK must
        // finish in the normal three clocks even when the old row missed.
        settle();
        if (|ifault || |dfault || ipa != 'h0201_2340 || dpa != 'h0410_0400)
            $fatal(1,"TLBWR refill forwarding");
        write('h18, 'h3ff);
        settle();
        if (|ifault || |dfault || ipa != 'h0201_2340 || dpa != 'h0410_0400)
            $fatal(1,"global 2 MiB pair");
        // Replace the huge hit with a 4 KiB pair. Both addresses used to
        // select the even leaf. The D lookup now needs the odd leaf.
        write('h10, 'h0c00_001f);
        write('h11, 'h00c1_2000);
        write('h12, 'h0008_0053);
        write('h13, 'h0009_0053);
        dva = 'h00c1_3456;
        execute('h06483000);
        settle();
        if (|ifault || |dfault || ipa != 'h0080_0340 || dpa != 'h0090_0456)
            $fatal(1,"TLBWR page size forwarding");
        write('h10, 'h8c00_001f);
        execute('h06483000);
        settle();
        if (ifault != 'h7f || dfault != 'h7f)
            $fatal(1,"TLBWR disabled row forwarding");
        write('h10, 'h0c00_001f);
        execute('h06483000);
        settle();
        if (|ifault || |dfault || ipa != 'h0080_0340 || dpa != 'h0090_0456)
            $fatal(1,"TLBWR enabled row forwarding");
        execute('h06498000);
        settle();
        if (ifault != 'h7f || dfault != 'h7f) $fatal(1,"stale TLB after INVTLB");
        write('h0, 8);
        if (iwait || dwait || ipa != iva || dpa != dva) $fatal(1,"DA");
        write('h4, 'hffff_ffff);
        check('h4,'h1bff);
        write('h41, 5);
        repeat (6) tick();
        check('h5, 'h0004_0800);
        if (irq) $fatal(1,"masked IRQ");
        write('h0, 12);
        if (!irq) $fatal(1,"timer IRQ");
        write('h44, 1);
        if (irq) $fatal(1,"timer clear");
        intrpt = 2;
        check('h5, 'h0004_0008);
        if (!irq) $fatal(1,"external IRQ");
        intrpt = 0;
        write('h5, 3);
        rj = 2;
        rd = 0;
        execute({8'h04,14'h5,5'd4,5'd2});
        check('h5, 'h0004_0001);
        execute('h20000000);
        check('h60, 1);
        write('h60, 4);
        execute('h06483800);
        check('h60, 1);
        execute('h21000000);
        check('h60, 0);
        $display("privileged_tb passed");
        $finish;
    end
endmodule
