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

    // RAS changes only on resolved branches. On overflow discard the oldest
    // entry, on underflow keep the last indirect destination from the BTB.
    logic [31:0] ras [0:15];
    logic [3:0] tos;
    logic [4:0] depth;
    always_ff @(posedge clk) begin
        if (!resetn) begin
            tos <= 0;
            depth <= 0;
        end else if (update && taken) begin
            if (call_op) begin
                ras[tos + 4'd1] <= branch_pc + 4;
                tos <= tos + 1'b1;
                if (!depth[4]) depth <= depth + 1'b1;
            end else if (ret_op && depth != 0) begin
                tos <= tos - 1'b1;
                depth <= depth - 1'b1;
            end
        end
    end

    // Each conditional branch owns a seven-bit local outcome history.
    // Resolve its next pattern in the training pipeline, leaving only
    // the per-PC direction lookup on the fetch path.
    logic pattern_update, actual;
    logic [31:0] pattern_pc;
    always_ff @(posedge clk) begin
        pattern_update <= resetn && update && branch_inst[31:26]>=6'h16;
        pattern_pc <= branch_pc;
        actual <= taken;
    end
    wire [SET_BITS-1:0] local_pc = pattern_pc[TAG_LSB-1:4];
    wire [1:0] bucket = pattern_pc[5:4] ^ pattern_pc[8:7] ^ pattern_pc[11:10];
    logic [3:0] move, is_return;
    wire [3:0] active_slots = 4'b1111 << fetch_pc[3:2];
    logic [31:0] dest [0:3];
    for (genvar s = 0; s < 4; s++) begin : bank
        logic [SETS-1:0] valid;
        logic [HIGH:TAG_LSB] tags [0:SETS-1];
        logic [1:0] history [0:SETS-1];
        logic [34:0] destinations [0:SETS-1];
        logic [6:0] outcomes [0:SETS-1];
        (* ram_style="distributed" *) logic [1:0] patterns [0:511];
        logic [1:0] direction [0:SETS-1];
        initial begin
            for (int n=0;n<SETS;n++) begin
                outcomes[n]=0;
                direction[n]=1;
            end
            for (int n=0;n<512;n++) patterns[n]=1;
        end
        wire [6:0] past = outcomes[local_pc];
        wire [6:0] recent = {past[5:0],actual};
        wire learn = pattern_update && pattern_pc[3:2]==s;
        logic [8:0] prev_key, next_key, save_key;
        logic [SET_BITS-1:0] index1,index2;
        logic valid1,valid2,taken1,taken2,same_pattern;
        logic [1:0] prior, likely;
        wire [1:0] adjusted = taken2 ? (&prior ? prior : prior+1'b1) :
                                       (|prior ? prior-1'b1 : prior);
        always_ff @(posedge clk) begin
            if (learn) outcomes[local_pc] <= recent;
            prev_key <= {bucket,past};
            next_key <= {bucket,recent};
            valid1 <= resetn && learn;
            taken1 <= actual;
            index1 <= local_pc;

            prior <= patterns[prev_key];
            likely <= patterns[next_key];
            same_pattern <= prev_key==next_key;
            save_key <= prev_key;
            valid2 <= resetn && valid1;
            taken2 <= taken1;
            index2 <= index1;

            if (valid2) begin
                patterns[save_key] <= adjusted;
                direction[index2] <= same_pattern ? adjusted : likely;
            end
        end
        wire [1:0] h = history[train];
        wire same = valid[train] && tags[train] == tag;
        wire [1:0] next = !same ? {taken, !taken} :
                          taken ? (&h ? 2'd3 : h + 1'b1) :
                                  (|h ? h - 1'b1 : 2'd0);
        wire train_bank = update && branch_pc[3:2] == s;
        always_ff @(posedge clk) begin
            if (!resetn) valid <= 0;
            else if (train_bank) valid[train] <= 1;
            if (train_bank) begin
                tags[train] <= tag;
                history[train] <= next;
                // Keep the two-bit saturating counter local to the
                // write port. Fetch only needs the updated sign bit.
                destinations[train] <= {next[1],branch_inst[31:26]>=6'h16,ret_op,branch_target};
            end
        end
        wire fallback, conditional;
        assign {fallback,conditional,is_return[s],dest[s]} = destinations[lookup];
        wire [1:0] advice = direction[lookup];
        wire positive = !conditional || (&advice) || (|advice && fallback);
        // The lookup splits across three parallel six-input LUTs:
        // three tag bits, two plus valid, and the direction vote with
        // the starting slot. No priority chain follows the tag match.
        wire [4:0] saved_tag = tags[lookup];
        (* keep="true" *) wire low_hit = saved_tag[2:0] == fetch_pc[TAG_LSB+:3];
        (* keep="true" *) wire high_hit = valid[lookup] && saved_tag[4:3] == fetch_pc[HIGH-:2];
        (* keep="true" *) wire eligible = positive && active_slots[s];
        assign move[s] = low_hit && high_hit && eligible;
    end

    assign predict = |move;
    assign slot = {!(|move[1:0]) && |move[3:2],
                   !move[0] && (move[1] || (!move[2] && move[3]))};
    wire [31:0] guess [0:3];
    for (genvar i=0; i<4; i++) begin : muxes
        assign guess[i] = is_return[i] && depth!=0 ? ras[tos] : dest[i];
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
