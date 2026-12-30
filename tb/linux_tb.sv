// Observation wrapper only. No CPU state is written by the testbench.
module linux_tb(
    input logic aclk, aresetn,
    input logic [7:0] intrpt,
    output logic [3:0] arid, awid, wid,
    output logic [31:0] araddr, awaddr, wdata,
    output logic [7:0] arlen, awlen,
    output logic [2:0] arsize, awsize,
    output logic [1:0] arburst, awburst,
    output logic arvalid, rready, awvalid, wvalid, wlast, bready,
    output logic [3:0] wstrb,
    input logic arready, rvalid, rlast, awready, wready, bvalid,
    input logic [3:0] rid, bid,
    input logic [31:0] rdata,
    output logic retire0, retire1, retire2,
    output logic [31:0] pc0, ins0, pc1, ins1, pc2, ins2,
    output logic [1:0] loop_extra,
    output logic [31:0] loop_last_pc,
    output logic exception, user_mode,
    output logic [5:0] cause,
    output logic [31:0] epc, badv
);
    core_top cpu(
        .arlock(), .arcache(), .arprot(), .awlock(), .awcache(), .awprot(),
        .break_point(1'b0), .infor_flag(1'b0), .reg_num(5'b0), .rresp(2'b0), .bresp(2'b0),
        .ws_valid(), .rf_rdata(), .debug0_wb_pc(), .debug0_wb_rf_wen(),
        .debug0_wb_rf_wnum(), .debug0_wb_rf_wdata(), .*
    );

    assign loop_extra = {1'b0,cpu.middle_jump || cpu.final_jump}+{1'b0,cpu.group_end};
    assign loop_last_pc = cpu.group_end ? cpu.stream.test.pc : cpu.stream.jump.pc;
    assign retire0 = cpu.retire0;
    assign retire1 = cpu.retire1;
    assign retire2 = cpu.retire2;
    assign pc2 = cpu.pc2;
    assign ins2 = cpu.ins2;
    assign pc0 = cpu.pc0;
    assign pc1 = cpu.pc1;
    assign ins0 = cpu.ins0;
    assign ins1 = cpu.ins1;
    assign exception = cpu.priv.exc;
    // Privilege changes at commit. Delay the pre-commit PLV together with
    // the retiring instructions through the P and W pipeline registers.
    logic pending_user;
    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            pending_user <= 0;
            user_mode <= 0;
        end else if (!cpu.d_busy) begin
            pending_user <= cpu.priv.user_mode;
            user_mode <= pending_user;
        end
    end
    assign cause = cpu.priv.ecode;
    assign epc = cpu.priv.epc;
    assign badv = cpu.priv.badv;
endmodule
