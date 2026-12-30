`timescale 1ns/1ps
module stream_read_tb;
    logic clk=0,resetn=0,invalidate=0;
    logic d_req=0,d_line=0,d_write=0;
    logic [31:0] d_addr,d_wdata;
    logic [1:0] d_size;
    logic [3:0] d_strb;
    wire d_accept,d_valid,d_last,d_next;
    wire [31:0] d_data;
    wire m_req,m_line,m_write;
    wire [31:0] m_addr,m_wdata;
    wire [1:0] m_size;
    wire [3:0] m_strb;
    logic m_accept=0, m_valid=0, m_last=0, m_next=0;
    logic [31:0] m_data;
    stream_read dut(.*);
    always #5 clk=~clk;
    logic [31:0] mem[0:32767];
    integer start_at[0:3], first[0:3], words[0:3];
    integer rd=0,wr=0, n=0,wi=0,wl=0, this_cycle=0, peak=0, reqs=0;
    integer line_reads=0, hits=0;
    logic whole_word=0, masked_line=0, cancel_write=0;
    logic [31:0] region=0;
    logic response=0, accepted, valid, last, nxt, held=0;
    logic [31:0] data, haddr;
    logic [31:0] page;
    task automatic tick;
        begin
            #1;
            m_accept=m_req && $urandom_range(3)!=0;
            m_next=0; m_valid=0; m_last=0; m_data='x;
            if (n!=0 && this_cycle >= start_at[rd] && $urandom_range(3)!=0) begin
                m_data=mem[first[rd]];
                m_valid=1;
                m_last=(words[rd]==1);
                first[rd]=first[rd]+1;
                words[rd]=words[rd]-1;
                if (m_last) begin rd=(rd+1)%4; n=n-1; end
            end
            if (wl>0 && $urandom_range(2)!=0) begin
                m_next=1;
                for (integer i=0;i<4;i=i+1)
                    if (m_strb[i]) mem[wi][i*8+:8]=m_wdata[i*8+:8];
                wi=wi+1; wl=wl-1;
                if (wl==0) response=1;
            end else if (response && $urandom_range(2)!=0) begin
                m_valid=1; m_last=1; response=0;
            end
            if (cancel_write && m_next) invalidate=1;
            #1;
            if (held && (!m_req || m_addr!==haddr)) $fatal(1,"unstable proposal");
            haddr=m_addr; held=m_req && !m_accept;
            if (m_accept) begin
                if (m_write || !m_line) begin
                    if (n!=0 || wl>0 || response) $fatal(1,"bypass failed to drain");
                    if (m_addr!==d_addr || m_size!==d_size || d_line!==m_line)
                        $fatal(1,"bypass address");
                end else begin
                    if (m_addr[5:0]!=0 || m_size!=2) $fatal(1,"invalid line");
                    if (page!=32'hffffffff && m_addr[31:12]!=page[31:12])
                        $fatal(1,"cross-page prefetch %h on page %h",m_addr,page);
                    line_reads=line_reads+1;
                end
                if (m_write) begin
                    wi={17'b0,m_addr[16:2]}; wl=m_line ? 16 : 1;
                end else begin
                    first[wr]={17'b0,m_addr[16:2]};
                    words[wr]=m_line ? 16 : 1;
                    start_at[wr]=this_cycle+20+$urandom_range(35);
                    wr=(wr+1)%4; n=n+1;
                    if (n>3) $fatal(1,"too many outstanding reads");
                    if (n>peak) peak=n;
                end
            end
            accepted=d_accept;
            valid=d_valid; last=d_last; data=d_data; nxt=d_next;
            @(posedge clk); #1;
            if (cancel_write && nxt) begin invalidate=0; cancel_write=0; end
            this_cycle=this_cycle+1;
        end
    endtask
    task automatic request(input integer idx,input logic line,write_it);
        integer want, sent, seen, cycles;
        begin
            reqs=reqs+1;
            want=line ? 16 : 1; sent=0; seen=0;
            d_req=1; d_line=line; d_write=write_it;
            d_size=(line || whole_word) ? 2 : 0;
            d_addr=region + idx*4; d_strb=(line || whole_word) ? 15 : 1;
            d_wdata=$urandom;
            tick();
            while (!accepted) tick();
            d_req=0; cycles=0;
            while (seen < (write_it ? 1 : want)) begin
                tick(); cycles=cycles+1;
                if (nxt) begin
                    if (!write_it) $fatal(1,"read consumed data");
                    sent=sent+1; d_wdata=$urandom;
                    if (line && masked_line) d_strb=sent[0] ? 0 : 15;
                end
                if (valid) begin
                    if (!write_it && data!==mem[idx+seen])
                        $fatal(1,"stale or misrouted line at %h got=%h expected=%h word=%0d",idx,data,mem[idx+seen],seen);
                    seen=seen+1;
                    if (last!=(write_it || seen==want)) $fatal(1,"last");
                end
                if (cycles>600) $fatal(1,"stuck at request %0d",reqs);
            end
            if (write_it && sent!=want) $fatal(1,"write count");
            if (!write_it && line && cycles<=17) hits=hits+1;
        end
    endtask
    task automatic expect_line(input integer idx, input bit memory_required);
        integer pri;
        pri=line_reads;
        request(idx,1,0);
        if (line_reads!=pri+int'(memory_required))
            $fatal(1,"unexpected backing reads at %h: old=%d new=%d",idx,pri,line_reads);
    endtask
    task automatic mirror_checks;
        // Finish the initial tag scrub, then collect an incomplete line.
        repeat(1100) tick();
        whole_word=1;
        for (int j=1; j<16; j++) request(128+j,0,1);
        expect_line(128,1);
        request(128,0,1);
        expect_line(128,0);
        // A narrow write must discard the corresponding copy.
        whole_word=0;
        request(128,0,1);
        expect_line(128,1);
        whole_word=1;
        for (int j=0; j<16; j++) request(128+j,0,0);
        expect_line(128,0);
        // A complete writeback must discard any prior replica.
        request(128,1,1);
        expect_line(128,1);
        // Writeback also drops a line if only some beats have WSTRB.
        for (int j=0; j<16; j++) request(128+j,0,0);
        expect_line(128,0);
        masked_line=1;
        request(128,1,1);
        masked_line=0;
        expect_line(128,1);
        // Interleaved copy from a source separated by one cache capacity.
        // Reads must reach RAM and leave the partially written line intact.
        for (int j=0; j<16; j++) begin
            request(432+j,0,1);
            request(16384+432+j,0,0);
        end
        expect_line(432,0);
        expect_line(16384+432,1);
        // But a colliding write still clears the earlier set.
        request(16384+432,0,1);
        expect_line(432,1);
        // Conflicting tags cannot combine disjoint partial writes.
        for (int j=0; j<16; j++) request((j[0] ? 16384 : 0)+208+j,0,1);
        expect_line(208,1);
        expect_line(16384+208,1);
        // A maintenance command coinciding with the final write must
        // suppress hits both during and after the metadata scrub.
        for (int j=0; j<15; j++) request(288+j,0,1);
        cancel_write=1;
        request(288+15,0,1);
        expect_line(288,1);
        repeat(1100) tick();
        expect_line(288,1);
        // The RAM aliases have independent tags, while MMIO is excluded.
        region=32'h1c00_0000;
        for (int j=0; j<16; j++) request(384+j,0,1);
        expect_line(384,0);
        region=32'h1fe0_0000;
        for (int j=0; j<16; j++) request(384+j,0,1);
        expect_line(384,1);
        region=32'h1c00_0000;
        expect_line(384,1);
        for (int j=0; j<16; j++) request(384+j,0,1);
        expect_line(384,0);
        // Memory contents may change while data caches are invalidated.
        invalidate=1; tick(); invalidate=0;
        mem[384]=$urandom;
        expect_line(384,1);
        repeat(1100) tick();
        expect_line(384,1);
        for (int j=0; j<16; j++) request(384+j,0,0);
        expect_line(384,0);
        resetn=0; tick(); resetn=1;
        mem[384]=$urandom;
        expect_line(384,1);
        repeat(1100) tick();
        expect_line(384,1);
        whole_word=0;
        region=0;
    endtask
    integer idx, oldhits;
    initial begin
        for (integer i=0;i<32768;i=i+1) mem[i]=$urandom;
        repeat(3) tick();
        resetn=1;
        page=0;
        // No prefetch on a cold line or just one observed stride. The
        // third consecutive demand should launch exactly one ahead.
        request(0,1,0);
        request(16,1,0);
        repeat(120) tick();
        if (line_reads!=2 || hits!=0) $fatal(1,"premature prefetch");
        request(32,1,0);
        repeat(120) tick();
        if (line_reads!=4) $fatal(1,"expected one line of lookahead");
        request(48,1,0);
        if (hits!=1) $fatal(1,"sequential prefetch was not consumed");
        // Both narrow and full-line writes must invalidate prefetched data.
        request(64,0,1);
        request(64,1,0);
        request(80,1,1);
        request(80,1,0);
        request(96,0,0);

        // Invalidate a real outstanding read, then mutate backing memory.
        request(128,1,0);
        request(144,1,0);
        request(160,1,0);
        if (n==0) $fatal(1,"expected outstanding lookahead");
        invalidate=1; tick(); invalidate=0;
        repeat(200) tick();
        mem[176]=$urandom;
        request(176,1,0);

        // Alternating streams should each provide one independent hit.
        request(256,1,0); request(512,1,0);
        request(272,1,0); request(528,1,0);
        request(288,1,0); request(544,1,0);
        repeat(180) tick();
        oldhits=hits;
        request(304,1,0); request(560,1,0);
        if (hits!=oldhits+2) $fatal(1,"alternating streams not recognized");

        // Train right up to a page boundary. tick checks every AXI address.
        request(976,1,0);
        request(992,1,0);
        request(1008,1,0);
        repeat(100) tick();
        page='1;
        mirror_checks();
        for (integer i=0;i<900;i=i+1) begin
            idx=$urandom_range(2047)*16;
            if (i%9==0) begin invalidate=1; tick(); invalidate=0; end
            request(idx,1,0);
            if (i%5==0) request(idx,1,1);
            if (i%7==0) request(idx,0,1);
            if (i%3==0) request(idx,0,0);
            if (idx<32704) begin
                request(idx+16,1,0);
                request(idx+32,1,0);
                request(idx+48,1,0);
            end
        end
        if (peak<2) $fatal(1,"insufficient parallelism");
        $display("stream_read PASS %0d requests, %0d AXI line reads, %0d buffered hits, peak %0d",reqs,line_reads,hits,peak);
        $finish;
    end
    initial #10000000 $fatal(1,"runaway");
endmodule
