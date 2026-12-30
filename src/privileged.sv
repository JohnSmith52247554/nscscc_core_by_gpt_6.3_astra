// SERIALIZED allows system operations to use a preparation cycle.
// Hold inst, rj and rd stable for at least one full cycle before commit
// of a system operation. Only assert commit for system instructions
// in this mode. Exceptions still take effect at the current edge.
// PIPE_TLB_WRITE uses the redirect cycle after TLBWR or TLBFILL.
// Enable only with SERIALIZED and a redirect that squashes the next op.
// With CHECK_LLSC_TRANSLATION, commit permits an LL/SC subject to
// the current translation response. No other privileged operation
// needs a data response to update its architectural state.
module privileged #(
    parameter bit SERIALIZED = 0,
    parameter bit PIPE_TLB_WRITE = 0,
    parameter bit CHECK_LLSC_TRANSLATION = 0
) (
    input logic clk, resetn,
    input logic [7:0] intrpt,
    input logic [31:0] iva, dva,
    input logic store,
    input logic ivalid, dvalid,
    output logic iwait, dwait,
    output logic [7:0] page_map, cache_map, low_map,
    output logic [31:0] ipa, dpa,
    output logic icached, idirect, dcached, ddirect,
    output logic [6:0] ifault, dfault,
    input logic [31:0] inst, rj, rd,
    output logic [31:0] csr_result,
    output logic irq, user_mode, llbit,
    output logic [31:0] trap_pc,
    input logic commit, exc,
    input logic [5:0] ecode,
    input logic [8:0] esubcode,
    input logic [31:0] epc, badv
);
    // CSR and MMU state changes only at retirement. For INVTLB, rd carries rk.
    localparam logic [5:0] PIL = 1, PIS = 2, PIF = 3, PME = 4, PPI = 7,
                           ADE = 8, ALE = 9, TLBR = 63;
    localparam logic [31:0] TLBSRCH = 32'h06482800, TLBRD = 32'h06482c00,
                            TLBWR = 32'h06483000, TLBFILL = 32'h06483400,
                            ERTN = 32'h06483800;
    localparam logic [13:0] CRMD = 'h0, PRMD = 'h1, ECFG = 'h4, ESTAT = 'h5,
        ERA = 'h6, BADV = 'h7, EENTRY = 'hc, TLBIDX = 'h10, TLBEHI = 'h11,
        TLBELO0 = 'h12, TLBELO1 = 'h13, ASID = 'h18, PGDL = 'h19,
        PGDH = 'h1a, PGD = 'h1b, SAVE0 = 'h30, SAVE1 = 'h31, SAVE2 = 'h32,
        SAVE3 = 'h33, TID = 'h40, TCFG = 'h41, TVAL = 'h42, TICLR = 'h44,
        LLBCTL = 'h60, TLBRENTRY = 'h88, DMW0 = 'h180, DMW1 = 'h181;

    logic [8:0] crmd;
    logic [2:0] prmd;
    logic [12:0] ecfg;
    logic [1:0] sw_irq;
    logic timer_irq, keep_ll;
    logic [5:0] cause;
    logic [8:0] subcause;
    logic [31:0] era, badaddr, eentry, save0, save1, save2, save3, tid;
    logic [31:0] tcfg, tval;
    logic [63:0] counter;
    logic [31:0] tlbidx, tlbehi, tlbelo0, tlbelo1, pgdl, pgdh, tlbrentry;
    logic [9:0] asid;
    logic [31:0] dmw0, dmw1;
    wire [12:0] pending = {1'b0, timer_irq, 1'b0, intrpt, sw_irq};
    assign irq = crmd[2] && |(ecfg & pending);
    assign user_mode = crmd[1:0] != 0;
    assign trap_pc = exc ? (ecode == TLBR ? tlbrentry : eentry) : era;

    // One entry maps a pair of consecutive 4 KiB or 2 MiB pages. The valid
    // bit for the whole entry is independent of the V bits for each page.
    typedef struct packed {
        logic [18:0] vpn;
        logic [9:0] context_id;
        logic global_page;
        logic huge;
    } tag_t;
    typedef struct packed {
        logic [27:0] even_page;
        logic [27:0] odd_page;
    } leaf_t;

    // Only the tags participate in the associative search. An encoded
    // match indexes a small RAM holding both halves of each translation.
    tag_t tlb [0:31];
    (* ram_style = "distributed" *) logic [55:0] leaves [0:31];
    logic [31:0] enabled;
    logic [4:0] victim;
    wire [4:0] idx = tlbidx[4:0];
    wire [4:0] write_idx = (inst == TLBFILL) ? victim : idx;
    wire [13:0] addr = inst[23:10];
    logic [31:0] qinst;
    if (SERIALIZED) begin
        always_ff @(posedge clk) qinst <= inst;
    end else begin
        assign qinst = inst;
    end
    wire write_csr = commit && qinst[31:24] == 8'h04 && qinst[9:5] != 0;
    wire invalidate = commit && qinst[31:15] == 17'hc93;

    function automatic logic same_pair(input tag_t tag, input logic [31:0] va);
        same_pair = tag.vpn[18:9] == va[31:22] &&
                    (tag.huge || tag.vpn[8:0] == va[21:13]);
    endfunction

    // A committed table write changes neither the source CSRs nor the
    // address space. The registered mask and write index capture the
    // pre-increment victim again at commit. Hold only the permission bit
    // across the following redirect cycle to drive the CAM and leaf RAM.
    logic [31:0] wr_q;
    logic pending_write;
    wire table_commit = commit && (qinst == TLBWR || qinst == TLBFILL);
    wire table_we = PIPE_TLB_WRITE ? pending_write : table_commit;
    wire new_valid = !tlbidx[31] || cause == TLBR;
    tag_t new_tag;
    assign new_tag = {tlbehi[31:13], asid, tlbelo0[6] & tlbelo1[6],
                      tlbidx[29:24] == 6'd21};
    if (PIPE_TLB_WRITE) begin
        always_ff @(posedge clk) pending_write <= resetn && table_commit;
`ifndef SYNTHESIS
        always @(posedge clk) if (resetn && pending_write) begin
            assert(SERIALIZED && !commit && !exc);
            assert($onehot(wr_q));
        end
`endif
    end else begin
        assign pending_write = 0;
    end

    // DA and direct windows have no translation stalls. The two associative
    // lookups run independently, with a registered result for each port.
    // A stalled operation may withdraw its request or change its address.
    // Waiting never feeds the current request-valid signal back into itself.
    wire invalidate_lookup = exc || write_csr || invalidate ||
        (commit && (qinst == ERTN || qinst == TLBWR || qinst == TLBFILL || qinst == TLBRD));
    wire paging = crmd[4] && !crmd[3];
    wire enable0 = paging && dmw0[{3'b0,crmd[1:0]}];
    wire enable1 = paging && dmw1[{3'b0,crmd[1:0]}];

    // Direct mapping and memory type depend on the segment alone.
    // Prepare all eight cases in parallel. A translation-changing
    // retirement flushes the younger requests while this table updates.
    for (genvar seg=0;seg<8;seg++) begin : segments
        wire hit0 = enable0 && dmw0[31:29]==seg[2:0];
        wire hit1 = enable1 && dmw1[31:29]==seg[2:0];
        wire mapped = paging && !hit0 && !hit1;
        wire [2:0] region = hit0 ? dmw0[27:25] : hit1 ? dmw1[27:25] : seg[2:0];
        wire [1:0] mat = hit0 ? dmw0[5:4] : hit1 ? dmw1[5:4] : crmd[8:7];
        always_ff @(posedge clk) begin
            page_map[seg] <= mapped;
            cache_map[seg] <= !mapped && mat==1 && (region[1] || region==3'b100);
            low_map[seg] <= !mapped && mat==1 && region==0;
        end
    end

    for (genvar port = 0; port < 2; port++) begin : translations
        localparam bit FETCH = port == 0;
        wire [31:0] va = FETCH ? iva : dva;
        wire valid = FETCH ? ivalid : dvalid;
        wire writing = !FETCH && store;
        wire window0 = enable0 && dmw0[31:29] == va[31:29];
        wire window1 = enable1 && dmw1[31:29] == va[31:29];
        wire misalign = FETCH && |va[1:0];
        wire use_tlb = paging && !window0 && !window1 && !misalign;
        if (FETCH) assign idirect = !use_tlb;
        wire [2:0] segment = window0 ? dmw0[27:25] : window1 ? dmw1[27:25] : va[31:29];
        wire [1:0] direct_mat = window0 ? dmw0[5:4] : window1 ? dmw1[5:4] :
                                FETCH ? crmd[6:5] : crmd[8:7];

        typedef enum logic [1:0] {EMPTY, CHOOSE, CHECK, READY} step_t;
        step_t step;
        logic [31:0] key;
        logic write_key;
        logic [31:0] hits, odd;
        logic [4:0] selected, index;
        logic use_odd, big_selected, big_page, found_q;
        wire [55:0] pair = leaves[index];
        wire [27:0] page = use_odd ? pair[27:0] : pair[55:28];
        logic [19:0] result_ppn;
        logic [6:0] result_fault;
        logic result_cached;
        // A translation remains valid throughout its 4 KiB subpage.
        // The byte offset always comes directly from the current request.
        wire same = va[31:12] == key[31:12] && writing == write_key;
        wire stalled = use_tlb && (step != READY || !same);
        wire [31:0] pa = use_tlb ? {result_ppn, va[11:0]} : {segment, va[28:0]};
        wire [6:0] fault = misalign ? {1'b1, ADE} : use_tlb ? result_fault : 7'b0;
        wire cached = use_tlb ? result_cached : direct_mat == 2'b01;
        if (FETCH) begin
            assign {iwait, ipa, ifault, icached} = {stalled, pa, fault, cached};
        end else begin
            // READY records a paged translation outside both windows.
            // Window matching depends only on VA[31:29]. Any change of
            // mode, privilege or window registers invalidates READY.
            // A segment match therefore selects the PPN for the cache
            // in parallel with the full VPN and store-permission check.
            wire page_segment = step == READY && key[31:29] == va[31:29];
            // The paired port only consumes ddirect on a completed
            // translation. Use the same segment test as the first port.
            assign ddirect = !page_segment;
            wire [2:0] high = ({3{!paging}} & va[31:29]) |
                              ({3{window0}} & dmw0[27:25]) |
                              ({3{window1 && !window0}} & dmw1[27:25]) |
                              ({3{page_segment}} & result_ppn[19:17]);
            assign dpa = {high, page_segment ? result_ppn[16:0] : va[28:12], va[11:0]};
            assign {dwait, dfault, dcached} = {stalled, fault, cached};
`ifndef SYNTHESIS
            always @(posedge clk) if (resetn && valid && !stalled) begin
                assert(page_segment == use_tlb);
                assert(dpa == pa);
            end
`endif
        end

        // One-hot selection. No priority chain across the 32 comparators.
        always_comb begin
            selected = 0;
            big_selected = 0;
            for (int n = 0; n < 32; n++) begin
                if (hits[n]) begin
                    selected |= n[4:0];
                    big_selected |= tlb[n].huge;
                end
            end
        end

        // A speculative lookup can start in the redirect cycle. Forward
        // the written row at the comparator output. Its ASID is current.
        // CHOOSE reads the updated tag and CHECK reads the updated leaf.
        wire new_hit = new_valid && same_pair(new_tag, va);
        // Invalidation only kills the state. Capturing speculative CAM
        // matches during the same cycle is harmless in EMPTY.
        always_ff @(posedge clk) if (valid && (step == EMPTY || !same)) begin
            key <= va;
            write_key <= writing;
            for (int n = 0; n < 32; n++) begin
                if (pending_write && wr_q[n]) begin
                    hits[n] <= new_hit;
                    odd[n] <= new_tag.huge ? va[21] : va[12];
                end else begin
                    hits[n] <= enabled[n] && same_pair(tlb[n], va) &&
                               (tlb[n].global_page || tlb[n].context_id == asid);
                    odd[n] <= tlb[n].huge ? va[21] : va[12];
                end
            end
        end
        always_ff @(posedge clk) begin
            if (!resetn || invalidate_lookup || !use_tlb) step <= EMPTY;
            else if (step == EMPTY || !same) step <= valid ? CHOOSE : EMPTY;
            else if (step == CHOOSE) step <= CHECK;
            else if (step == CHECK) step <= READY;
        end

        // Consumers wait for READY and a matching key. Invalidation or
        // restart discards the in-flight data by changing only step.
        always_ff @(posedge clk) if (step == CHOOSE) begin
            index <= selected;
            use_odd <= |(odd & hits);
            big_page <= big_selected;
            found_q <= |hits;
        end
        always_ff @(posedge clk) if (step == CHECK) begin
            result_ppn <= !found_q ? 0 :
                          big_page ? {page[27:17], key[20:12]} : page[27:8];
            result_cached <= found_q && page[5:4] == 2'b01;
            if (!found_q)
                result_fault <= {1'b1, TLBR};
            else if (!page[0])
                result_fault <= {1'b1, FETCH ? PIF : (write_key ? PIS : PIL)};
            else if (crmd[1:0] > page[3:2])
                result_fault <= {1'b1, PPI};
            else if (write_key && !page[1])
                result_fault <= {1'b1, PME};
            else
                result_fault <= 0;
        end
    end

    logic [31:0] match_mask, inv_mask, wr_mask;
    logic [31:0] match_q, inv_q;
    tag_t read_q;
    leaf_t leaf_q;
    logic [4:0] write_idx_q;
    logic valid_q;
    always_comb begin
        for (int i = 0; i < 32; i++) begin
            match_mask[i] = enabled[i] && same_pair(tlb[i], tlbehi) &&
                            (tlb[i].global_page || tlb[i].context_id == asid);
            wr_mask[i] = write_idx == i[4:0] && (inst == TLBWR || inst == TLBFILL);
            case (inst[4:0])
                0, 1: inv_mask[i] = 1;
                2: inv_mask[i] = tlb[i].global_page;
                3: inv_mask[i] = !tlb[i].global_page;
                4: inv_mask[i] = !tlb[i].global_page && tlb[i].context_id == rj[9:0];
                5: inv_mask[i] = !tlb[i].global_page && tlb[i].context_id == rj[9:0]
                                 && same_pair(tlb[i], rd);
                6: inv_mask[i] = (tlb[i].global_page || tlb[i].context_id == rj[9:0])
                                 && same_pair(tlb[i], rd);
                default: inv_mask[i] = 0;
            endcase
        end
    end

    // The preparation cycle performs the associative comparisons and
    // TLBRD's indexed array read. Only commit authorizes a state update.
    if (SERIALIZED) begin
        always_ff @(posedge clk) begin
            match_q <= match_mask;
            inv_q <= inv_mask;
            wr_q <= wr_mask;
            read_q <= tlb[idx];
            leaf_q <= leaves[idx];
            write_idx_q <= write_idx;
            valid_q <= enabled[idx];
        end
    end else begin
        assign match_q = match_mask;
        assign inv_q = inv_mask;
        assign wr_q = wr_mask;
        assign read_q = tlb[idx];
        assign leaf_q = leaves[idx];
        assign write_idx_q = write_idx;
        assign valid_q = enabled[idx];
    end
    wire found = |match_q;
    logic [4:0] search_idx;
    always_comb begin
        search_idx = 0;
        for (int i = 0; i < 32; i++)
            if (match_q[i]) search_idx |= i[4:0];
    end
    always_ff @(posedge clk) begin
        if (table_we)
            leaves[write_idx_q] <= {tlbelo0[27:0],tlbelo1[27:0]};
        if (!resetn) victim <= 0;
        else if (commit && qinst == TLBFILL) victim <= victim + 1'b1;
    end
    always_ff @(posedge clk) begin
        if (!resetn) enabled <= 0;
        else if (invalidate) enabled <= enabled & ~inv_q;
        else if (table_we) begin
            for (int i=0; i<32; i++) begin
                if (wr_q[i]) enabled[i] <= new_valid;
            end
        end
        for (int i=0; i<32; i++) begin
            if (table_we && wr_q[i]) tlb[i] <= new_tag;
        end
    end

    // Read-before-write CSR semantics. Masked writes use the old value for
    // every bit not selected by rj. Unimplemented CSRs read as zero.
    logic [31:0] old;
    wire [31:0] mask = (inst[9:5] == 1) ? 32'hffff_ffff : rj;
    logic [31:0] read_data, set_bits, preserve;
    logic [3:0] live_q;
    wire [3:0] live_read = {inst[31:10] == 22'h18 && inst[4:0] != 0,
                            inst[31:10] == 22'h19,
                            inst[31:10] == {8'h04,TVAL},
                            inst[31:10] == {8'h04,ESTAT}};
    wire [31:0] value = set_bits | (preserve & read_data);
    wire [13:0] qaddr = qinst[23:10];
    always_comb begin
        case (addr)
            CRMD:      old = {23'b0, crmd};
            PRMD:      old = {29'b0, prmd};
            ECFG:      old = {19'b0, ecfg};
            ESTAT:     old = {1'b0, subcause, cause, 14'b0, sw_irq};
            ERA:       old = era;
            BADV:      old = badaddr;
            EENTRY:    old = eentry;
            TLBIDX:    old = tlbidx;
            TLBEHI:    old = tlbehi;
            TLBELO0:   old = tlbelo0;
            TLBELO1:   old = tlbelo1;
            ASID:      old = {16'd10, 6'b0, asid};
            PGDL:      old = pgdl;
            PGDH:      old = pgdh;
            PGD:       old = badaddr[31] ? pgdh : pgdl;
            SAVE0:     old = save0;
            SAVE1:     old = save1;
            SAVE2:     old = save2;
            SAVE3:     old = save3;
            TID:       old = tid;
            TCFG:      old = tcfg;
            TVAL:      old = 0;
            LLBCTL:    old = {29'b0, keep_ll, 1'b0, llbit};
            TLBRENTRY: old = tlbrentry;
            DMW0:      old = dmw0;
            DMW1:      old = dmw1;
            default:   old = 0;
        endcase
        if (inst[31:10] == 22'h18) old = inst[4:0]==0 ? tid : 0;
        if (inst[31:10] == 22'h19) old = 0;
        if (inst[31:10] == 22'h1b) begin
            case (rj)
                1:  old = 32'h0001_f1f4; // LA32R, paging, 32-bit PA and VA
                16: old = 32'h0000_0005; // split L1 I/D
                17: old = 32'h0607_0003; // 4 ways, 128 sets, 64 B
                18: old = 32'h0608_0003; // 4 ways, 256 sets, 64 B
                default: old = 0;
            endcase
        end
    end

    if (SERIALIZED) begin
        always_ff @(posedge clk) begin
            read_data <= old;
            live_q <= live_read;
            set_bits <= mask & rd;
            preserve <= ~mask;
        end
    end else begin
        assign read_data = old;
        assign live_q = live_read;
        assign set_bits = mask & rd;
        assign preserve = ~mask;
    end
    // Counter, timer and interrupt status can change between preparation
    // and commit. Use the live value for these reads.
    assign csr_result = read_data | ({32{live_q[3]}} & counter[31:0]) |
                        ({32{live_q[2]}} & counter[63:32]) |
                        ({32{live_q[1]}} & tval) |
                        ({32{live_q[0]}} & {19'b0,pending});

    always_ff @(posedge clk) begin
        if (!resetn) begin
            counter <= 0;
            tcfg <= 0;
            tval <= '1;
            timer_irq <= 0;
        end else begin
            counter <= counter + 1'b1;
            if (write_csr && qaddr == TCFG) begin
                tcfg <= value;
                if (value[0]) tval <= {value[31:2], 2'b0};
            end else if (tcfg[0] && !(&tval)) begin
                if (tval != 0) tval <= tval - 1'b1;
                else tval <= tcfg[1] ? {tcfg[31:2], 2'b0} : 32'hffff_ffff;
            end
            if (tcfg[0] && tval == 0) timer_irq <= 1;
            else if (write_csr && qaddr == TICLR && value[0]) timer_irq <= 0;
        end
    end

    always_ff @(posedge clk) begin
        if (!resetn) begin
            crmd <= 9'h008;
            prmd <= 0;
            ecfg <= 0;
            sw_irq <= 0;
            cause <= 0;
            subcause <= 0;
            era <= 0;
            badaddr <= 0;
            eentry <= 0;
            save0 <= 0;
            save1 <= 0;
            save2 <= 0;
            save3 <= 0;
            tid <= 0;
            llbit <= 0;
            keep_ll <= 0;
            tlbidx <= 0;
            tlbehi <= 0;
            tlbelo0 <= 0;
            tlbelo1 <= 0;
            asid <= 0;
            pgdl <= 0;
            pgdh <= 0;
            tlbrentry <= 0;
            dmw0 <= 0;
            dmw1 <= 0;
        end else if (exc) begin
            prmd <= crmd[2:0];
            crmd[2:0] <= 0;
            cause <= ecode;
            subcause <= esubcode;
            era <= epc;
            if (ecode == TLBR) crmd[4:3] <= 2'b01;
            case (ecode)
                TLBR, PIL, PIS, PIF, PME, PPI: begin
                    badaddr <= badv;
                    tlbehi <= {badv[31:13], 13'b0};
                end
                ALE, ADE: badaddr <= badv;
                default: ;
            endcase
        end else if (write_csr) begin
            case (qaddr)
                CRMD:   crmd <= value[8:0];
                PRMD:   prmd <= value[2:0];
                ECFG:   ecfg <= value[12:0] & 13'h1bff;
                ESTAT:  sw_irq <= value[1:0];
                ERA:    era <= value;
                BADV:   badaddr <= value;
                EENTRY: eentry <= value & 32'hffff_ffc0;
                TLBIDX: tlbidx <= value & 32'hbf00_001f;
                TLBEHI: tlbehi <= value & 32'hffff_e000;
                TLBELO0: tlbelo0 <= value & 32'h0fff_ff7f;
                TLBELO1: tlbelo1 <= value & 32'h0fff_ff7f;
                ASID:   asid <= value[9:0];
                PGDL:   pgdl <= value & 32'hffff_f000;
                PGDH:   pgdh <= value & 32'hffff_f000;
                SAVE0:  save0 <= value;
                SAVE1:  save1 <= value;
                SAVE2:  save2 <= value;
                SAVE3:  save3 <= value;
                TID:    tid <= value;
                LLBCTL: begin
                    keep_ll <= value[2];
                    if (value[1]) llbit <= 0;
                end
                TLBRENTRY: tlbrentry <= value & 32'hffff_ffc0;
                DMW0: dmw0 <= value & 32'hee00_0039;
                DMW1: dmw1 <= value & 32'hee00_0039;
                default: ;
            endcase
        end else if (commit) begin
            case (qinst)
                ERTN: begin
                    crmd[2:0] <= prmd;
                    if (cause == TLBR) crmd[4:3] <= 2'b10;
                    if (!keep_ll) llbit <= 0;
                    keep_ll <= 0;
                end
                TLBSRCH: begin
                    tlbidx[31] <= !found;
                    if (found) tlbidx[4:0] <= search_idx;
                end
                TLBRD: begin
                    tlbidx[31] <= !valid_q;
                    tlbidx[29:24] <= valid_q ? (read_q.huge ? 6'd21 : 6'd12) : 0;
                    asid <= valid_q ? read_q.context_id : 0;
                    tlbehi <= valid_q ? {read_q.vpn, 13'b0} : 0;
                    tlbelo0 <= valid_q ? {4'b0, leaf_q.even_page[27:7],
                                        read_q.global_page, leaf_q.even_page[5:0]} : 0;
                    tlbelo1 <= valid_q ? {4'b0, leaf_q.odd_page[27:7],
                                        read_q.global_page, leaf_q.odd_page[5:0]} : 0;
                end
                default: begin
                    if (qinst[31:25] == 7'h10 &&
                        (!CHECK_LLSC_TRANSLATION || (!dwait && !dfault[6])))
                        llbit <= !qinst[24];
                end
            endcase
        end
    end
endmodule
