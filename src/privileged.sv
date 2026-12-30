module privileged(
    input logic clk, resetn,
    input logic [7:0] intrpt,
    input logic [31:0] iva, dva,
    input logic store,
    input logic ivalid, dvalid,
    output logic iwait, dwait,
    output logic [31:0] ipa, dpa,
    output logic icached, dcached,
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
        logic [27:0] even_page;
        logic [27:0] odd_page;
    } entry_t;
    entry_t tlb [0:31];
    logic [31:0] enabled;
    logic [4:0] victim;
    wire [4:0] idx = tlbidx[4:0];
    wire [4:0] write_idx = (inst == TLBFILL) ? victim : idx;
    wire [13:0] addr = inst[23:10];
    wire write_csr = commit && inst[31:24] == 8'h04 && inst[9:5] != 0;
    wire invalidate = commit && inst[31:15] == 17'hc93;

    function automatic logic same_pair(input entry_t tag, input logic [31:0] va);
        same_pair = tag.vpn[18:9] == va[31:22] &&
                    (tag.huge || tag.vpn[8:0] == va[21:13]);
    endfunction

    // DA and direct windows have no translation stalls. The two associative
    // lookups run independently, with a registered result for each port.
    // A stalled operation may withdraw its request or change its address.
    // Waiting never feeds the current request-valid signal back into itself.
    wire invalidate_lookup = exc || write_csr || invalidate ||
        (commit && (inst == ERTN || inst == TLBWR || inst == TLBFILL || inst == TLBRD));
    wire paging = crmd[4] && !crmd[3];
    wire enable0 = paging && dmw0[{3'b0,crmd[1:0]}];
    wire enable1 = paging && dmw1[{3'b0,crmd[1:0]}];

    for (genvar port = 0; port < 2; port++) begin : translations
        localparam bit FETCH = port == 0;
        wire [31:0] va = FETCH ? iva : dva;
        wire valid = FETCH ? ivalid : dvalid;
        wire writing = !FETCH && store;
        wire window0 = enable0 && dmw0[31:29] == va[31:29];
        wire window1 = enable1 && dmw1[31:29] == va[31:29];
        wire misalign = FETCH && |va[1:0];
        wire use_tlb = paging && !window0 && !window1 && !misalign;
        wire [2:0] segment = window0 ? dmw0[27:25] : window1 ? dmw1[27:25] : va[31:29];
        wire [1:0] direct_mat = window0 ? dmw0[5:4] : window1 ? dmw1[5:4] :
                                FETCH ? crmd[6:5] : crmd[8:7];

        typedef enum logic [1:0] {EMPTY, CHOOSE, CHECK, READY} step_t;
        step_t step;
        logic [31:0] key;
        logic write_key;
        logic [31:0] hits, odd;
        logic [27:0] selected, page;
        logic big_selected, big_page, found_q;
        logic [19:0] result_ppn;
        logic [6:0] result_fault;
        logic result_cached;
        wire same = va == key && writing == write_key;
        wire stalled = use_tlb && (step != READY || !same);
        wire [31:0] pa = use_tlb ? {result_ppn, va[11:0]} : {segment, va[28:0]};
        wire [6:0] fault = misalign ? {1'b1, ADE} : use_tlb ? result_fault : 7'b0;
        wire cached = use_tlb ? result_cached : direct_mat == 2'b01;
        if (FETCH) begin
            assign {iwait, ipa, ifault, icached} = {stalled, pa, fault, cached};
        end else begin
            assign {dwait, dpa, dfault, dcached} = {stalled, pa, fault, cached};
        end

        // One-hot selection. No priority chain across the 32 comparators.
        always_comb begin
            selected = 0;
            big_selected = 0;
            for (int n = 0; n < 32; n++) begin
                if (hits[n]) begin
                    selected |= odd[n] ? tlb[n].odd_page : tlb[n].even_page;
                    big_selected |= tlb[n].huge;
                end
            end
        end

        // Invalidation only kills the state. Capturing speculative CAM
        // matches during the same cycle is harmless in EMPTY.
        always_ff @(posedge clk) if (valid && (step == EMPTY || !same)) begin
            key <= va;
            write_key <= writing;
            for (int n = 0; n < 32; n++) begin
                hits[n] <= enabled[n] && same_pair(tlb[n], va) &&
                           (tlb[n].global_page || tlb[n].context_id == asid);
                odd[n] <= tlb[n].huge ? va[21] : va[12];
            end
        end
        always_ff @(posedge clk) begin
            if (!resetn || invalidate_lookup || !use_tlb) step <= EMPTY;
            else if (step == EMPTY || !same) begin
                if (valid) begin
                    step <= CHOOSE;
                end else step <= EMPTY;
            end else if (step == CHOOSE) begin
                page <= selected;
                big_page <= big_selected;
                found_q <= |hits;
                step <= CHECK;
            end else if (step == CHECK) begin
                result_ppn <= big_page ? {page[27:17], key[20:12]} : page[27:8];
                result_cached <= page[5:4] == 2'b01;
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
                step <= READY;
            end
        end
    end

    logic found;
    logic [4:0] search_idx;
    logic [31:0] inv_mask;
    always_comb begin
        found = 0;
        search_idx = 0;
        for (int i = 0; i < 32; i++) begin
            if (enabled[i] && same_pair(tlb[i], tlbehi) &&
                (tlb[i].global_page || tlb[i].context_id == asid)) begin
                found = 1;
                search_idx |= i[4:0];
            end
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

    always_ff @(posedge clk) begin
        if (!resetn) begin
            enabled <= 0;
            victim <= 0;
        end else if (invalidate) begin
            enabled <= enabled & ~inv_mask;
        end else if (commit && (inst == TLBWR || inst == TLBFILL)) begin
            enabled[write_idx] <= !tlbidx[31] || cause == TLBR;
            tlb[write_idx] <= {tlbehi[31:13], asid, tlbelo0[6] & tlbelo1[6],
                               tlbidx[29:24] == 6'd21, tlbelo0[27:0], tlbelo1[27:0]};
            if (inst == TLBFILL) victim <= victim + 1'b1;
        end
    end

    // Read-before-write CSR semantics. Masked writes use the old value for
    // every bit not selected by rj. Unimplemented CSRs read as zero.
    logic [31:0] old;
    wire [31:0] mask = (inst[9:5] == 1) ? 32'hffff_ffff : rj;
    wire [31:0] value = (mask & rd) | (~mask & old);
    always_comb begin
        case (addr)
            CRMD:      old = {23'b0, crmd};
            PRMD:      old = {29'b0, prmd};
            ECFG:      old = {19'b0, ecfg};
            ESTAT:     old = {1'b0, subcause, cause, 3'b0, pending};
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
            TVAL:      old = tval;
            LLBCTL:    old = {29'b0, keep_ll, 1'b0, llbit};
            TLBRENTRY: old = tlbrentry;
            DMW0:      old = dmw0;
            DMW1:      old = dmw1;
            default:   old = 0;
        endcase
        case (inst[31:10])
            22'h18: csr_result = (inst[4:0] == 0) ? tid : counter[31:0];
            22'h19: csr_result = counter[63:32];
            22'h1b: begin
                case (rj)
                    1:  csr_result = 32'h0001_f1f4; // LA32R, paging, 32-bit PA and VA
                    16: csr_result = 32'h0000_0005; // split L1 I/D
                    17: csr_result = 32'h0607_0003; // 4 ways, 128 sets, 64 B
                    18: csr_result = 32'h0608_0003; // 4 ways, 256 sets, 64 B
                    default: csr_result = 0;
                endcase
            end
            default: csr_result = old;
        endcase
    end

    always_ff @(posedge clk) begin
        if (!resetn) begin
            counter <= 0;
            tcfg <= 0;
            tval <= '1;
            timer_irq <= 0;
        end else begin
            counter <= counter + 1'b1;
            if (write_csr && addr == TCFG) begin
                tcfg <= value;
                if (value[0]) tval <= {value[31:2], 2'b0};
            end else if (tcfg[0] && !(&tval)) begin
                if (tval != 0) tval <= tval - 1'b1;
                else tval <= tcfg[1] ? {tcfg[31:2], 2'b0} : 32'hffff_ffff;
            end
            if (tcfg[0] && tval == 0) timer_irq <= 1;
            else if (write_csr && addr == TICLR && value[0]) timer_irq <= 0;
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
            case (addr)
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
            case (inst)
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
                    tlbidx[31] <= !enabled[idx];
                    tlbidx[29:24] <= enabled[idx] ? (tlb[idx].huge ? 6'd21 : 6'd12) : 0;
                    asid <= enabled[idx] ? tlb[idx].context_id : 0;
                    tlbehi <= enabled[idx] ? {tlb[idx].vpn, 13'b0} : 0;
                    tlbelo0 <= enabled[idx] ? {4'b0, tlb[idx].even_page[27:7],
                                        tlb[idx].global_page, tlb[idx].even_page[5:0]} : 0;
                    tlbelo1 <= enabled[idx] ? {4'b0, tlb[idx].odd_page[27:7],
                                        tlb[idx].global_page, tlb[idx].odd_page[5:0]} : 0;
                end
                default: begin
                    if (inst[31:24] == 8'h20) llbit <= 1;
                    if (inst[31:24] == 8'h21) llbit <= 0;
                end
            endcase
        end
    end
endmodule
