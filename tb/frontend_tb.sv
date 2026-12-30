// Fetch, translation stall, I-cache refill and issue-FIFO boundary checks.
module frontend_tb;
    localparam logic [31:0] START = 32'h1c00_0000;
    bit clk,resetn,redirect,fence_i,iwait,update,taken,d_busy,m_accept,m_line;
    logic [31:0] redirect_pc, packet_pc, branch_pc, branch_inst, branch_target;
    logic [1:0] pop;
    logic [2:0] icmd;
    logic [31:0] iop_addr;
    wire [31:0] iva,ipa;
    wire [6:0] ifault;
    wire idirect = 1;
    wire icached, i_busy;
    wire valid0,valid1,valid2;
    wire [31:0] pc0,pc1,inst0,inst1,pkt0,pkt1,next0,next1,pc2,inst2,pkt2,next2;
    wire [6:0] fault0,fault1,fault2;
    wire i_req,i_line;
    wire [31:0] i_addr;
    logic i_accept,i_valid,i_last;
    logic [31:0] i_data;
    frontend dut(.*);

    // Bit 16 selects uncached execution. One word represents a fetch fault.
    assign ipa=iva;
    assign icached=!iva[16];
    assign ifault=(iva==START+32'h20) ? 7'h7f : 0;
    int beats,reads,checked;
    logic [31:0] ptr,expected,epoch;
    bit train;
    task automatic consume(input logic [31:0] pc, word, npc, input logic [6:0] fault);
        if (pc!=expected) $fatal(1,"wanted PC %x, got %x",expected,pc);
        if (pc==START+32'h20) begin
            if (fault!=7'h7f) $fatal(1,"lost instruction fault");
        end else if (fault!=0 || word!==(pc^epoch))
            $fatal(1,"PC %x got word %x fault %h",pc,word,fault);
        expected=train && pc==branch_pc ? branch_target : pc+4;
        if (npc!=expected) $fatal(1,"next PC %x, expected %x",npc,expected);
        checked++;
    endtask
    task automatic tick(input integer slots);
        pop=0;
        i_accept=0; i_valid=0; i_last=0;
        #1;
        if (beats>0 && $urandom_range(3)!=0) begin
            i_valid=1;
            i_data=ptr^epoch;
            ptr=ptr+4;
            i_last=beats==1;
            beats--;
        end else if (i_req && $urandom_range(3)!=0) begin
            if (beats!=0) $fatal(1,"overlapping fetch");
            if (i_line && i_addr[5:0]!=0) $fatal(1,"unaligned line");
            if (i_line==i_addr[16]) $fatal(1,"wrong cacheability");
            i_accept=1;
            beats=i_line ? 16 : 1;
            ptr=i_addr;
            reads++;
        end
        if (!resetn) expected=START;
        else if (redirect) expected=redirect_pc;
        else if (slots>0 && valid0) begin
            consume(pc0,inst0,next0,fault0);
            pop=1;
            if (slots>=2 && valid1) begin
                consume(pc1,inst1,next1,fault1);
                pop=2;
                if (slots>=3 && valid2) begin
                    consume(pc2,inst2,next2,fault2);
                    pop=3;
                end
            end
        end
        #1 clk=1;
        #1 clk=0;
        #1;
    endtask
    task automatic jump(input logic [31:0] dest);
        redirect_pc=dest;
        redirect=1;
        tick(0);
        redirect=0;
    endtask
    int target, before_reads;
    task automatic drain(input integer count);
        target=checked+count;
        while (checked<target) begin
            iwait=$urandom_range(5)==0;
            tick($urandom_range(3));
        end
        iwait=0;
    endtask
    initial begin
        icmd=0;
        epoch=32'ha5a50000;
        repeat(3) tick(0);
        resetn=1;
        while (beats==0) tick(0);
        jump(START+12); // Redirect while the old miss drains.
        drain(80);
        jump(START+32'h10008);
        drain(15);
        jump(START+12);
        drain(8);
        before_reads=reads;
        drain(20);
        if (reads!=before_reads) $fatal(1,"hot code refilled");
        // Train a taken branch in slot 2. Its target starts in slot 3.
        branch_pc=START+32'h408;
        branch_inst=32'h50000000;
        branch_target=START+32'h68c;
        packet_pc=START+32'h400;
        train=1; taken=1; update=1;
        jump(packet_pc);
        update=0;
        drain(15);
        // A serializing instruction invalidates I and blocks new refills.
        fence_i=1;
        while (i_busy) tick(0);
        icmd=4;
        jump(START+12);
        icmd=0;
        epoch=32'h55aa0000;
        repeat(10) begin
            tick(3);
            if (i_req || valid0) $fatal(1,"fetch escaped instruction barrier");
        end
        fence_i=0;
        drain(40);
        $display("frontend PASS (%0d instructions, %0d reads)",checked,reads);
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
