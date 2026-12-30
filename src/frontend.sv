// Four packets, each holding up to four contiguous instructions. The second
// lane can consume the first word of the next packet in the same cycle.
module frontend(
    input logic clk,resetn,
    output logic [31:0] iva,
    input logic [31:0] ipa,
    input logic icached,
    input logic [6:0] ifault,
    input logic redirect, fence_i, iwait,
    input logic [31:0] redirect_pc,
    input logic [2:0] icmd,
    input logic [31:0] iop_addr,
    output logic i_busy,
    input logic update,
    input logic [31:0] packet_pc, branch_pc, branch_inst, branch_target,
    input logic taken,
    input logic [1:0] pop,
    output logic valid0,valid1,
    output logic [31:0] pc0,pc1,inst0,inst1,pkt0,pkt1,next0,next1,
    output logic [6:0] fault0,fault1,
    output logic i_req,i_line,
    output logic [31:0] i_addr,
    input logic i_accept,i_valid,i_last,
    input logic [31:0] i_data
);
    logic predict;
    logic [31:0] target;
    logic [1:0] slot;
    predictor pred(.fetch_pc(iva),.*);
    logic [2:0] maintenance;
    logic [31:0] maintenance_addr;
    always_ff @(posedge clk) begin
        maintenance <= resetn ? icmd : 3'b0;
        maintenance_addr <= iop_addr;
    end
    typedef struct packed {
        logic [31:0] start_pc;
        logic [31:0] npc;
        logic [1:0] last;
        logic [6:0] fault;
    } meta_t;
    meta_t meta, fifo [0:3];
    logic [127:0] words[0:3];
    logic [127:0] data;
    logic [1:0] head,tail,first;
    logic [2:0] count;
    logic pending;
    wire [1:0] nhead = head + 1'b1;
    wire last0 = first == fifo[head].last;
    wire [1:0] second = last0 ? fifo[nhead].start_pc[3:2] : first+1'b1;
    wire [1:0] idx1 = last0 ? nhead : head;
    wire last1 = second == fifo[idx1].last;
    assign valid0 = count!=0;
    assign valid1 = count>1 || (count!=0 && !last0);
    assign fault0 = fifo[head].fault;
    assign fault1 = fifo[idx1].fault;
    assign pkt0 = fifo[head].start_pc;
    assign pkt1 = fifo[idx1].start_pc;
    assign pc0 = {pkt0[31:4],first,pkt0[1:0]};
    assign pc1 = {pkt1[31:4],second,pkt1[1:0]};
    assign inst0 = words[head][32*first+:32];
    // Read both candidates before testing the packet boundary. The
    // comparison only selects a word and never drives the RAM address.
    wire [1:0] following = first+2'd1;
    wire [1:0] next_first = fifo[nhead].start_pc[3:2];
    wire [31:0] same_packet = words[head][32*following+:32];
    wire [31:0] next_packet = words[nhead][32*next_first+:32];
    assign inst1 = last0 ? next_packet : same_packet;
    assign next0 = last0 ? fifo[head].npc : {pkt0[31:4],first+2'd1,pkt0[1:0]};
    assign next1 = last1 ? fifo[idx1].npc : {pkt1[31:4],second+2'd1,pkt1[1:0]};
    wire [1:0] drop = {1'b0,(pop!=0 && last0)} + {1'b0,(pop==2 && last1)};
    wire [1:0] new_head = head + drop;
    // Maintenance waits for the complete burst. An ordinary fetch
    // proceeds as soon as the requested group is available.
    wire stall, filling;
    assign i_busy = stall || filling;
    wire push = pending && !stall;
    wire issue = resetn && maintenance==0 && !iwait && !fence_i && !stall && count<4 && !(count==3 && pending);
    wire predict_ok = predict && icached && !ifault[6];
    wire [1:0] end_slot = (!icached || ifault[6]) ? iva[3:2] :
                         predict_ok ? slot : 2'd3;
    wire [31:0] predicted_pc = predict_ok ? target :
                               (!icached || ifault[6]) ? iva+4 : {iva[31:4]+1'b1,4'b0};
    icache l1i(.addr(maintenance!=0 ? maintenance_addr : ipa),.cmd(maintenance),
               .access((issue && !redirect && !ifault[6]) || maintenance!=0), .cached(icached),.busy(stall),.*);
    // Redirect discards pending. Speculative metadata and FIFO slots
    // can be overwritten without placing redirect on the data RAM enables.
    always_ff @(posedge clk) begin
        if (issue) meta <= {iva,predicted_pc,end_slot,ifault};
        // Pending already owns its FIFO slot. Speculative data writes
        // during misses avoid coupling the tag comparison to RAM enables.
        if (pending) begin
            words[tail] <= data;
            fifo[tail] <= meta;
        end
    end
    always_ff @(posedge clk) begin
        if (!resetn || redirect) begin
            iva <= resetn ? redirect_pc : 32'h1c00_0000;
            head <= 0;
            tail <= 0;
            count <= 0;
            pending <= 0;
            first <= 0;
        end else begin
            if (!stall) pending <= issue;
            if (issue) begin
                iva <= predicted_pc;
            end
            if (push) begin
                tail <= tail + 1'b1;
            end
            count <= count + {2'b0,push} - {1'b0,drop};
            head <= new_head;
            if (count == {1'b0,drop} && push)
                first <= meta.start_pc[3:2];
            else if (pop!=0) begin
                if (pop==1) first <= second;
                else first <= last1 ? fifo[new_head].start_pc[3:2] : second+1'b1;
            end
        end
    end
endmodule
