// Burst restart, speculative fills and instruction-cache barriers.
module icache_tb;
    bit clk, resetn, access, cached, idirect, prefetch_ok, background_ok;
    bit i_accept, i_valid, i_last, block_address;
    logic [31:0] addr, i_data;
    logic [2:0] cmd;
    wire busy, filling, draining, i_req, i_line;
    wire [127:0] data;
    wire [31:0] i_addr;
    icache dut(.*);

    int beats, reads;
    logic [31:0] ptr, epoch;
    task automatic tick;
        #1;
        i_accept=0;
        i_valid=0;
        i_last=0;
        if (beats>0) begin
            if (i_req) $fatal(1,"overlapping bursts");
            i_valid=1;
            i_data=ptr^epoch;
            i_last=beats==1;
            ptr=ptr+4;
            beats--;
        end else if (i_req && !block_address) begin
            if (i_line && i_addr[5:0]!=0) $fatal(1,"unaligned fill");
            if (i_line && (i_addr[31:16]==16'h1fe0 || i_addr[31:16]==16'h1faf))
                $fatal(1,"speculative IO read");
            i_accept=1;
            ptr=i_addr;
            beats=i_line ? 16 : 1;
            reads++;
        end
        #1 clk=1;
        #1 clk=0;
        #1;
    endtask
    task automatic read_word(input logic [31:0] pc, input bit cacheable);
        if (busy) $fatal(1,"overlapping demand");
        addr=pc;
        cached=cacheable;
        access=1;
        tick();
        access=0;
        while (busy) tick();
        if (data[pc[3:2]*32+:32] !== (pc^epoch)) $fatal(1,"wrong word at %x",pc);
    endtask
    task automatic pause_walk;
        prefetch_ok=0;
        while (draining || filling) tick();
        repeat(6) begin
            if (i_req) $fatal(1,"request after drain");
            tick();
        end
    endtask
    task automatic check_request(input logic [31:0] expected);
        block_address=1;
        while (!i_req) tick();
        repeat(4) begin
            if (!i_req || !i_line || i_addr!=expected)
                $fatal(1,"wanted stable request %x got %x",expected,i_addr);
            tick();
        end
        block_address=0;
        tick();
    endtask

    int mark;
    initial begin
        cmd=0;
        epoch=32'h52a50000;
        repeat(2) tick();
        resetn=1;
        prefetch_ok=1;
        read_word(32'h1c000fc0,1);
        if (beats==0) $fatal(1,"waited for entire burst");
        read_word(32'h1c000fd8,1);
        repeat(40) tick();
        if (reads!=1) $fatal(1,"page boundary or throttle violated");
        background_ok=1;
        check_request(32'h1c000000);
        read_word(32'h1c000fc4,1);
        if (busy || beats==0) $fatal(1,"blocked hit under fill");
        read_word(32'h1c000008,1);
        if (reads!=2) $fatal(1,"duplicate line read");
        pause_walk();

        // Direct mappings can walk a wider region using the same MAT.
        idirect=1;
        prefetch_ok=1;
        read_word(32'h1c004fc8,1);
        check_request(32'h1c005000);
        read_word(32'h1c008c00,1);
        pause_walk();
        access=1;
        cmd=4;
        tick();
        access=0;
        cmd=0;
        epoch=32'h395a0000;
        read_word(32'h1c000fc0,1);
        pause_walk();

        prefetch_ok=1;
        mark=reads;
        read_word(32'h1faf0040,0);
        read_word(32'h1fe001e4,0);
        repeat(30) tick();
        if (reads!=mark+2) $fatal(1,"uncached access count");
        repeat(160) begin
            idirect=$urandom_range(1)!=0;
            read_word(32'h1c000000+($urandom_range(9)<<13)+($urandom_range(15)<<2),1);
            repeat($urandom_range(28)) tick();
        end
        pause_walk();
        $display("icache PASS (%0d reads)",reads);
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
