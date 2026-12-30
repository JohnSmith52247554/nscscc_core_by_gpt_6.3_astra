// LA32R three-issue core. Pipeline registers carry complete instruction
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
        logic fixed_jump,sequential,use_pc,use_imm,mem,store,branch,sys,kernel,illegal,md;
        logic [2:0] mdop;
    } decoded_t;
    typedef struct packed {
        logic [31:0] pc, inst, value;
        logic [4:0] dest;
        logic valid;
    } result_t;
    logic [31:0] iva, ipa, dva, dpa;
    logic [6:0] ifault,dfault;
    logic icached, idirect, dcached, ddirect, i_busy, d_busy, redirect, update;
    logic [31:0] redirect_pc, packet_pc, branch_pc, branch_inst, branch_target;
    logic taken;
    logic [1:0] pop;
    logic [2:0] icmd,dcmd;
    logic fv0,fv1,fv2,iwait,dwait;
    // Cache maintenance and subsequent misses cannot issue on adjacent
    // cycles. Synchronously discard prefetched lines in that gap.
    logic pf_kill;
    always_ff @(posedge clk) pf_kill <= resetn && (|icmd || |dcmd);
    stream_read prefetch(.invalidate(pf_kill),.*);
    typedef struct packed {
        logic [31:0] pc, inst, npc, packet_pc;
        logic [6:0] fault;
    } raw_t;
    raw_t raw[0:2], fd[0:2];
    logic [1:0] ndec;
    wire [1:0] push;
    logic advance,sleeping;
    // A retirement-side trace buffer recognizes loops consisting of
    // one ALU instruction, a memory access and a conditional backedge.
    // An optional intermediate direct branch has a statically checked
    // target. All instruction identities survive until retirement.
    typedef struct packed {
        logic [31:0] pc, inst;
    } op_t;
    typedef struct packed {
        op_t a, memop, jump, test;
        logic direct, first_jump, load, sense;
        logic [31:0] exit_pc;
        logic [4:0] dst,ldst;
    } loop_t;
    loop_t stream;
    logic stream_ok, starting, repeating;
    logic [4:0] stream_age;
    wire match0 = stream_ok && ndec!=0 && stream.a.pc==fd[0].pc;
    wire match1 = stream_ok && ndec>=2 && stream.a.pc==fd[1].pc;
    wire match2 = stream_ok && ndec==3 && stream.a.pc==fd[2].pc;
    wire enter_stream = accept && (match0 || match1 || match2) && !starting && !repeating &&
                        !capture && stream_step==0 && !probe_rec;
    wire drained;
    function automatic raw_t replay_op(input op_t o);
        replay_op = {o.pc,o.inst,o.pc+4,o.pc,7'b0};
    endfunction
    decoded_t f[0:2];
    wire [31:0] fetched [0:2];
    logic [31:0] op_addr;
    logic fence_i, ic_ready;
    wire drain_ic;
    // While a maintenance operation is waiting, stop initiating new
    // instruction fills. This takes the tag lookup out of the global stall.
    always_ff @(posedge clk) begin
        if (!resetn || advance) ic_ready <= 0;
        else if (drain_ic && !i_busy) ic_ready <= 1;
    end
    logic train, train_taken, train_speculative;
    // The instruction following a fused load/branch may already
    // have reached the training register when the comparison resolves.
    // Gate its write before it can update the recovery RAS or BTB.

    logic [31:0] train_pkt, train_pc, train_inst, train_target;
    // Short recovery traces. Each entry replays the first four fetch
    // groups of a previous restart on a direct, cached 4 KiB page.
    // As with BTB hits, the original predicted PCs go through the
    // normal branch checks and exceptions before any side effect.
    typedef struct packed {
        // All three words have passed the same-page check. Only
        // the first PC and final successor need a full page number.
        logic [1:0] size;
        logic [31:0] pc, inst;
        logic [11:0] off1, off2;
        logic [31:0] inst1, inst2, next_pc;
    } group_t;
    localparam integer REC_BITS = 6;
    localparam integer REC_ROWS = 1 << REC_BITS;
    group_t fetched_group [0:3];
    logic [REC_ROWS-1:0] rec_valid;
    logic [31:0] rec_pc;
    logic [REC_BITS-1:0] rec_index;
    wire [REC_BITS-1:0] read_index = redirect_pc[2+:REC_BITS] ^ redirect_pc[9+:REC_BITS];
    logic [1:0] rec_count;
    logic capture, probe_rec, has_trace;
    logic [1:0] stream_step;
    group_t cached [0:3];
    group_t sample;
    // Record words after the packet selector. Capture consumes the
    // same handshake as the issue queue and never counts a stall twice.
    assign sample = {ndec,fd[0].pc,fd[0].inst,fd[1].pc[11:0],fd[2].pc[11:0],
                     fd[1].inst,fd[2].inst,
                     ndec==3 ? fd[2].npc : ndec==2 ? fd[1].npc : fd[0].npc};
    wire rec_hit = probe_rec && has_trace && cached[0].pc==rec_pc;
    wire next_group = rec_hit || stream_step!=0;
    wire [1:0] group_id = rec_hit ? 2'd1 : stream_step;
    wire capture_good = !fd[0].fault[6] && fd[0].pc[31:12]==rec_pc[31:12] &&
                        (push<2 || (!fd[1].fault[6] && fd[1].pc[31:12]==rec_pc[31:12])) &&
                        (push<3 || (!fd[2].fault[6] && fd[2].pc[31:12]==rec_pc[31:12]));
    // With infrequent corrections the normal predictor is well trained.
    // Reuse a saved path only during a burst of redirects.
    logic boundary;  // change in translation or instruction visibility
    logic [6:0] recent_redirect;
    always_ff @(posedge clk) begin
        if (!resetn || boundary) recent_redirect <= 0;
        else if (redirect) recent_redirect <= '1;
        else if (|recent_redirect) recent_redirect <= recent_redirect-1'b1;
    end
    logic [7:0] replay_age;
    always_ff @(posedge clk)
        replay_age <= !resetn || redirect ? 0 : {replay_age[6:0],rec_hit};
    function automatic raw_t rec_word(input group_t g, input integer lane);
        logic [31:0] pc1,pc2;
        pc1 = {g.pc[31:12],g.off1};
        pc2 = {g.pc[31:12],g.off2};
        case (lane)
            0: rec_word = {g.pc,g.inst,g.size>1 ? pc1 : g.next_pc,g.pc,7'b0};
            1: rec_word = {pc1,g.inst1,g.size>2 ? pc2 : g.next_pc,pc1,7'b0};
            default: rec_word = {pc2,g.inst2,g.next_pc,pc2,7'b0};
        endcase
    endfunction
    always_ff @(posedge clk) begin
        if (!resetn || boundary) rec_valid <= 0;
        else if (redirect && |replay_age) rec_valid[rec_index] <= 0;
        else if (capture && push!=0 && !redirect) begin
            rec_valid[rec_index] <= rec_count==3 && capture_good;
        end
        if (!resetn || boundary || redirect) begin
            capture <= 0;
            rec_count <= 0;
            stream_step <= 0;
        end else begin
            if (probe_rec && !rec_hit && idirect && icached && !ifault[6]) capture <= 1;
            if (capture && push!=0) begin
                rec_count <= rec_count+1'b1;
                if (!capture_good || rec_count==3) capture <= 0;
            end
            if (accept && next_group) stream_step <= group_id+1'b1;
        end
        probe_rec <= resetn && redirect && !boundary;
        if (redirect) begin
            rec_pc <= redirect_pc;
            rec_index <= read_index;
            has_trace <= rec_valid[read_index] && |recent_redirect;
        end
    end
    // Keep each bank as a one-dimensional packed-word RAM. The
    // asynchronous port also feeds the first group directly into decode.
    for (genvar g=0;g<4;g++) begin : rec_bank
        (* ram_style="distributed" *) logic [$bits(group_t)-1:0] entries [0:REC_ROWS-1];
        assign fetched_group[g] = entries[read_index];
        always_ff @(posedge clk) begin
            if (redirect) cached[g] <= fetched_group[g];
            if (capture && push!=0 && !redirect && rec_count==g[1:0])
                entries[rec_index] <= sample;
        end
    end
    frontend fe(.redirect(redirect || rec_hit),.redirect_pc(redirect ? redirect_pc : cached[3].next_pc),
                .update(train),.taken(train_taken),.branch_pc(train_pc),
        .branch_inst(train_inst),.branch_target(train_target),.packet_pc(train_pkt),
        .fence_i(fence_i || drain_ic),.valid2(fv2),.valid0(fv0),.valid1(fv1),.iop_addr(op_addr),
        .pc0(raw[0].pc),.pc1(raw[1].pc),.inst0(raw[0].inst),.inst1(raw[1].inst),
        .pc2(raw[2].pc),.inst2(raw[2].inst),.next2(raw[2].npc),
        .pkt2(raw[2].packet_pc),.fault2(raw[2].fault),
        .pkt0(raw[0].packet_pc),.pkt1(raw[1].packet_pc),
        .next0(raw[0].npc),.next1(raw[1].npc),.fault0(raw[0].fault),.fault1(raw[1].fault),.*);
    for (genvar l=0;l<3;l++) begin: dec
        assign fetched[l] = fd[l].inst;
        // A correctly predicted direct B has no register operands or
        // architectural side effects. Validate its destination before
        // issue so the other lane can use the normal branch machinery.
        assign f[l].fixed_jump = fd[l].inst[31:26]==6'h14 &&
                                 fd[l].pc + {{4{fd[l].inst[9]}},fd[l].inst[9:0],fd[l].inst[25:10],2'b0} == fd[l].npc;
        assign f[l].sequential = fd[l].npc[1:0]==fd[l].pc[1:0] &&
                                  fd[l].npc[6:2]==fd[l].pc[6:2]+5'd1 &&
                                  ((&fd[l].pc[6:2]) ? fd[l].npc[31:7]==fd[l].pc[31:7]+25'd1 :
                                                      fd[l].npc[31:7]==fd[l].pc[31:7]);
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
    decoded_t queue [0:7];
    logic [2:0] qhead,qtail;
    logic [3:0] qcount;
    logic [1:0] issue;
    wire [2:0] h1 = qhead+3'd1, h2 = qhead+3'd2;
    decoded_t q0,q1,q2;
    // The payload stays circular. Source tags and frequent dispatch
    // predicates stay in age order so the RF and dependency checks see
    // registers directly, without the circular head address decoder.
    typedef struct packed {
        logic [4:0] ra,rb,dest;
        logic mem,store,sys,md,branch,cond,indirect;
        logic zero_off,add_op,inc,addend,mul_low,divide,vshift;
        logic wide_store,read_port2,trap,sequential,fixed;
    } ticket_t;
    function automatic ticket_t ticket(input decoded_t d);
        // Only ordinary instructions can have an in-group consumer.
        // For these the destination is rd, r1 on BL, or absent on
        // stores and branches without a link. System instructions
        // issue alone and use their full destination from the payload.
        logic [4:0] group_dest, read_j;
        logic [5:0] opcode;
        logic is_add;
        opcode = d.inst[31:26];
        group_dest = opcode==6'h15 ? 5'd1 :
                     (opcode>=6'h14 || (opcode==6'h0a && d.inst[24])) ? 5'd0 : d.inst[4:0];
        is_add = d.inst[31:15]==17'h020 || d.inst[31:22]==10'h00a ||
                 d.inst[31:25]==7'h0a || d.inst[31:25]==7'h0e;
        // Read tags need only distinguish the formats with no source.
        // An illegal instruction traps before it can write anything.
        read_j = d.inst[9:5];
        if (opcode==6'h05 || opcode==6'h07 || opcode==6'h14 || opcode==6'h15 ||
            (opcode==0 && (d.inst[31:10]==22'h018 ||
                           d.inst[31:15]==17'h054 || d.inst[31:15]==17'h056)) ||
            (opcode==1 && !(d.inst[31:24]==8'h04 && d.inst[9:5]>1) &&
             d.inst[31:22]!=10'h018 && d.inst[31:15]!=17'hc93))
            read_j = 0;
        ticket = {read_j,d.rb,group_dest,d.mem,d.store,d.sys,d.md,d.branch,
                  d.branch && d.inst[31:26]>=6'h16,d.inst[31:26]==6'h13,
                  d.inst[21:10]==0,is_add,d.inst[31:22]==10'h00a,
                  d.inst[31:15]==17'h020 || d.inst[31:22]==10'h00a,
                  d.mdop==0,d.mdop[2],
                  d.inst[31:15]==17'h02e || d.inst[31:15]==17'h02f || d.inst[31:15]==17'h030,
                  d.inst[23],d.inst[25] || d.inst[23],d.fault[6],d.sequential,d.fixed_jump};
    endfunction
    ticket_t win[0:7], appended[0:10];
    logic dispatch, together, third_ok;
    (* keep="true" *) logic eligible;
    always_comb begin
        q0 = queue[qhead];
        q1 = queue[h1];
        q2 = queue[h2];
        {q0.ra,q0.rb,q0.mem,q0.store,q0.sys,q0.md,q0.branch} =
            {win[0].ra,win[0].rb,win[0].mem,win[0].store,win[0].sys,win[0].md,win[0].branch};
        {q1.ra,q1.rb,q1.mem,q1.store,q1.sys,q1.md,q1.branch} =
            {win[1].ra,win[1].rb,win[1].mem,win[1].store,win[1].sys,win[1].md,win[1].branch};
        {q2.ra,q2.rb,q2.mem,q2.store,q2.sys,q2.md,q2.branch} =
            {win[2].ra,win[2].rb,win[2].mem,win[2].store,win[2].sys,win[2].md,win[2].branch};
    end
    // A stalled enqueue can write its payload immediately. Keep
    // its tags separately until the next advance, so the D-cache
    // hit signal only drives register enables in the issue logic.
    logic [1:0] reserved;
    ticket_t saved_ticket [0:2], incoming [0:2];
    // On an interlock preserve the complete issue window. Changing
    // a single enable is sufficient even when there are eight tags.
    wire move_window = advance && (eligible || qcount==0);
    wire [1:0] enqueue = |reserved ? reserved : push;
    for (genvar k=0;k<3;k++) begin : park
        always_ff @(posedge clk) if (!(|reserved)) saved_ticket[k] <= ticket(f[k]);
        assign incoming[k] = |reserved ? saved_ticket[k] : ticket(f[k]);
    end
    always_ff @(posedge clk)
        if (!resetn || redirect || move_window) reserved <= 0;
        else if (!(|reserved)) reserved <= push;
    // Keep register tags in issue order. Empty entries can be
    // overwritten before the corresponding instruction is accepted.
    always_comb begin
        for (int i=0;i<8;i++) begin
            appended[i] = win[i];
            if (int'(qcount)==i) appended[i] = incoming[0];
            if (int'(qcount)+1==i) appended[i] = incoming[1];
            if (int'(qcount)+2==i) appended[i] = incoming[2];
        end
        for (int i=8;i<11;i++) appended[i] = '0;
    end
    always_ff @(posedge clk) if (move_window) begin
        for (int i=0;i<8;i++)
            win[i] <= qcount==0 ? appended[i] : !together ? appended[i+1] :
                      third_ok ? appended[i+3] : appended[i+2];
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn) begin
        for (int i=0;i<3;i++)
            if (ndec>i[1:0] && !f[i].illegal) assert(incoming[i].ra==f[i].ra || |reserved);
        if (qcount>0 && !q0.sys) assert(win[0].dest==q0.dest);
        if (qcount>1 && !q1.sys) assert(win[1].dest==q1.dest);
        assert(qcount+{2'b0,reserved}<=8);
        if (|reserved) assert(push==0);
        if (qcount>=3) assert(win[2] == ticket(queue[h2]));
        if (probe_rec) assert(!fv0);
        if (qcount!=0 && !q0.sys && q0.mem)
            assert(win[0].zero_off==(q0.imm==0));
        if (qcount>=2 && !q1.sys && q1.mem)
            assert(win[1].zero_off==(q1.imm==0));
        if (capture && rec_count==0 && push!=0) assert(fd[0].pc==rec_pc);
        if (qcount!=0) assert(win[0] == ticket(queue[qhead]));
        if (qcount>=2) assert(win[1] == ticket(queue[h1]));
    end
`endif
    // A small elastic buffer isolates the fetch word selector from decode.
    wire accept = !(|reserved) && (probe_rec || qcount+{2'b0,ndec} <= 8);
    assign pop = starting || repeating || stream_step!=0 || !accept || !fv0 ? 0 : fv2 ? 3 : fv1 ? 2 : 1;
    assign push = enter_stream ? (match0 ? 0 : match1 ? 1 : 2) : accept && (!probe_rec || rec_hit) ? ndec : 0;
    always_ff @(posedge clk) begin
        if (redirect) begin
            fd[0] <= rec_word(fetched_group[0],0);
            fd[1] <= rec_word(fetched_group[0],1);
            fd[2] <= rec_word(fetched_group[0],2);
        end else if (accept && !repeating) begin
            fd[0] <= next_group ? rec_word(cached[group_id],0) : raw[0];
            fd[2] <= next_group ? rec_word(cached[group_id],2) : raw[2];
            fd[1] <= next_group ? rec_word(cached[group_id],1) : raw[1];
        end
        if (starting && drained && !redirect) begin
            fd[0] <= replay_op(stream.a);
            fd[1] <= replay_op(stream.memop);
        end
        if (!resetn) ndec <= 0;
        else if (redirect) ndec <= boundary ? 0 : fetched_group[0].size;
        else if (enter_stream) ndec <= 0;
        else if (starting && drained || repeating) ndec <= 2;
        else if (accept) ndec <= next_group ? cached[group_id].size : pop;
        // Only an accepted ticket can expose a payload. Prepare all
        // free positions in parallel, without waiting for a replay hit
        // or a trace entry match to propagate to the wide RAM.
        if (!(|reserved) && qcount<8) queue[qtail] <= f[0];
        if (!(|reserved) && qcount<7) queue[qtail+3'd1] <= f[1];
        if (!(|reserved) && qcount<6) queue[qtail+3'd2] <= f[2];
    end
    wire [3:0] qtotal = qcount+{2'b0,enqueue};
    always_ff @(posedge clk) begin
        if (!resetn || redirect) begin
            qhead<=0;
            qtail<=0;
            qcount<=0;
        end else if (move_window) begin
            if (qcount!=0) qhead <= !together ? h1 : third_ok ? qhead+3'd3 : h2;
            qtail <= qtail+{1'b0,enqueue};
            qcount <= qcount==0 ? qtotal : !together ? qtotal-1 : third_ok ? qtotal-3 : qtotal-2;
        end
    end

    decoded_t x0,x1,x2,m0,m1,m2;
    logic xv0,xv1,xv2,mv0,mv1,mv2;
    logic [31:0] ma, mb, mr0,mr1;
    result_t p0,p1,p2,w0,w1,w2;
    logic [1:0] byte_index, sign_index;
    logic pbyte, pword, sign_enable, pload, planesel, pmul;
    wire retire0 = w0.valid;
    wire retire1 = w1.valid;
    wire retire2 = w2.valid;
    wire [31:0] pc2=w2.pc, ins2=w2.inst;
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
    (* ram_style="distributed" *) logic [31:0] rf0 [0:31], rf1 [0:31], rf2 [0:31];
    // A callee may save a caller register before the first program
    // write. The reset selector chooses bank zero for every register.
    // Specify the FPGA power-up contents without resetting LUTRAM.
    initial for (int i=0;i<32;i++) rf0[i]='0;
    logic [31:0][1:0] live;
    always_ff @(posedge clk) begin
        if (retire0 && w0.dest!=0) rf0[w0.dest] <= w0.value;
        if (retire1 && w1.dest!=0) rf1[w1.dest] <= w1.value;
        if (retire2 && w2.dest!=0) rf2[w2.dest] <= w2.value;
        if (!resetn) live <= 0;
        else begin
            if (retire0) live[w0.dest] <= 0;
            if (retire1) live[w1.dest] <= 1;
            if (retire2) live[w2.dest] <= 2;
        end
    end
    // No register or memory prediction. A new iteration uses ordinary
    // operand forwarding. Invariant comparison operands are captured
    // only after draining all older operations.
    op_t history[0:5], h[0:3];
    logic [5:0] recorded;
    logic span;
    wire [1:0] end_index = is_test(history[0]) ? 0 : is_test(history[1]) ? 1 : 2;
    function automatic logic is_test(input op_t o);
        is_test = o.inst[31:26]>=6'h16 && o.inst[31:26]<=6'h1b;
    endfunction
    always_ff @(posedge clk) begin
        if (!resetn || redirect || starting || repeating) begin
            stream_age <= 0;
            recorded <= 0;
            span <= 0;
        end else begin
            if (!(&stream_age)) stream_age <= stream_age+1'b1;
            if (stream_age<3) recorded <= 0;
            else if (retire2) begin
                history[0] <= {pc2,ins2};
                history[1] <= {pc1,ins1};
                history[2] <= {pc0,ins0};
                for (int i=3;i<6;i++) history[i] <= history[i-3];
                recorded <= {recorded[2:0],3'b111};
            end else if (retire1) begin
                history[0] <= {pc1,ins1};
                history[1] <= {pc0,ins0};
                for (int i=2;i<6;i++) history[i] <= history[i-2];
                recorded <= {recorded[3:0],2'b11};
            end else if (retire0) begin
                history[0] <= {pc0,ins0};
                for (int i=1;i<6;i++) history[i] <= history[i-1];
                recorded <= {recorded[4:0],1'b1};
            end
            span <= &recorded;
        end
        for (int i=0;i<4;i++) h[i] <= history[3'(end_index)+3'(i)];
    end
    loop_t pattern;
    wire candidate_first = h[2].inst[31:26]==6'h14;
    wire candidate_last = h[1].inst[31:26]==6'h14;
    logic first_jump, last_jump, full_history;
    wire has_jump = first_jump || last_jump;
    op_t u,v,jump_op,conditional;
    always_ff @(posedge clk) begin
        u <= candidate_first || candidate_last ? h[3] : h[2];
        v <= candidate_last ? h[2] : h[1];
        jump_op <= candidate_first ? h[2] : h[1];
        conditional <= h[0];
        first_jump <= candidate_first;
        last_jump <= candidate_last;
        full_history <= span;
    end
    wire [31:0] dest_pc = jump_op.pc + {{4{jump_op.inst[9]}},jump_op.inst[9:0],jump_op.inst[25:10],2'b0};
    wire [31:0] target_pc = conditional.pc + {{14{conditional.inst[25]}},conditional.inst[25:10],2'b0};
    wire [31:0] fall_pc = conditional.pc+4;
    wire [4:0] urj,urk,urd,vrj,vrk,vrd;
    wire umem,ubr,umd,usys,vmem,vstore,vsys;
    decoder u_check(.inst(u.inst),.ra(urj),.rb(urk),.dest(urd),.mem(umem),
        .branch(ubr),.md(umd),.system_op(usys),.imm(),.alu(),.use_pc(),.use_imm(),
        .store(),.privileged_op(),.illegal(),.mdop());
    decoder v_check(.inst(v.inst),.ra(vrj),.rb(vrk),.dest(vrd),.mem(vmem),.store(vstore),
        .system_op(vsys),.imm(),.alu(),.use_pc(),.use_imm(),.branch(),.md(),.privileged_op(),.illegal(),.mdop());
    logic shape, dependencies_ok, checked;
    loop_t verified;
    always_ff @(posedge clk) begin
        pattern <= {u,v,jump_op,conditional,has_jump,first_jump,!vstore,target_pc==u.pc,
                    target_pc==u.pc ? fall_pc : target_pc,urd,vrd};
        dependencies_ok <= (vrd==0 || (vrd!=urj && vrd!=urk && vrd!=vrj && vrd!=urd)) &&
                           (urd==0 || urd!=vrj || u.inst[31:22]==10'h00a);
        shape <= resetn && full_history && is_test(conditional) && !(umem || ubr || umd || usys) &&
                 !(u.inst[31:15]==17'h02e || u.inst[31:15]==17'h02f || u.inst[31:15]==17'h030) &&
                 vmem && !vsys && (target_pc==u.pc || fall_pc==u.pc) &&
                 (u.pc+4==(first_jump ? jump_op.pc : v.pc)) &&
                 (v.pc+4==(last_jump ? jump_op.pc : conditional.pc)) &&
                 (!has_jump || dest_pc==(first_jump ? v.pc : conditional.pc)) &&
                 conditional.pc[31:12]==u.pc[31:12] && v.pc[31:12]==u.pc[31:12] &&
                 (!has_jump || jump_op.pc[31:12]==u.pc[31:12]);
        verified <= pattern;
        checked <= shape && dependencies_ok && idirect && icached && !ifault[6] && iva[31:12]==pattern.a.pc[31:12];
        if (!resetn || redirect) stream_ok <= 0;
        else if (checked && stream_age>9 && !enter_stream && !starting && !repeating) begin
            stream <= verified;
            stream_ok <= 1;
        end
    end
    assign drained = !(|reserved) && qcount==0 && !xv0 && !mv0 && !p0.valid && !w0.valid;
    always_ff @(posedge clk) begin
        if (!resetn || redirect) begin
            starting <= 0;
            repeating <= 0;
        end else if (enter_stream) starting <= 1;
        else if (starting && drained) begin
            starting <= 0;
            repeating <= 1;
        end
    end
    wire [4:0] crj = stream.test.inst[9:5], crd = stream.test.inst[4:0];
    logic [31:0] inv_a, inv_b;
    function automatic logic [31:0] stable_rf(input logic [4:0] n);
        stable_rf = n==0 ? 0 : live[n]==2 ? rf2[n] : live[n]==1 ? rf1[n] : rf0[n];
    endfunction
    always_ff @(posedge clk) if (starting) begin
        inv_a <= stable_rf(crj);
        inv_b <= stable_rf(crd);
    end
    logic p_stream, w_stream;
    wire group_end = w_stream && retire1;
    wire middle_jump = w_stream && stream.direct && stream.first_jump && retire0;
    wire final_jump = group_end && stream.direct && !stream.first_jump;
    // Compute forwarding tags during issue. The execute stage has only
    // one parallel mux before each arithmetic unit, no priority compares.
    typedef struct packed {
        logic use_rf;
        logic [7:0] bypass;
        logic [31:0] value;
    } source_t;
    function automatic source_t operand(input logic [4:0] n);
        logic [7:0] v;
        begin
            v = {xv1 && x1.dest==n, xv0 && x0.dest==n,
                 mv2 && m2.dest==n, mv1 && m1.dest==n, mv0 && m0.dest==n,
                 p2.valid && p2.dest==n, p1.valid && p1.dest==n, p0.valid && p0.dest==n};
            for (int j=0;j<8;j++)
                operand.bypass[j] = n!=0 && v[j] && !(|(v>>(j+1)));
            operand.use_rf = n==0 || !(|v);
            if (n==0) operand.value=0;
            else if (w2.valid && w2.dest==n) operand.value=w2.value;
            else if (w1.valid && w1.dest==n) operand.value=w1.value;
            else if (w0.valid && w0.dest==n) operand.value=w0.value;
            else operand.value=live[n]==2 ? rf2[n] : live[n]==1 ? rf1[n] : rf0[n];
        end
    endfunction
    function automatic logic [31:0] forward(input source_t s);
        forward = ({32{s.bypass[7]}} & mr1) | ({32{s.bypass[6]}} & mr0) |
                  ({32{s.bypass[5]}} & p2.value) | ({32{s.bypass[4]}} & p1.value) |
                  ({32{s.bypass[3]}} & p0.value) | ({32{s.bypass[2]}} & w2.value) |
                  ({32{s.bypass[1]}} & w1.value) | ({32{s.bypass[0]}} & w0.value) |
                  ({32{s.use_rf}} & s.value);
    endfunction
    source_t sa0,sb0,sa1,sb1,sa2,sb2;
    logic [31:0] a0,b0,a1,b1,a2,b2;
    logic stalled_x;
    logic [31:0] saved_a0,saved_b0,saved_a1,saved_b1,saved_a2,saved_b2;
    always_comb begin
        a2=forward(sa2) | ({32{stalled_x}} & saved_a2);
        b2=forward(sb2) | ({32{stalled_x}} & saved_b2);
        a0=forward(sa0) | ({32{stalled_x}} & saved_a0);
        b0=forward(sb0) | ({32{stalled_x}} & saved_b0);
        a1=forward(sa1) | ({32{stalled_x}} & saved_a1);
        b1=forward(sb1) | ({32{stalled_x}} & saved_b1);
    end
    // Choose immediate and PC operands in the register read stage.
    // Stores and privileged instructions retain the original data path.
    function automatic source_t read_a(input decoded_t op);
        read_a = op.use_pc ? {1'b1,8'b0,op.pc} : operand(op.ra);
    endfunction
    function automatic source_t read_b(input decoded_t op);
        read_b = op.use_imm && !op.mem && !op.sys ?
                 {1'b1,8'b0,op.imm} : operand(op.rb);
    endfunction
    always_ff @(posedge clk) begin
        stalled_x <= resetn && !advance;
        saved_a0 <= a0;
        sa0 <= read_a(q0);
        saved_b0 <= b0;
        sb0 <= read_b(q0);
        saved_a1 <= a1;
        sa1 <= read_a(q1);
        saved_b1 <= b1;
        sb1 <= read_b(q1);
        saved_a2 <= a2;
        sa2 <= read_a(q2);
        saved_b2 <= b2;
        sb2 <= read_b(q2);
        if (!advance) begin
            {sa0.use_rf,sa0.bypass} <= 0;
            {sb0.use_rf,sb0.bypass} <= 0;
            {sa1.use_rf,sa1.bypass} <= 0;
            {sb1.use_rf,sb1.bypass} <= 0;
            {sa2.use_rf,sa2.bypass} <= 0;
            {sb2.use_rf,sb2.bypass} <= 0;
        end
    end

    // A late operand is supplied either by the preceding load or by the
    // older ALU in the same pair. Store data can also use this path.
    typedef struct packed {
        logic [2:0] prev_a,prev_b;
        logic load_a,load_b,pair_a,pair_b,second_a,second_b;
    } late_t;
    late_t l0,l1,l2,xl0,xl1,xl2,ml0,ml1;
    // The age-priority tests for X and M are shared by dispatch and
    // bypass selection. A pending X result always hides either M result.
    function automatic logic fast_mul(input decoded_t op);
        fast_mul = op.md && !op.mdop[2];
    endfunction
    // Paired loads, or a multiply with a following load, produce two
    // delayed results. Keep the multiplier on forwarding port zero.
    // The dependent ADD and MUL.W share the multiplier partial
    // products. Both destinations remain independently visible.
    logic xaddmul, maddmul;
    wire xslow1 = x1.mem || x1.md || xaddmul;
    wire mslow1 = m1.mem || m1.md || maddmul;
    wire addmul = q0.md && win[0].mul_low && (l1.pair_a ^ l1.pair_b) &&
                  win[1].addend;
    wire two_late_x = xv1 && ((x0.mem || x0.md) && xslow1 || x1.md);
    wire two_late_m = mv1 && ((m0.mem || m0.md) && mslow1 || m1.md);
    wire dual_m = mv1 && m0.mem && m1.mem;
    // A variable shift resolves in M. Immediate shift amounts come
    // straight from X metadata, keeping the register bypass mux off
    // the five high-fanout select signals of both early shifters.
    wire var0 = win[0].vshift;
    wire var1 = win[1].vshift;
    logic xl0_used,xl1_used, x0_interlock, x0_late, m0_late;
    always_ff @(posedge clk) if (advance) begin
        xl0_used <= |l0 || var0;
        xl1_used <= (|l1 && !addmul) || var1;
        xaddmul <= addmul;
        maddmul <= xv1 && xaddmul;
        x0_interlock <= q0.mem || q0.sys || q0.md;
        x0_late <= (q0.mem && !q0.store) || fast_mul(q0);
        m0_late <= x0_late;
    end
    typedef struct packed {
        logic wait_x, from_x_load, late, load_m, load_second;
        logic [2:0] prev;
    } dep_t;
    function automatic dep_t producer(input logic [4:0] n);
        logic a,b,c,d,e,f2;
        begin
            e = n!=0 && xv2 && x2.dest==n;
            f2 = n!=0 && mv2 && m2.dest==n;
            a = !e && n!=0 && xv0 && x0.dest==n;
            b = !e && n!=0 && xv1 && x1.dest==n;
            c = !e && !f2 && n!=0 && mv0 && m0.dest==n;
            d = !e && !f2 && n!=0 && mv1 && m1.dest==n;
            producer.wait_x = (a && x0_interlock) || (b && xslow1);
            producer.from_x_load = b ? xslow1 && !x1.store : a && x0_late;
            producer.prev = {e,b && xl1_used, !b && a && xl0_used};
            producer.load_m = !a && !b && (d ? mslow1 : c && m0_late);
            producer.load_second = !a && !b && d && two_late_m;
            producer.late = e || (b ? xl1_used : a ? xl0_used : d ? mslow1 : c && m0_late);
        end
    endfunction
    dep_t da0,db0,da1,db1,da2,db2;
    always_comb begin
        da0 = producer(q0.ra);
        db0 = producer(q0.rb);
        da1 = producer(q1.ra);
        db1 = producer(q1.rb);
        da2 = producer(q2.ra);
        db2 = producer(q2.rb);
    end
    wire late0 = da0.late || db0.late;
    wire late1 = da1.late || db1.late || l1.pair_a || l1.pair_b;
    // The fast multiplier forwarding ports accept aligned words
    // directly. A narrow source waits for the normal W extension.
    logic narrow0,narrow1;
    always_ff @(posedge clk) if (advance) begin
        narrow0 <= x0.mem ? !x0.inst[23] : !x1.inst[23];
        narrow1 <= !x1.inst[23];
    end
    wire narrow_mult = (da0.load_m && (da0.load_second ? narrow1 : narrow0)) ||
                       (db0.load_m && (db0.load_second ? narrow1 : narrow0));
    wire bad_mul = q0.md && (win[0].divide ? late0 :
                    narrow_mult || |da0.prev || |db0.prev ||
                    ((m0.md || (mv1 && m1.md)) && (da0.load_m || db0.load_m)));
    // A zero-offset address can consume the preceding late ALU result.
    // Word pointers can also feed the address adder from port zero in P.
    wire raw_pointer = da0.load_m && !da0.load_second && !m0.md &&
                       (m0.mem ? m0.inst[23] : m1.inst[23]);
    wire alu_pointer = |da0.prev && win[0].zero_off;
    wire bypass_address = !q0.sys && (raw_pointer || alu_pointer);
    logic [4:0] pointer_x;
    logic [5:0] pointer_m;
    always_ff @(posedge clk) if (advance) begin
        pointer_x <= q0.mem && bypass_address ?
                     {1'b0,raw_pointer,da0.prev} : 5'b10000;
        pointer_m <= {pointer_x[3] && deferred,pointer_x[4],
                      pointer_x[3] && !deferred,pointer_x[2:0]};
    end
    wire block0 = da0.wait_x || db0.wait_x || bad_mul ||
                  ((q0.sys || win[0].indirect) && late0) || (q0.mem && da0.late && !bypass_address);
    // The second multiplier accepts independent operands resolved in X.
    // Products never cascade through another DSP in the same cycle.
    wire block1 = da1.wait_x || db1.wait_x || (win[1].indirect && late1) ||
                  (q1.mem && (da1.late || l1.pair_a));
    // Conditional branches may consume a load in the same packet or
    // the preceding packet. They compare when the load reaches W.
    // A slot-two conditional may compare either or both load results.
    // Qualify the register matches after pairing and carry their source
    // ports with the delayed comparison through the memory stage.
    logic [1:0] xfuse2,mfuse2,xfuse_slot,mfuse_slot;
    wire xfused = (xv1 && x0.mem && x1.branch && (xl1.pair_a || xl1.pair_b)) ||
                  (xv2 && |xfuse2);
    wire fuse_pair = q0.mem && !q0.store && win[1].cond;
    logic [1:0] near_args;
    // A consumer can remain at the queue head as the producer advances.
    // Re-evaluate on a changing producer even when source numbers stay fixed.
    always_comb near_args = {da0.from_x_load,db0.from_x_load};
    // A conditional branch in slot 1 can wait for either load in
    // the preceding packet. Retain the branch on a taken correction.
    wire [1:0] near1_args = {da1.from_x_load && !l1.pair_a,
                             db1.from_x_load && !l1.pair_b};
    wire near1 = !xfused && !q0.branch && !q0.mem && !q0.md && win[1].cond && |near1_args;
    wire near_branch = !xfused && win[0].cond && |near_args;
    // Paired branch and memory operations use the early comparator.
    // Registered outcome and target checks suppress a wrong-path access
    // before the translation and exception checks in M.
    logic early_taken, wrong_target0, wrong_target1;
    wire memory_safe = (!near_branch || !q1.store) && !win[0].indirect;
    logic [1:0] xnear, mnear, xnear1, xslot1;
    wire forward_store0 = q0.store && !q0.sys &&
                          db0.from_x_load && !da0.from_x_load && !da0.late;
    wire forward_store1 = q1.store && !q1.sys &&
                          !l1.pair_b && db1.from_x_load && !da1.from_x_load &&
                          !da1.late && !l1.pair_a;
    // The data of a dependent store may consume the ALU result
    // after its final computation in M. Address formation stays early.
    wire store_pair = q1.store && l1.pair_b && !l1.pair_a && !q0.branch;
    logic xstore_pair, mstore_pair;
    always_ff @(posedge clk) begin
        if (advance) begin
            xstore_pair <= store_pair;
            mstore_pair <= xv1 && xstore_pair;
        end
    end
    logic xstore, mstore, xstore1;
    // The prior packet may itself contain two memory operations. Keep
    // the producing port from issue through store lookup and miss replay.
    logic [1:0] xstore_port;
    logic mstore_port;
    logic [2:0] pstore_sel;
    always_ff @(posedge clk) begin
        if (advance) begin
            xstore_port <= {two_late_x && q1.rb==x1.dest,two_late_x && q0.rb==x1.dest};
            mstore_port <= xv1 && x1.store ? xstore_port[1] : xstore_port[0];
        end
        if (!d_busy) pstore_sel <= mstore_pair ? 3'b100 :
                                  mstore_port ? 3'b010 : 3'b001;
    end
    logic [1:0] xslot,m_slot;
    // A load or store and a following load can share one translation in a
    // direct segment, or within a mapped 4 KiB page. Any uncertainty
    // about the second access replays that instruction by itself.
    wire dual_pair = q0.mem && q1.mem && !q1.store;
    logic [31:0] address2;
    logic pair_ok;
    // Fold the two signed 12-bit immediates during issue. A pointer
    // increment and a dependent memory operation then need only one
    // address addition in X. Register-register ADD still needs offset 0.
    wire increment = win[0].inc;
    logic [12:0] combined;
    logic x_increment;
    always_ff @(posedge clk) if (advance) begin
        combined <= q0.imm[12:0] + q1.imm[12:0];
        x_increment <= increment;
    end
    wire [31:0] pair_offset = x_increment ? {{19{combined[12]}},combined} : b0;
    wire can_add_address = q1.mem && (increment || win[1].zero_off) && l1.pair_a && !q0.branch &&
                        win[0].add_op && !q0.md && !q0.mem &&
                        (!q1.store || l1.pair_b || !db1.wait_x);
    wire address_pair = can_add_address && !late0;
    // Two additions A+B and (A+B)+C can issue even if A is late.
    // Form B+C in X, then use the same late A for both sums in M.
    // Both architectural destinations remain independently visible.
    wire reassociate = win[0].addend && win[1].addend && l1.pair_a &&
                       !l1.pair_b && da0.late && !db0.late && !db1.late;
    logic xchain;
    always_ff @(posedge clk) if (advance) xchain <= reassociate;
    wire needs_early = (q0.branch && q1.mem && !near_branch) ||
                       (!fuse_pair && !addmul && !store_pair && (l1.pair_a || l1.pair_b));
    // Lane 2 has its own M-stage ALU. It can consume either
    // independent X result without extending the X combinational path.
    wire use1a = win[1].dest!=0 && q2.ra==win[1].dest;
    wire use1b = win[1].dest!=0 && q2.rb==win[1].dest;
    wire use0a = !use1a && win[0].dest!=0 && q2.ra==win[0].dest;
    wire use0b = !use1b && win[0].dest!=0 && q2.rb==win[0].dest;
    wire pair2a = use1a || use0a;
    wire pair2b = use1b || use0b;
    logic x_use1a,x_use1b;
    always_comb begin
        l2.prev_a = pair2a ? 0 : da2.prev;
        l2.prev_b = pair2b ? 0 : db2.prev;
        l2.load_a = !pair2a && da2.load_m;
        l2.load_b = !pair2b && db2.load_m;
        l2.second_a = !pair2a && da2.load_second;
        l2.second_b = !pair2b && db2.load_second;
        l2.pair_a = use0a;
        l2.pair_b = use0b;
    end
    wire [1:0] fuse2 = {use0a && q0.mem || use1a && q1.mem,
                        use0b && q0.mem || use1b && q1.mem};
    always_ff @(posedge clk) if (advance) begin
        xfuse2 <= win[2].cond ? fuse2 : 0;
        mfuse2 <= xfuse2;
        xfuse_slot <= {use1a,use1b};
        mfuse_slot <= xfuse_slot;
    end
    assign third_ok = !repeating && qcount>=3 && !q2.mem && !q2.sys && !q2.md && !win[2].trap &&
                      (q1.branch || win[1].sequential) && (q2.branch || win[2].sequential) &&
                      !(q2.branch && (q1.branch || q0.branch || win[2].indirect)) &&
                      !(q0.mem && q1.branch && (l1.pair_a || l1.pair_b)) &&
                      !((use0a || use0b) && (q0.mem ? !win[2].cond : var0 || late0 || q0.md)) &&
                      !((use1a || use1b) && (q1.mem ? !win[2].cond : var1 || late1 || q1.md)) &&
                      !(!pair2a && da2.wait_x) && !(!pair2b && db2.wait_x);
    logic x_address_pair;
    wire irq;
    always_comb begin
        l0 = {da0.prev, db0.prev, da0.load_m, db0.load_m, 2'b0,
              da0.load_second, db0.load_second};
        l1.pair_a = win[0].dest!=0 && q1.ra==win[0].dest;
        l1.pair_b = win[0].dest!=0 && q1.rb==win[0].dest;
        l1.prev_a = l1.pair_a ? 0 : da1.prev;
        l1.prev_b = l1.pair_b ? 0 : db1.prev;
        l1.load_a = !l1.pair_a && da1.load_m;
        l1.load_b = !l1.pair_b && db1.load_m;
        l1.second_a = !l1.pair_a && da1.load_second;
        l1.second_b = !l1.pair_b && db1.load_second;
    end
    always_comb begin
        pair_ok = qcount>=2 && !q0.sys && !q1.sys && !win[0].trap && !win[1].trap
               && (!q1.md || (!win[1].divide && !late1 && !(q0.md && win[0].divide)))
               && !(q0.branch && ((q1.branch && !win[0].fixed && !win[1].fixed) || (q1.mem && !memory_safe)))
               && (dual_pair || !((q0.mem || (q0.md && win[0].divide)) && q1.mem))
               && (q0.branch || win[0].sequential) && (fuse_pair || addmul || !((q0.mem || q0.md) && (l1.pair_a || l1.pair_b)))
               && !(xfused && q1.mem && (!q0.mem || q1.store)) && (!near_branch || (win[1].sequential && !q1.branch)) &&
                  !(needs_early && (late0 || var0) && !reassociate);
        // Arbitration of slot 1 runs independently of first-slot stalls.
        // Keep two consecutive reads together when a branch would
        // otherwise occupy one of the two memory ports.
        together = pair_ok && !(q0.branch && q1.mem && !q1.store &&
                                 qcount>=3 && q2.mem && !q2.store) &&
                   (near1 || can_add_address || !block1 || forward_store1);
        eligible = (!sleeping || irq) && qcount!=0 &&
                 !(xfused && (q0.store || q0.sys || q0.md || win[0].trap)) &&
                 (near_branch || forward_store0 || !block0);
        dispatch = advance && eligible;
        issue = !dispatch ? 0 : !together ? 1 : third_ok ? 3 : 2;
    end

    // Decode result enables in parallel with issue. In both stages
    // the adder, subtractor, shifters and logic only drive an OR mux.
    typedef struct packed {
        logic add, sub, less, unsign, shl, shr, arith, link;
        logic [3:0] truth;
    } op_mask_t;
    function automatic op_mask_t prepare(input decoded_t d);
        prepare = '0;
        if (d.branch) prepare.link = 1;
        else case (d.alu)
            1: prepare.sub = 1;
            2: prepare.less = 1;
            3: begin prepare.less = 1; prepare.unsign = 1; end
            4: prepare.truth = 4'b0001;
            5: prepare.truth = 4'b1000;
            6: prepare.truth = 4'b1110;
            7: prepare.truth = 4'b0110;
            8: prepare.shl = 1;
            9: prepare.shr = 1;
            10: begin prepare.shr = 1; prepare.arith = 1; end
            default: prepare.add = 1;
        endcase
    endfunction
    op_mask_t ox0,ox1,ox2,om0,om1,om2;
    always_ff @(posedge clk) if (advance) begin
        ox0 <= prepare(q0);
        ox1 <= prepare(q1);
        ox2 <= prepare(q2);
        om2 <= ox2;
        om0 <= ox0;
        om1 <= ox1;
    end
    function automatic logic [31:0] alu(input op_mask_t sel, input logic [31:0] u,v,
                                         input logic [4:0] amount, input logic [31:0] link);
        logic [32:0] right;
        logic [31:0] bools;
        logic less;
        right = $signed({sel.arith && u[31],u}) >>> amount;
        less = {u[31]^!sel.unsign,u[30:0]} < {v[31]^!sel.unsign,v[30:0]};
        for (int k=0;k<32;k++)
            bools[k] = u[k] ? (v[k] ? sel.truth[3] : sel.truth[2]) :
                              (v[k] ? sel.truth[1] : sel.truth[0]);
        alu = bools | ({32{sel.link}} & link) | {31'b0,sel.less && less} |
              ({32{sel.shl}} & (u << amount)) | ({32{sel.shr}} & right[31:0]) |
              ({32{sel.add}} & (u + v)) | ({32{sel.sub}} & (u - v));
    endfunction
    function automatic logic condition(input logic [5:0] op, input logic [31:0] a,b);
        logic lt, eq;
        begin
            lt = {a[31]^!op[1],a[30:0]} < {b[31]^!op[1],b[30:0]};
            eq = a==b;
            condition = op<6'h16 || ((op[3] ? lt : eq) ^ op[0]);
        end
    endfunction
    wire [31:0] xr0=alu(ox0,a0,b0,x0.imm[4:0],x0.pc+4), xr1=alu(ox1,a1,b1,x1.imm[4:0],x1.pc+4);
    wire [31:0] btarget0=(x0.inst[31:26]==6'h13 ? a0:x0.pc)+x0.imm;
    wire [31:0] btarget1=(x1.inst[31:26]==6'h13 ? a1:x1.pc)+x1.imm;
    logic [31:0] ma1,mb1,last_load,last_second;
    // Add the signed displacement to the forwarded word in two
    // parallel half-width carry chains. A negative displacement
    // borrows when the low half does not carry. A positive one
    // increments the high half only when the low half carries.
    logic [31:0] normal_address, deferred_address;
    logic [15:0] pointer_low, high_adjusted, high_unchanged;
    logic take_adjusted, take_unchanged;
    wire [16:0] pointer_sum = {1'b0,load_data[15:0]} + {1'b0,x0.imm[15:0]};
    wire adjust = pointer_sum[16] ^ x0.imm[31];
    always_ff @(posedge clk) if (advance) begin
        deferred_address <= deferred_data + x0.imm;
        pointer_low <= pointer_sum[15:0];
        high_adjusted <= load_data[31:16] + {{15{x0.imm[31]}},1'b1};
        high_unchanged <= load_data[31:16];
        take_adjusted <= pointer_x[3] && !deferred && adjust;
        take_unchanged <= pointer_x[3] && !deferred && !adjust;
    end
    assign dva = ({32{pointer_m[5]}} & deferred_address) |
                 ({32{pointer_m[4]}} & normal_address) |
                 {({16{take_adjusted}} & high_adjusted) |
                  ({16{take_unchanged}} & high_unchanged),
                  {16{pointer_m[3]}} & pointer_low} |
                 ({32{pointer_m[2]}} & p2.value) |
                 ({32{pointer_m[1]}} & p1.value) |
                 ({32{pointer_m[0]}} & p0.value);
    // The M-stage data mux uses a registered one-hot select per input.
    // Select preparation is independent of the arithmetic carry chains.
    logic [6:0] ma0_sel,mb0_sel,ma1_sel,mb1_sel,ma2_sel,mb2_sel;
    logic [31:0] ma2,mb2;
    logic m_use1a,m_use1b;
    function automatic logic [6:0] late_sel(input logic [2:0] prev, input logic load,paired,other);
        late_sel = {paired,load && !other,other,prev,!(|{paired,load,prev})};
    endfunction
    always_ff @(posedge clk) if (advance) begin
        ma2_sel <= late_sel(xl2.prev_a,xl2.load_a,xl2.pair_a,xl2.second_a);
        mb2_sel <= late_sel(xl2.prev_b,xl2.load_b,xl2.pair_b,xl2.second_b);
        m_use1a <= x_use1a;
        m_use1b <= x_use1b;
        ma0_sel <= late_sel(xl0.prev_a,xl0.load_a,xl0.pair_a,xl0.second_a);
        mb0_sel <= late_sel(xl0.prev_b,xl0.load_b,xl0.pair_b,xl0.second_b);
        ma1_sel <= xchain ? late_sel(xl0.prev_a,xl0.load_a,1'b0,xl0.second_a) :
                   late_sel(xl1.prev_a,xl1.load_a,xl1.pair_a,xl1.second_a);
        mb1_sel <= late_sel(xl1.prev_b,xl1.load_b,xl1.pair_b,xl1.second_b);
    end
    // Pass every producer explicitly, including data that can change
    // during an interlock without a change to the forwarding tags.
    function automatic logic [31:0] late_mux(input logic [6:0] sel,
        input logic [31:0] fallback, paired, first, second, older0, older1, older2);
        late_mux = ({32{sel[6]}} & paired) | ({32{sel[5]}} & first) | ({32{sel[4]}} & second) |
                   ({32{sel[3]}} & older2) | ({32{sel[2]}} & older1) |
                   ({32{sel[1]}} & older0) | ({32{sel[0]}} & fallback);
    endfunction
    logic [31:0] la0, lb0, la1, lb1, la2, lb2;
    always_comb begin
        la0 = late_mux(ma0_sel,ma,mr0,last_load,last_second,p0.value,p1.value,p2.value);
        lb0 = late_mux(mb0_sel,mb,mr0,last_load,last_second,p0.value,p1.value,p2.value);
        la1 = late_mux(ma1_sel,ma1,mr0,last_load,last_second,p0.value,p1.value,p2.value);
        lb1 = late_mux(mb1_sel,mb1,mr0,last_load,last_second,p0.value,p1.value,p2.value);
        la2 = m_use1a ? mr1 : late_mux(ma2_sel,ma2,mr0,last_load,last_second,p0.value,p1.value,p2.value);
        lb2 = m_use1b ? mr1 : late_mux(mb2_sel,mb2,mr0,last_load,last_second,p0.value,p1.value,p2.value);
    end
    wire [31:0] final_alu2 = alu(om2,la2,lb2,lb2[4:0],m2.pc+4);
    wire [31:0] store_value = mv1 && m1.mem && !m0.mem ? lb1 : lb0;
    wire [31:0] final_alu0 = alu(om0,la0,lb0,lb0[4:0],m0.pc+4);
    wire [31:0] final_alu1 = alu(om1,la1,lb1,lb1[4:0],m1.pc+4);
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
    wire [31:0] btarget2 = x2.pc+x2.imm;
    logic wrong_target2, wrong_fall2, m_use2;
    logic [31:0] fall2;
    wire x_use2 = xv2 && x2.branch;
    always_ff @(posedge clk) if (advance) begin
        m_use2 <= x_use2;
        wrong_target2 <= btarget2!=x2.npc;
        wrong_fall2 <= x2.pc+4!=x2.npc;
        fall2 <= x2.pc+4;
    end
    wire x_use1 = xv1 && (!x0.branch || (x0.fixed_jump && x1.branch));
    logic m_use1;
    always_ff @(posedge clk) if (advance) m_use1 <= x_use1;
    // Resolve comparisons in parallel and select the predicate with
    // a single LUT. A jump, non-branch or equality test must not
    // depend on an unused, potentially unknown ordering comparison.
    // Mask bits are {use equality, use less-than, invert}.
    function automatic logic [2:0] branch_mask_from_inst(input logic [31:0] bits);
        case (bits[31:26])
            6'h13,6'h14,6'h15: branch_mask_from_inst=3'b001;
            6'h16,6'h17: branch_mask_from_inst={2'b10,bits[26]};
            6'h18,6'h1a,6'h19,6'h1b: branch_mask_from_inst={2'b01,bits[26]};
            default: branch_mask_from_inst=0;
        endcase
    endfunction
    logic [2:0] test0,test1,test2;
    always_ff @(posedge clk) if (advance) begin
        test0 <= branch_mask_from_inst(x0.inst);
        test1 <= branch_mask_from_inst(x1.inst);
        test2 <= branch_mask_from_inst(x2.inst);
    end
    function automatic logic evaluate(input logic [2:0] mask,
                                      input logic unsign, input logic [31:0] a,b);
        logic lt;
        lt = {a[31]^!unsign,a[30:0]} < {b[31]^!unsign,b[30:0]};
        evaluate = mask[0] ^ ((mask[2] && a==b) || (mask[1] && lt));
    endfunction
    wire yes0 = evaluate(test0,m0.inst[27],la0,lb0);
    wire yes1 = evaluate(test1,m1.inst[27],la1,lb1);
    wire yes2 = evaluate(test2,m2.inst[27],la2,lb2);
    assign taken = m_use2 ? yes2 : m_use1 ? yes1 : yes0;
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && mv0) begin
        // A fused comparison has no defined value in M. Verify its
        // outcome at W, when both architectural operands are ready.
        if (!delayed || m_use1 || m_use2)
            assert(yes0 == (m0.branch && condition(m0.inst[31:26],la0,lb0)));
        if (mv1 && (!delayed || m_use2 || !m_use1))
            assert(yes1 == (m1.branch && condition(m1.inst[31:26],la1,lb1)));
        if (mv2 && (!delayed || !m_use2))
            assert(yes2 == (m2.branch && condition(m2.inst[31:26],la2,lb2)));
    end
`endif
    always_ff @(posedge clk) begin
        if (!resetn || redirect) begin
            xv2 <= 0;
            mv2 <= 0;
            xv0 <= 0;
            xv1 <= 0;
            mv0 <= 0;
            mv1 <= 0;
        end else if (advance) begin
            xv2 <= eligible && together && third_ok;
            mv2 <= xv2;
            xv0 <= eligible;
            xv1 <= eligible && together;
            mv0 <= xv0;
            mv1 <= xv1;
        end
        if (advance) begin
            x_address_pair <= address_pair;
            xstore <= forward_store0;
            xstore1 <= forward_store1 || store_pair;
            mstore <= xstore || (xv1 && xstore1);
            xnear <= near_branch ? near_args : 0;
            xnear1 <= near1 ? near1_args : 0;
            xslot1 <= {xv1 && xslow1 && x1.dest==q1.ra,
                       xv1 && xslow1 && x1.dest==q1.rb};
            mnear <= xv1 && x1.branch ? xnear1 : xnear;
            xslot <= {xv1 && xslow1 && x1.dest==q0.ra,
                      xv1 && xslow1 && x1.dest==q0.rb};
            m_slot <= xv1 && x1.branch ? xslot1 : xslot;
            x2 <= q2;
            m2 <= x2;
            xl2 <= l2;
            x_use1a <= use1a;
            x_use1b <= use1b;
            ma2 <= a2;
            mb2 <= b2;
            x0 <= q0;
            x1 <= q1;
            m0 <= x0;
            m1 <= x1;
            mr0 <= xr0;
            mr1 <= xr1;
            ma <= a0;
            mb <= b0;
            ma1 <= a1;
            mb1 <= xchain ? (b0 + b1) : b1;
            xl0 <= l0;
            xl1 <= l1;
            ml0 <= xl0;
            ml1 <= xl1;
            address2 <= a1 + x1.imm;
            normal_address <= xv1 && x1.mem && !x0.mem ?
                   (x_address_pair ? (a0 + pair_offset) : (a1 + x1.imm)) : (a0 + x0.imm);
            branch_target <= x_use2 ? btarget2 : x_use1 ? btarget1 : btarget0;
        end
    end

    // All side effects are authorized at the head of the pipeline. When the
    // second operation faults the first one is still allowed to retire.
    // A branch waiting for load data may speculatively read cached
    // direct RAM. Resolve it while the data cache checks tags. Unmapped,
    // device or faulting addresses instead reissue on the resolved path.
    // A second load may issue behind a load/compare. Resolve the
    // first branch while checking the second load in P. Only aligned,
    // direct, cacheable RAM may be read without a resolved branch.
    wire shadow_load = pending_cmp && mv0 && m0.mem;
    wire probe_load = (m0.branch && |mnear && mv1 && m1.mem) || shadow_load;
    wire annul_memory = m0.branch && !(|mnear) && (early_taken ? wrong_target0 : wrong_fall0);
    wire secondary_mem = mv1 && m1.mem && !m0.mem && !annul_memory;
    wire [31:0] phys2 = {dpa[31:29],ddirect ? address2[28:12] : dpa[28:12],address2[11:0]};
    wire second_ram = phys2[31:24]==8'h1c || phys2[31:28]==0 ||
                      phys2[30] || phys2[31:29]==3'b100;
    wire same_translation = ddirect ? address2[31:29]==dva[31:29] : address2[31:12]==dva[31:12];
    wire aligned2 = m1.inst[23] ? !(|address2[1:0]) : !m1.inst[22] || !address2[0];
    wire dual_access = dual_m && dcached && same_translation && aligned2 && second_ram;
    wire replay = dual_m && !dual_access;
    logic pdual;
    wire mem = m0.mem || secondary_mem;
    wire store = secondary_mem ? m1.store : m0.store;
    wire [31:0] inst = m0.inst;
    // Width is known before the branch resolves. Annulment removes
    // the entire second memory access, so it cannot change the width
    // of a surviving access.
    logic [1:0] size;
    logic load_unsigned;
    wire [31:0] x_mem_inst = xv1 && x1.mem && !x0.mem ? x1.inst : x0.inst;
    always_ff @(posedge clk) if (advance) begin
        size <= x_mem_inst[31:25]==7'h10 ? 2'd2 : x_mem_inst[23:22];
        load_unsigned <= x_mem_inst[25];
    end
`ifndef SYNTHESIS
    wire [31:0] check_mem = secondary_mem ? m1.inst : m0.inst;
    always @(posedge clk) if (resetn && mv0 && mem) begin
        assert(size == (check_mem[31:25]==7'h10 ? 2'd2 : check_mem[23:22]));
        assert(load_unsigned == check_mem[25]);
    end
`endif
    wire misaligned = size==2 ? |dva[1:0] : size==1 && dva[0];
    wire cacop = inst[31:22]==10'h018;
    wire is_ibar = inst[31:15]==17'h70e5;
    wire is_idle = inst[31:15]==17'hc91;
    wire is_ertn = inst==32'h06483800;
    wire is_sc = inst[31:24]==8'h21;
    wire write_csr = inst[31:24]==8'h04 && inst[9:5]!=0;
    logic translate_op;
    always_ff @(posedge clk) if (advance)
        translate_op <= x0.inst[31:22]==10'h018 && x0.inst[4:3]==2;
    wire [2:0] cache_cmd = is_ibar ? 3'd4 : {1'b0,inst[4:3]}+1'b1;
    wire do_ic = is_ibar || (cacop && inst[2:0]==0);
    wire do_dc = is_ibar || (cacop && inst[2:0]==1);
    // Decode indexed maintenance alongside effective address generation.
    // A normal access and a hit-based CACOP both need the physical page.
    logic index_op;
    always_ff @(posedge clk) if (advance)
        index_op <= x0.inst[31:22]==10'h018 && x0.inst[4:3]!=2;
    assign op_addr = {index_op ? dva[31:12] : dpa[31:12], dva[11:0]};
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && mv0)
        assert(index_op == (cacop && !translate_op));
`endif
    wire user_mode, llbit;
    wire [31:0] csr_result,trap_pc;
    logic [5:0] cause_m, cause_q;
    logic synchronous;
    always_comb begin
        synchronous=1;
        if (m0.fault[6]) cause_m=m0.fault[5:0];
        else if (inst[31:15]==17'h056) cause_m=11;
        else if (inst[31:15]==17'h054) cause_m=12;
        else if (m0.illegal) cause_m=13;
        else if (m0.kernel && user_mode) cause_m=14;
        else if (mem && !probe_load && misaligned) cause_m=9;
        else if ((mem || translate_op) && !probe_load && page_fault) cause_m=dfault[5:0];
        else begin synchronous=0; cause_m=0; end
    end
    // The authorization cycle freezes M. Snapshot the synchronous
    // cause there, keeping address and translation out of CSR enables.
    // Interrupt priority still reflects the retirement edge itself.
    always_ff @(posedge clk) cause_q <= cause_m;
    wire [5:0] ecode = irq ? 6'd0 : cause_q;
    wire exception = irq || synchronous;
    wire [7:0] page_map, cache_map, low_map;
    wire [2:0] segment = dva[31:29];
    wire safe_ram = cache_map[segment] ||
                    (low_map[segment] && (!dva[28] || dva[28:24]==5'h1c));
    wire deny_load = probe_load && (misaligned || !safe_ram);
    // A mapped access holds M until the translation has been sampled.
    // Keep the full VPN match and permission logic local to the MMU.
    // DA and direct windows can still accept one request every cycle.
    logic page_checked, page_fault;
    wire page_wait = dvalid && page_map[segment] && !page_checked;
    always_ff @(posedge clk) begin
        if (!resetn || redirect || advance) begin
            page_checked <= 0;
            page_fault <= 0;
        end else if (dvalid && !dwait) begin
            page_checked <= 1;
            page_fault <= dfault[6];
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && mv0 && !redirect && (mem || translate_op)) begin
        assert(!dwait || page_map[segment]);
        if (dvalid && !page_wait) begin
            assert(!dwait && page_map[segment]==!ddirect);
            assert(page_fault==dfault[6]);
        end
        assert(safe_ram == (!dwait && ddirect && dcached && !dfault[6] &&
                (dpa[31:24]==8'h1c || dpa[31:28]==0 || dpa[30] || dpa[31:29]==3'b100)));
    end
`endif
    logic retry_iteration;
    wire bad_iteration = repeating && mv0 && (irq || misaligned || !safe_ram);
    // Stop only the side effects on a rejected iteration. The queue
    // and both ALU stages may keep moving while the older P result
    // drains and its branch finally resolves.
    wire reject_stream = retry_iteration || bad_iteration;
    always_ff @(posedge clk)
        retry_iteration <= resetn && !redirect && reject_stream;
    wire replay_stream = !redirect && reject_stream && !d_busy && !p0.valid;
    wire [31:0] epc = secondary_mem && !irq ? m1.pc : m0.pc;
    wire [31:0] badv = m0.fault[6] ? m0.pc : dva;
    // The privilege unit always sees stable inputs for one full cycle.
    // This is a local retirement barrier. The preceding data transaction
    // must have completed, so its tag comparison need not gate CSR writes.
    wire dvalid;
    wire serial_md;
    logic md_started,md_done;
    // Detect unconditional interlocks from X metadata. Decode traps,
    // CSR privilege faults, illegal instructions and CACOP translation
    // faults already have the system bit and need no separate enable.
    logic barrier_op, data_op, ic_op, iterative;
    always_ff @(posedge clk) if (advance) begin
        barrier_op <= x0.sys || x0.fault[6];
        data_op <= x0.mem || (xv1 && x1.mem);
        ic_op <= x0.inst[31:15]==17'h70e5 ||
                 (x0.inst[31:22]==10'h018 && x0.inst[2:0]==0);
        iterative <= x0.md && x0.mdop[2];
    end
    wire special = barrier_op || irq ||
                   (data_op && !annul_memory && !probe_load && (misaligned || page_fault));
    logic authorized;
    always_ff @(posedge clk) begin
        if (!resetn || redirect || advance) authorized <= 0;
        // An LL/SC or hit-based cache operation cannot acquire
        // authorization before a data translation is ready. This leaves
        // the CSR write enable independent of the live memory lanes.
        else if (mv0 && special && !d_busy && !pending_cmp && !page_wait) authorized <= 1;
    end
    wire unit_ready = !(drain_ic && !ic_ready) &&
                 !(mv0 && serial_md && !(md_started && md_done));
    wire ready = !page_wait && unit_ready;
    wire exc = !repeating && authorized && unit_ready && mv0 && (irq || |cause_q) && !redirect;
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
    // The data translation has been checked before authorization.
    // IRQ and instruction cache drain status can still change.
    wire sys_permit = authorized && sys_eligible && !irq && !redirect;
    wire sys_commit = sys_permit && !(sys_data && page_fault) &&
                      !(sys_fetch && !ic_ready);
    // Indexed cache operations cannot update privileged state.
    wire priv_permit = sys_permit && !sys_fetch && (!sys_data || (m0.mem && !page_fault));
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn) begin
        if (authorized) begin
            assert(!page_wait);
            if (!redirect) begin
                assert(cause_q==cause_m);
                assert(exception==(irq || |cause_q));
                assert(exc==(!repeating && ready && mv0 && exception));
            end
        end
        assert(sys_commit == (authorized && ready && mv0 && m0.sys && !exception && !redirect));
        if (priv_permit && m0.mem) assert(inst[31:25]==7'h10);
        assert(priv_permit ==
               (sys_commit && !sys_fetch && (!sys_data || m0.mem)));
    end
`endif
    // Stores must resolve the branch before a younger store can
    // reach M. Reads can compare at W, with two younger iterations
    // discarded on exit. No younger read may have device side effects.
    logic alu_l,alu_r,load_l,load_r;
    always_ff @(posedge clk) if (starting) begin
        alu_l <= crj!=0 && crj==stream.dst;
        alu_r <= crd!=0 && crd==stream.dst;
        load_l <= crj!=0 && crj==stream.ldst;
        load_r <= crd!=0 && crd==stream.ldst;
    end
    wire test_store = condition(stream.test.inst[31:26],alu_l ? mr0 : inv_a,alu_r ? mr0 : inv_b);
    wire test_load = condition(stream.test.inst[31:26],
        load_l ? w1.value : alu_l ? w0.value : inv_a,
        load_r ? w1.value : alu_r ? w0.value : inv_b);
    wire read_exit = group_end && stream.load && test_load!=stream.sense;
    wire commit = !reject_stream && advance && mv0 && !exception && !redirect;
    wire write_exit = commit && repeating && !stream.load && test_store!=stream.sense;
    wire leave_stream = read_exit || write_exit;
    // Register restart sources independently. A late loop comparison
    // need not traverse the normal branch and exception priority tree.
    logic loop_go, control_restart;
    assign redirect = control_restart || loop_go;
    logic [31:0] loop_pc;
    always_ff @(posedge clk) begin
        loop_go <= resetn && (leave_stream || replay_stream);
        loop_pc <= leave_stream ? stream.exit_pc : stream.a.pc;
        if (!resetn) begin
            p_stream <= 0;
            w_stream <= 0;
        end else if (!d_busy) begin
            p_stream <= repeating && commit;
            w_stream <= p_stream;
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && repeating && !redirect) begin
        if (dispatch) assert(!third_ok && together && q0.pc==stream.a.pc && q1.pc==stream.memop.pc);
        if (mv0) assert(mv1 && !m0.mem && m1.mem && !m0.branch && !m1.branch);
    end
`endif
    wire ivalid = resetn;
    assign dvalid = mv0 && (mem || translate_op) && !probe_load;
    privileged #(.SERIALIZED(1), .PIPE_TLB_WRITE(1), .CHECK_LLSC_TRANSLATION(0))
        priv(.commit(priv_permit), .rj(ma), .rd(mb), .esubcode(9'b0), .*);

    assign serial_md = iterative;
    wire md_start = !redirect && mv0 && serial_md && !md_started && !d_busy;
    wire [31:0] md_result;
    muldiv md_unit(.start(md_start),.op({1'b1,m0.mdop[1:0]}),.a(ma),.b(mb),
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
    assign drain_ic = mv0 && ic_op;
    assign advance = ready && !d_busy && !(mv0 && special && !authorized);
    assign icmd = sys_commit && do_ic ? cache_cmd : 3'd0;
    assign dcmd = sys_commit && do_dc ? cache_cmd : 3'd0;
    assign packet_pc = m_use2 ? m2.packet_pc : m_use1 ? m1.packet_pc : m0.packet_pc;
    assign branch_inst = m_use2 ? m2.inst : m_use1 ? m1.inst : m0.inst;
    assign branch_pc = m_use2 ? m2.pc : m_use1 ? m1.pc : m0.pc;
    assign update = commit && !replay && (m_use2 || (m_use1 ? m1.branch : m0.branch));
    wire [31:0] resolved = taken ? branch_target : (m_use2 ? fall2 : m_use1 ? fall1 : fall0);
    wire [31:0] predicted = m_use2 ? m2.npc : m_use1 ? m1.npc : m0.npc;
    wire serialize = cacop || is_ibar || is_idle || is_ertn || write_csr ||
                     (inst[31:24]==8'h06 && !cacop);
    // Invalidate at the redirect edge. The offending instruction has
    // committed, and no new path can use a trace before this edge.
    always_ff @(posedge clk) boundary <= resetn && (exc || (sys_commit && serialize) || fence_i);
    wire bad_target = m_use2 ? wrong_target2 : m_use1 ? wrong_target1 : wrong_target0;
    wire wrong0 = yes0 ? wrong_target0 : wrong_fall0;
    wire wrong1 = yes1 ? wrong_target1 : wrong_fall1;
    wire mispredict = m_use2 ? (yes2 ? wrong_target2 : wrong_fall2) : m_use1 ? wrong1 : wrong0;
    wire stale_slot = m0.branch && !m_use1 && mv1 && !m1.fixed_jump && wrong_fall1;
    wire fused2 = mv2 && |mfuse2;
    wire fused = (mv1 && m0.mem && m1.branch && (ml1.pair_a || ml1.pair_b)) || fused2;
    wire delayed = fused || |mnear;
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && mv1 && m0.branch && m1.branch) begin
        if (m_use1) begin assert(m0.inst[31:26]==6'h14 && !wrong0); end
        else begin assert(m1.inst[31:26]==6'h14 && !wrong1); end
    end
`endif
    typedef struct packed {
        logic [31:0] a,b;
        logic [31:0] pc, target, inst, pkt;
        logic [1:0] which;
        logic [1:0] slot;
        logic bad_t,bad_f,both,keep1;
    } compare_t;
    compare_t cmp_m,cmp_p,cmp_w;
    logic pending_cmp,late_valid;
    always_comb begin
        cmp_m.a = m_use2 ? la2 : m_use1 ? la1 : la0;
        cmp_m.b = m_use2 ? lb2 : m_use1 ? lb1 : lb0;
        cmp_m.pc = branch_pc;
        cmp_m.target = branch_target;
        cmp_m.inst = branch_inst;
        cmp_m.pkt = packet_pc;
        cmp_m.which = fused2 ? mfuse2 : fused ? {ml1.pair_a,ml1.pair_b} : mnear;
        cmp_m.slot = fused2 ? mfuse_slot : fused ? 0 : m_slot;
        cmp_m.bad_t = deny_load || bad_target;
        cmp_m.bad_f = deny_load || (m_use2 ? wrong_fall2 : m_use1 ? wrong_fall1 : wrong_fall0);
        cmp_m.both = fused;
        cmp_m.keep1 = m_use1 && !fused;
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
    assign redirect_pc = loop_go ? loop_pc : cmp_sel ? (cmp_taken_q ? cmp_jump_q : cmp_linear_q) :
                         trap_sel ? fault_q : skip_q ? skip_pc : jump_sel ? jump_q : linear_q;
    // A deferred load comparison and a branch without dependencies can
    // retire together. Prioritise the latter (possibly a call or return)
    // and remember the older conditional for the next idle training slot.
    wire immediate_branch = mv0 && !redirect && (m0.branch || (mv1 && m1.branch) || (mv2 && m2.branch)) && !delayed;
    // Only an immediate branch behind a pending data comparison
    // needs to wait. Use the training register as a one-cycle buffer.
    // In a three-way collision the current M branch takes priority.
    wire hold_branch = train_speculative && !immediate_branch;
    wire occupied = immediate_branch || train_speculative;
    logic saved_cmp, saved_taken;
    logic [31:0] saved_pkt, saved_pc, saved_inst, saved_target;
    always_ff @(posedge clk) begin
        saved_cmp <= resetn && ((late_valid && occupied) ||
                                (saved_cmp && (late_valid || occupied)));
        if (late_valid && occupied) begin
            saved_pkt <= cmp_w.pkt;
            saved_pc <= cmp_w.pc;
            saved_inst <= cmp_w.inst;
            saved_target <= cmp_w.target;
            saved_taken <= late_taken;
        end
    end
    (* keep="true" *) wire check0 = resetn && commit && !delayed && !m_use1;
    (* keep="true" *) wire check1 = resetn && commit && !delayed && m_use1 && !m_use2;
    (* keep="true" *) wire check2 = resetn && commit && !delayed && m_use2;
    (* keep="true" *) wire must_redirect = resetn && (late_wrong ||
                   (!redirect && (exc || (commit && (serialize || replay || (!delayed && stale_slot))))));
    // No store or serial instruction can enter the first packet
    // behind a fused branch. On a miss cancel the second packet
    // at the D-cache request register and the first at the register file.
    always_ff @(posedge clk) begin
        if (!resetn || late_wrong) begin
            late_valid <= 0;
            pending_cmp <= 0;
        end else begin
            late_valid <= !d_busy && (pending_cmp || (commit && |mnear));
            if (!d_busy) pending_cmp <= commit && !replay && fused;
        end
        if (!d_busy) cmp_p <= cmp_m;
        cmp_w <= pending_cmp ? cmp_p : cmp_m;
        // For device, paged and unaligned accesses force a refetch at
        // the actual successor, even on a correct path prediction.
        if (shadow_load && deny_load) begin
            cmp_w.bad_t <= 1;
            cmp_w.bad_f <= 1;
        end
        train_speculative <= resetn && pending_cmp && immediate_branch && update && !late_wrong;
        train <= resetn && (immediate_branch ? update && !late_wrong && !pending_cmp :
                          hold_branch ? late_valid && !late_wrong : late_valid || saved_cmp);
        if (!hold_branch) begin
            train_taken <= immediate_branch ? taken : late_valid ? late_taken : saved_taken;
            train_pc <= immediate_branch ? branch_pc : late_valid ? cmp_w.pc : saved_pc;
            train_target <= immediate_branch ? branch_target : late_valid ? cmp_w.target : saved_target;
            train_inst <= immediate_branch ? branch_inst : late_valid ? cmp_w.inst : saved_inst;
            train_pkt <= immediate_branch ? packet_pc : late_valid ? cmp_w.pkt : saved_pkt;
        end
        control_restart <= must_redirect || (check0 && wrong0) || (check1 && wrong1) ||
                    (check2 && (yes2 ? wrong_target2 : wrong_fall2));
        cmp_sel <= late_wrong;
        cmp_taken_q <= late_taken;
        cmp_jump_q <= cmp_w.target;
        cmp_linear_q <= cmp_w.pc+4;
        trap_sel <= exc || is_ertn;
        fault_q <= trap_pc;
        skip_q <= replay || (!wrong0 && stale_slot);
        skip_pc <= replay ? m1.pc : fall1;
        jump_sel <= taken;
        jump_q <= branch_target;
        linear_q <= m_use2 ? fall2 : m_use1 ? fall1 : fall0;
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
    wire [31:0] load_data,raw_second;
    // The two load ports sign-extend independently.
    // Decode the second port before the RAM response. When the
    // request is replayed, every mask is zero regardless of RAM data.
    logic [3:0] byte_pick2, byte_sign2, sign_pick2;
    logic [1:0] mid_pick2;
    logic wide2;
    wire [3:0] lane2 = 4'b1 << address2[1:0];
    wire [3:0] sign_lane2 = 4'b1 << {address2[1],address2[0] || m1.inst[22]};
    always_ff @(posedge clk) if (!d_busy) begin
        byte_pick2 <= dual_access ? lane2 : 0;
        byte_sign2 <= dual_access && !m1.inst[25] && !m1.inst[23] && !m1.inst[22] ? lane2 : 0;
        sign_pick2 <= dual_access && !m1.inst[25] && !m1.inst[23] ? sign_lane2 : 0;
        mid_pick2 <= dual_access && (m1.inst[23] || m1.inst[22]) ?
                     (address2[1] ? 2'b10 : 2'b01) : 0;
        wide2 <= dual_access && m1.inst[23];
    end
    (* keep="true" *) wire byte_lo2 = (byte_sign2[0] && raw_second[7]) || (byte_sign2[1] && raw_second[15]);
    (* keep="true" *) wire byte_hi2 = (byte_sign2[2] && raw_second[23]) || (byte_sign2[3] && raw_second[31]);
    (* keep="true" *) wire sign2_lo = (sign_pick2[0] && raw_second[7]) || (sign_pick2[1] && raw_second[15]);
    (* keep="true" *) wire sign2_hi = (sign_pick2[2] && raw_second[23]) || (sign_pick2[3] && raw_second[31]);
    wire [31:0] load_second;
    assign load_second[31:16] = (raw_second[31:16] & {16{wide2}}) | {16{sign2_lo || sign2_hi}};
    assign load_second[15:8] = (raw_second[15:8] & {8{mid_pick2[0]}}) |
                               (raw_second[31:24] & {8{mid_pick2[1]}}) | {8{byte_lo2 || byte_hi2}};
    assign load_second[7:0] = (raw_second[7:0] & {8{byte_pick2[0]}}) |
                              (raw_second[15:8] & {8{byte_pick2[1]}}) |
                              (raw_second[23:16] & {8{byte_pick2[2]}}) |
                              (raw_second[31:24] & {8{byte_pick2[3]}});
    wire launch = !reject_stream && ready && mv0 && !exception && !redirect && (!m0.sys || authorized) && ((mem && (!is_sc || llbit)) || do_dc);
    logic dval_q, dlast_q;
    logic [31:0] drdata_q;
    always_ff @(posedge clk) begin
        dval_q <= resetn && d_valid;
        dlast_q <= d_last;
        drdata_q <= d_data;
    end
    wire [31:0] recent_data = ({32{pstore_sel[2]}} & p0.value) |
                              ({32{pstore_sel[1]}} & last_second) |
                              ({32{pstore_sel[0]}} & last_load);
    dcache l1d(.access(launch && !late_wrong && !deny_load),.addr(op_addr),.cached(dcached),.wr(store),
               .dual(dual_access),.addr2(phys2),.rdata2(raw_second),
               .recent_store(mstore),.recent_data(recent_data),
               .cmd(dcmd),.wdata(write_data),.strb(byte_mask),.busy(d_busy),
               .rdata(load_data),.d_valid(dval_q),.d_last(dlast_q),.d_data(drdata_q),.*);
    wire [31:0] value0 = serial_md ? md_result : is_sc ? {31'b0,llbit} :
                         m0.sys && !m0.mem ? csr_result : final_alu0;
    // Four 17x17 DSP products in M. Operand halves acquire a sign
    // bit only at the high end of signed MULH. Carry-save reduction
    // in P combines the overlapping three terms before selection.
    logic [31:0] mul_a, mul_b;
    logic [31:0] next_mul_a, next_mul_b;
    logic [31:0] ll, hh;
    logic [32:0] lh, hl;
    logic product_high;
    wire signed [16:0] al = {1'b0,mul_a[15:0]};
    wire signed [16:0] bl = {1'b0,mul_b[15:0]};
    wire signed [16:0] ah = {m0.mdop==1 && mul_a[31],mul_a[31:16]};
    wire signed [16:0] bh = {m0.mdop==1 && mul_b[31],mul_b[31:16]};
    always_ff @(posedge clk) begin
        if (advance) begin
            mul_a <= next_mul_a;
            mul_b <= next_mul_b;
        end
        if (!d_busy) begin
            ll <= al*bl;
            hh <= ah*bh;
            lh <= al*bh;
            hl <= ah*bl;
            product_high <= m0.mdop!=0;
        end
    end
    wire [47:0] out_pair = {hh,ll[31:16]};
    wire [47:0] lo_hi = {{15{lh[32]}},lh};
    wire [47:0] hi_lo = {{15{hl[32]}},hl};
    wire [47:0] xor_terms = out_pair ^ lo_hi ^ hi_lo;
    wire [47:0] carries = (out_pair & lo_hi) | (out_pair & hi_lo) | (lo_hi & hi_lo);
    wire [47:0] upper_product = xor_terms + (carries << 1);
    wire [31:0] product = product_high ? upper_product[47:16] : {upper_product[15:0],ll[15:0]};
    // Independent multiplier in slot one. Use the ordinary registered
    // X operands and keep its writeback on the second delayed-result bus.
    logic pmul1, high1;
    logic [31:0] ll1, hh1;
    logic [32:0] lh1, hl1;
    wire signed [16:0] al1 = {1'b0,ma1[15:0]};
    wire signed [16:0] bl1 = {1'b0,mb1[15:0]};
    wire signed [16:0] ah1 = {m1.mdop==1 && ma1[31],ma1[31:16]};
    wire signed [16:0] bh1 = {m1.mdop==1 && mb1[31],mb1[31:16]};
    always_ff @(posedge clk) if (!d_busy) begin
        ll1 <= al1*bl1;
        hh1 <= ah1*bh1;
        lh1 <= al1*bh1;
        hl1 <= ah1*bl1;
        high1 <= m1.mdop!=0;
        pmul1 <= mv1 && m1.md;
    end
    wire [47:0] double1 = {hh1,ll1[31:16]};
    wire [47:0] low_high1 = {{15{lh1[32]}},lh1};
    wire [47:0] high_low1 = {{15{hl1[32]}},hl1};
    wire [47:0] xor1 = double1 ^ low_high1 ^ high_low1;
    wire [47:0] carries1 = (double1 & low_high1) | (double1 & high_low1) | (low_high1 & high_low1);
    wire [47:0] upper1 = xor1 + (carries1 << 1);
    wire [31:0] product1_high = upper1[47:16];
    wire [31:0] product1_low = {upper1[15:0],ll1[15:0]};
    logic accumulate;
    logic [31:0] addend;
    always_ff @(posedge clk) if (!d_busy) begin
        accumulate <= maddmul;
        addend <= ml1.pair_a ? lb1 : la1;
    end
    // The two cross terms contribute only to the upper half.
    // Compress these with the high halves of LL and the addend.
    wire [15:0] carry1 = (lh[15:0] & hl[15:0]) |
                          (ll[31:16] & (lh[15:0] | hl[15:0]));
    wire [15:0] sum1 = lh[15:0] ^ hl[15:0] ^ ll[31:16];
    wire [15:0] carry2 = (sum1 & (carry1 << 1)) |
                          (addend[31:16] & (sum1 | (carry1 << 1)));
    wire [15:0] sum2 = sum1 ^ (carry1 << 1) ^ addend[31:16];
    wire [31:0] mac_value = {sum2,ll[15:0]} + {carry2[14:0],1'b0,addend[15:0]};
    wire [31:0] extended, prior_value, w_value0, w_value1;
    // Only a real delayed result is ever read through this bus.
    // The normal ALU value need not propagate to the hold registers.
    wire [31:0] secondary_alternate;
    // A full multiply result need only drive the last LUT. The
    // load port and MAC prepare their contribution independently.
    wire [31:0] mul_out = ({32{pmul1 && high1}} & product1_high) |
                          ({32{pmul1 && !high1}} & product1_low);
    wire [31:0] mem_out = load_second | secondary_alternate;
    wire [31:0] second_result = mem_out | mul_out;
    // P can retire while M is waiting on a TLB walk or the divider. Keep
    // the older load available for M until this transfer actually advances.
    logic deferred;
    logic [31:0] deferred_data;
    // If a load drains while M is blocked there cannot be a second
    // valid P packet until M advances. W already stores that value.
    wire [31:0] deferred_second = w1.value;
    always_ff @(posedge clk) begin
        if (!resetn) deferred <= 0;
        else if (advance) begin
            deferred <= 0;
            if (deferred || ((pload || pdual || pmul1) && p0.valid)) begin
                last_load <= prior_value;
                last_second <= deferred ? deferred_second : second_result;
            end
        end else if (!d_busy && (pload || pdual || pmul1) && p0.valid) deferred <= 1;
        if (!d_busy && (pload || pdual || pmul1) && p0.valid) begin
            deferred_data <= extended;
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && mv0) begin
        // dfault is data, valid only on a completed translation. While
        // waiting, check the interlock instead of comparing a stale or
        // uninitialized fault code. This includes wrong-path addresses.
        if (dvalid && !redirect && (dwait || page_wait)) begin
            assert(!advance && !commit && !launch && !exc && !sys_commit);
            assert(!priv_permit || (m0.mem && !do_dc));
        end else begin
            if (!redirect) assert(special == (m0.sys || exception));
        end
        if (deferred) assert(!p0.valid);
        assert(ic_op == do_ic);
        assert(iterative == (m0.md && !fast_mul(m0)));
    end
    always @(posedge clk) if (resetn) begin
        if (dispatch && together && addmul)
            assert(q0.md && q0.mdop==0 && !q1.md);
        if (train_speculative) assert(late_valid && !train);
        if (pending_cmp && mv0)
            assert(!m0.sys && !m0.store && !(mv1 && m1.store));
        if (pending_cmp && l1d.access)
            assert(shadow_load && safe_ram && !misaligned && !store);
    end
    always @(posedge clk) if (resetn && commit && probe_load) begin
        if (shadow_load) begin
            assert(!m0.store && !m0.sys && !(mv1 && m1.store));
            assert(!deny_load || !l1d.access);
        end else begin
            assert(!m1.store && delayed && !m0.mem && m1.sequential);
        end
    end
    always @(posedge clk) if (resetn && commit && !late_wrong && mv1 && m0.branch && m1.mem && !probe_load)
        assert(annul_memory == mispredict && !delayed && !m0.mem);
    logic held_compare, uses_held_compare;
    always_ff @(posedge clk) begin
        if (!resetn || redirect || advance) held_compare <= 0;
        else if (!d_busy && mv0 && |mnear && p0.valid) held_compare <= 1;
        uses_held_compare <= held_compare && !pending_cmp;
    end
    always @(posedge clk) if (resetn && late_valid) begin
        assert(!sys_commit && !exc);
        assert(!$isunknown(late_taken));
        assert(late_taken == evaluate(branch_mask_from_inst(cmp_w.inst),cmp_w.inst[27],
                    cmp_w.which[1] ? from_a : cmp_w.a,cmp_w.which[0] ? from_b : cmp_w.b));
        if (d_busy) assert(pload && !cmp_w.keep1 && (planesel ^ cmp_w.both));
        assert(uses_held_compare || ((|(cmp_w.slot & cmp_w.which)) ? w1.valid : w0.valid));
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
    wire select0 = pload && (!planesel || pmul);
    wire select1 = pload && planesel && !pdual;
    wire use_load = !deferred && !pmul;
    wire [3:0] take_load = {select1,select0 && !pmul,use_load,!pmul};
    // A destination choosing memory contributes zero from every other
    // source. Retain the one-hot terms so the final OR stays local.
    (* keep="true" *) wire [31:0] other [0:3];
    assign other[0] = {32{pmul}} & product;
    assign other[1] = ({32{deferred}} & deferred_data) |
                      ({32{!deferred && pmul}} & product);
    assign other[2] = ({32{!select0}} & p0.value) | ({32{select0 && pmul}} & product);
    // Keep cache port 1 out of the primary sign-extension tree.
    // Its data joins each destination only at the final selection.
    assign other[3] = ({32{accumulate}} & mac_value);
    wire [31:0] routed [0:3];
    for (genvar sink=0; sink<4; sink++) begin : write_data_mux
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
    assign secondary_alternate = routed[3];
    wire ordinary1 = !(select1 || pmul1 || accumulate);
    assign w_value1 = ({32{!pdual && ordinary1}} & p1.value) | second_result;
    function automatic logic [31:0] multiplier_source(
        input logic [31:0] normal, input logic load, second, held,
        input logic [31:0] ram0, ram1, saved0, saved1);
        multiplier_source = ({32{!load}} & normal) |
                            ({32{load && !second && !held}} & ram0) |
                            ({32{load && second && !held}} & ram1) |
                            ({32{load && !second && held}} & saved0) |
                            ({32{load && second && held}} & saved1);
    endfunction
    always_comb begin
        next_mul_a = multiplier_source(a0,xl0.load_a,xl0.second_a,deferred,
                                       load_data,raw_second,deferred_data,deferred_second);
        next_mul_b = multiplier_source(b0,xl0.load_b,xl0.second_b,deferred,
                                       load_data,raw_second,deferred_data,deferred_second);
    end
    always_ff @(posedge clk) begin
        if (!resetn) begin
            p2.valid<=0;
            w2.valid<=0;
            p0.valid<=0;
            p1.valid<=0;
            w0.valid<=0;
            w1.valid<=0;
        end else if (!d_busy) begin
            p2 <= {m2.pc,m2.inst,final_alu2,m2.dest,commit && mv2 && !late_wrong && !replay &&
                   (delayed || !((m0.branch && wrong0) || (m1.branch && wrong1)))};
            w2 <= p2;
            if (late_wrong) w2.valid <= 0;
            p0 <= {m0.pc,m0.inst,value0,m0.dest,(commit && !late_wrong) || (exc && secondary_mem && !irq)};
            p1 <= {m1.pc,m1.inst,final_alu1,m1.dest,commit && mv1 && !replay && !late_wrong && !(m0.branch && !delayed && wrong0)};
            // If P retires during an M interlock, keep these bypass
            // values available until the next M-to-P transfer.
            if (!advance) begin
                p0.value <= p0.value;
                p2.value <= p2.value;
                p1.value <= p1.value;
            end
            pload <= (mem && !store) || fast_mul(m0);
            pmul <= fast_mul(m0);
            // The controls depend only on the address and instruction.
            byte_index <= size[1] ? 2'd0 : dva[1:0];
            sign_index <= dva[1:0] + {1'b0,size==1};
            sign_enable <= !load_unsigned && !size[1] && !(size==1 && &dva[1:0]);
            pbyte <= size==0;
            pword <= size[1];
            planesel <= secondary_mem && !store;
            pdual <= dual_access;
            w0 <= p0;
            w1 <= p1;
            // On a read-loop exit the two speculative iterations
            // in M and P can only have accessed direct cached RAM.
            // Cancel their writebacks locally, keeping the W comparator
            // out of the dispatch and memory-request enable networks.
            if (read_exit) begin
                p0.valid <= 0;
                p1.valid <= 0;
                w0.valid <= 0;
                w1.valid <= 0;
            end
            if (late_wrong && cmp_w.both) w0.valid <= 0;
            if (late_wrong && !cmp_w.keep1) w1.valid <= 0;
            // Interrupt authorization may hold a near branch in M
            // after its load has retired. Keep both operands until
            // another real P packet replaces the preceding one.
            w0.value <= p0.valid ? w_value0 : w0.value;
            w1.value <= p0.valid ? w_value1 : w1.value;
        end else begin
            if (read_exit) begin
                p0.valid <= 0;
                p1.valid <= 0;
            end
            if (late_wrong && cmp_w.both) p0.valid <= 0;
            if (late_wrong) p1.valid <= 0;
            if (late_wrong) p2.valid <= 0;
            w2.valid<=0;
            w0.valid<=0;
            w1.valid<=0;
        end
    end
endmodule
