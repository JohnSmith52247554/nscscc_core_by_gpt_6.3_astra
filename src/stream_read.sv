// Four coherent line buffers in front of the AXI master. Only reads of
// cacheable lines speculate. All responses have the same AXI D read ID.
// The oldest accepted address always owns the next returning burst.
module stream_read #(
    parameter integer AHEAD = 1
) (
    input logic clk, resetn, invalidate,
    input logic d_req, d_line, d_write,
    input logic [31:0] d_addr,
    input logic [1:0] d_size,
    input logic [31:0] d_wdata,
    input logic [3:0] d_strb,
    output logic d_accept, d_valid, d_last,
    output logic [31:0] d_data,
    output logic d_next,

    output logic m_req, m_line, m_write,
    output logic [31:0] m_addr,
    output logic [1:0] m_size,
    output logic [31:0] m_wdata,
    output logic [3:0] m_strb,
    input logic m_accept, m_valid, m_last,
    input logic [31:0] m_data,
    input logic m_next
);
    typedef enum logic [2:0] {IDLE, LOOKUP, STREAM, REPLAY, BYPASS, PREPARE, MIRROR} state_t;
    state_t state;
    logic [25:0] line, following;
    logic [1:0] remaining;
    wire want_cached = d_line && !d_write;
    // Only prefetch after two strides. Detect an alternating source and
    // destination stream as well as a single ascending stream. On the
    // competition RAM every unused burst delays the following demand.
    logic [25:0] prev [0:3];
    logic [3:0] history;
    // Predict a repeated positive stride in the same physical page.
    // prev stores the successor of each past line, hence the +1.
    wire [6:0] stride = {1'b0,prev[0][5:0]} - {1'b0,prev[1][5:0]};
    logic [6:0] expected;
    logic [3:0] distance;
    logic trained;
    // A cacheable request occupies at least LOOKUP and a response
    // cycle after IDLE, leaving time to compute its next prediction.
    always_ff @(posedge clk) begin
        expected <= {1'b0,prev[0][5:0]} + stride - 1'b1;
        distance <= stride[3:0];
        trained <= history[1] && stride>=2 && stride<16 &&
                   prev[0][25:6]==prev[1][25:6] && |prev[1][5:0];
    end
    wire [6:0] next_offset = expected + {3'b0,distance};
    wire striding = history[1] && trained && !next_offset[6] &&
                    {prev[0][25:6],expected[5:0]}==d_addr[31:6];
    wire stream = (history[1] && d_addr[31:6] == prev[0] && prev[0] == prev[1]+1'b1)
               || (history[3] && d_addr[31:6] == prev[1] && prev[1] == prev[3]+1'b1);
    always_ff @(posedge clk) begin
        if (!resetn || invalidate) history <= 0;
        else if (d_accept && want_cached) begin
            history <= {history[2:0],1'b1};
            prev[0] <= d_addr[31:6] + 1'b1;
            for (int t=1; t<4; t++) prev[t] <= prev[t-1];
        end
    end
    logic [3:0] present, filling;
    logic [25:0] bases [0:3];
    (* ram_style="distributed" *) logic [31:0] words [0:63];
    logic [3:0] word_no, reply_word;
    logic [1:0] active;
    // A fixed head avoids an indexed queue lookup on the return path.
    logic [1:0] count, owner, second, third;

    logic [3:0] hits;
    wire [3:0] prefetched, conflicts, invalidate_way;
    for (genvar i=0;i<4;i++) begin : lookup
        assign prefetched[i] = present[i] && bases[i] == following;
        assign conflicts[i] = present[i] && bases[i] == d_addr[31:6];
        // Some SRAM integrations ignore high address bits. Writes
        // conservatively evict aliases without relaxing read matching.
        assign invalidate_way[i] = bases[i][13:0] == d_addr[19:6];
    end
    function automatic logic [1:0] first(input logic [3:0] choices);
        first = choices[0] ? 0 : choices[1] ? 1 : choices[2] ? 2 : 3;
    endfunction
    wire [1:0] match = first(hits);
    wire [3:0] held = state == LOOKUP ? hits :
                      (state == REPLAY || state == STREAM) ? (4'd1 << active) : 4'd0;
    wire [3:0] free_lanes = ~(filling | held);
    wire [3:0] empty_lanes = free_lanes & ~present;
    wire [1:0] alloc = first(|empty_lanes ? empty_lanes : free_lanes);
    logic launch;
    logic [1:0] allocated;
    logic [25:0] launch_line;
    wire bypass_req = state == IDLE && d_req && !want_cached && !invalidate &&
                      count == 0 && !launch;
    // A physically tagged, direct-mapped copy of completed RAM transfers.
    // All uncached operations still transact externally. Only a cacheable
    // line read can use this replica, and only if every word belongs to
    // the same physical line. Explicit maintenance empties it completely.
    // The allowed regions are RAM windows M01 of the ChipLab crossbar.
    function automatic logic system_ram(input logic [31:0] a);
        system_ram = a[31:28] == 4'h0 || a[31:24] == 8'h1c ||
                     a[31:30] == 2'b01 || a[31:29] == 3'b100 ||
                     a[31:30] == 2'b11;
    endfunction
    (* ram_style="block" *) logic [31:0] mirror [0:16383];
    (* ram_style="block" *) logic [31:0] metadata [0:1023];
    logic [31:0] saved_address, saved_meta, mirror_word, mirror_data;
    logic observing, observed_write, observed_full;
    logic [3:0] mirror_index;
    logic clearing;
    logic [9:0] clear_index;
    // The BRAM outputs arrive late. Check the tag in LUT-sized groups.
    // The mask update needs a full tag compare, but the read qualification
    // can fold the complete-word checks into the reduction in parallel.
    (* keep="true" *) wire [5:0] equal_group;
    for (genvar g=0; g<5; g++) begin : check_tag
        assign equal_group[g] = saved_meta[16+3*g+:3] == saved_address[16+3*g+:3];
    end
    assign equal_group[5] = saved_meta[31] == saved_address[31];
    wire tag_matches = &equal_group;
    (* keep="true" *) wire [2:0] complete = {&saved_meta[15:12], &saved_meta[11:6],
                                              &saved_meta[5:0]};
    (* keep="true" *) wire low_ok = (&equal_group[2:0]) && (&complete);
    (* keep="true" *) wire high_ok = (&equal_group[5:3]) && observing;
    wire mirror_hit = low_ok && high_ok;
    // Writes always replace. Preserve already collected words if a
    // source read aliases the destination of a memory copy in this set.
    wire read_space = tag_matches || !(|saved_meta[15:0]);
    wire capture = state == BYPASS && observing &&
                   (observed_write ? m_next : (m_valid && read_space));
    wire whole = observed_full && (!observed_write || (&d_strb));
    wire [15:0] word_en = 16'h1 << saved_address[5:2];
    wire [15:0] new_mask = (tag_matches ? saved_meta[15:0] : 16'b0) | word_en;
    // Discard a stale copy on any writeback, including a masked writeback.
    // A subsequent uncached read may establish a fresh copy.
    always_ff @(posedge clk) begin
        if (!resetn || invalidate) begin
            clear_index <= 0;
            clearing <= 1;
            observing <= 0;
        end else if (clearing) begin
            clear_index <= clear_index + 1'b1;
            if (&clear_index) clearing <= 0;
        end else if (d_accept) begin
            saved_address <= d_addr;
            observing <= system_ram(d_addr) && !(d_write && d_line);
            observed_write <= d_write;
            observed_full <= d_size == 2 && d_addr[1:0] == 0;
        end
    end
    // Invalidate same-index non-RAM writes conservatively as well.
    wire drop_line = d_accept && d_write && (d_line || !system_ram(d_addr));
    wire meta_we = clearing || drop_line || (capture && (whole || observed_write));
    wire [9:0] write_set = clearing ? clear_index : drop_line ?
                           d_addr[15:6] : saved_address[15:6];
    wire [31:0] write_meta = clearing || drop_line || !whole ? 32'b0 :
                            {saved_address[31:16],new_mask};
    always_ff @(posedge clk) begin
        if (meta_we) metadata[write_set] <= write_meta;
        if (d_accept) saved_meta <= metadata[d_addr[15:6]];
    end
    // Capture only occurs in BYPASS. The next request is accepted
    // in IDLE at least one clock later, and its first word is addressed
    // in the following cycle. Register the write port in that gap.
    logic mirror_we;
    logic [13:0] mirror_wa;
    logic [31:0] mirror_wd;
    always_ff @(posedge clk) begin
        mirror_we <= resetn && !invalidate && capture && whole;
        mirror_wa <= saved_address[15:2];
        mirror_wd <= observed_write ? d_wdata : m_data;
        if (mirror_we) mirror[mirror_wa] <= mirror_wd;
        if (d_accept) mirror_index <= 0;
        else mirror_index <= mirror_index + 1'b1;
        mirror_word <= mirror[{saved_address[15:6],mirror_index}];
        mirror_data <= mirror_word;
    end

    // Choose a candidate without waiting for the replica tags. A mirror
    // hit vetoes the final reservation only. The output slot is idle
    // whenever we form a candidate, so its payload can be staged early.
    wire demand = state == LOOKUP && !(|hits);
    wire lookahead = remaining != 0 && following[25:6] == line[25:6] &&
                     !(state == IDLE && d_req) && state != BYPASS && !demand;
    (* keep="true" *) wire propose = (demand || (lookahead && !(|prefetched))) &&
                                    !invalidate && !launch && count < 3 && |free_lanes;
    (* keep="true" *) wire step = lookahead && (|prefetched || propose);
    wire [25:0] candidate = demand ? line : following;
    wire reserve = propose && !mirror_hit;
    wire use_mirror = demand && !invalidate && mirror_hit;
    // Local lane enables avoid routing a late shared write enable through
    // a second decoder to all 104 address bits.
    wire [3:0] grant;
    for (genvar lane=0; lane<4; lane++) begin : lane_select
        (* keep="true" *) wire selected = propose && alloc==lane;
        assign grant[lane] = selected && !mirror_hit;
        always_ff @(posedge clk) if (grant[lane]) bases[lane] <= candidate;
    end
    // Hits are stable throughout the burst, avoiding a late tag compare
    // from each line buffer through the data cache BRAM write enables.
    always_ff @(posedge clk) begin
        if (!resetn || invalidate) hits <= 0;
        else if (d_accept) hits <= conflicts;
        else if (reserve && demand) hits <= grant;
    end
    wire push = launch && m_accept;
    wire received = m_valid && state != BYPASS && count != 0;
    wire pop = received && m_last;

    assign m_req   = launch || bypass_req;
    assign m_line  = launch || d_line;
    assign m_write = !launch && d_write;
    assign m_addr  = launch ? {launch_line,6'b0} : d_addr;
    assign m_size  = launch ? 2'd2 : d_size;
    assign m_wdata = d_wdata;
    assign m_strb  = d_strb;
    assign d_accept = state == IDLE && resetn && d_req && !invalidate &&
                      (want_cached || (bypass_req && m_accept));
    assign d_next  = state == BYPASS && m_next;

    // Forward a demand fill immediately if beat zero has not passed.
    // Otherwise replay the entire completed line from the buffer.
    wire direct = state == LOOKUP && received && word_no == 0 &&
                  hits[owner] && !invalidate;
    assign d_valid = state == REPLAY || state == MIRROR || direct ||
                     ((state == STREAM || state == BYPASS) && m_valid);
    // A direct response is beat zero of a sixteen-beat line.
    assign d_last = (state == REPLAY || state == MIRROR) ? &reply_word :
                    ((state == STREAM || state == BYPASS) && m_valid && m_last);
    assign d_data = state == MIRROR ? mirror_data : state == REPLAY ? words[{active,reply_word}] : m_data;
    always_ff @(posedge clk) begin
        if (received) words[{owner,word_no}] <= m_data;
        if (!resetn) begin
            state <= IDLE;
            count <= 0;
            launch <= 0;
            present <= 0;
            filling <= 0;
            remaining <= 0;
            word_no <= 0;
            reply_word <= 0;
        end else begin
            if (propose) begin
                launch_line <= candidate;
                allocated <= alloc;
            end
            if (reserve) launch <= 1;
            for (int lane=0; lane<4; lane++) begin
                if (grant[lane]) begin
                    present[lane] <= 1;
                    filling[lane] <= 1;
                end
            end
            if (received) word_no <= word_no + 1'b1;
            if (pop) begin
                owner <= second;
                second <= third;
                word_no <= 0;
                filling[owner] <= 0;
            end
            if (push) begin
                launch <= 0;
                case (count - {1'b0,pop})
                    0: owner <= allocated;
                    1: second <= allocated;
                    default: third <= allocated;
                endcase
            end
            count <= count + {1'b0,push} - {1'b0,pop};
            if (step && !mirror_hit) begin
                remaining <= remaining - 1'b1;
                // A one-line stream is exhausted at the first step.
                if (AHEAD > 1) following <= following + 1'b1;
            end
            case (state)
                IDLE: if (d_accept) begin
                    if (want_cached) begin
                        state <= LOOKUP;
                        line <= d_addr[31:6];
                        following <= striding ? {d_addr[31:12],next_offset[5:0]} : d_addr[31:6]+1'b1;
                        remaining <= (stream || striding) && system_ram(d_addr) ? AHEAD[1:0] : 0;
                    end else begin
                        state <= BYPASS;
                        remaining <= 0;
                        if (d_write) present <= present & ~invalidate_way;
                    end
                end
                LOOKUP: if (use_mirror) begin
                    state <= PREPARE;
                    remaining <= 0;
                    reply_word <= 0;
                end else if (direct) begin
                    active <= owner;
                    state <= STREAM;
                end else if (|hits && !filling[match] && !invalidate) begin
                    active <= match;
                    reply_word <= 0;
                    state <= REPLAY;
                end
                PREPARE: state <= MIRROR;
                MIRROR: begin
                    reply_word <= reply_word + 1'b1;
                    if (&reply_word) state <= IDLE;
                end
                STREAM,REPLAY: begin
                    if (state == REPLAY) reply_word <= reply_word + 1'b1;
                    if (d_last) begin
                        present[active] <= 0;
                        state <= IDLE;
                    end
                end
                BYPASS: if (d_last) state <= IDLE;
                default: state <= IDLE;
            endcase
            // Invalidation kills the data immediately. Address requests already
            // offered to the master finish normally, and their slots remain
            // reserved through the final beat. No response sets present.
            if (invalidate) begin
                present <= 0;
                remaining <= 0;
            end
        end
    end
endmodule
