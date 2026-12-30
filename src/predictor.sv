// A fetch can begin on any instruction in a 16 byte block. Branch entries
// are banked by slot so training a later branch keeps earlier ones intact.
module predictor(
    input logic clk, resetn,
    input logic [31:0] fetch_pc,
    output logic predict,
    output logic [31:0] target,
    output logic [1:0] slot,
    input logic update,
    input logic [31:0] packet_pc, branch_pc, branch_inst, branch_target,
    input logic taken
);
    // Without an explicit fetch handshake, use only resolved returns.
    fetch_predictor impl(.accept_fetch(1'b0),.recover(1'b1),.*);
endmodule

module fetch_predictor(
    input logic accept_fetch, recover,
    input logic clk, resetn,
    input logic [31:0] fetch_pc,
    output logic predict,
    output logic [31:0] target,
    output logic [1:0] slot,
    input logic update,
    input logic [31:0] packet_pc, branch_pc, branch_inst, branch_target,
    input logic taken
);
    indexed_predictor selected(.hint_addr(~fetch_pc[10:4]),.*);
endmodule

module indexed_predictor(
    input logic [6:0] hint_addr,
    input logic accept_fetch, recover,
    input logic clk, resetn,
    input logic [31:0] fetch_pc,
    output logic predict,
    output logic [31:0] target,
    output logic [1:0] slot,
    input logic update,
    input logic [31:0] packet_pc, branch_pc, branch_inst, branch_target,
    input logic taken
);
    localparam integer SET_BITS = 7;
    localparam integer TAG_LSB = SET_BITS + 4;
    localparam integer SETS = 1 << SET_BITS;
    wire [SET_BITS-1:0] lookup = fetch_pc[TAG_LSB-1:4];
    wire [SET_BITS-1:0] train = branch_pc[TAG_LSB-1:4];
    // Short tags only affect the speculation hit rate. Every predicted
    // destination, even for a non-branch, is checked before retirement.
    localparam integer HIGH = TAG_LSB+4;
    wire [HIGH:TAG_LSB] tag = branch_pc[HIGH:TAG_LSB];
    wire jirl = branch_inst[31:26] == 6'h13;
    wire call_op = (branch_inst[31:26] == 6'h15) || (jirl && branch_inst[4:0] == 1);
    wire ret_op = jirl && branch_inst[25:0] == 26'h20; // jirl r0,r1,0

    // Resolved calls provide the recovery point for the speculative RAS.
    // On overflow discard the oldest entry. Underflow uses the BTB.
    logic [31:0] ras [0:15];
    logic [3:0] tos;
    logic [4:0] depth;
    wire push_call = update && taken && call_op;
    wire pop_call = update && taken && ret_op && depth!=0;
    wire [3:0] retired_top = push_call ? tos+4'd1 : pop_call ? tos-4'd1 : tos;
    wire [4:0] retired_depth = push_call && !depth[4] ? depth+5'd1 :
                               pop_call ? depth-5'd1 : depth;
    always_ff @(posedge clk) begin
        if (!resetn) begin
            tos <= 0;
            depth <= 0;
        end else begin
            if (push_call) ras[tos+4'd1] <= branch_pc+4;
            tos <= retired_top;
            depth <= retired_depth;
        end
    end

    // The fetch stack shadows speculative writes. After a redirect the
    // resolved stack is authoritative, including this cycle's update.
    // Register push/pop intent so BTB selection does not feed a RAM WE.
    logic [31:0] shadow [0:15];
    logic [15:0] shadowed;
    logic [3:0] top;
    logic [4:0] level;
    logic push, pop;
    logic [31:0] predicted_call;
    wire [31:0] return_pc = shadowed[top] ? shadow[top] : ras[top];
    // A confirmed call can arrive one cycle after recovery when
    // it depended on an older load comparison. No push or pop
    // can already be pending on the first cycle after a redirect.
    logic recovering;
    always_ff @(posedge clk) recovering <= resetn && recover;
    always_ff @(posedge clk) begin
        if (!resetn || recover || recovering) begin
            shadowed <= 0;
            top <= !resetn ? 0 : retired_top;
            level <= !resetn ? 0 : retired_depth;
        end else if (push) begin
            shadow[top+4'd1] <= predicted_call+4;
            shadowed[top+4'd1] <= 1;
            top <= top+4'd1;
            if (!level[4]) level <= level+5'd1;
        end else if (pop && level!=0) begin
            top <= top-4'd1;
            level <= level-5'd1;
        end
    end

    // Conditional branches use two sources of evidence. A per-slot
    // saturating counter reacts immediately. A shared background trainer
    // compares several lengths of the same branch's own outcome history.
    // Fetch only sees a two-bit cached recommendation per BTB entry.
    logic [3:0] modal;
    logic [5:0] learn, actual, base;
    logic [13:0] key_pc [0:5];
    always_ff @(posedge clk) begin
        learn <= resetn ? {learn[4:0],update && branch_inst[31:26]>=6'h16} : 6'b0;
        actual <= {actual[4:0],taken};
        base <= {base[4:0],modal[branch_pc[3:2]]};
        key_pc[0] <= branch_pc[15:2];
        for (int j=1;j<6;j++) key_pc[j] <= key_pc[j-1];
    end

    (* ram_style="distributed" *) logic [47:0] outcomes [0:511];
    initial for (int j=0;j<512;j++) outcomes[j]=0;
    wire [8:0] local_id = key_pc[0][8:0];
    logic [47:0] past, recent;
    always_ff @(posedge clk) begin
        past <= outcomes[local_id];
        recent <= {outcomes[local_id][46:0],actual[0]};
        if (learn[0]) outcomes[local_id] <= {outcomes[local_id][46:0],actual[0]};
    end

    // An entry holds valid, a five-bit signature and a two-bit counter.
    // The signature rejects unrelated histories hashing to the same row.
    function automatic logic [15:0] pattern(input logic [13:0] pc,
                                           input logic [31:0] h);
        pattern = {pc[4:0]^pc[9:5]^h[9:5]^h[24:20],
                   h[10:0]^h[21:11]^{1'b0,h[31:22]}^{pc[7:0],3'b0}^{5'b0,pc[13:8]}};
    endfunction
    function automatic logic [1:0] count2(input logic [1:0] old,input logic up);
        count2 = up ? (&old ? old : old+1'b1) : (|old ? old-1'b1 : old);
    endfunction
    localparam integer N = 6;
    logic [N-1:0] before_valid, after_valid, before_sign, after_sign;
    for (genvar r=0;r<N;r++) begin : lengths
        localparam integer WIDTH = r==0 ? 2 : r==1 ? 5 : r==2 ? 8 : r==3 ? 12 :
                                   r==4 ? 17 : 24;
        localparam logic [31:0] MASK = 32'hffff_ffff >> (32-WIDTH);
        logic [15:0] prev_key, next_key, write_key;
        logic [4:0] next_tag;
        // Two copies provide one training read and one look-ahead read
        // per cycle using simple dual-port block memories.
        (* ram_style="block" *) logic [7:0] trained [0:2047];
        (* ram_style="block" *) logic [7:0] predicted [0:2047];
        initial for (int j=0;j<2048;j++) begin
            trained[j]=0;
            predicted[j]=0;
        end
        logic [7:0] prior, likely;
        wire matched = prior[7:2]=={1'b1,write_key[15:11]};
        wire [1:0] adjusted = matched ? count2(prior[1:0],actual[3]) :
                                        {actual[3],!actual[3]};
        wire [7:0] value = {1'b1,write_key[15:11],adjusted};
        always_ff @(posedge clk) begin
            prev_key <= pattern(key_pc[1],past[31:0] & MASK);
            next_key <= pattern(key_pc[1],recent[31:0] & MASK);
            prior <= trained[prev_key[10:0]];
            likely <= predicted[next_key[10:0]];
            write_key <= prev_key;
            next_tag <= next_key[15:11];
            if (learn[3]) begin
                trained[write_key[10:0]] <= value;
                predicted[write_key[10:0]] <= value;
            end
            before_valid[r] <= matched && (prior[1]==prior[0]);
            before_sign[r] <= prior[1];
            after_valid[r] <= likely[7:2]=={1'b1,next_tag} && (likely[1]==likely[0]);
            after_sign[r] <= likely[1];
        end
    end

    // Detect variable-period repetitions in the local outcome stream.
    // With an exact nonconstant suffix match, reuse the bit that followed
    // the previous occurrence. Smaller periods take priority. None of
    // the comparisons or priority encoding is on the PC lookup path.
    logic [31:0] matches_q, follow_q;
    logic [7:0] candidate, direction_q;
    logic [1:0] found, follow;
    logic periodic, periodic_sign;
    wire diversity = |recent[15:0] && !(&recent[15:0]);
    always_ff @(posedge clk) begin
        for (int k=0;k<32;k++) begin
            matches_q[k] <= diversity && recent[15:0]==recent[k+1+:16];
            follow_q[k] <= recent[k];
        end
        for (int j=0;j<8;j++) begin
            candidate[j] <= |matches_q[j*4+:4];
            direction_q[j] <= matches_q[j*4]   ? follow_q[j*4] :
                              matches_q[j*4+1] ? follow_q[j*4+1] :
                              matches_q[j*4+2] ? follow_q[j*4+2] : follow_q[j*4+3];
        end
        for (int j=0;j<2;j++) begin
            found[j] <= |candidate[j*4+:4];
            follow[j] <= candidate[j*4]   ? direction_q[j*4] :
                         candidate[j*4+1] ? direction_q[j*4+1] :
                         candidate[j*4+2] ? direction_q[j*4+2] : direction_q[j*4+3];
        end
        periodic <= |found;
        periodic_sign <= found[0] ? follow[0] : follow[1];
    end

    // Use the longest confident match. The chooser only trains on
    // disagreement, so a nearly random branch can keep its stable bias.
    logic old_choice, new_choice;
    always_comb begin
        old_choice = 0;
        new_choice = 0;
        for (int n=0;n<N;n++) begin
            if (before_valid[n]) old_choice = before_sign[n];
            if (after_valid[n]) new_choice = after_sign[n];
        end
    end
    logic change, correct, override_valid, override_sign;
    always_ff @(posedge clk) begin
        change <= |before_valid && old_choice!=base[4];
        correct <= old_choice==actual[4];
        override_valid <= |after_valid;
        override_sign <= new_choice;
    end
    wire [1:0] decision_slot = key_pc[5][1:0];
    wire [6:0] decision_index = key_pc[5][8:2];
    logic [3:0] move, is_return, is_call;
    wire conditional_op = branch_inst[31:26]>=6'h16;
    wire [3:0] active_slots = 4'b1111 << fetch_pc[3:2];
    logic [31:0] dest [0:3];
    for (genvar s = 0; s < 4; s++) begin : bank
        // A row marker resets four entries together. On the first
        // write after reset, discard all stale flags in that row.
        // The four presence bits themselves fit in a small LUTRAM.
        logic [31:0] active_rows;
        (* ram_style="distributed" *) logic [3:0] masks [0:31];
        wire [6:0] hint_write = ~train;
        wire [4:0] wr_row = hint_write[6:2];
        wire [3:0] wr_mask = active_rows[wr_row] ? masks[wr_row] : 4'd0;
        wire row_hit = active_rows[hint_addr[6:2]];
        wire slot_hit = masks[hint_addr[6:2]][hint_addr[1:0]];
        logic [HIGH:TAG_LSB] tags [0:SETS-1];
        logic [3:0] history [0:SETS-1];
        // Detect strict alternation locally. In a short loop the next
        // fetch can arrive before the pattern trainer finishes.
        logic [5:0] last_six [0:SETS-1];
        logic [33:0] destinations [0:SETS-1];
        logic [1:0] guide [0:SETS-1];
        logic [1:0] direction [0:SETS-1];
        logic [1:0] chooser [0:SETS-1];
        initial for (int n=0;n<SETS;n++) begin
            direction[n]=1;
            chooser[n]=2;
            history[n]=7;
            last_six[n]=0;
        end
        wire [1:0] trust = chooser[decision_index];
        wire [1:0] confidence = change ? count2(trust,correct) : trust;
        always_ff @(posedge clk) if (learn[5] && decision_slot==s) begin
            chooser[decision_index] <= confidence;
            direction[~decision_index] <= periodic ? {2{periodic_sign}} :
                                         confidence[1] && override_valid ? {2{override_sign}} : 2'b01;
        end
        wire [3:0] h = history[train];
        assign modal[s] = h[3];
        wire same = wr_mask[hint_write[1:0]] && tags[hint_write] == tag;
        wire [3:0] next = !same ? {taken, {3{!taken}}} :
                          taken ? (&h ? h : h + 1'b1) :
                                  (|h ? h - 1'b1 : h);
        wire alternates = (last_six[train]==6'b010101 && !taken) ||
                          (last_six[train]==6'b101010 && taken);
        wire use_pattern = conditional_op && !alternates;
        wire default_sign = !conditional_op || (alternates ? !taken : next[3]);
        wire train_bank = update && branch_pc[3:2] == s;
        always_ff @(posedge clk) begin
            if (!resetn) active_rows <= 0;
            else if (train_bank) begin
                active_rows[wr_row] <= 1;
                masks[wr_row] <= wr_mask | (4'd1 << hint_write[1:0]);
            end
            if (train_bank) begin
                tags[hint_write] <= tag;
                history[train] <= next;
                last_six[train] <= {last_six[train][4:0],taken};
                guide[hint_write] <= {default_sign,use_pattern};
                destinations[train] <= {call_op,ret_op,branch_target};
            end
        end
        wire fallback, consult;
        assign {fallback,consult} = guide[hint_addr];
        assign {is_call[s],is_return[s],dest[s]} = destinations[lookup];
        wire [1:0] advice = direction[hint_addr];
        wire positive = consult ? ((&advice) || (|advice && fallback)) : fallback;
        // The lookup splits across three parallel six-input LUTs:
        // three tag bits, two plus valid, and the direction vote with
        // the starting slot. No priority chain follows the tag match.
        wire [4:0] saved_tag = tags[hint_addr];
        (* keep="true" *) wire low_hit = saved_tag[2:0] == fetch_pc[TAG_LSB+:3];
        (* keep="true" *) wire high_hit = row_hit && slot_hit && saved_tag[4:3] == fetch_pc[HIGH-:2];
        (* keep="true" *) wire eligible = positive && active_slots[s];
        assign move[s] = low_hit && high_hit && eligible;
    end

    assign predict = |move;
    assign slot = {!(|move[1:0]) && |move[3:2],
                   !move[0] && (move[1] || (!move[2] && move[3]))};
    wire [3:0] first = {move[3] && !(|move[2:0]), move[2] && !(|move[1:0]),
                        move[1] && !move[0], move[0]};
    always_ff @(posedge clk) begin
        push <= resetn && accept_fetch && !recover && |(first & is_call);
        pop <= resetn && accept_fetch && !recover && |(first & is_return);
        predicted_call <= {fetch_pc[31:4],slot,2'b0};
    end
    wire [31:0] guess [0:3];
    for (genvar i=0; i<4; i++) begin : muxes
        assign guess[i] = is_return[i] && level!=0 ? return_pc : dest[i];
    end

    // Resolve each pair in parallel. Fold the fall-through into the
    // second pair so target always carries the next cached fetch PC.
    // The low pair only needs its second input when move[1] is set.
    wire [31:0] linear = {fetch_pc[31:4]+1'b1,4'b0};
    (* keep="true" *) wire [31:0] lower = move[0] ? guess[0] : guess[1];
    (* keep="true" *) wire [31:0] upper = move[2] ? guess[2] : move[3] ? guess[3] : linear;
    assign target = |move[1:0] ? lower : upper;

`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && update)
        assert (packet_pc[31:4] == branch_pc[31:4] && packet_pc[3:2] <= branch_pc[3:2])
            else $error("branch must be inside its fetch packet");
`endif
endmodule
