`timescale 1ns/1ps
module dcache_tb;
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
    wire d_req, d_line, d_write;
    wire [31:0] d_addr, d_wdata;
    wire [1:0] d_size;
    wire [3:0] d_strb;
    logic d_accept=0, d_valid=0, d_last=0, d_next=0;
    logic [31:0] d_data;
    dcache dut(.*);
    always #5 clk=~clk;

    logic [31:0] memory[0:65535], reference[0:65535];
    integer ptr, count=0, misses=0, stores=0, requests=0, index;
    logic writing, reply=0;
    logic [15:0] last_write_mask;
    logic [31:0] last_write_address;
    integer wait_cycles;
    task automatic tick;
        begin
            #1;
            d_accept=0; d_valid=0; d_last=0; d_next=0;
            if (reply) begin
                if ($urandom_range(2)!=0) begin
                    d_valid=1; d_last=1; reply=0;
                end
            end else if (count>0) begin
                if ($urandom_range(3)!=0) begin
                    if (writing) begin
                        d_next=1;
                        if (d_line) begin
                            if (d_strb!==4'hf && d_strb!==4'h0)
                                $fatal(1,"word strobe %h at %h",d_strb,ptr*4);
                            last_write_mask[ptr[3:0]]=d_strb[0];
                            if (d_strb[0] && d_wdata!==reference[ptr])
                                $fatal(1,"bad writeback at %h expected %h got %h",
                                       ptr*4,reference[ptr],d_wdata);
                        end
                        for (integer i=0;i<4;i=i+1) if (d_strb[i])
                            memory[ptr][i*8+:8]=d_wdata[i*8+:8];
                        reply=(count==1);
                    end else begin
                        d_valid=1;
                        d_last=(count==1);
                        d_data=memory[ptr];
                    end
                    count=count-1; ptr=ptr+1;
                end
            end else if (d_req && $urandom_range(2)!=0) begin
                d_accept=1;
                if (d_line && (d_addr[5:0]!=0 || d_size!=2)) $fatal(1,"line alignment");
                ptr={16'b0,d_addr[17:2]}; count=d_line ? 16 : 1;
                writing=d_write;
                if (writing && d_line) begin
                    last_write_mask=0;
                    last_write_address=d_addr;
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
    // Program order within a packet is store, then load. The second
    // port may need to see a forwarded value or wait for another fill.
    task automatic store_load(input logic [31:0] pa,pb,value);
        begin
            dual=1;
            addr2=pb;
            issue(pa,1,4'hf,value,0);
            dual=0;
            if (rdata2!==reference[pb[17:2]])
                $fatal(1,"store/load %h/%h expected %h got %h",
                       pa,pb,reference[pb[17:2]],rdata2);
            requests=requests+1;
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
    task automatic late_store(input logic [31:0] pa, input logic [1:0] width,
                              input logic [31:0] value);
        logic [31:0] spread;
        logic [3:0] lanes;
        begin
            if (busy !== 0) $fatal(1,"late store while busy");
            spread = width==0 ? {4{value[7:0]}} : width==1 ? {2{value[15:0]}} : value;
            lanes = (width==0 ? 4'd1 : width==1 ? 4'd3 : 4'd15) << pa[1:0];
            addr=pa; cached=1; wr=1; strb=lanes; size=width;
            wdata=~spread; recent_store=1; cmd=0; access=1;
            tick();
            recent_data=value; recent_store=0;
            while (busy) begin
                // The pending request is isolated from the next launch.
                access=1; addr=$urandom; cmd=1; cached=0; wdata=$urandom;
                tick();
            end
            access=0;
            for (integer i=0;i<4;i=i+1) if (lanes[i])
                reference[pa[17:2]][i*8+:8]=spread[i*8+:8];
            requests=requests+1;
        end
    endtask
    task automatic late_tests;
        localparam logic [31:0] A=32'h1500;
        integer reads_before;
        begin
            reads_before=misses;
            late_store(A+4,2,$urandom);
            late_store(A+12,2,$urandom);
            load(A+12);
            if (wait_cycles!=0) $fatal(1,"late word forwarding");
            late_store(A+6,1,$urandom);
            load(A+4);
            late_store(A+7,0,$urandom);
            load(A+4);
            if (misses!=reads_before || wait_cycles!=0) $fatal(1,"late narrow forwarding");
            late_store(A+51,0,$urandom);
            load(A+48);
            if (misses!=reads_before+1) $fatal(1,"late byte to missing word");
            issue(A,1,0,0,3);
            load(A+4);
        end
    endtask
    task automatic dual_tests;
        localparam logic [31:0] A=32'h16c0, B=32'h1700, C=32'h1740;
        integer reads_before;
        begin
            reads_before=misses;
            read_pair(A+60,15);
            if (misses!=reads_before+1) $fatal(1,"duplicate cold pair");
            for (integer j=0;j<256;j++) begin
                read_pair(A+4*(j>>4),j[3:0]);
                if (wait_cycles!=0) $fatal(1,"pair hit stalled");
            end
            late_store(A+37,0,$urandom);
            read_pair(A+36,9);
            late_store(A+54,1,$urandom);
            read_pair(A+4,13);
            issue(B+12,1,15,$urandom,0);
            late_store(B+48,2,$urandom);
            read_pair(B+12,12);
            if (wait_cycles!=0 || misses!=reads_before+1) $fatal(1,"sparse hit");
            late_store(B+8,2,$urandom);
            read_pair(B+8,14);
            if (misses!=reads_before+2) $fatal(1,"missing second word");
            issue(C,1,15,$urandom,0);
            late_store(C+52,2,$urandom);
            read_pair(C+16,13);
            if (misses!=reads_before+3) $fatal(1,"missing first word");
            issue(C,1,0,0,3);
            read_pair(C+52,0);
            if (misses!=reads_before+4) $fatal(1,"cold pair");
        end
    endtask
    task automatic cross_line_tests;
        localparam logic [31:0] A=32'h2000, B=32'h2040, C=32'h6000;
        localparam logic [31:0] D=32'h2080, E=D+32'h4000, F=32'h20c0;
        localparam logic [31:0] G=32'h2100, H=32'h2140;
        integer reads_before,writes_before;
        begin
            reads_before=misses;
            read_span(A+4,B+4,2);
            if (misses!=reads_before+2) $fatal(1,"independent cold pair");
            read_span(A+60,B,2);
            if (wait_cycles!=0) $fatal(1,"cross-set hot pair stalled");
            read_span(B+5,A+33,0);
            if (wait_cycles!=0) $fatal(1,"hot byte pair stalled");
            read_span(A+2,C+6,1);
            if (misses!=reads_before+3) $fatal(1,"second miss");
            read_span(C+30,A+2,1);
            if (wait_cycles!=0) $fatal(1,"same-set hot pair stalled");

            // Colliding low addresses in different tags and different sets.
            late_store(C+5,0,$urandom);
            read_span(A+4,C+5,0);
            if (wait_cycles!=0) $fatal(1,"second byte forwarding");
            late_store(A+6,1,$urandom);
            read_span(A+4,B+4,1);
            if (wait_cycles!=0) $fatal(1,"first half forwarding");
            late_store(B+4,2,$urandom);
            read_span(F+4,B+4,2);
            if (misses!=reads_before+4) $fatal(1,"first miss with forwarding");
            late_store(B+4,2,$urandom);
            read_span(B+4,F+32'h4004,2);
            if (misses!=reads_before+5) $fatal(1,"second miss with forwarding");

            // Two sparse lines sharing a set. The second port may see a
            // full-word hit store to a hole before the validity bit updates.
            issue(D+12,1,15,$urandom,0);
            issue(E+12,1,15,$urandom,0);
            late_store(E+36,2,$urandom);
            read_span(D+12,E+36,2);
            if (wait_cycles!=0) $fatal(1,"sparse forwarding stalled");
            late_store(D+20,2,$urandom);
            read_span(D+20,E+12,2);
            if (wait_cycles!=0) $fatal(1,"sparse primary forwarding stalled");
            read_span(E+8,D+8,2);
            if (misses!=reads_before+7) $fatal(1,"independent partial lines");
            read_span(D+20,E+36,2);
            if (wait_cycles!=0) $fatal(1,"refilled hits stalled");

            // Fill all four ways with sparse dirty lines. The first read
            // replaces the second read's way. Preserve the second hit.
            for (int i=0;i<4;i++) issue(G+i*32'h4000,1,15,$urandom,0);
            writes_before=stores;
            read_span(G+32'h10000,G,2);
            if (misses!=reads_before+8 || stores!=writes_before+1 || last_write_address!=G)
                $fatal(1,"first miss replaced wrong way");
            // Repeat with an absent word in the second line. Retry must
            // observe the eviction instead of using the old sparse mask.
            for (int i=0;i<4;i++) issue(H+i*32'h4000,1,15,$urandom,0);
            writes_before=stores;
            read_span(H+32'h10000,H+4,2);
            if (misses!=reads_before+10 || stores!=writes_before+2)
                $fatal(1,"retry did not replace two dirty lines");
            read_span(H,H+32'h10000,2);
            if (wait_cycles!=0) $fatal(1,"replayed pair not retained");
        end
    endtask
    task automatic sparse_lines;
        integer reads_before,writes_before;
        localparam logic [31:0] A=32'h1240, B=32'h1280, C=32'h12c0;
        begin
            reads_before=misses;
            writes_before=stores;
            // A full-word miss should allocate locally. Fill in the line
            // out of order and read each new word in the very next cycle.
            issue(A+60,1,15,32'hffffaaaa,0);
            load(A+60);
            if (wait_cycles!=0) $fatal(1,"allocated word did not hit");
            issue(A,1,15,32'h12345678,0);
            issue(A+20,1,15,32'haaaaaaaa,0);
            load(A+20);
            if (wait_cycles!=0) $fatal(1,"adjacent store/load stalled");
            issue(A+32,1,15,32'h87654321,0);
            issue(A+32,1,4'b0010,32'h0000ff00,0);
            load(A+32);
            if (wait_cycles!=0 || misses!=reads_before || stores!=writes_before)
                $fatal(1,"unwanted fill or stall on sparse stores");
            issue(A,1,0,0,3);
            if (last_write_address!==A || last_write_mask!==16'h8121 ||
                stores!=writes_before+1) $fatal(1,"sparse write strobe mask %h",last_write_mask);
            for (integer i=0;i<16;i++)
                if (memory[(A>>2)+i]!==reference[(A>>2)+i])
                    $fatal(1,"sparse store damaged word %0d",i);

            // Reading a hole fetches one line and preserves dirty words.
            issue(B+4,1,15,32'h00112233,0);
            issue(B+12,1,15,32'h44556677,0);
            load(B+8);
            if (misses!=reads_before+1) $fatal(1,"missing word must cause one fill");
            for (integer i=0;i<16;i++) begin
                load(B+i*4);
                if (wait_cycles!=0) $fatal(1,"line remained incomplete");
            end
            issue(B,1,0,0,3);
            if (last_write_address!==B || last_write_mask!==16'hffff ||
                stores!=writes_before+2) $fatal(1,"dirty bit lost on fill");

            // A partial store to a hole must merge the old bytes from RAM.
            issue(C,1,15,32'h77aa44dd,0);
            issue(C+12,1,4'b1100,32'h99880000,0);
            load(C+12);
            load(C);
            if (misses!=reads_before+2) $fatal(1,"incorrect partial-write fill count");
        end
    endtask
    initial begin
        for (integer i=0;i<65536;i=i+1) begin
            memory[i]=$urandom;
            reference[i]=memory[i];
        end
        repeat (3) tick();
        resetn=1;
        repeat (256) tick();
        // Repeated hits test forwarding across overlapping stores.
        load(0);
        issue(0,1,4'h3,32'hcafebeef,0);
        load(0);
        issue(0,1,4'h6,32'h12345678,0);
        issue(0,1,4'hc,32'hcafe0000,0);
        load(0);
        if (misses!=1 || stores!=0) $fatal(1,"unexpected cache traffic");
        // Hit and index maintenance, including a miss and a dropped dirty line.
        issue(32'h4000,1,0,0,3);
        if (stores!=0) $fatal(1,"nonmatching invalidation");
        issue(0,1,0,0,3);
        issue(0,0,0,0,0);
        issue(0,0,15,32'h12345678,0);
        load(0);
        issue(0,1,1,32'hfe,0);
        issue(0,1,0,0,2);
        if (memory[0]!==reference[0]) $fatal(1,"writeback by index");
        issue(0,1,15,32'habcd,0);
        issue(0,1,0,0,1);
        reference[0]=memory[0];
        load(0);

        for (integer j=0;j<16;j++) begin
            issue(32'h2400+4*j,0,15,$urandom,0);
            issue(32'h2400+4*j,0,0,0,0);
        end
        for (integer j=0;j<16;j++) begin
            read_pair(32'h2400+4*j,4'(15-j));
            if (wait_cycles!=0) $fatal(1,"valid publication missed");
        end
        issue(32'h102400,0,1,$urandom,0);
        load(32'h2400);
        if (wait_cycles==0) $fatal(1,"clean alias retained after write");
        for (integer j=0;j<15;j++) issue(32'h2440+4*j,0,15,$urandom,0);
        read_pair(32'h2440,15);
        if (wait_cycles==0) $fatal(1,"partial publication");
        for (integer j=0;j<16;j++) begin
            if (j==8) issue(32'h2480,1,0,0,3);
            issue(32'h2480+4*j,0,15,$urandom,0);
        end
        load(32'h2480);
        if (wait_cycles==0) $fatal(1,"interrupted by maintenance");
        for (integer j=0;j<16;j++) issue(32'h24c0+4*j,0,j==7 ? 1 : 15,$urandom,0);
        load(32'h24c0);
        if (wait_cycles==0) $fatal(1,"narrow publication");
        for (integer j=0;j<4;j++) issue(32'h2500+32'h4000*j,1,15,$urandom,0);
        for (integer j=0;j<16;j++) issue(32'h12500+4*j,0,15,$urandom,0);
        for (integer j=0;j<4;j++) begin
            load(32'h2500+32'h4000*j);
            if (wait_cycles!=0) $fatal(1,"evicted dirty on observation");
        end
        $display("store observation PASS");
        sparse_lines();

        late_tests();
        dual_tests();
        store_load('h3700,'h3700,'h804523aa);
        store_load('h3704,'h3708,'h98765432);
        store_load('h7700,'hb700,'h00377137);
        for (integer j=0; j<1200; j++) begin
            index=($urandom_range(13)<<14) | 32'h3800 | ($urandom_range(15)<<2);
            case (j%5)
                0: store_load(index,index,$urandom);
                1: store_load(index,index ^ 16,$urandom);
                2: store_load(index,index ^ 'h4000,$urandom);
                3: store_load(index,index ^ 'h8080,$urandom);
                4: read_span(index,index ^ 'h4000,2);
            endcase
        end
        $display("mixed store/load PASS");
        cross_line_tests();
        for (integer i=0; i<2000; i=i+1) begin
            index=$urandom_range(65535);
            if (i%3==0) index=index & 32'hf00f;
            issue(index*4,1,4'($urandom_range(15)),$urandom,0);
            if (i%4==0) read_pair(index*4,4'($urandom));
            else if (i%4==1) read_span(index*4,$urandom_range(65535)*4,2);
            else if (i%4==2) read_span($urandom_range(65535)*4,index*4,2);
            else load(index*4);
        end
        issue(0,1,0,0,4);
        for (integer i=0;i<65536;i=i+1)
            if (memory[i]!==reference[i]) $fatal(1,"sync mismatch at %h",i*4);
        index=stores;
        issue(0,1,0,0,4);
        if (stores!=index) $fatal(1,"clean line written twice");
        $display("dcache PASS (%0d requests, %0d reads, %0d writes)",requests,misses,stores);
        $finish;
    end
    initial #3000000 $fatal(1,"timeout");
endmodule
