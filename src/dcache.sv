// 64 KiB physically indexed, physically tagged, four-way write-back cache.
// Each cycle accepts one request. dual reads two cacheable physical
// addresses in parallel. Both results are unshifted 32-bit words.
// busy blocks the next request until both results are available.
module dcache (
    input  logic clk, resetn, access,
    input  logic [31:0] addr,
    input  logic cached, wr, dual,
    input  logic [31:0] addr2,
    input  logic [1:0] size,
    input  logic [31:0] wdata,
    input  logic recent_store,
    input  logic [31:0] recent_data,
    input  logic [3:0] strb,
    input  logic [2:0] cmd,
    output logic busy,
    output logic [31:0] rdata, rdata2,

    output logic d_req, d_line, d_write,
    output logic [31:0] d_addr,
    output logic [1:0] d_size,
    output logic [31:0] d_wdata,
    output logic [3:0] d_strb,
    input  logic d_accept, d_valid, d_last,
    input  logic [31:0] d_data,
    input  logic d_next
);
    localparam logic [2:0] NORMAL=0, INIT_INDEX=1, WB_INDEX=2,
                           WB_HIT=3, SYNC_ALL=4;
    typedef enum logic [3:0] {
        CLEAR, LOOKUP, BYPASS_REQ, BYPASS_RESP, EVICT_REQ, EVICT_RESP,
        FILL_REQ, FILL_RESP, SCAN_ADDR, SCAN_TEST, FINISH, ALLOC, REPLACE,
        RETARGET, RETAG, RESELECT
    } state_t;
    state_t state;

    logic pending, q_cached, q_wr;
    logic [31:0] q_addr, q_saved, saved, saved2;
    logic [31:2] q_addr2;
    logic retry, second_leg, capture2;
    logic q_recent;
    logic [3:0] q_strb;
    logic [1:0] q_size;
    // The previous load reaches W in the store's tag-check cycle.
    wire [31:0] q_data = !q_recent ? q_saved :
                         q_size==0 ? {4{recent_data[7:0]}} :
                         q_size==1 ? {2{recent_data[15:0]}} : recent_data;
    logic [2:0] q_cmd;
    wire [7:0] q_set = q_addr[13:6];
    wire [17:0] q_tag = q_addr[31:14];
    logic [1:0] scan_way;
    wire [9:0] scan = {q_set,scan_way};
    logic [3:0] beat;
    logic [1:0] victim;
    logic [31:0] evict_addr;
    // During maintenance q_set walks the data RAM. Keep the set index
    // registered for the distributed tag, presence, dirty and PLRU arrays.
    wire [7:0] meta_set = q_set;
    // No retry mux on either launch port. Maintenance and the slow
    // retry path can read the write port's current set independently.
    wire [7:0] read_set = addr[13:6];
    wire [7:0] read_set2 = addr2[13:6];

    logic [18:0] tag_q [0:3];
    logic [31:0] data_q [0:3], data2_q [0:3];
    logic [3:0] valid, dirty;
    (* keep="true" *) logic [3:0] hit, hit2;
    logic [3:0] retry_hit;
    wire matched = |hit;
    wire [1:0] hit_way = {hit[2] | hit[3], hit[1] | hit[3]};
    wire lookup = state == LOOKUP && pending;
    // Allocate a full-word store without reading the rest of the line.
    // The mask records which words can be read or written back. Missing
    // words are fetched on first use, preserving all earlier stores.
    logic [15:0] word_valid [0:3];
    logic [3:0] have_word, have_word2;
    // Compare the late segment separately. The store must be the
    // immediate predecessor, and its byte enables apply to both ports.
    (* keep="true" *) logic [2:0] same_word, same_word2;
    logic [3:0] previous_mask;
    logic previous_store;
    wire forward_first = previous_store && &same_word;
    wire forward_second = previous_store && &same_word2;
    logic [15:0] saved_mask;
    logic keep_dirty;
    wire full_store = q_wr && &q_strb;
    logic skip_check, skip_check2;
    // Keep both read-port interlocks independent of the high-fanout
    // way enables that select the data. A pair of ways fits one LUT6.
    logic [3:0] lo, hi, lo2, hi2;
    (* keep="true" *) wire [1:0] found, found2;
    for (genvar n=0;n<2;n++) begin: presence
        assign found[n] = (lo[2*n] && hi[2*n] && have_word[2*n]) ||
                          (lo[2*n+1] && hi[2*n+1] && have_word[2*n+1]);
        assign found2[n] = (lo2[2*n] && hi2[2*n] && have_word2[2*n]) ||
                           (lo2[2*n+1] && hi2[2*n+1] && have_word2[2*n+1]);
    end
    // The preceding store could only admit a new lookup on a hit.
    // Its forwarded word is therefore present, even if the read-first
    // mask RAM still contains a zero in that word position.
    wire usable = |found || forward_first;
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && access && !busy && dual) begin
        assert(addr[31:29]==addr2[31:29]);
        if (wr) begin
            case(size)
                0: assert(strb == (4'b1 << addr[1:0]));
                1: assert(!addr[0] && strb == (4'b11 << addr[1:0]));
                default: assert(size==2 && &strb && addr[1:0]==0);
            endcase
        end
    end
`endif
    // A full store can supply the entire second result. A partial
    // store supplies only its own bytes. Read the rest from the
    // preceding bypass, RAM or a line fill in that priority order.
    logic pair_forward;
    always_ff @(posedge clk) if (!busy)
        pair_forward <= wr && dual && addr[28:2]==addr2[28:2];
    wire usable2 = skip_check2 || forward_second || |found2;
`ifndef SYNTHESIS
    always @(posedge clk) if (resetn && lookup && q_cached && q_cmd==NORMAL) begin
        assert(!forward_first || matched);
        assert(usable == (|(hit & have_word) || (matched && (skip_check || forward_first))));
        assert(usable2 == ((pair_forward && full_store) || skip_check2 || forward_second || |(hit2 & have_word2)));
    end
`endif
    wire common_line = q_addr[31:6] == q_addr2[31:6];
    wire store_hit = lookup && q_cmd == NORMAL && q_cached && usable && q_wr;
    wire allocating = state == ALLOC;
    wire filling = state == FILL_RESP && d_valid;
    // Collect ascending full-word stores to physical RAM in a spare way.
    // These stores still transact externally. A line becomes visible on
    // completion of the sixteenth store, never after a partial sequence.
    wire ordinary_ram = q_addr[31:28]==4'h0 || q_addr[31:24]==8'h1c ||
                        q_addr[30] || q_addr[31:29]==3'b100;
    logic [25:0] assembling;
    logic [1:0] staging_way;
    logic [3:0] expected;
    logic collect, replace_valid;
    // Victim and replacement validity have been latched by BYPASS_REQ.
    // The chosen way must remain unchanged, including on RAM aliasing.
    wire extending = q_addr[5:2] == expected && q_addr[31:6] == assembling &&
                     victim == staging_way;
    wire next_store = ordinary_ram && full_store && q_size==2 && q_addr[1:0]==0 &&
                      !replace_valid && (q_addr[5:2]==0 || extending);
    always_ff @(posedge clk) begin
        if (!resetn || (lookup && (q_cmd!=NORMAL || q_cached))) expected <= 0;
        else if (state==BYPASS_REQ && d_accept && q_wr) begin
            assembling <= q_addr[31:6];
            staging_way <= victim;
            expected <= next_store ? q_addr[5:2]+1'b1 : 4'b0;
        end
        if (state==BYPASS_REQ) collect <= next_store;
    end
    wire observed = state == BYPASS_RESP && d_valid && d_last && collect;
    wire publish = observed && &q_addr[5:2];
    wire install = (filling && d_last) || allocating || publish;
    wire invalidate = lookup && (q_cmd == INIT_INDEX || q_cmd == WB_INDEX ||
                                   (q_cmd == WB_HIT && matched));
    wire [1:0] inv_way = q_cmd == WB_HIT ? hit_way : q_addr[1:0];

    // Tree PLRU bits point away from the most recently accessed way.
    (* ram_style = "distributed" *) logic [2:0] plru [0:255];
    wire [2:0] tree = plru[meta_set];
    wire [1:0] repl = !valid[0] ? 2'd0 : !valid[1] ? 2'd1 :
                      !valid[2] ? 2'd2 : !valid[3] ? 2'd3 :
                      {tree[2], tree[2] ? tree[1] : tree[0]};
    wire [1:0] touched = install ? victim : hit_way;
    always_ff @(posedge clk) begin
        if (state == CLEAR) plru[meta_set] <= 3'd0;
        else if (install || (lookup && q_cached && q_cmd == NORMAL && matched))
            plru[meta_set] <= {~touched[1],
                               touched[1] ? ~touched[0] : tree[1],
                               touched[1] ? tree[0] : ~touched[0]};
    end

    // On a write miss merge the bytes into the refill before writing BRAM.
    wire [31:0] mask = {{8{q_strb[3]}},{8{q_strb[2]}},{8{q_strb[1]}},{8{q_strb[0]}}};
    wire [31:0] fill_word = q_wr && beat == q_addr[5:2] ?
                             (d_data & ~mask) | (q_data & mask) : d_data;
    wire [31:0] data_in = filling ? fill_word : q_data;
    wire [11:0] write_index = filling ? {q_set,beat} : q_addr[13:2];
    // Prime the eviction read before the first d_next and hold it on stalls.
    wire [3:0] next_word = beat + {3'd0,d_next};
    wire [11:0] read_index = (state == EVICT_REQ || state == EVICT_RESP) ?
                             {evict_addr[13:6],next_word} : addr[13:2];

    wire [15:0] store_bit = 16'h1 << q_addr[5:2];
    for (genvar way=0; way<4; way=way+1) begin : ways
        (* ram_style = "distributed" *) logic [18:0] tags [0:255];
        (* ram_style = "distributed" *) logic [15:0] present [0:255];
        assign word_valid[way] = present[meta_set];
        always_ff @(posedge clk) begin
            have_word[way] <= (wr && &strb) || present[read_set][addr[5:2]];
            have_word2[way] <= present[read_set2][addr2[5:2]];
            if (install && victim == way)
                present[meta_set] <= allocating ? store_bit : 16'hffff;
            else if (store_hit && hit[way])
                present[meta_set] <= present[meta_set] | store_bit;
        end
        (* ram_style = "distributed" *) logic modified [0:255];
        // Identical write ports keep both read copies coherent.
        (* ram_style = "block" *) logic [31:0] words [0:4095];
        (* ram_style = "block" *) logic [31:0] words2 [0:4095];
        assign valid[way] = tag_q[way][18];
        assign dirty[way] = modified[meta_set];
        // Compare the page offset and page-frame tags at lookup launch.
        // The translation window selects the segment late, so leave those
        // three bits for a small equality gate after this register.
        always_ff @(posedge clk) begin
            lo[way] <= tags[read_set][14:0] == addr[28:14];
            hi[way] <= tags[read_set][18:15] == {1'b1,addr[31:29]};
            lo2[way] <= tags[read_set2][14:0] == addr2[28:14];
            hi2[way] <= tags[read_set2][18:15] == {1'b1,addr2[31:29]};
            retry_hit[way] <= tags[meta_set] == {1'b1,q_tag};
        end
        assign hit[way] = lo[way] && hi[way];
        assign hit2[way] = lo2[way] && hi2[way];
        // The minimum 1 MiB physical memory can alias higher address
        // bits. An uncached write discards a clean copy of any alias.
        // Apply this in BYPASS_REQ, off the tag-lookup write port path.
        logic discard;
        always_ff @(posedge clk) begin
            if (lookup) discard <= q_wr && ordinary_ram && valid[way] &&
                                   !dirty[way] && tag_q[way][5:0]==q_tag[5:0];
            tag_q[way] <= (state == SCAN_ADDR || state == RETAG) ?
                          tags[meta_set] : tags[read_set];
            if (state == CLEAR || (invalidate && inv_way == way) ||
                (state==BYPASS_REQ && discard))
                tags[meta_set] <= '0;
            else if (install && victim == way)
                tags[meta_set] <= {1'b1,q_tag};
            if (install && victim == way)
                modified[meta_set] <= !publish && (q_wr || keep_dirty);
            else if (store_hit && hit[way])
                modified[meta_set] <= 1'b1;
            else if (state == SCAN_TEST && scan[1:0] == way)
                modified[meta_set] <= 1'b0;
        end
        wire [3:0] we = ((allocating || observed || (filling && !saved_mask[beat])) && victim == way) ? 4'hf :
                        (store_hit && hit[way]) ? q_strb : 4'h0;
        always_ff @(posedge clk) begin
            data_q[way] <= words[read_index];
            for (int lane=0; lane<4; lane=lane+1)
                if (we[lane]) words[write_index][8*lane+:8] <= data_in[8*lane+:8];
        end
        always_ff @(posedge clk) begin
            data2_q[way] <= words2[addr2[13:2]];
            for (int lane=0; lane<4; lane=lane+1)
                if (we[lane]) words2[write_index][8*lane+:8] <= data_in[8*lane+:8];
        end
    end

    // Synchronous read-first RAM returns the old word for colliding ports.
    // Forward only the bytes of the immediately preceding store.
    logic [31:0] fwd_data;
    always_ff @(posedge clk) begin
        // A request accepted after FINISH already sees the new BRAM data.
        previous_store <= lookup && q_wr;
        previous_mask <= lookup && q_wr ? q_strb : 4'd0;
        same_word <= {addr[31:29]==q_addr[31:29], addr[28:14]==q_addr[28:14],
                      addr[13:2]==q_addr[13:2]};
        same_word2 <= {addr2[31:29]==q_addr[31:29], addr2[28:14]==q_addr[28:14],
                       addr2[13:2]==q_addr[13:2]};
        skip_check <= wr && &strb;
        skip_check2 <= !dual || (wr && &strb && addr[28:2]==addr2[28:2]);
        fwd_data <= q_data;
    end
    // The first three ways fit a single LUT6 per bit. Select the fourth
    // alongside a precomputed byte bypass in the final LUT.
    (* keep="true" *) wire [31:0] first_three = ({32{hit[0]}} & data_q[0]) |
                         ({32{hit[1]}} & data_q[1]) | ({32{hit[2]}} & data_q[2]);
    (* keep="true" *) wire [31:0] alternate = state == FINISH ? saved : fwd_data;
    wire [3:0] bypass = (previous_mask & {4{&same_word}}) | {4{state == FINISH}};
    (* keep="true" *) wire [31:0] first_three2 = ({32{hit2[0]}} & data2_q[0]) |
                         ({32{hit2[1]}} & data2_q[1]) | ({32{hit2[2]}} & data2_q[2]);
    wire [3:0] pair_mask = {4{pair_forward}} & q_strb;
    (* keep="true" *) wire [31:0] alternate2;
    for (genvar lane=0; lane<4; lane++) begin : merge_store
        assign alternate2[lane*8+:8] = state==FINISH ? saved2[lane*8+:8] :
                     pair_mask[lane] ? q_data[lane*8+:8] : fwd_data[lane*8+:8];
    end
    wire [3:0] bypass2 = (previous_mask & {4{&same_word2}}) | {4{state == FINISH}} | pair_mask;
    logic direct;
    always_ff @(posedge clk) direct <= cached && cmd==NORMAL;
    assign busy = state == LOOKUP ? pending && (!direct || !usable || !usable2) :
                                   state != FINISH;
    for (genvar b=0; b<32; b++) begin : result_bits
        assign rdata[b] = bypass[b/8] ? alternate[b] : first_three[b] | (hit[3] && data_q[3][b]);
        assign rdata2[b] = bypass2[b/8] ? alternate2[b] : first_three2[b] | (hit2[3] && data2_q[3][b]);
    end

    assign d_req = state == EVICT_REQ || state == BYPASS_REQ || state == FILL_REQ;
    assign d_line = state != BYPASS_REQ && state != BYPASS_RESP;
    assign d_write = d_line ? (state == EVICT_REQ || state == EVICT_RESP) : q_wr;
    assign d_addr = !d_line ? q_addr : d_write ? evict_addr : {q_addr[31:6],6'b0};
    assign d_size = d_line ? 2'd2 : q_size;
    assign d_wdata = d_line ? data_q[victim] : q_data;
    assign d_strb = d_line ? {4{saved_mask[beat]}} : q_strb;

    // Metadata is never overwritten until the old writeback address has
    // been captured. A maintenance operation is complete only after B.
    wire [3:0] select_hits = state == RESELECT ? retry_hit : hit;
    wire [1:0] select_way = {select_hits[2] | select_hits[3], select_hits[1] | select_hits[3]};
    wire [1:0] selected = q_cmd == NORMAL ? (|select_hits ? select_way : repl) :
                          q_cmd == SYNC_ALL ? scan[1:0] : inv_way;
    wire write_cmd = valid[inv_way] && dirty[inv_way];
    wire write_scan = valid[scan_way] && dirty[scan_way];
    wire write_victim = replace_valid && dirty[victim];
    always_ff @(posedge clk) begin
        if (!resetn) begin
            pending <= 0;
            state <= CLEAR;
            q_addr <= 0;
            scan_way <= 0;
            beat <= 0;
            q_cmd <= NORMAL;
        end else begin
            pending <= !busy && access;
            if (!busy) begin
                q_addr <= addr;
                q_addr2 <= addr2[31:2];
                q_cached <= cached;
                q_wr <= wr;
                q_size <= size;
                q_saved <= wdata;
                q_recent <= recent_store;
                q_strb <= strb;
                q_cmd <= cmd;
            end
            if (lookup) begin
                // Snapshot hit data, including any forwarded lanes, before
                // either fill can evict the other line from the same set.
                saved <= rdata;
                saved2 <= rdata2;
                retry <= !usable2 && !common_line;
                capture2 <= !usable2 && common_line;
                second_leg <= 0;
            end
            if (lookup || state == SCAN_TEST || state == RESELECT) begin
                victim <= selected;
                replace_valid <= valid[selected];
                keep_dirty <= |select_hits && dirty[selected];
                saved_mask <= word_valid[selected];
                evict_addr <= {tag_q[selected][17:0],meta_set,6'd0};
                beat <= 0;
            end
            case (state)
                CLEAR: begin
                    q_addr[13:6] <= q_set+8'd1;
                    if (&scan[9:2]) state <= LOOKUP;
                end
                LOOKUP: if (pending) begin
                    case (q_cmd)
                        NORMAL: begin
                            if (!q_cached) state <= BYPASS_REQ;
                            else if (!matched) state <= REPLACE;
                            else if (!usable || (!usable2 && common_line))
                                state <= FILL_REQ;
                            else if (!usable2) state <= RETARGET;
                        end
                        WB_INDEX, WB_HIT: state <= invalidate && write_cmd ? EVICT_REQ : FINISH;
                        SYNC_ALL: begin q_addr[13:6] <= 0; scan_way <= 0; state <= SCAN_ADDR; end
                        default: state <= FINISH;
                    endcase
                end
                // A miss in a distinct second line cannot turn into a hit
                // while servicing the first. Its sparse tag may have been
                // evicted, so re-read tags, dirty bits, word mask and PLRU
                // after the first transaction is fully committed.
                RETARGET: begin
                    q_addr <= {q_addr2,2'b0};
                    q_wr <= 0;
                    retry <= 0;
                    second_leg <= 1;
                    capture2 <= 1;
                    state <= RETAG;
                end
                RETAG: state <= RESELECT;
                RESELECT: state <= |retry_hit ? FILL_REQ : REPLACE;
                // Select a victim before testing its dirty state. Hits keep
                // the one-cycle turnaround and miss arbitration is off-path.
                REPLACE: begin
                    state <= write_victim ? EVICT_REQ : full_store && !capture2 ? ALLOC : FILL_REQ;
                    if (!write_victim) saved_mask <= 0;
                end
                BYPASS_REQ: if (d_accept) state <= BYPASS_RESP;
                BYPASS_RESP: if (d_valid && d_last) begin
                    saved <= d_data;
                    state <= FINISH;
                end
                EVICT_REQ: if (d_accept) state <= EVICT_RESP;
                EVICT_RESP: begin
                    if (d_next) beat <= beat + 1'b1;
                    if (d_valid && d_last) begin
                        beat <= 0;
                        if (q_cmd == NORMAL) begin
                            state <= full_store && !capture2 ? ALLOC : FILL_REQ;
                            saved_mask <= 0;
                        end
                        else if (q_cmd == SYNC_ALL && !(&scan)) begin
                            {q_addr[13:6],scan_way} <= scan + 1'b1;
                            state <= SCAN_ADDR;
                        end else state <= FINISH;
                    end
                end
                ALLOC: state <= retry ? RETARGET : FINISH;
                FILL_REQ: if (d_accept) state <= FILL_RESP;
                FILL_RESP: if (d_valid) begin
                    if (!saved_mask[beat]) begin
                        if (!second_leg && beat == q_addr[5:2]) saved <= fill_word;
                        if (capture2 && beat == q_addr2[5:2]) saved2 <= fill_word;
                    end
                    beat <= beat + 1'b1;
                    if (d_last) state <= retry ? RETARGET : FINISH;
                end
                SCAN_ADDR: state <= SCAN_TEST;
                SCAN_TEST: begin
                    if (write_scan) state <= EVICT_REQ;
                    else if (&scan) state <= FINISH;
                    else begin {q_addr[13:6],scan_way} <= scan + 1'b1; state <= SCAN_ADDR; end
                end
                FINISH: state <= LOOKUP;
                default: state <= CLEAR;
            endcase
        end
    end
endmodule
