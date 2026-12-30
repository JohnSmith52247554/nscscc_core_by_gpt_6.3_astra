// LA32R dual-issue core. Pipeline registers carry complete instruction
// identity so the verification interface never counts speculative work.
module core_top (
    input  logic        aclk,
    input  logic        aresetn,
    output logic [3:0]  arid,
    output logic [31:0] araddr,
    output logic [7:0]  arlen,
    output logic [2:0]  arsize,
    output logic [1:0]  arburst,
    output logic [1:0]  arlock,
    output logic [3:0]  arcache,
    output logic [2:0]  arprot,
    output logic        arvalid,
    input  logic        arready,
    input  logic [3:0]  rid,
    input  logic [31:0] rdata,
    input  logic [1:0]  rresp,
    input  logic        rlast,
    input  logic        rvalid,
    output logic        rready,
    output logic [3:0]  awid,
    output logic [31:0] awaddr,
    output logic [7:0]  awlen,
    output logic [2:0]  awsize,
    output logic [1:0]  awburst,
    output logic [1:0]  awlock,
    output logic [3:0]  awcache,
    output logic [2:0]  awprot,
    output logic        awvalid,
    input  logic        awready,
    output logic [3:0]  wid,
    output logic [31:0] wdata,
    output logic [3:0]  wstrb,
    output logic        wlast,
    output logic        wvalid,
    input  logic        wready,
    input  logic [3:0]  bid,
    input  logic [1:0]  bresp,
    input  logic        bvalid,
    output logic        bready,

    input  logic break_point, infor_flag,
    input  logic [4:0] reg_num,
    input  logic [7:0] intrpt,
    output logic ws_valid,
    output logic [31:0] rf_rdata,
    output logic [31:0] debug0_wb_pc,
    output logic [3:0] debug0_wb_rf_wen,
    output logic [4:0] debug0_wb_rf_wnum,
    output logic [31:0] debug0_wb_rf_wdata
);
    wire clk = aclk;
    wire resetn = aresetn;
    wire i_req, i_line, i_accept, i_valid, i_last;
    wire [31:0] i_addr, i_data;
    wire d_req, d_line, d_write, d_accept, d_valid, d_last, d_next;
    wire [1:0] d_size;
    wire [31:0] d_addr, d_wdata, d_data;
    wire [3:0] d_strb;
    wire m_req, m_line, m_write, m_accept, m_valid, m_last, m_next;
    wire [1:0] m_size;
    wire [31:0] m_addr, m_wdata, m_data;
    wire [3:0] m_strb;
    axi_master bus(.d_req(m_req),.d_line(m_line),.d_write(m_write),
                   .d_accept(m_accept),.d_valid(m_valid),.d_last(m_last),
                   .d_next(m_next),.d_size(m_size),.d_addr(m_addr),
                   .d_wdata(m_wdata),.d_data(m_data),.d_strb(m_strb),.*);

    typedef struct packed {
        logic [31:0] pc, inst, npc, packet_pc, imm;
        logic [6:0] fault;
        logic [4:0] ra,rb,dest;
        logic [3:0] alu;
        logic sequential,use_pc,use_imm,mem,store,branch,sys,kernel,illegal,md;
        logic [2:0] mdop;
    } decoded_t;
    typedef struct packed {
        logic [31:0] pc, inst, value;
        logic [4:0] dest;
        logic valid;
    } result_t;
    logic [31:0] iva, ipa, dva, dpa;
    logic [6:0] ifault,dfault;
    logic icached, idirect, dcached, i_busy, d_busy, redirect, update;
    logic [31:0] redirect_pc, packet_pc, branch_pc, branch_inst, branch_target;
    logic taken;
    logic [1:0] pop;
    logic [2:0] icmd,dcmd;
    logic fv0,fv1,iwait,dwait;
    // Cache maintenance and subsequent misses cannot issue on adjacent
    // cycles. Synchronously discard prefetched lines in that gap.
    logic pf_kill;
    always_ff @(posedge clk) pf_kill <= resetn && (|icmd || |dcmd);
    stream_read prefetch(.invalidate(pf_kill),.*);
    typedef struct packed {
        logic [31:0] pc, inst, npc, packet_pc;
        logic [6:0] fault;
    } raw_t;
    raw_t raw[0:1], fd[0:1];
    logic [1:0] ndec;
    decoded_t f[0:1];
    wire [31:0] fetched [0:1];
    logic [31:0] op_addr;
    logic fence_i, ic_ready;
    wire drain_ic;
    // While a maintenance operation is waiting, stop initiating new
    // instruction fills. This takes the tag lookup out of the global stall.
    always_ff @(posedge clk) begin
        if (!resetn || advance) ic_ready <= 0;
        else if (drain_ic && !i_busy) ic_ready <= 1;
    end
    logic train, train_taken;
    logic [31:0] train_pkt, train_pc, train_inst, train_target;
    frontend fe(.update(train),.taken(train_taken),.branch_pc(train_pc),
        .branch_inst(train_inst),.branch_target(train_target),.packet_pc(train_pkt),
        .fence_i(fence_i || drain_ic),.valid0(fv0),.valid1(fv1),.iop_addr(op_addr),
        .pc0(raw[0].pc),.pc1(raw[1].pc),.inst0(raw[0].inst),.inst1(raw[1].inst),
        .pkt0(raw[0].packet_pc),.pkt1(raw[1].packet_pc),
        .next0(raw[0].npc),.next1(raw[1].npc),.fault0(raw[0].fault),.fault1(raw[1].fault),.*);
    for (genvar l=0;l<2;l++) begin: dec
        assign fetched[l] = fd[l].inst;
        assign f[l].sequential = fd[l].npc == fd[l].pc+4;
        assign f[l].inst = fd[l].inst;
        assign f[l].pc = fd[l].pc;
        assign f[l].packet_pc = fd[l].packet_pc;
        assign f[l].npc = fd[l].npc;
        assign f[l].fault = fd[l].fault;
        decoder d(.inst(fetched[l]),.ra(f[l].ra),.rb(f[l].rb),.dest(f[l].dest),
                  .imm(f[l].imm),.alu(f[l].alu),.use_pc(f[l].use_pc),
                  .use_imm(f[l].use_imm),.mem(f[l].mem),.store(f[l].store),
                  .branch(f[l].branch),.system_op(f[l].sys),.privileged_op(f[l].kernel),
                  .illegal(f[l].illegal),.md(f[l].md),.mdop(f[l].mdop));
    end

    // Independent issue queue. It can accept a fetch pair while the integer
    // pipeline is stalled on memory or an inter-instruction dependency.
    decoded_t queue [0:3];
    logic [1:0] qhead,qtail;
    logic [2:0] qcount;
    logic [1:0] issue;
    wire [1:0] h1 = qhead + 1'b1;
    decoded_t q0,q1;
    // Source numbers arrive on the RF and hazard comparators via one
    // 4:1 mux. Avoid cascading two LUTRAM reads on that short loop.
    typedef struct packed { logic [4:0] ra,rb,dest; } regs_t;
    (* ram_style="registers" *) regs_t ids [0:3];
    always_comb begin
        q0 = queue[qhead];
        q1 = queue[h1];
        {q0.ra,q0.rb,q0.dest} = ids[qhead];
        unique case (qhead)
            2'd0: {q1.ra,q1.rb,q1.dest} = ids[1];
            2'd1: {q1.ra,q1.rb,q1.dest} = ids[2];
            2'd2: {q1.ra,q1.rb,q1.dest} = ids[3];
            2'd3: {q1.ra,q1.rb,q1.dest} = ids[0];
        endcase
    end
    // A small elastic buffer isolates the fetch word selector from decode.
    wire accept = qcount+{1'b0,ndec} <= 4;
    assign pop = !accept || !fv0 ? 0 : fv1 ? 2 : 1;
    wire [1:0] push = accept ? ndec : 0;
    always_ff @(posedge clk) begin
        if (accept) begin
            fd[0] <= raw[0];
            fd[1] <= raw[1];
        end
        if (!resetn || redirect) ndec <= 0;
        else if (accept) ndec <= pop;
        for (int i=0;i<4;i++) begin
            if (push!=0 && qtail==i[1:0]) ids[i] <= {f[0].ra,f[0].rb,f[0].dest};
            if (push==2 && qtail+2'd1==i[1:0]) ids[i] <= {f[1].ra,f[1].rb,f[1].dest};
        end
        if (push!=0) queue[qtail] <= f[0];
        if (push==2) queue[qtail+2'd1] <= f[1];
    end
    wire [2:0] qtotal = qcount+{1'b0,push};
    always_ff @(posedge clk) begin
        if (!resetn || redirect) begin
            qhead<=0;
            qtail<=0;
            qcount<=0;
        end else begin
            qhead <= issue==2 ? qhead+2'd2 : issue==1 ? h1 : qhead;
            qtail <= qtail+push;
            qcount <= issue==2 ? qtotal-2 : issue==1 ? qtotal-1 : qtotal;
        end
    end

    decoded_t x0,x1,m0,m1;
    logic xv0,xv1,mv0,mv1;
    logic [31:0] ma, mb, mr0,mr1;
    result_t p0,p1,w0,w1;
    logic [1:0] byte_index, sign_index;
    logic pbyte, pword, sign_enable, pload, planesel, pmul;
    wire retire0 = w0.valid;
    wire retire1 = w1.valid;
    wire [31:0] pc0 = w0.pc, pc1 = w1.pc;
    wire [31:0] ins0 = w0.inst, ins1 = w1.inst;
    assign debug0_wb_pc = retire0 ? pc0 : 0;
    assign debug0_wb_rf_wen = {4{retire0 && w0.dest!=0}};
    assign debug0_wb_rf_wnum = w0.dest;
    assign debug0_wb_rf_wdata = w0.value;
    assign ws_valid = retire0;
    assign rf_rdata = 0;

    // A live-value table selects the last writer for a register. Reads
    // are combinational, each bank has one write port. Slot 1 is younger.
    (* ram_style="distributed" *) logic [31:0] rf0 [0:31], rf1 [0:31];
    logic [31:0] live;
    always_ff @(posedge clk) begin
        if (retire0 && w0.dest!=0) rf0[w0.dest] <= w0.value;
        if (retire1 && w1.dest!=0) rf1[w1.dest] <= w1.value;
        if (!resetn) live <= 0;
        else begin
            if (retire0) live[w0.dest] <= 0;
            if (retire1) live[w1.dest] <= 1;
        end
    end
    // Compute forwarding tags during issue. The execute stage has only
    // one parallel mux before each arithmetic unit, no priority compares.
    typedef struct packed {
        logic use_rf;
        logic [5:0] bypass;
        logic [31:0] value;
    } source_t;
    function automatic source_t operand(input logic [4:0] n);
        logic [5:0] v;
        begin
            v = {xv1 && x1.dest==n, xv0 && x0.dest==n,
                 mv1 && m1.dest==n, mv0 && m0.dest==n,
                 p1.valid && p1.dest==n, p0.valid && p0.dest==n};
            for (int j=0;j<6;j++)
                operand.bypass[j] = n!=0 && v[j] && !(|(v>>(j+1)));
            operand.use_rf = n==0 || !(|v);
            if (n==0) operand.value=0;
            else if (w1.valid && w1.dest==n) operand.value=w1.value;
            else if (w0.valid && w0.dest==n) operand.value=w0.value;
            else operand.value=live[n] ? rf1[n] : rf0[n];
        end
    endfunction
    function automatic logic [31:0] forward(input source_t s);
        forward = ({32{s.bypass[5]}} & mr1) | ({32{s.bypass[4]}} & mr0) |
                  ({32{s.bypass[3]}} & p1.value) | ({32{s.bypass[2]}} & p0.value) |
                  ({32{s.bypass[1]}} & w1.value) | ({32{s.bypass[0]}} & w0.value) |
                  ({32{s.use_rf}} & s.value);
    endfunction
    source_t sa0,sb0,sa1,sb1;
    logic [31:0] a0,b0,a1,b1;
    always_comb begin
        a0=forward(sa0);
        b0=forward(sb0);
        a1=forward(sa1);
        b1=forward(sb1);
    end
    // Choose immediate and PC operands in the register read stage.
    // Stores and privileged instructions retain the original data path.
    function automatic source_t read_a(input decoded_t op);
        read_a = op.use_pc ? {1'b1,6'b0,op.pc} : operand(op.ra);
    endfunction
    function automatic source_t read_b(input decoded_t op);
        read_b = op.use_imm && !op.mem && !op.sys ?
                 {1'b1,6'b0,op.imm} : operand(op.rb);
    endfunction
    logic advance,sleeping;
    always_ff @(posedge clk) begin
        if (advance) begin
            sa0 <= read_a(q0);
            sb0 <= read_b(q0);
            sa1 <= read_a(q1);
            sb1 <= read_b(q1);
        end else begin
            // Older writes may retire even while this packet is stopped.
            sa0 <= {1'b1,6'b0,a0};
            sb0 <= {1'b1,6'b0,b0};
            sa1 <= {1'b1,6'b0,a1};
            sb1 <= {1'b1,6'b0,b1};
        end
    end

    // A late operand is supplied either by the preceding load or by the
    // older ALU in the same pair. Store data can also use this path.
    typedef struct packed {
        logic [1:0] prev_a,prev_b;
        logic load_a,load_b,pair_a,pair_b,second_a,second_b;
    } late_t;
    late_t l0,l1,xl0,xl1,ml0,ml1;
    function automatic logic depends(input decoded_t op, input logic [4:0] dest);
        depends = dest!=0 && (op.ra==dest || op.rb==dest);
    endfunction
    // A low multiply and an integer load share the late-result path.
    function automatic logic fast_mul(input decoded_t op);
        fast_mul = op.md && op.mdop==0;
    endfunction
    function automatic logic delayed_load(input logic [4:0] n);
        delayed_load = n!=0 && !(xv0 && x0.dest==n) && !(xv1 && x1.dest==n) &&
                       ((mv0 && ((m0.mem && !m0.store) || fast_mul(m0)) && m0.dest==n && !(mv1 && m1.dest==n)) ||
                        (mv1 && m1.mem && m1.dest==n));
    endfunction
    // An ALU that itself consumed a late operand can forward its
    // result from P into the next instruction's late ALU in M.
    logic xl0_used,xl1_used;
    always_ff @(posedge clk) if (advance) begin
        xl0_used <= |l0;
        xl1_used <= |l1;
    end
    function automatic logic [1:0] prev_alu(input logic [4:0] n);
        prev_alu[1] = n!=0 && xv1 && x1.dest==n && xl1_used;
        prev_alu[0] = n!=0 && xv0 && x0.dest==n && xl0_used && !(xv1 && x1.dest==n);
    endfunction
    wire dual_x = xv1 && x0.mem && x1.mem;
    wire dual_m = mv1 && m0.mem && m1.mem;
    function automatic logic second(input logic [4:0] n);
        second = dual_m && m1.dest==n;
    endfunction
    function automatic logic blocked(input decoded_t op,input late_t l);
        blocked = (xv0 && (x0.mem || x0.sys || x0.md) && depends(op,x0.dest)) ||
                  (xv1 && x1.mem && depends(op,x1.dest)) ||
                  ((op.sys || (op.md && (!fast_mul(op) || l.second_a || l.second_b || |l.prev_a || |l.prev_b)) ||
                    op.inst[31:26]==6'h13) && |l) ||
                  (op.mem && (l.load_a || l.pair_a || |l.prev_a));
    endfunction
    // Conditional branches may consume a load in the same packet or
    // the preceding packet. They compare when the load reaches W.
    function automatic logic load_x(input logic [4:0] n);
        load_x = n!=0 && ((xv1 && x1.mem && !x1.store && x1.dest==n) ||
                (xv0 && ((x0.mem && !x0.store) || fast_mul(x0)) && x0.dest==n && !(xv1 && x1.dest==n)));
    endfunction
    wire xfused = xv1 && x0.mem && x1.branch && (xl1.pair_a || xl1.pair_b);
    wire fuse_pair = q0.mem && !q0.store && q1.branch && q1.inst[31:26]>=6'h16;
    logic [1:0] near_args;
    // A consumer can remain at the queue head as the producer advances.
    // Re-evaluate on a changing producer even when source numbers stay fixed.
    always_comb near_args = {load_x(q0.ra),load_x(q0.rb)};
    wire near_branch = !xfused && q0.branch && q0.inst[31:26]>=6'h16 && |near_args;
    // Paired branch and memory operations use the early comparator.
    // Registered outcome and target checks suppress a wrong-path access
    // before the translation and exception checks in M.
    logic early_taken, wrong_target0, wrong_target1;
    wire memory_safe = !near_branch && !(|l0) && q0.inst[31:26]!=6'h13;
    logic [1:0] xnear, mnear;
    function automatic logic store_after_load(input decoded_t op, input late_t l);
        store_after_load = !(dual_x && op.rb==x1.dest) && op.store && !op.sys && !l.pair_b && load_x(op.rb) &&
                           !load_x(op.ra) && !l.load_a && !l.pair_a && !(|l.prev_a);
    endfunction
    logic xstore, mstore, xstore1;
    logic [1:0] xslot,m_slot;
    // Equal upper offsets bound the distance to less than a cache line.
    // A mismatch of address bit 6 then detects all line crossings.
    wire two_reads = q0.inst[31:22]==10'ha2 && q1.inst[31:22]==10'ha2 &&
                      q0.ra==q1.ra && q0.imm[31:6]==q1.imm[31:6] &&
                      q0.imm[1:0]==q1.imm[1:0];
    logic [6:0] address2;
    logic pair_ok;
    // An add followed by a zero-offset memory operation needs only one
    // address adder. Both instructions still carry their own PC.
    wire address_pair = q1.mem && q1.imm==0 && l1.pair_a && !q0.branch &&
                        q0.alu==0 && !q0.md && !q0.mem && !(|l0) &&
                        (!q1.store || l1.pair_b || q1.rb==0 ||
                         (!(xv0 && (x0.mem || x0.sys || x0.md) && x0.dest==q1.rb) &&
                          !(xv1 && x1.mem && x1.dest==q1.rb)));
    logic x_address_pair;
    wire irq;
    always_comb begin
        l0 = {prev_alu(q0.ra),prev_alu(q0.rb),delayed_load(q0.ra),delayed_load(q0.rb),4'b0};
        l0.second_a = l0.load_a && second(q0.ra);
        l0.second_b = l0.load_b && second(q0.rb);
        l1.pair_a = q0.dest!=0 && q1.ra==q0.dest;
        l1.pair_b = q0.dest!=0 && q1.rb==q0.dest;
        l1.prev_a = l1.pair_a ? 0 : prev_alu(q1.ra);
        l1.prev_b = l1.pair_b ? 0 : prev_alu(q1.rb);
        l1.load_a = !l1.pair_a && delayed_load(q1.ra);
        l1.load_b = !l1.pair_b && delayed_load(q1.rb);
        l1.second_a = l1.load_a && second(q1.ra);
        l1.second_b = l1.load_b && second(q1.rb);
    end
    always_comb begin
        pair_ok = qcount>=2 && !q0.sys && !q1.sys && !q0.fault[6] && !q1.fault[6]
               && (!q0.md || fast_mul(q0)) && !q1.md
               && !(q0.branch && (q1.branch || (q1.mem && !memory_safe)))
               && (two_reads || !((q0.mem || q0.md) && q1.mem))
               && (q0.branch || q0.sequential) && (fuse_pair || !((q0.mem || q0.md || |l0) && (l1.pair_a || l1.pair_b)))
               && !(xfused && q1.mem) && (!near_branch || q1.sequential);
        issue = (!advance || (sleeping && !irq) || qcount==0 ||
                 (xfused && (q0.mem || q0.sys || q0.md || q0.fault[6])) ||
                 (!near_branch && !store_after_load(q0,l0) && blocked(q0,l0))) ?
                        0 : (pair_ok && (address_pair || !blocked(q1,l1) || store_after_load(q1,l1))) ? 2 : 1;
    end

    function automatic logic [31:0] alu(input decoded_t op, input logic [31:0] a,b);
        logic [31:0] u,v;
        begin
            u=a;
            v=b;
            case(op.alu)
                1: alu=u-v;
                2: alu={31'b0,$signed(u)<$signed(v)};
                3: alu={31'b0,u<v};
                4: alu=~(u|v);
                5: alu=u&v;
                6: alu=u|v;
                7: alu=u^v;
                8: alu=u<<v[4:0];
                9: alu=u>>v[4:0];
                10: alu=$signed(u)>>>v[4:0];
                default: alu=u+v;
            endcase
            if (op.branch) alu=op.pc+4;
        end
    endfunction
    function automatic logic condition(input logic [5:0] op, input logic [31:0] a,b);
        logic lt, eq;
        begin
            lt = {a[31]^!op[1],a[30:0]} < {b[31]^!op[1],b[30:0]};
            eq = a==b;
            condition = op<6'h16 || ((op[3] ? lt : eq) ^ op[0]);
        end
    endfunction
    wire [31:0] xr0=alu(x0,a0,b0), xr1=alu(x1,a1,b1);
    wire [31:0] btarget0=(x0.inst[31:26]==6'h13 ? a0:x0.pc)+x0.imm;
    wire [31:0] btarget1=(x1.inst[31:26]==6'h13 ? a1:x1.pc)+x1.imm;
    logic [31:0] ma1,mb1,last_load,last_second;
    // The M-stage data mux uses a registered one-hot select per input.
    // Select preparation is independent of the arithmetic carry chains.
    logic [5:0] ma0_sel,mb0_sel,ma1_sel,mb1_sel;
    function automatic logic [5:0] late_sel(input logic [1:0] prev, input logic load,paired,other);
        late_sel = {paired,load && !other,other,prev,!(|{paired,load,prev})};
    endfunction
    always_ff @(posedge clk) if (advance) begin
        ma0_sel <= late_sel(xl0.prev_a,xl0.load_a,xl0.pair_a,xl0.second_a);
        mb0_sel <= late_sel(xl0.prev_b,xl0.load_b,xl0.pair_b,xl0.second_b);
        ma1_sel <= late_sel(xl1.prev_a,xl1.load_a,xl1.pair_a,xl1.second_a);
        mb1_sel <= late_sel(xl1.prev_b,xl1.load_b,xl1.pair_b,xl1.second_b);
    end
    function automatic logic [31:0] late_mux(input logic [5:0] sel, input logic [31:0] fallback);
        late_mux = ({32{sel[5]}} & mr0) | ({32{sel[4]}} & last_load) | ({32{sel[3]}} & last_second) |
                   ({32{sel[2]}} & p1.value) | ({32{sel[1]}} & p0.value) | ({32{sel[0]}} & fallback);
    endfunction
    logic [31:0] la0, lb0, la1, lb1;
    always_comb begin
        la0 = late_mux(ma0_sel,ma);
        lb0 = late_mux(mb0_sel,mb);
        la1 = late_mux(ma1_sel,ma1);
        lb1 = late_mux(mb1_sel,mb1);
    end
    wire [31:0] store_value = mv1 && m1.mem ? lb1 : lb0;
    wire [31:0] final_alu0 = alu(m0,la0,lb0);
    wire [31:0] final_alu1 = alu(m1,la1,lb1);
    // A correctly predicted branch can issue with the following ALU op.
    // Only slot zero may change architectural state on a misprediction.
    logic [31:0] fall0,fall1;
    logic wrong_fall0,wrong_fall1;
    always_ff @(posedge clk) if (advance) begin
        early_taken <= condition(x0.inst[31:26],a0,b0);
        wrong_target0 <= btarget0!=x0.npc;
        wrong_target1 <= btarget1!=x1.npc;
        fall0 <= x0.pc+4;
        fall1 <= x1.pc+4;
        wrong_fall0 <= x0.pc+4 != x0.npc;
        wrong_fall1 <= x1.pc+4 != x1.npc;
    end
    wire x_use1 = xv1 && !x0.branch;
    logic m_use1;
    always_ff @(posedge clk) if (advance) m_use1 <= x_use1;
    assign taken = m_use1 ? m1.branch && condition(m1.inst[31:26],la1,lb1) :
                          m0.branch && condition(m0.inst[31:26],la0,lb0);
    always_ff @(posedge clk) begin
        if (!resetn || redirect) begin
            xv0 <= 0;
            xv1 <= 0;
            mv0 <= 0;
            mv1 <= 0;
        end else if (advance) begin
            xv0 <= issue!=0;
            xv1 <= issue==2;
            mv0 <= xv0;
            mv1 <= xv1;
        end
        if (advance) begin
            x_address_pair <= address_pair;
            xstore <= store_after_load(q0,l0);
            xstore1 <= store_after_load(q1,l1);
            mstore <= xstore || (xv1 && xstore1);
            xnear <= near_branch ? near_args : 0;
            mnear <= xnear;
            xslot <= {xv1 && x1.mem && x1.dest==q0.ra,
                      xv1 && x1.mem && x1.dest==q0.rb};
            m_slot <= xslot;
            x0 <= q0;
            x1 <= q1;
            m0 <= x0;
            m1 <= x1;
            mr0 <= xr0;
            mr1 <= xr1;
            ma <= a0;
            mb <= b0;
            ma1 <= a1;
            mb1 <= b1;
            xl0 <= l0;
            xl1 <= l1;
            ml0 <= xl0;
            ml1 <= xl1;
            address2 <= a0[6:0] + x1.imm[6:0];
            dva <= xv1 && x1.mem && !x0.mem ?
                   (x_address_pair ? (a0 + b0) : (a1 + x1.imm)) : (a0 + x0.imm);
            branch_target <= x_use1 ? btarget1 : btarget0;
        end
    end

    // All side effects are authorized at the head of the pipeline. When the
    // second operation faults the first one is still allowed to retire.
    wire annul_memory = m0.branch && (early_taken ? wrong_target0 : wrong_fall0);
    wire secondary_mem = mv1 && m1.mem && !m0.mem && !annul_memory;
    wire dual_access = dual_m && dcached && address2[6]==dva[6];
    wire replay = dual_m && !dual_access;
    logic pdual;
    wire mem = m0.mem || secondary_mem;
    wire store = secondary_mem ? m1.store : m0.store;
    wire [31:0] inst = m0.inst;
    wire [31:0] mem_inst = secondary_mem ? m1.inst : m0.inst;
    wire [1:0] size = mem_inst[31:25]==7'h10 ? 2'd2 : mem_inst[23:22];
    wire misaligned = size==2 ? |dva[1:0] : size==1 && dva[0];
    wire cacop = inst[31:22]==10'h018;
    wire is_ibar = inst[31:15]==17'h70e5;
    wire is_idle = inst[31:15]==17'hc91;
    wire is_ertn = inst==32'h06483800;
    wire is_sc = inst[31:24]==8'h21;
    wire write_csr = inst[31:24]==8'h04 && inst[9:5]!=0;
    wire translate_op = cacop && inst[4:3]==2;
    wire [2:0] cache_cmd = is_ibar ? 3'd4 : {1'b0,inst[4:3]}+1'b1;
    wire do_ic = is_ibar || (cacop && inst[2:0]==0);
    wire do_dc = is_ibar || (cacop && inst[2:0]==1);
    assign op_addr = cacop && !translate_op ? dva : dpa;
    wire user_mode, llbit;
    wire [31:0] csr_result,trap_pc;
    logic [5:0] ecode;
    logic exception;
    always_comb begin
        exception=1;
        if (irq) ecode=0;
        else if (m0.fault[6]) ecode=m0.fault[5:0];
        else if (inst[31:15]==17'h056) ecode=11;
        else if (inst[31:15]==17'h054) ecode=12;
        else if (m0.illegal) ecode=13;
        else if (m0.kernel && user_mode) ecode=14;
        else if (mem && misaligned) ecode=9;
        else if ((mem || translate_op) && dfault[6]) ecode=dfault[5:0];
        else begin exception=0; ecode=0; end
    end
    wire [31:0] epc = secondary_mem && !irq ? m1.pc : m0.pc;
    wire [31:0] badv = m0.fault[6] ? m0.pc : dva;
    // The privilege unit always sees stable inputs for one full cycle.
    // This is a local retirement barrier. The preceding data transaction
    // must have completed, so its tag comparison need not gate CSR writes.
    wire dvalid;
    wire serial_md;
    logic md_started,md_done;
    wire special = m0.sys || exception;
    logic authorized;
    always_ff @(posedge clk) begin
        if (!resetn || redirect || advance) authorized <= 0;
        else if (mv0 && special && !d_busy && !pending_cmp) authorized <= 1;
    end
    wire ready = !(dvalid && dwait) && !(drain_ic && !ic_ready) &&
                 !(mv0 && serial_md && !(md_started && md_done));
    wire exc = authorized && ready && mv0 && exception && !redirect;
    // System instructions occupy slot zero alone. The authorization
    // barrier keeps M stable, so check the invariant causes in parallel
    // with CSR preparation. LL/SC are the only memory system operations.
    logic sys_eligible, sys_data, sys_fetch;
    always_ff @(posedge clk) begin
        sys_eligible <= mv0 && m0.sys && !m0.fault[6] && !m0.illegal &&
                        !(m0.kernel && user_mode) && inst[31:15]!=17'h056 &&
                        inst[31:15]!=17'h054 && !(m0.mem && |dva[1:0]);
        sys_data <= m0.mem || translate_op;
        sys_fetch <= do_ic;
    end
    // IRQ, translation and cache drain status can still change on this edge.
    wire sys_commit = authorized && sys_eligible && !irq && !redirect &&
                      !(sys_data && (dwait || dfault[6])) && !(sys_fetch && !ic_ready);
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn)
        assert(sys_commit == (authorized && ready && mv0 && m0.sys && !exception && !redirect));
`endif
    wire commit = advance && mv0 && !exception && !redirect;
    wire ivalid = resetn;
    assign dvalid = mv0 && (mem || translate_op);
    privileged #(.SERIALIZED(1),.PIPE_TLB_WRITE(1)) priv(.commit(sys_commit),.rj(ma),.rd(mb),.esubcode(9'b0),.*);

    assign serial_md = m0.md && !fast_mul(m0);
    wire md_start = !redirect && mv0 && serial_md && !md_started && !d_busy;
    wire [31:0] md_result;
    muldiv md_unit(.start(md_start),.op(m0.mdop),.a(ma),.b(mb),
                   .done(md_done),.result(md_result),.*);
    always_ff @(posedge clk) begin
        if (!resetn || advance || redirect) md_started <= 0;
        else if (md_start) md_started <= 1;
        if (!resetn || irq) sleeping <= 0;
        else if (sys_commit && is_idle) sleeping <= 1;
    end
    // An IBAR writes back D before the next instruction can refill I.
    always_ff @(posedge clk) begin
        if (!resetn) fence_i <= 0;
        else if (!d_busy) fence_i <= sys_commit && is_ibar;
    end
    assign drain_ic = mv0 && do_ic;
    assign advance = ready && !d_busy && !(mv0 && special && !authorized);
    assign icmd = sys_commit && do_ic ? cache_cmd : 3'd0;
    assign dcmd = sys_commit && do_dc ? cache_cmd : 3'd0;
    assign packet_pc = m_use1 ? m1.packet_pc : m0.packet_pc;
    assign branch_inst = m_use1 ? m1.inst : m0.inst;
    assign branch_pc = m_use1 ? m1.pc : m0.pc;
    assign update = commit && (m_use1 ? m1.branch : m0.branch);
    wire [31:0] resolved = taken ? branch_target : (m_use1 ? fall1 : fall0);
    wire [31:0] predicted = m_use1 ? m1.npc : m0.npc;
    wire serialize = cacop || is_ibar || is_idle || is_ertn || write_csr ||
                     (inst[31:24]==8'h06 && !cacop);
    wire bad_target = m_use1 ? wrong_target1 : wrong_target0;
    wire mispredict = taken ? bad_target : (m_use1 ? wrong_fall1 : wrong_fall0);
    wire stale_slot = m0.branch && mv1 && wrong_fall1;
    wire fused = mv1 && m0.mem && m1.branch && (ml1.pair_a || ml1.pair_b);
    wire delayed = fused || |mnear;
    typedef struct packed {
        logic [31:0] a,b;
        logic [31:0] pc, target, inst, pkt;
        logic [1:0] which;
        logic [1:0] slot;
        logic bad_t,bad_f,both;
    } compare_t;
    compare_t cmp_m,cmp_p,cmp_w;
    logic pending_cmp,late_valid;
    always_comb begin
        cmp_m.a = fused ? la1 : la0;
        cmp_m.b = fused ? lb1 : lb0;
        cmp_m.pc = branch_pc;
        cmp_m.target = branch_target;
        cmp_m.inst = branch_inst;
        cmp_m.pkt = packet_pc;
        cmp_m.which = fused ? {ml1.pair_a,ml1.pair_b} : mnear;
        cmp_m.slot = fused ? 0 : m_slot;
        cmp_m.bad_t = bad_target;
        cmp_m.bad_f = m_use1 ? wrong_fall1 : wrong_fall0;
        cmp_m.both = fused;
    end
    wire [31:0] from_a = cmp_w.slot[1] ? w1.value : w0.value;
    wire [31:0] from_b = cmp_w.slot[0] ? w1.value : w0.value;
    wire late_taken = condition(cmp_w.inst[31:26],cmp_w.which[1] ? from_a : cmp_w.a,
                               cmp_w.which[0] ? from_b : cmp_w.b);
    wire late_wrong = late_valid && (late_taken ? cmp_w.bad_t : cmp_w.bad_f);
    // Separate the branch condition from target selection. Both possible
    // addresses enter the recovery registers before a redirect is used.
    logic [31:0] jump_q, linear_q, fault_q, cmp_jump_q, cmp_linear_q;
    logic jump_sel, trap_sel, cmp_sel, cmp_taken_q, skip_q;
    logic [31:0] skip_pc;
    assign redirect_pc = cmp_sel ? (cmp_taken_q ? cmp_jump_q : cmp_linear_q) :
                         trap_sel ? fault_q : skip_q ? skip_pc : jump_sel ? jump_q : linear_q;
    // No memory or serial instruction is admitted in the first shadow
    // packet behind a fused branch. On a miss cancel the second packet
    // at the D-cache request register and the first at the register file.
    always_ff @(posedge clk) begin
        if (!resetn || late_wrong) begin
            late_valid <= 0;
            pending_cmp <= 0;
        end else begin
            late_valid <= !d_busy && (pending_cmp || (commit && |mnear));
            if (!d_busy) pending_cmp <= commit && fused;
        end
        if (!d_busy) cmp_p <= cmp_m;
        cmp_w <= pending_cmp ? cmp_p : cmp_m;
        train <= resetn && (late_valid || (update && !delayed));
        train_taken <= late_valid ? late_taken : taken;
        train_pc <= late_valid ? cmp_w.pc : branch_pc;
        train_target <= late_valid ? cmp_w.target : branch_target;
        train_inst <= late_valid ? cmp_w.inst : branch_inst;
        train_pkt <= late_valid ? cmp_w.pkt : packet_pc;
        if (!resetn) redirect <= 0;
        else if (late_wrong) redirect <= 1;
        else if (redirect) redirect <= 0;
        else redirect <= exc || (commit && (serialize || replay || (!delayed && (mispredict || stale_slot))));
        cmp_sel <= late_wrong;
        cmp_taken_q <= late_taken;
        cmp_jump_q <= cmp_w.target;
        cmp_linear_q <= cmp_w.pc+4;
        trap_sel <= exc || is_ertn;
        fault_q <= trap_pc;
        skip_q <= replay || (!mispredict && stale_slot);
        skip_pc <= replay ? m1.pc : fall1;
        jump_sel <= taken;
        jump_q <= branch_target;
        linear_q <= m_use1 ? fall1 : fall0;
    end

    logic [31:0] write_data;
    logic [3:0] byte_mask;
    always_comb begin
        case (size)
            0: begin write_data={4{store_value[7:0]}}; byte_mask=4'b0001<<dva[1:0]; end
            1: begin write_data={2{store_value[15:0]}}; byte_mask=dva[1]?4'hc:4'h3; end
            default: begin write_data=store_value; byte_mask=4'hf; end
        endcase
    end
    wire [31:0] load_data,load_second;
    wire launch = ready && mv0 && !exception && !redirect && (!m0.sys || authorized) && ((mem && (!is_sc || llbit)) || do_dc);
    dcache l1d(.access(launch && !late_wrong),.addr(op_addr),.cached(dcached),.wr(store),
               .dual(dual_access),.index2(address2[5:2]),.rdata2(load_second),
               .recent_store(mstore),.recent_data(last_load),
               .cmd(dcmd),.wdata(write_data),.strb(byte_mask),.busy(d_busy),
               .rdata(load_data),.*);
    wire [31:0] value0 = m0.md ? md_result : is_sc ? {31'b0,llbit} :
                         m0.sys && !m0.mem ? csr_result : final_alu0;
    // M computes three independent DSP products. P combines the low 32
    // bits. The operand registers stay stable during memory backpressure.
    logic [31:0] ll;
    logic [15:0] lh, hl;
    // Hold independent DSP inputs across a stall. A load in P can
    // forward directly to the input registers of the multiplier.
    logic [31:0] mul_a, mul_b;
    wire [31:0] next_mul_a, next_mul_b;
    always_ff @(posedge clk) begin
        if (advance) begin
            mul_a <= next_mul_a;
            mul_b <= next_mul_b;
        end
        if (!d_busy) begin
            ll <= mul_a[15:0] * mul_b[15:0];
            lh <= mul_a[15:0] * mul_b[31:16];
            hl <= mul_a[31:16] * mul_b[15:0];
        end
    end
    wire [31:0] product = {ll[31:16] + lh + hl, ll[15:0]};
    wire [31:0] extended, prior_value, w_value0, w_value1;
    // P can retire while M is waiting on a TLB walk or the divider. Keep
    // the older load available for M until this transfer actually advances.
    logic deferred;
    logic [31:0] deferred_data,deferred_second;
    always_ff @(posedge clk) begin
        if (!resetn) deferred <= 0;
        else if (advance) begin
            deferred <= 0;
            if (deferred || (pload && p0.valid)) begin
                last_load <= prior_value;
                last_second <= deferred ? deferred_second : load_second;
            end
        end else if (!d_busy && pload && p0.valid) begin
            deferred <= 1;
            deferred_data <= extended;
            deferred_second <= load_second;
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && commit && !late_wrong && mv1 && m0.branch && m1.mem)
        assert(annul_memory == mispredict && !delayed && !m0.mem);
    always @(posedge clk) if (resetn && late_valid) begin
        assert(!d_busy && !sys_commit && !exc);
        assert((|(cmp_w.slot & cmp_w.which)) ? w1.valid : w0.valid);
    end
`endif
    // One LUT6 selects each byte bit. Sign selection is local to each
    // destination. The multiplier inputs and slot 1 choose alternatives
    // in parallel with the SRAM read instead of after sign extension.
    (* keep="true" *) wire [7:0] low_byte, mid_byte;
    for (genvar bit_no=0; bit_no<8; bit_no++) begin : byte_mux
        wire [3:0] column = {load_data[24+bit_no],load_data[16+bit_no],
                             load_data[8+bit_no],load_data[bit_no]};
        wire [3:0] upper = {1'b0,column[3:1]};
        assign low_byte[bit_no] = column[byte_index];
        assign mid_byte[bit_no] = upper[byte_index];
    end
    wire select0 = pload && !planesel;
    wire select1 = pload && planesel && !pdual;
    wire use_load = !deferred && !pmul;
    wire [5:0] take_load = {xl0.load_b && use_load, xl0.load_a && use_load,
                            select1 && !pmul, select0 && !pmul, use_load, !pmul};
    // A destination choosing memory contributes zero from every other
    // source. Retain the one-hot terms so the final OR stays local.
    (* keep="true" *) wire [31:0] other [0:5];
    assign other[0] = {32{pmul}} & product;
    assign other[1] = ({32{deferred}} & deferred_data) |
                      ({32{!deferred && pmul}} & product);
    assign other[2] = ({32{!select0}} & p0.value) | ({32{select0 && pmul}} & product);
    assign other[3] = ({32{pdual}} & load_second) | ({32{!pdual && !select1}} & p1.value) |
                      ({32{select1 && pmul}} & product);
    assign other[4] = ({32{!xl0.load_a}} & a0) |
                      ({32{xl0.load_a && deferred}} & deferred_data) |
                      ({32{xl0.load_a && !deferred && pmul}} & product);
    assign other[5] = ({32{!xl0.load_b}} & b0) |
                      ({32{xl0.load_b && deferred}} & deferred_data) |
                      ({32{xl0.load_b && !deferred && pmul}} & product);
    wire [31:0] routed [0:5];
    for (genvar sink=0; sink<6; sink++) begin : write_data_mux
        wire take = take_load[sink];
        (* keep="true" *) wire sign_low = take && sign_enable && !sign_index[1] &&
                                   (sign_index[0] ? load_data[15] : load_data[7]);
        (* keep="true" *) wire sign_high = take && sign_enable && sign_index[1] &&
                                    (sign_index[0] ? load_data[31] : load_data[23]);
        (* keep="true" *) wire take_mid = take && !pbyte;
        (* keep="true" *) wire take_word = take && pword;
        assign routed[sink][7:0] = other[sink][7:0] | ({8{take}} & low_byte);
        assign routed[sink][15:8] = other[sink][15:8] | ({8{take_mid}} & mid_byte) |
                                    {8{pbyte && (sign_low || sign_high)}};
        assign routed[sink][31:16] = other[sink][31:16] | ({16{take_word}} & load_data[31:16]) |
                                     {16{sign_low || sign_high}};
    end
    assign extended = routed[0];
    assign prior_value = routed[1];
    assign w_value0 = routed[2];
    assign w_value1 = routed[3];
    assign next_mul_a = routed[4];
    assign next_mul_b = routed[5];
    always_ff @(posedge clk) begin
        if (!resetn) begin
            p0.valid<=0;
            p1.valid<=0;
            w0.valid<=0;
            w1.valid<=0;
        end else if (!d_busy) begin
            p0 <= {m0.pc,m0.inst,value0,m0.dest,(commit && !late_wrong) || (exc && secondary_mem && !irq)};
            p1 <= {m1.pc,m1.inst,final_alu1,m1.dest,commit && mv1 && !replay && !late_wrong && !(m0.branch && !delayed && mispredict)};
            // If P retires during an M interlock, keep these bypass
            // values available until the next M-to-P transfer.
            if (!advance) begin
                p0.value <= p0.value;
                p1.value <= p1.value;
            end
            pload <= (mem && !store) || fast_mul(m0);
            pmul <= fast_mul(m0);
            // The controls depend only on the address and instruction.
            byte_index <= size[1] ? 2'd0 : dva[1:0];
            sign_index <= dva[1:0] + {1'b0,size==1};
            sign_enable <= !mem_inst[25] && !size[1] && !(size==1 && &dva[1:0]);
            pbyte <= size==0;
            pword <= size[1];
            planesel <= secondary_mem;
            pdual <= dual_access;
            w0 <= p0;
            w1 <= p1;
            if (late_wrong && cmp_w.both) w0.valid <= 0;
            if (late_wrong) w1.valid <= 0;
            w0.value <= w_value0;
            w1.value <= w_value1;
        end else begin
            w0.valid<=0;
            w1.valid<=0;
        end
    end
endmodule
