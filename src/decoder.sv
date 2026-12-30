// LA32R. Unused register operands always select r0, also for instructions
// with embedded opcode bits in a register field (CSR, cache, counter, TLB).
module decoder (
    input  logic [31:0] inst,
    output logic [4:0]  ra, rb, dest,
    output logic [31:0] imm,
    output logic [3:0]  alu,
    output logic use_pc, use_imm, mem, store, branch, system_op,
    output logic privileged_op, illegal, md,
    output logic [2:0] mdop
);
    wire [4:0] rj = inst[9:5], rk = inst[14:10], rd = inst[4:0];
    wire [5:0]  op6  = inst[31:26];
    wire [9:0]  op10 = inst[31:22];
    wire [16:0] op17 = inst[31:15];

    wire add_w = op17 == 17'h020;
    wire sub_w = op17 == 17'h022;
    wire slt   = op17 == 17'h024;
    wire sltu  = op17 == 17'h025;
    wire nor_w = op17 == 17'h028;
    wire and_w = op17 == 17'h029;
    wire or_w  = op17 == 17'h02a;
    wire xor_w = op17 == 17'h02b;
    wire sll_w = op17 == 17'h02e;
    wire srl_w = op17 == 17'h02f;
    wire sra_w = op17 == 17'h030;
    wire reg_alu = add_w | sub_w | slt | sltu | nor_w | and_w | or_w | xor_w |
                   sll_w | srl_w | sra_w;

    wire slli = op17 == 17'h081;
    wire srli = op17 == 17'h089;
    wire srai = op17 == 17'h091;
    wire shift_imm = slli | srli | srai;
    wire slti  = op10 == 10'h008;
    wire sltui = op10 == 10'h009;
    wire addi  = op10 == 10'h00a;
    wire andi  = op10 == 10'h00d;
    wire ori   = op10 == 10'h00e;
    wire xori  = op10 == 10'h00f;
    wire logic_imm = andi | ori | xori;
    wire imm_alu = addi | slti | sltui | logic_imm | shift_imm;
    wire lu12i = inst[31:25] == 7'h0a;
    wire pcaddu12i = inst[31:25] == 7'h0e;
    wire upper = lu12i | pcaddu12i;

    // Operations sharing a datapath have the same control code for both formats.
    assign alu = ({4{sub_w}}       & 4'd1) | ({4{slt | slti}}   & 4'd2) |
                 ({4{sltu | sltui}} & 4'd3) | ({4{nor_w}}        & 4'd4) |
                 ({4{and_w | andi}} & 4'd5) | ({4{or_w | ori}}   & 4'd6) |
                 ({4{xor_w | xori}} & 4'd7) | ({4{sll_w | slli}} & 4'd8) |
                 ({4{srl_w | srli}} & 4'd9) | ({4{sra_w | srai}} & 4'd10);

    wire mul = op17 == 17'h038 | op17 == 17'h039 | op17 == 17'h03a;
    wire div = inst[31:17] == 15'h010;
    assign md = mul | div;
    assign mdop = {div, inst[16:15]};

    wire load  = op10 == 10'ha0 | op10 == 10'ha1 | op10 == 10'ha2 |
                 op10 == 10'ha8 | op10 == 10'ha9;
    wire write_mem = op10 == 10'ha4 | op10 == 10'ha5 | op10 == 10'ha6;
    wire llsc = inst[31:25] == 7'h10;
    assign store = write_mem | (llsc & inst[24]);
    assign mem = load | write_mem | llsc;

    wire jirl = op6 == 6'h13;
    wire b    = op6 == 6'h14;
    wire bl   = op6 == 6'h15;
    wire conditional = op6 == 6'h16 | op6 == 6'h17 | op6 == 6'h18 |
                       op6 == 6'h19 | op6 == 6'h1a | op6 == 6'h1b;
    assign branch = jirl | b | bl | conditional;

    wire csr    = inst[31:24] == 8'h04;
    wire cpucfg = inst[31:10] == 22'h01b;
    wire cntid  = inst[31:10] == 22'h018 && rd == 0;
    wire cntval = (inst[31:10] == 22'h018 || inst[31:10] == 22'h019) && rj == 0;
    wire cacop  = op10 == 10'h018;
    wire preld  = op10 == 10'h0ab;
    wire tlb    = inst == 32'h0648_2800 | inst == 32'h0648_2c00 |
                  inst == 32'h0648_3000 | inst == 32'h0648_3400;
    wire ertn   = inst == 32'h0648_3800;
    wire idle   = op17 == 17'hc91;
    wire invtlb = op17 == 17'hc93 && rd <= 6;
    wire barrier = op17 == 17'h70e4 | op17 == 17'h70e5;
    wire trap = op17 == 17'h054 | op17 == 17'h056;

    assign privileged_op = csr | tlb | ertn | idle | invtlb | (cacop && rd[4:3] != 2);
    wire sys = csr | tlb | ertn | idle | invtlb | cacop | preld | cpucfg |
               cntid | cntval | llsc | barrier | trap;
    assign illegal = !(sys | mem | branch | md | reg_alu | imm_alu | upper);
    assign system_op = sys | illegal;

    wire uses_rj = reg_alu | md | imm_alu | mem | conditional | jirl | cpucfg |
                   cacop | preld | invtlb | (csr && rj > 1);
    wire uses_rk = reg_alu | md | invtlb;
    wire reads_rd = store | conditional | (csr && rj != 0);
    wire writes_rd = reg_alu | md | imm_alu | upper | load | llsc | jirl |
                     csr | cpucfg | cntval;
    assign ra = uses_rj ? rj : 5'b0;
    assign rb = ({5{uses_rk}} & rk) | ({5{reads_rd}} & rd);
    assign dest = ({5{writes_rd}} & rd) | ({5{cntid}} & rj) | {4'b0, bl};

    // SLTUI compares unsigned operands but sign extends its 12-bit immediate.
    wire signed12 = slti | sltui | addi | load | write_mem | cacop | preld;
    assign use_pc = pcaddu12i;
    assign use_imm = imm_alu | upper | mem | cacop | preld;
    assign imm =
        ({32{shift_imm}}          & {27'b0, rk}) |
        ({32{logic_imm}}          & {20'b0, inst[21:10]}) |
        ({32{signed12}}           & {{20{inst[21]}}, inst[21:10]}) |
        ({32{upper}}              & {inst[24:5], 12'b0}) |
        ({32{llsc}}               & {{16{inst[23]}}, inst[23:10], 2'b0}) |
        ({32{conditional | jirl}} & {{14{inst[25]}}, inst[25:10], 2'b0}) |
        ({32{b | bl}}             & {{4{inst[9]}}, inst[9:0], inst[25:10], 2'b0});
endmodule
