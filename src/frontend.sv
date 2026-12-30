// Four packets, each holding up to four contiguous instructions. The second
// lane can consume the first word of the next packet in the same cycle.
module frontend(
    input logic clk,resetn,
    output logic [31:0] iva,
    input logic [31:0] ipa,
    input logic icached, idirect,
    input logic [6:0] ifault,
    input logic redirect, fence_i, iwait, d_busy, m_accept, m_line,
    input logic [31:0] redirect_pc,
    input logic [2:0] icmd,
    input logic [31:0] iop_addr,
    output logic i_busy,
    input logic update,
    input logic [31:0] packet_pc, branch_pc, branch_inst, branch_target,
    input logic taken,
    input logic [1:0] pop,
    output logic valid0,valid1,valid2,
    output logic [31:0] pc0,pc1,inst0,inst1,pkt0,pkt1,next0,next1,pc2,inst2,pkt2,next2,
    output logic [6:0] fault0,fault1,fault2,
    output logic i_req,i_line,
    output logic [31:0] i_addr,
    input logic i_accept,i_valid,i_last,
    input logic [31:0] i_data
);
    logic predict;
    logic [31:0] target;
    logic [1:0] slot;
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
    wire fifo_valid0,fifo_valid1,fifo_valid2;
    wire [6:0] fifo_fault0,fifo_fault1,fifo_fault2;
    wire [31:0] fifo_pkt0,fifo_pkt1,fifo_pkt2,fifo_pc0,fifo_pc1,fifo_pc2;
    wire [31:0] fifo_inst0,fifo_inst1,fifo_inst2,fifo_next0,fifo_next1,fifo_next2;
    wire [1:0] nhead = head + 1'b1;
    wire last0 = first == fifo[head].last;
    wire [1:0] second = last0 ? fifo[nhead].start_pc[3:2] : first+1'b1;
    wire [1:0] idx1 = last0 ? nhead : head;
    wire last1 = second == fifo[idx1].last;
    assign fifo_valid0 = count!=0;
    assign fifo_valid1 = count>1 || (count!=0 && !last0);
    assign fifo_fault0 = fifo[head].fault;
    assign fifo_fault1 = fifo[idx1].fault;
    assign fifo_pkt0 = fifo[head].start_pc;
    assign fifo_pkt1 = fifo[idx1].start_pc;
    assign fifo_pc0 = {fifo_pkt0[31:4],first,fifo_pkt0[1:0]};
    assign fifo_pc1 = {fifo_pkt1[31:4],second,fifo_pkt1[1:0]};
    assign fifo_inst0 = words[head][32*first+:32];
    // Read both candidates before testing the packet boundary. The
    // comparison only selects a word and never drives the RAM address.
    wire [1:0] following = first+2'd1;
    wire [1:0] next_first = fifo[nhead].start_pc[3:2];
    wire [31:0] same_packet = words[head][32*following+:32];
    wire [31:0] next_packet = words[nhead][32*next_first+:32];
    assign fifo_inst1 = last0 ? next_packet : same_packet;
    assign fifo_next0 = last0 ? fifo[head].npc : {fifo_pkt0[31:4],first+2'd1,fifo_pkt0[1:0]};
    wire [31:0] same_npc = following == fifo[head].last ? fifo[head].npc :
                           {fifo_pkt0[31:4],first+2'd2,fifo_pkt0[1:0]};
    wire [31:0] first_npc = next_first == fifo[nhead].last ? fifo[nhead].npc :
                            {fifo[nhead].start_pc[31:4],next_first+2'd1,fifo[nhead].start_pc[1:0]};
    assign fifo_next1 = last0 ? first_npc : same_npc;
    // Read at most two fetch blocks per cycle. Adjacent one-word
    // blocks leave the third decoder idle.
    wire ends_here = !last0 && following==fifo[head].last;
    wire [1:0] third = last0 ? next_first+2'd1 : ends_here ? next_first : first+2'd2;
    wire other_block = last0 || ends_here;
    wire [1:0] idx2 = other_block ? nhead : head;
    wire last2 = third == fifo[idx2].last;
    assign fifo_valid2 = other_block ? count>1 && !(last0 && last1) : count!=0;
    assign fifo_fault2 = fifo[idx2].fault;
    assign fifo_pkt2 = fifo[idx2].start_pc;
    assign fifo_pc2 = {fifo_pkt2[31:4],third,fifo_pkt2[1:0]};
    assign fifo_inst2 = last0 ? words[nhead][{next_first+2'd1,5'b0}+:32] :
                   ends_here ? next_packet : words[head][{first+2'd2,5'b0}+:32];
    assign fifo_next2 = last2 ? fifo[idx2].npc : {fifo_pkt2[31:4],third+2'd1,fifo_pkt2[1:0]};
    wire [1:0] drop = {1'b0,(pop!=0 && last0)} + {1'b0,(pop>=2 && last1)}
                     + {1'b0,(pop==3 && last2)};
    wire [1:0] new_head = head + drop;
    // Maintenance waits for the complete burst. An ordinary fetch
    // proceeds as soon as the requested group is available.
    wire stall, filling, draining;
    assign i_busy = draining || filling;
    wire push = pending && !stall;
    // When the packet FIFO is empty, decode directly from the returning
    // cache group. Any unconsumed words remain in the ordinary FIFO.
    wire bypass = count==0;
    wire [1:0] start = meta.start_pc[3:2];
    wire [2:0] available = {1'b0,meta.last} - {1'b0,start} + 3'd1;
    assign valid0 = bypass ? push && available>0 : fifo_valid0;
    assign fault0 = bypass ? meta.fault : fifo_fault0;
    assign pkt0 = bypass ? meta.start_pc : fifo_pkt0;
    assign pc0 = bypass ? {meta.start_pc[31:4],start+2'd0,meta.start_pc[1:0]} : fifo_pc0;
    assign inst0 = bypass ? data[{start+2'd0,5'b0}+:32] : fifo_inst0;
    assign next0 = bypass ? (available==1 ? iva :
                     {meta.start_pc[31:4],start+2'd1,meta.start_pc[1:0]}) : fifo_next0;
    assign valid1 = bypass ? push && available>1 : fifo_valid1;
    assign fault1 = bypass ? meta.fault : fifo_fault1;
    assign pkt1 = bypass ? meta.start_pc : fifo_pkt1;
    assign pc1 = bypass ? {meta.start_pc[31:4],start+2'd1,meta.start_pc[1:0]} : fifo_pc1;
    assign inst1 = bypass ? data[{start+2'd1,5'b0}+:32] : fifo_inst1;
    assign next1 = bypass ? (available==2 ? iva :
                     {meta.start_pc[31:4],start+2'd2,meta.start_pc[1:0]}) : fifo_next1;
    assign valid2 = bypass ? push && available>2 : fifo_valid2;
    assign fault2 = bypass ? meta.fault : fifo_fault2;
    assign pkt2 = bypass ? meta.start_pc : fifo_pkt2;
    assign pc2 = bypass ? {meta.start_pc[31:4],start+2'd2,meta.start_pc[1:0]} : fifo_pc2;
    assign inst2 = bypass ? data[{start+2'd2,5'b0}+:32] : fifo_inst2;
    assign next2 = bypass ? (available==3 ? iva :
                     {meta.start_pc[31:4],start+2'd3,meta.start_pc[1:0]}) : fifo_next2;
    wire issue = resetn && maintenance==0 && !iwait && !fence_i && !stall && count<4 && !(count==3 && pending);
    // A dedicated address register drives only the BTB tag and vote
    // arrays, leaving targets and translation on the ordinary PC.
    logic [6:0] hint_addr;
    indexed_predictor pred(.fetch_pc(iva),.hint_addr(hint_addr),.accept_fetch(issue && icached && !ifault[6]),
                         .recover(redirect),.*);
    wire predict_ok = predict && icached && !ifault[6];
    wire [1:0] end_slot = (!icached || ifault[6]) ? iva[3:2] :
                         predict_ok ? slot : 2'd3;
    // The predictor returns the linear group address on a miss.
    wire [31:0] predicted_pc = (!icached || ifault[6]) ? iva+4 : target;
    always_ff @(posedge clk) begin
        if (!resetn || redirect) hint_addr <= resetn ? ~redirect_pc[10:4] : 7'h7f;
        else if (issue) hint_addr <= ~predicted_pc[10:4];
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn) assert(hint_addr==~iva[10:4]);
`endif
    // Stop proposing speculative traffic when a maintenance command
    // starts to drain the instruction port.
    // Stop background fills during a D-cache miss stream. A single
    // isolated data access only pauses the walk while it is in progress.
    logic [8:0] cooldown;
    logic throttled, data_busy;
    always_ff @(posedge clk) begin
        data_busy <= d_busy;
        if (!resetn) begin
            cooldown <= 0;
            throttled <= 0;
        end else if (m_accept && m_line) begin
            cooldown <= 9'h1ff;
            throttled <= |cooldown;
        end else if (|cooldown) cooldown <= cooldown - 1'b1;
    end
    wire background_ok = !data_busy && !(throttled && |cooldown);
    icache l1i(.prefetch_ok(!fence_i && maintenance==0),.addr(maintenance!=0 ? maintenance_addr : ipa),.cmd(maintenance),
               .access((issue && !redirect && !ifault[6]) || maintenance!=0), .cached(icached),.busy(stall),.*);
    // Redirect discards pending. Speculative metadata and FIFO slots
    // can be overwritten without placing redirect on the data RAM enables.
    always_ff @(posedge clk) begin
        // While a request is pending, iva already holds its selected
        // successor. Let that register carry the prediction to the FIFO.
        if (issue) meta <= {iva,32'd0,end_slot,ifault};
        // Pending already owns its FIFO slot. Speculative data writes
        // during misses avoid coupling the tag comparison to RAM enables.
        if (pending) begin
            words[tail] <= data;
            fifo[tail] <= {meta.start_pc,iva,meta.last,meta.fault};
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
            if (bypass && pop!=0) begin
                count <= {1'b0,pop}==available ? 0 : 1;
                head <= {1'b0,pop}==available ? nhead : head;
                first <= start+pop;
            end else begin
                count <= count + {2'b0,push} - {1'b0,drop};
                head <= new_head;
                if (count == {1'b0,drop} && push)
                    first <= meta.start_pc[3:2];
                else if (pop!=0) begin
                    if (pop==1) first <= second;
                    else if (pop==3) first <= last2 ? fifo[new_head].start_pc[3:2] : third+1'b1;
                    else first <= last1 ? fifo[new_head].start_pc[3:2] : second+1'b1;
                end
            end
        end
    end
endmodule
