`timescale 1ns/1ps
// Serial test of the complete data-cache and read-buffer path.
// The backing port randomly stalls addresses, response beats and writes.
module memory_tb;
    logic clk=0, resetn=0, access=0, cached, wr;
    logic [31:0] addr,wdata;
    logic recent_store=0;
    logic [31:0] recent_data=0;
    logic [1:0] size;
    logic [3:0] strb;
    logic [2:0] cmd;
    wire busy;
    logic dual=0;
    logic [31:0] addr2=0;
    wire [31:0] rdata,rdata2;
    wire d_req,d_line,d_write,d_accept,d_valid,d_last,d_next;
    wire [31:0] d_addr,d_wdata,d_data;
    wire [1:0] d_size;
    wire [3:0] d_strb;
    wire m_req,m_line,m_write;
    wire [31:0] m_addr,m_wdata;
    wire [1:0] m_size;
    wire [3:0] m_strb;
    logic m_accept=0,m_valid=0,m_last=0,m_next=0;
    logic [31:0] m_data;
    dcache dut(.*);
    logic invalidate;
    always @(posedge clk) invalidate <= resetn && access && !busy && (|cmd);
    stream_read observer(.*);
    always #5 clk=~clk;

    logic [31:0] memory[0:65535], reference[0:65535];
    integer ptr, count=0, misses=0, stores=0, requests=0;
    logic writing, reply=0;
    logic [15:0] last_write_mask;
    logic [31:0] last_write_address;
    integer wait_cycles;
    task automatic tick;
        begin
            #1;
            m_accept=0; m_valid=0; m_last=0; m_next=0;
            if (reply) begin
                if ($urandom_range(2)!=0) begin
                    m_valid=1; m_last=1; reply=0;
                end
            end else if (count>0) begin
                if ($urandom_range(3)!=0) begin
                    if (writing) begin
                        m_next=1;
                        if (m_line) begin
                            if (m_strb!==4'hf && m_strb!==4'h0)
                                $fatal(1,"word strobe %h at %h",m_strb,ptr*4);
                            last_write_mask[ptr[3:0]]=m_strb[0];
                            if (m_strb[0] && m_wdata!==reference[ptr])
                                $fatal(1,"bad writeback at %h expected %h got %h",
                                       ptr*4,reference[ptr],m_wdata);
                        end
                        for (integer i=0;i<4;i=i+1) if (m_strb[i])
                            memory[ptr][i*8+:8]=m_wdata[i*8+:8];
                        reply=(count==1);
                    end else begin
                        m_valid=1;
                        m_last=(count==1);
                        m_data=memory[ptr];
                    end
                    count=count-1; ptr=ptr+1;
                end
            end else if (m_req && $urandom_range(2)!=0) begin
                m_accept=1;
                if (m_line && (m_addr[5:0]!=0 || m_size!=2)) $fatal(1,"line alignment");
                ptr={16'b0,m_addr[17:2]}; count=m_line ? 16 : 1;
                writing=m_write;
                if (writing && m_line) begin
                    last_write_mask=0;
                    last_write_address=m_addr;
                end
                if (writing) stores=stores+1;
                else misses=misses+1;
            end
            @(posedge clk); #1;
        end
    endtask

    task automatic issue(input logic [31:0] pa, input logic is_cached,
                         input logic [3:0] lanes, input logic [31:0] value,
                         input logic [2:0] op);
        begin
            if (busy !== 0) $fatal(1,"access while busy");
            addr=pa; cached=is_cached; wr=|lanes; strb=lanes; size=2;
            wdata=value; cmd=op; access=1;
            tick();
            access=0;
            wait_cycles=0;
            while (busy) begin
                tick();
                wait_cycles=wait_cycles+1;
            end
            if (op==0) begin
                requests=requests+1;
                if (lanes!=0) begin
                    for (integer i=0;i<4;i=i+1) if (lanes[i])
                        reference[pa[17:2]][8*i+:8]=value[8*i+:8];
                end else if (rdata!==reference[pa[17:2]]) begin
                    $fatal(1,"load %h expected %h got %h after %d requests",
                           pa,reference[pa[17:2]],rdata,requests);
                end
            end
        end
    endtask
    task automatic read_span(input logic [31:0] pa,pb,input logic [1:0] width);
        logic [15:0] ia,ib;
        begin
            if (busy !== 0) $fatal(1,"pair while busy");
            ia=pa[17:2]; ib=pb[17:2];
            addr=pa; addr2=pb; cached=1; dual=1;
            wr=0; cmd=0; access=1; size=width; strb=0;
            tick();
            dual=0; addr2=~pb; access=0;
            wait_cycles=0;
            while (busy) begin
                addr=$urandom; addr2=$urandom; cmd=1; access=1; wr=1;
                strb=15; wdata=$urandom; cached=0;
                tick();
                wait_cycles=wait_cycles+1;
                if (wait_cycles>1000) $fatal(1,"pair stalled at %h/%h",pa,pb);
            end
            access=0;
            if (busy !== 0 || rdata!==reference[ia] || rdata2!==reference[ib])
                $fatal(1,"pair %h/%h expected %h/%h got %h/%h",
                       pa,pb,reference[ia],reference[ib],rdata,rdata2);
            requests=requests+2;
        end
    endtask
    task automatic read_pair(input logic [31:0] pa, input logic [3:0] other);
        read_span(pa,{pa[31:6],other,2'b0},2);
    endtask
    task automatic load(input logic [31:0] pa);
        issue(pa,1,0,0,0);
    endtask
    localparam logic [31:0] A=32'h1900, B=32'h1940, C=32'h1a80;
    initial begin
        for (integer i=0;i<65536;i=i+1) begin
            memory[i]=$urandom;
            reference[i]=memory[i];
        end
        repeat(3) tick();
        resetn=1;
        repeat(1100) tick();
        // Collect three complete lines, leaving the L1 tags invalid.
        for (int j=0;j<16;j++) begin
            issue(A+j*4,0,15,$urandom,0);
            issue(B+j*4,0,15,$urandom,0);
            issue(C+j*4,0,15,$urandom,0);
        end
        // Stores to a sparse L1 line make parts of the replica stale.
        // Both demand fill and byte merge must keep the newer dirty words.
        issue(A+4,1,15,$urandom,0);
        issue(A+32,1,15,$urandom,0);
        read_pair(A+36,8);
        issue(B+4,1,15,$urandom,0);
        issue(B+56,1,4'hc,$urandom,0);
        for (int j=0;j<16;j++) begin
            load(A+j*4);
            load(B+j*4);
        end
        if (misses!=0) $fatal(1,"unexpected backing read on replica hit");

        // Evict a dirty line without an explicit maintenance command.
        // A stale replica must not survive the writeback request.
        for (int j=1;j<9;j++) issue(A+j*32'h4000,1,15,$urandom,0);
        load(A+4);
        load(A+32);
        if (misses!=1) $fatal(1,"stale replica survived dirty replacement");

        // SYNC_ALL clears replicas, even for an untouched clean line.
        issue(0,1,0,0,4);
        memory[C>>2]=$urandom;
        reference[C>>2]=memory[C>>2];
        load(C);
        if (misses!=2) $fatal(1,"stale replica survived synchronization");
        issue(B,1,0,0,3);
        load(B+4);
        read_pair(B+56,1);
        if (misses!=3) $fatal(1,"stale replica survived CACOP");
        // Two sparse lines with independently matching replica data.
        repeat (1100) tick();
        for (int j=0;j<16;j++) begin
            issue(32'h2100+j*4,0,15,$urandom,0);
            issue(32'h2140+j*4,0,15,$urandom,0);
        end
        issue(32'h2110,1,15,$urandom,0);
        issue(32'h2150,1,15,$urandom,0);
        read_span(32'h2100,32'h2140,2);
        read_span(32'h2150,32'h2110,2);
        if (wait_cycles!=0 || misses!=3) $fatal(1,"dual mirror replay");
        read_span(32'h6500,32'h2500,2);
        read_span(32'h2500,32'h6500,2);
        if (wait_cycles!=0 || misses!=5) $fatal(1,"dual external replay");
        issue(0,1,0,0,4);
        for (integer i=0;i<65536;i=i+1)
            if (memory[i]!==reference[i]) $fatal(1,"memory mismatch at %h",i*4);
        $display("memory PASS (%0d requests, %0d reads, %0d writes)",requests,misses,stores);
        $finish;
    end
    initial #1000000 $fatal(1,"timeout");
endmodule
