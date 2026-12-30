module predictor_tb;
    bit clk, resetn, update, taken;
    bit [31:0] fetch_pc, packet_pc, branch_pc, branch_inst, branch_target;
    wire predict;
    wire [1:0] slot;
    wire [31:0] target;
    predictor dut(.*);

    task automatic tick;
        #2 clk = 1;
        #2 clk = 0;
        #1;
    endtask
    task automatic train(input logic [31:0] pc, instruction, to, input logic direction);
        packet_pc = pc & ~15;
        branch_pc = pc;
        branch_inst = instruction;
        branch_target = to;
        taken = direction;
        update = 1;
        tick();
        update = 0;
    endtask
    task automatic check(input logic [31:0] from, input integer expected_slot, input logic [31:0] to);
        fetch_pc = from;
        #1;
        if (predict !== (expected_slot >= 0) ||
            (predict && (slot !== expected_slot[1:0] || target !== to)))
            $fatal(1, "fetch %h, predicted=%b slot=%d to %h", from, predict, slot, target);
    endtask
    initial begin
        tick();
        resetn = 1;
        check('h100, -1, 0);
        train('h10c, 'h5000_0000, 'h180, 1);
        train('h104, 'h5800_0000, 'h1c0, 1);
        check('h100, 1, 'h1c0);
        check('h104, 1, 'h1c0);
        check('h108, 3, 'h180);
        check('h10c, 3, 'h180);
        train('h104, 'h5800_0000, 'h1c0, 1);
        train('h104, 'h5800_0000, 'h1c0, 0);
        check('h100, 1, 'h1c0);
        train('h104, 'h5800_0000, 'h1c0, 0);
        check('h100, 3, 'h180);
        train('h9104, 'h5800_0000, 'h91c0, 1);
        check('h100, 3, 'h180);
        check('h9100, 1, 'h91c0);
        train('h30c, 'h4c00_0020, 'h200, 1);
        check('h300, 3, 'h200);
        train('h504, 'h5400_0000, 'h300, 1);
        train('h608, 'h4c00_0061, 'h300, 1);
        check('h300, 3, 'h60c);
        train('h30c, 'h4c00_0020, 'h60c, 1);
        check('h300, 3, 'h508);
        train('h30c, 'h4c00_0020, 'h508, 1);
        for (int i=0; i<17; i++) train('h1000+i*4, 'h5400_0000, 'h300, 1);
        for (int i=17; i>1; i--) begin
            check('h30c, 3, 'h1000+i*4);
            train('h30c, 'h4c00_0020, 'h1000+i*4, 1);
        end
        resetn = 0;
        tick();
        check('h300,-1,0);
        $display("predictor_tb passed");
        $finish;
    end
endmodule
