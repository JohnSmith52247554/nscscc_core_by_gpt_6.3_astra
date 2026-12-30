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

    logic [3:0] candidate, is_return;
    logic [31:0] dest [0:3];
    for (genvar s = 0; s < 4; s++) begin : bank
        logic [SETS-1:0] valid;
        logic [HIGH:TAG_LSB] tags [0:SETS-1];
        logic [1:0] history [0:SETS-1];
        logic [32:0] destinations [0:SETS-1];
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
                destinations[train] <= {ret_op, branch_target};
            end
        end
        assign {is_return[s],dest[s]} = destinations[lookup];
        assign candidate[s] = valid[lookup] && history[lookup][1] &&
                              tags[lookup] == fetch_pc[HIGH:TAG_LSB];
    end

    wire [3:0] move = candidate & (4'b1111 << fetch_pc[3:2]);
    wire [3:0] selected = {move[3] && !(|move[2:0]), move[2] && !(|move[1:0]),
                           move[1] && !move[0], move[0]};
    assign predict = |move;
    assign slot = {selected[3] | selected[2], selected[3] | selected[1]};
    wire [31:0] selected_dest [0:3];
    for (genvar i=0; i<4; i++) begin : muxes
        wire [31:0] guess = is_return[i] && depth!=0 ? ras[tos] : dest[i];
        assign selected_dest[i] = {32{selected[i]}} & guess;
    end
    assign target = selected_dest[0] | selected_dest[1] | selected_dest[2] | selected_dest[3];

`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && update)
        assert (packet_pc[31:4] == branch_pc[31:4] && packet_pc[3:2] <= branch_pc[3:2])
            else $error("branch must be inside its fetch packet");
`endif
endmodule
