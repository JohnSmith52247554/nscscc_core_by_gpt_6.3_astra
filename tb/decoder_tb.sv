// Vectors use r4 as rd, r5 as rj, and r6 as rk unless the format dictates otherwise.
module decoder_tb;
    logic [31:0] inst, imm;
    logic [4:0] ra, rb, dest;
    logic [3:0] alu;
    logic [2:0] mdop;
    logic use_pc, use_imm, mem, store, branch, system_op, privileged_op, illegal, md;
    decoder dut (.*);
    localparam [8:0] PC=1, IMM=2, MEM=4, ST=8, BR=16, SYS=32, PRIV=64, BAD=128, MD=256;
    wire [8:0] flags = {md, illegal, privileged_op, system_op, branch, store, mem, use_imm, use_pc};
    int count;
    task automatic check(input logic [31:0] word, input logic [4:0] a, b, d,
                         input logic [8:0] f, input logic [31:0] offset,
                         input logic [3:0] op);
        inst = word;
        #1;
        if ({ra, rb, dest, flags, imm, (md ? {1'b0, mdop} : alu)} !== {a, b, d, f, offset, op})
            $fatal(1, "decode %x: ra=%d rb=%d dest=%d flags=%x imm=%x alu=%d mdop=%d",
                   inst, ra, rb, dest, flags, imm, alu, mdop);
        count++;
    endtask
    initial begin
        check('h001018a4,5,6,4,0,0,0);
        check('h001118a4,5,6,4,0,0,1);
        check('h001218a4,5,6,4,0,0,2);
        check('h001298a4,5,6,4,0,0,3);
        check('h001418a4,5,6,4,0,0,4);
        check('h001498a4,5,6,4,0,0,5);
        check('h001518a4,5,6,4,0,0,6);
        check('h001598a4,5,6,4,0,0,7);
        check('h001718a4,5,6,4,0,0,8);
        check('h001798a4,5,6,4,0,0,9);
        check('h001818a4,5,6,4,0,0,10);

        check('h001c18a4,5,6,4,MD,0,0);
        check('h001c98a4,5,6,4,MD,0,1);
        check('h001d18a4,5,6,4,MD,0,2);
        check('h002018a4,5,6,4,MD,0,4);
        check('h002098a4,5,6,4,MD,0,5);
        check('h002118a4,5,6,4,MD,0,6);
        check('h002198a4,5,6,4,MD,0,7);

        check('h004098a4,5,0,4,IMM,6,8);
        check('h004498a4,5,0,4,IMM,6,9);
        check('h004898a4,5,0,4,IMM,6,10);
        check('h02bffca4,5,0,4,IMM,-1,0);
        check('h023ffca4,5,0,4,IMM,-1,2);
        check('h027ffca4,5,0,4,IMM,-1,3);
        check('h037ffca4,5,0,4,IMM,4095,5);
        check('h03bffca4,5,0,4,IMM,4095,6);
        check('h03fffca4,5,0,4,IMM,4095,7);
        check('h1c000024,0,0,4,IMM|PC,4096,0);
        check('h15ffffe4,0,0,4,IMM,-4096,0);

        check('h283ffca4,5,0,4,IMM|MEM,-1,0);
        check('h287ffca4,5,0,4,IMM|MEM,-1,0);
        check('h28bffca4,5,0,4,IMM|MEM,-1,0);
        check('h2a3ffca4,5,0,4,IMM|MEM,-1,0);
        check('h2a7ffca4,5,0,4,IMM|MEM,-1,0);
        check('h293ffca4,5,4,0,IMM|MEM|ST,-1,0);
        check('h297ffca4,5,4,0,IMM|MEM|ST,-1,0);
        check('h29bffca4,5,4,0,IMM|MEM|ST,-1,0);
        check('h20fff8a4,5,0,4,IMM|MEM|SYS,-8,0);
        check('h21fff8a4,5,4,4,IMM|MEM|SYS|ST,-8,0);

        for (int i=0; i<6; i++) check('h5bfffca4+(i<<26),5,4,0,BR,-4,0);
        check('h4ffffca4,5,0,4,BR,-4,0);
        check('h53fffffe,0,0,0,BR,-'h40004,0);
        check('h54000801,0,0,1,BR,'h40008,0);

        check('h04060404,0,0,4,SYS|PRIV,0,0);  // csrrd
        check('h04060424,0,4,4,SYS|PRIV,0,0);  // csrwr
        check('h040604a4,5,4,4,SYS|PRIV,0,0);  // csrxchg
        check('h00006ca4,5,0,4,SYS,0,0);       // cpucfg
        check('h00006004,0,0,4,SYS,0,0);       // rdcntvl
        check('h00006404,0,0,4,SYS,0,0);       // rdcntvh
        check('h00006080,0,0,4,SYS,0,0);       // rdcntid
        check('h002a0035,0,0,0,SYS,0,0);
        check('h002b0003,0,0,0,SYS,0,0);
        check('h06488000,0,0,0,SYS|PRIV,0,0);
        check('h38720000,0,0,0,SYS,0,0);
        check('h38728000,0,0,0,SYS,0,0);
        check('h2aff80a0,5,0,0,SYS|IMM,-32,0);      // preld
        check('h063f80b0,5,0,0,SYS|IMM,-32,0);      // cacop hit
        check('h063f80a1,5,0,0,SYS|IMM|PRIV,-32,0); // cacop index
        for (int i=0; i<5; i++) check('h06482800+(i<<10),0,0,0,SYS|PRIV,0,0);
        for (int i=0; i<7; i++) check('h064998a0+i,5,6,0,SYS|PRIV,0,0);
        check('h064998a7,0,0,0,SYS|BAD,0,0);   // reserved invtlb op
        check('h06483801,0,0,0,SYS|BAD,0,0);   // not ertn
        check('h00000000,0,0,0,SYS|BAD,0,0);
        check('hffffffff,0,0,0,SYS|BAD,0,0);
        $display("Decoder PASS (%0d vectors)", count);
        $finish;
    end
endmodule
