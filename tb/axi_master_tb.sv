`timescale 1ns/1ps
module axi_master_tb;
    logic aclk=0, aresetn=0;
    logic arready=0,awready=0,wready=0,rvalid=0,rlast=0,bvalid=0;
    logic [3:0] rid=0, bid=1;
    logic [1:0] bresp=0, rresp=0;
    logic [31:0] rdata=0;
    wire arvalid,awvalid,wvalid,wlast,rready,bready;
    wire [3:0] arid,awid,wid,wstrb,arcache,awcache;
    wire [31:0] araddr,awaddr,wdata;
    wire [7:0] arlen,awlen;
    wire [2:0] arsize,awsize,arprot,awprot;
    wire [1:0] arburst,awburst,arlock,awlock;
    logic i_req=0,i_line=0,d_req=0,d_line=0,d_write=0;
    logic [31:0] i_addr,d_addr,d_wdata;
    logic [1:0] d_size;
    logic [3:0] d_strb;
    wire i_accept,i_valid,i_last,d_accept,d_next,d_valid,d_last;
    wire [31:0] i_data,d_data;
    axi_master dut(.*);
    always #5 aclk=~aclk;
    task automatic tick;
        begin @(posedge aclk); #1; end
    endtask
    task automatic write_txn(input logic line);
        integer left, sent, seen;
        logic aw_pending;
        begin
            left = line ? 16 : 1;
            sent = 0; seen = 0;
            d_req=1; d_line=line; d_write=1; d_size=0; d_addr=32'h1c001000;
            d_wdata='x; d_strb='x;
            awready=0; wready=0;
            i_req=1; i_addr=32'h1c002000; i_line=0;
            #1;
            if (!d_accept || !i_accept || d_next) $fatal(1,"AW and I request");
            tick();
            i_req=0; d_req=0; d_addr='x; d_size='x; d_line='x; aw_pending=1;
            if (!arvalid || arid!=0 || araddr!=i_addr || arlen!=0 || arsize!=2)
                $fatal(1,"I single read");
            arready=1;
            while (seen < left || aw_pending) begin
                d_wdata=32'h5500+sent;
                d_strb=line ? 4'hf : 4'h1;
                wready=$urandom_range(1) != 0;
                awready=$urandom_range(2) == 0;
                #1;
                if (awvalid !== aw_pending) $fatal(1,"AW valid duration");
                if (awvalid) begin
                    if (awaddr!==32'h1c001000 || awlen!==left[7:0]-1'b1 || awsize!==(line?2:0)
                        || awid!==1 || awburst!==1) $fatal(1,"AW payload");
                    if (awready) aw_pending=0;
                end
                if (wvalid) begin
                    if (wdata!==32'h5500+seen || wlast!==(seen==left-1) ||
                        wstrb!==d_strb || wid!=1) $fatal(1,"W payload held");
                    if (wready) seen=seen+1;
                end
                if (d_next) sent=sent+1;
                tick();
                if (d_valid || i_valid || sent>left) $fatal(1,"unexpected response");
            end
            if (sent!=left || d_next || wvalid) $fatal(1,"wrong write count");
            bvalid=1; rid=0; rdata=32'habcd; rvalid=1; rlast=1;
            tick();
            if (!i_valid || !i_last || i_data!=32'habcd || !d_valid || !d_last)
                $fatal(1,"simultaneous B and R");
            bvalid=0; rvalid=0;
            tick();
            if (i_valid || d_valid) $fatal(1,"spurious completion");
        end
    endtask
    initial begin
        repeat (3) tick();
        aresetn=1;
        d_req=1; d_write=0; d_line=0; d_addr=32'h1fe00002; d_size=1;
        i_req=1; i_addr=32'h1c000000; i_line=1;
        #1;
        if (!d_accept || i_accept) $fatal(1,"read contention");
        tick(); d_req=0; d_addr='x; d_size='x;
        repeat (4) begin
            tick();
            if (!arvalid || arid!==1 || araddr!==32'h1fe00002 || arsize!==1 ||
                arlen!==0 || i_accept) $fatal(1,"AR stalled");
        end
        arready=1; #1;
        if (!i_accept) $fatal(1,"second read was dropped");
        tick(); i_req=0;
        if (!arvalid || arid!==0 || araddr!==32'h1c000000 || arsize!==2 ||
            arlen!==15 || arburst!==1) $fatal(1,"line read");
        tick();
        for (integer i=0;i<16;i=i+1) begin
            if (i==3) begin
                rvalid=1; rid=1; rlast=1; rdata=32'hbaad;
                tick();
                if (i_valid || !d_valid || !d_last || d_data!==32'hbaad)
                    $fatal(1,"D response interleaved with I");
            end
            rvalid=0;
            repeat ($urandom_range(2)) begin
                tick();
                if (i_valid || d_valid) $fatal(1,"read bubble");
            end
            rvalid=1; rid=0; rlast=i==15; rdata=i;
            tick();
            if (!i_valid || i_last!==rlast || i_data!==i || d_valid)
                $fatal(1,"I fill");
        end
        rvalid=0;
        repeat(100) begin
            write_txn(1);
            write_txn(0);
        end
        $display("axi_master PASS");
        $finish;
    end
    initial #1000000 $fatal(1,"timeout");
endmodule
