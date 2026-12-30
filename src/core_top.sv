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
        logic use_pc,use_imm,mem,store,branch,sys,kernel,illegal,md;
        logic [2:0] mdop;
    } decoded_t;
    typedef struct packed {
        logic [31:0] pc, inst, value;
        logic [4:0] dest;
        logic valid;
    } result_t;
    logic [31:0] iva, ipa, dva, dpa;
    logic [6:0] ifault,dfault;
    logic icached, dcached, i_busy, d_busy, redirect, update;
    logic [31:0] redirect_pc, packet_pc, branch_pc, branch_inst, branch_target;
    logic taken;
    logic [1:0] pop;
    logic [2:0] icmd,dcmd;
    logic fv0,fv1,iwait,dwait;
    stream_read prefetch(.invalidate(|icmd || |dcmd),.*);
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
    frontend fe(
        .fence_i(fence_i || drain_ic),.valid0(fv0),.valid1(fv1),.iop_addr(op_addr),
        .pc0(f[0].pc),.pc1(f[1].pc),.inst0(fetched[0]),.inst1(fetched[1]),
        .pkt0(f[0].packet_pc),.pkt1(f[1].packet_pc),
        .next0(f[0].npc),.next1(f[1].npc),.fault0(f[0].fault),.fault1(f[1].fault),.*);
    for (genvar l=0;l<2;l++) begin: dec
        assign f[l].inst = fetched[l];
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
    assign q0 = queue[qhead];
    assign q1 = queue[h1];
    assign pop = (qcount>=4 || !fv0) ? 0 : (qcount==3 || !fv1) ? 1 : 2;
    always_ff @(posedge clk) begin
        if (pop!=0) queue[qtail] <= f[0];
        if (pop==2) queue[qtail+2'd1] <= f[1];
    end
    always_ff @(posedge clk) begin
        if (!resetn || redirect) begin
            qhead<=0;
            qtail<=0;
            qcount<=0;
        end else begin
            qhead <= qhead+issue;
            qtail <= qtail+pop;
            qcount <= qcount+{1'b0,pop}-{1'b0,issue};
        end
    end

    decoded_t x0,x1,m0,m1;
    logic xv0,xv1,mv0,mv1;
    logic [31:0] ma, mb, mr0,mr1;
    result_t p0,p1,w0,w1;
    logic [1:0] psize, poff;
    logic punsigned, pload, planesel, pmul;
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
                  ({32{!(|s.bypass)}} & s.value);
    endfunction
    source_t sa0,sb0,sa1,sb1;
    logic [31:0] a0,b0,a1,b1;
    always_comb begin
        a0=forward(sa0);
        b0=forward(sb0);
        a1=forward(sa1);
        b1=forward(sb1);
    end
    logic advance,sleeping;
    always_ff @(posedge clk) begin
        if (advance) begin
            sa0 <= operand(q0.ra);
            sb0 <= operand(q0.rb);
            sa1 <= operand(q1.ra);
            sb1 <= operand(q1.rb);
        end else begin
            // Older writes may retire even while this packet is stopped.
            sa0 <= {6'b0,a0};
            sb0 <= {6'b0,b0};
            sa1 <= {6'b0,a1};
            sb1 <= {6'b0,b1};
        end
    end

    // A late operand is supplied either by the preceding load or by the
    // older ALU in the same pair. Store data can also use this path.
    typedef struct packed {
        logic [1:0] prev_a,prev_b;
        logic load_a,load_b,pair_a,pair_b;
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
    function automatic logic [1:0] prev_alu(input logic [4:0] n);
        prev_alu[1] = n!=0 && xv1 && x1.dest==n && |xl1;
        prev_alu[0] = n!=0 && xv0 && x0.dest==n && |xl0 && !(xv1 && x1.dest==n);
    endfunction
    function automatic logic blocked(input decoded_t op,input late_t l);
        blocked = (xv0 && (x0.mem || x0.sys || x0.md) && depends(op,x0.dest)) ||
                  (xv1 && x1.mem && depends(op,x1.dest)) ||
                  ((op.sys || op.md || op.inst[31:26]==6'h13) && |l) ||
                  (op.mem && (l.load_a || l.pair_a || |l.prev_a));
    endfunction
    logic pair_ok;
    wire irq;
    always_comb begin
        l0 = {prev_alu(q0.ra),prev_alu(q0.rb),delayed_load(q0.ra),delayed_load(q0.rb),2'b0};
        l1.pair_a = q0.dest!=0 && q1.ra==q0.dest;
        l1.pair_b = q0.dest!=0 && q1.rb==q0.dest;
        l1.prev_a = l1.pair_a ? 0 : prev_alu(q1.ra);
        l1.prev_b = l1.pair_b ? 0 : prev_alu(q1.rb);
        l1.load_a = !l1.pair_a && delayed_load(q1.ra);
        l1.load_b = !l1.pair_b && delayed_load(q1.rb);
        pair_ok = qcount>=2 && !q0.sys && !q1.sys && !q0.fault[6] && !q1.fault[6]
               && (!q0.md || fast_mul(q0)) && !q1.md
               && !(q0.branch && (q1.branch || q1.mem))
               && !((q0.mem || q0.md) && q1.mem)
               && (q0.branch || q0.npc==q0.pc+4) && !((q0.mem || q0.md || |l0) && (l1.pair_a || l1.pair_b));
        issue = (!advance || (sleeping && !irq) || qcount==0 || blocked(q0,l0)) ?
                        0 : (pair_ok && !blocked(q1,l1)) ? 2 : 1;
    end

    function automatic logic [31:0] alu(input decoded_t op, input logic [31:0] a,b);
        logic [31:0] u,v;
        begin
            u=op.use_pc ? op.pc : a;
            v=op.use_imm ? op.imm : b;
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
        case(op)
            6'h16: condition = a==b;
            6'h17: condition = a!=b;
            6'h18: condition = $signed(a)<$signed(b);
            6'h19: condition = $signed(a)>=$signed(b);
            6'h1a: condition = a<b;
            6'h1b: condition = a>=b;
            default: condition = 1;
        endcase
    endfunction
    wire [31:0] xr0=alu(x0,a0,b0), xr1=alu(x1,a1,b1);
    wire [31:0] btarget0=(x0.inst[31:26]==6'h13 ? a0:x0.pc)+x0.imm;
    wire [31:0] btarget1=(x1.inst[31:26]==6'h13 ? a1:x1.pc)+x1.imm;
    logic [31:0] ma1,mb1,last_load;
    wire [31:0] la0 = ml0.load_a ? last_load :
                      ml0.prev_a[1] ? p1.value : ml0.prev_a[0] ? p0.value : ma;
    wire [31:0] lb0 = ml0.load_b ? last_load :
                      ml0.prev_b[1] ? p1.value : ml0.prev_b[0] ? p0.value : mb;
    wire [31:0] la1 = ml1.pair_a ? mr0 : ml1.load_a ? last_load :
                      ml1.prev_a[1] ? p1.value : ml1.prev_a[0] ? p0.value : ma1;
    wire [31:0] lb1 = ml1.pair_b ? mr0 : ml1.load_b ? last_load :
                      ml1.prev_b[1] ? p1.value : ml1.prev_b[0] ? p0.value : mb1;
    wire [31:0] store_value = mv1 && m1.mem ? lb1 : lb0;
    wire [31:0] final_alu0 = |ml0 ? alu(m0,la0,lb0) : mr0;
    wire [31:0] final_alu1 = |ml1 ? alu(m1,la1,lb1) : mr1;
    // A correctly predicted branch can issue with the following ALU op.
    // Only slot zero may change architectural state on a misprediction.
    logic [31:0] fall0,fall1;
    logic wrong_fall0,wrong_fall1;
    always_ff @(posedge clk) if (advance) begin
        fall0 <= x0.pc+4;
        fall1 <= x1.pc+4;
        wrong_fall0 <= x0.pc+4 != x0.npc;
        wrong_fall1 <= x1.pc+4 != x1.npc;
    end
    wire x_use1 = xv1 && !x0.branch;
    wire m_use1 = mv1 && !m0.branch;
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
            dva <= xv1 && x1.mem ? (a1 + x1.imm) : (a0 + x0.imm);
            branch_target <= x_use1 ? btarget1 : btarget0;
        end
    end

    // All side effects are authorized at the head of the pipeline. When the
    // second operation faults the first one is still allowed to retire.
    wire secondary_mem = mv1 && m1.mem;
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
    wire exc = advance && mv0 && exception;
    wire commit = advance && mv0 && !exception;
    wire ivalid = resetn;
    wire dvalid = mv0 && (mem || translate_op);
    privileged priv(.rj(ma),.rd(mb),.esubcode(9'b0),.*);

    logic md_started,md_done;
    wire serial_md = m0.md && !fast_mul(m0);
    wire md_start = mv0 && serial_md && !md_started && !d_busy;
    wire [31:0] md_result;
    muldiv md_unit(.start(md_start),.op(m0.mdop),.a(ma),.b(mb),
                   .done(md_done),.result(md_result),.*);
    always_ff @(posedge clk) begin
        if (!resetn || advance) md_started <= 0;
        else if (md_start) md_started <= 1;
        if (!resetn || irq) sleeping <= 0;
        else if (commit && is_idle) sleeping <= 1;
    end
    // An IBAR writes back D before the next instruction can refill I.
    always_ff @(posedge clk) begin
        if (!resetn) fence_i <= 0;
        else if (!d_busy) fence_i <= commit && is_ibar;
    end
    assign drain_ic = mv0 && do_ic;
    assign advance = !(dvalid && dwait) && !d_busy && !(drain_ic && !ic_ready) &&
                     !(mv0 && serial_md && !(md_started && md_done));
    assign icmd = commit && do_ic ? cache_cmd : 3'd0;
    assign dcmd = commit && do_dc ? cache_cmd : 3'd0;
    assign packet_pc = m_use1 ? m1.packet_pc : m0.packet_pc;
    assign branch_inst = m_use1 ? m1.inst : m0.inst;
    assign branch_pc = m_use1 ? m1.pc : m0.pc;
    assign update = commit && (m_use1 ? m1.branch : m0.branch);
    wire [31:0] resolved = taken ? branch_target : (m_use1 ? fall1 : fall0);
    wire [31:0] predicted = m_use1 ? m1.npc : m0.npc;
    wire serialize = cacop || is_ibar || is_idle || is_ertn || write_csr ||
                     (inst[31:24]==8'h06 && !cacop);
    wire bad_target = branch_target!=predicted;
    wire mispredict = taken ? bad_target : (m_use1 ? wrong_fall1 : wrong_fall0);
    wire stale_slot = m0.branch && mv1 && wrong_fall1;
    assign redirect = exc || (commit && (serialize || mispredict || stale_slot));
    assign redirect_pc = (exc || is_ertn) ? trap_pc :
                         (!mispredict && stale_slot) ? fall1 : resolved;

    logic [31:0] write_data;
    logic [3:0] byte_mask;
    always_comb begin
        case (size)
            0: begin write_data={4{store_value[7:0]}}; byte_mask=4'b0001<<dva[1:0]; end
            1: begin write_data={2{store_value[15:0]}}; byte_mask=dva[1]?4'hc:4'h3; end
            default: begin write_data=store_value; byte_mask=4'hf; end
        endcase
    end
    wire [31:0] load_data;
    wire launch = commit && ((mem && (!is_sc || llbit)) || do_dc);
    dcache l1d(.access(launch),.addr(op_addr),.cached(dcached),.wr(store),
               .cmd(dcmd),.wdata(write_data),.strb(byte_mask),.busy(d_busy),
               .rdata(load_data),.*);
    wire [31:0] value0 = m0.md ? md_result : is_sc ? {31'b0,llbit} :
                         m0.sys && !m0.mem ? csr_result : final_alu0;
    // M computes three independent DSP products. P combines the low 32
    // bits. The operand registers stay stable during memory backpressure.
    logic [31:0] ll;
    logic [15:0] lh, hl;
    always_ff @(posedge clk) if (!d_busy) begin
        ll <= ma[15:0] * mb[15:0];
        lh <= ma[15:0] * mb[31:16];
        hl <= ma[31:16] * mb[15:0];
    end
    wire [31:0] product = {ll[31:16] + lh + hl, ll[15:0]};
    logic [31:0] extended;
    // P can retire while M is waiting on a TLB walk or the divider. Keep
    // the older load available for M until this transfer actually advances.
    logic deferred;
    logic [31:0] deferred_data;
    always_ff @(posedge clk) begin
        if (!resetn) deferred <= 0;
        else if (advance) begin
            deferred <= 0;
            if (deferred) last_load <= deferred_data;
            else if (pload && p0.valid) last_load <= extended;
        end else if (!d_busy && pload && p0.valid) begin
            deferred <= 1;
            deferred_data <= extended;
        end
    end
    wire [31:0] shifted = load_data >> {poff,3'b0};
    always_comb begin
        if (pmul) extended=product;
        else case (psize)
            0: extended={{24{!punsigned && shifted[7]}},shifted[7:0]};
            1: extended={{16{!punsigned && shifted[15]}},shifted[15:0]};
            default: extended=load_data;
        endcase
    end
    always_ff @(posedge clk) begin
        if (!resetn) begin
            p0.valid<=0;
            p1.valid<=0;
            w0.valid<=0;
            w1.valid<=0;
        end else if (!d_busy) begin
            p0 <= {m0.pc,m0.inst,value0,m0.dest,commit || (exc && secondary_mem && !irq)};
            p1 <= {m1.pc,m1.inst,final_alu1,m1.dest,commit && mv1 && !(m0.branch && mispredict)};
            // If P retires during an M interlock, keep these bypass
            // values available until the next M-to-P transfer.
            if (!advance) begin
                p0.value <= p0.value;
                p1.value <= p1.value;
            end
            pload <= (mem && !store) || fast_mul(m0);
            pmul <= fast_mul(m0);
            psize <= size;
            poff <= dva[1:0];
            punsigned <= mem_inst[25];
            planesel <= secondary_mem;
            w0 <= p0;
            w1 <= p1;
            if (pload && !planesel) w0.value <= extended;
            if (pload && planesel) w1.value <= extended;
        end else begin
            w0.valid<=0;
            w1.valid<=0;
        end
    end
endmodule
