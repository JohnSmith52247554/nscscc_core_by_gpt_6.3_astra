// One line fill may remain outstanding after the requested 16-byte group
// is ready. Hits to other ways continue while the remaining beats drain.
module icache(
    input logic clk, resetn,
    input logic access, cached, idirect, prefetch_ok, background_ok,
    input logic [31:0] addr,
    input logic [2:0] cmd,
    output logic busy, filling, draining,
    output logic [127:0] data,
    output logic i_req,i_line,
    output logic [31:0] i_addr,
    input logic i_accept,i_valid,i_last,
    input logic [31:0] i_data
);
    logic [31:0] pa;
    logic active, line, waiting, responding;
    logic [25:0] fill_addr;
    logic fill_line;
    logic [3:0] beat;
    logic [1:0] victim;
    logic [1:0] rr [0:127];
    wire [6:0] set_no = fill_addr[6:0];
    wire [6:0] read_set = addr[12:6];
    wire [3:0] hits;
    logic prefetch;
    logic [25:0] demand_next, next_probe, offer;
    logic probe, nominate;
    wire [3:0] present_next, used_next;
    logic [25:0] cursor;
    logic [6:0] left;
    logic background, background_q, walk_hit;
    logic direct, wide, established;
    // M01 memory windows in the NSCSCC 2x3 crossbar. Speculation may
    // only use ordinary RAM, never CONFREG, UART or an unmapped range.
    wire ram = pa[31:24]==8'h1c || pa[31:28]==4'h0 ||
               pa[30] || pa[31:29]==3'b100;
    wire stream = active && line && ram && !(&pa[11:6]);
    wire advance = background_ok && left!=0 && !stream && !busy && !filling && !i_req &&
                   !nominate && !probe && !walk_hit && prefetch_ok;
    logic [1:0] next_victim;
    wire [31:0] transfer = prefetch ? {offer,6'b0} : pa;
    wire [1:0] chosen = prefetch ? next_victim : rr[pa[12:6]];
    wire [127:0] from_way [0:3];
    wire refill = filling && i_valid && fill_line;
    // Maintenance has its own one-cycle command strobe. Qualifying it
    // with normal fetch eligibility would put the instruction TLB wait
    // and tag comparison on every valid-bit flip-flop.
    wire invalidating = cmd != 0;
    wire miss = active && (!line || !(|hits));

    // The request owns pa from detection through delivery. The victim
    // stays invalid until every group is stored. A concurrently read tag
    // can be one cycle old, so keep the completed buffer until reuse.
    logic [3:0] ready;
    logic [127:0] groups [0:3];
    logic [127:0] result;
    wire ready_cached = line && fill_addr==pa[31:6] && ready[pa[5:4]];
    wire ready_single = !line && filling && !fill_line && i_valid;
    wire respond = waiting && (ready_cached || ready_single);
    assign busy = waiting || miss;
    // Until the active lookup retires, assume it can miss. This keeps
    // maintenance authorization independent of the live tag comparison.
    assign draining = waiting || active || i_req;
    assign i_addr = prefetch ? {offer,6'b0} : line ? {pa[31:6],6'b0} : pa;
    assign i_line = prefetch || line;
    assign data = responding ? result :
                  from_way[0] | from_way[1] | from_way[2] | from_way[3];

    for (genvar w=0; w<4; w++) begin : ways
        (* ram_style="distributed" *) logic [18:0] tags [0:127];
        logic [127:0] present;
        // Leave the late translated segment separate.
        logic upper_hit, lower_hit;
        logic valid_bit;
        always_ff @(posedge clk) begin
            lower_hit <= tags[read_set][15:0]==addr[28:13];
            upper_hit <= tags[read_set][18:16]==addr[31:29];
            valid_bit <= present[read_set];
            if (refill && i_last && victim==w) tags[set_no] <= fill_addr[25:7];
            if (!resetn || (invalidating && cmd==4)) present <= 0;
            else if (refill && i_last && victim==w) present[set_no] <= 1;
            else if (i_accept && i_line && chosen==w)
                present[transfer[12:6]] <= 0;
            else if (invalidating && (cmd==3 || addr[1:0]==w))
                present[addr[12:6]] <= 0;
        end
        assign used_next[w] = present[demand_next[6:0]];
        assign present_next[w] = used_next[w] &&
                                 tags[demand_next[6:0]] == demand_next[25:7];
        assign hits[w] = valid_bit && upper_hit && lower_hit;
        for (genvar b=0; b<4; b++) begin : banks
            (* ram_style="block" *) logic [31:0] mem [0:511];
            logic [31:0] dout;
            always_ff @(posedge clk) begin
                dout <= mem[addr[12:4]];
                if (refill && victim==w && beat[1:0]==b)
                    mem[{set_no,beat[3:2]}] <= i_data;
            end
            assign from_way[w][32*b+:32] = dout & {32{hits[w]}};
        end
    end
    initial for (int i=0; i<128; i++) rr[i]=0;
    wire can_offer = nominate && prefetch_ok && !filling && !i_req &&
                     !(next_probe == fill_addr && |ready);
    // A foreground miss can preempt a walk between probe and offer. Keep
    // the cursor at the skipped address until the probe finds a resident
    // line, a full set, or the speculative request enters the output slot.
    // The next-line tag check runs off the demand path. Register its
    // decision before stepping the walker; an accepted offer already
    // passed through the same probe-to-nominate stage.
    always_ff @(posedge clk)
        walk_hit <= resetn && !miss && prefetch_ok && probe && background &&
                    (|present_next || &used_next);
    wire walk_step = walk_hit || (background_q && can_offer && !busy);
    // A short entry stub and the program it invokes need not share
    // a code region. Use the first transfer outside the original 2 KiB
    // block as an anchor, before the stream has substantially advanced.
    logic anchored;
    wire transfer_out = miss && line && direct && wide && left>=112 &&
                        ram && cursor[25:5]!=pa[31:11];
    wire relocate = transfer_out && !anchored && cursor[25:7]!=pa[31:13];
    always_ff @(posedge clk) begin
        if (!resetn || invalidating || !prefetch_ok || (active && !line)) anchored <= 0;
        else if (transfer_out || (wide && left<112 && left!=0)) anchored <= 1;
    end
    // Follow the footprint of demand within this region. If a direct
    // stream reaches the last quarter before the walk completes, use
    // subsequent idle slots for the next region. Never cross a 64 KiB
    // RAM boundary or evict a full set with these speculative requests.
    logic high_hint;
    wire new_walk = miss && line && ram && (left==0 ||
                    (wide && direct && established && cursor[25:7]!=pa[31:13]));
    wire extend = walk_step && left==1 && high_hint && wide && !(&cursor[9:7]);
    always_ff @(posedge clk) begin
        if (!resetn || invalidating || !prefetch_ok || (active && !line)) high_hint <= 0;
        else if (new_walk) high_hint <= direct && (&pa[12:11]);
        else if (walk_step && left==1) high_hint <= 0;
        else if (active && line && direct && cursor[25:7]==pa[31:13] && (&pa[12:11]))
            high_hint <= 1;
    end
    // Give an initial region enough residence to cover a page. Once
    // warmed, follow demand into other direct-mapped code regions.
    always_ff @(posedge clk) begin
        if (!resetn || invalidating || !prefetch_ok || (active && !line)) established <= 0;
        else if (extend && !new_walk) established <= 0;
        else if (wide && (left==32 || (left==64 && !high_hint)) && walk_step) established <= 1;
    end
    // Before the first walk step in a direct code region, follow
    // a forward demand jump of at most one KiB. These early short jumps
    // often skip data and cold code between neighboring basic blocks.
    wire [6:0] gap = pa[12:6]-cursor[6:0];
    wire catch_up = miss && line && direct && wide && left==127 &&
                    cursor[25:7]==pa[31:13] && gap>=6 && gap<16;
    // Probe the physical next line independently of the active lookup.
    always_ff @(posedge clk) begin
        // Walk a cacheable 4 KiB page after a cold miss. DA and DMW
        // mappings are contiguous, so a direct access can extend to
        // an aligned 8 KiB region. Never evict a full set for the walk.
        if (!resetn || invalidating || !prefetch_ok || (active && !line)) left <= 0;
        else if (relocate) begin
            cursor <= {pa[31:13],7'd0};
            left <= 7'd127;
        end else if (new_walk) begin
            wide <= direct;
            cursor <= direct ? {pa[31:13],pa[12:6]+7'd1} : {pa[31:12],pa[11:6]+6'd1};
            left <= direct ? 7'd127 : 7'd63;
        end else if (extend) begin
            cursor[9:0] <= {cursor[9:7]+3'd1,7'd0};
            left <= 7'd127;
        end else if (catch_up) begin
            cursor[6:0] <= pa[12:6]+7'd1;
            left <= left-gap-7'd1;
        end else if (walk_step && left!=0) begin
            cursor[6:0] <= wide ? cursor[6:0]+7'd1 : {cursor[6],cursor[5:0]+6'd1};
            left <= left - 1'b1;
        end
        probe <= resetn && prefetch_ok && (stream || advance);
        background <= !stream;
        background_q <= probe && background;
        demand_next <= stream ? {pa[31:12],pa[11:6]+6'd1} : cursor;
        nominate <= prefetch_ok && probe && !(|present_next) &&
                    !(background && &used_next);
        next_probe <= demand_next;
    end
    always_ff @(posedge clk) begin
        if (!busy) begin
            pa <= addr;
            line <= cached;
            direct <= idirect;
        end
        if (refill) groups[beat[3:2]][32*beat[1:0]+:32] <= i_data;
        if (respond) result <= ready_single ? {4{i_data}} : groups[pa[5:4]];
        if (!resetn) begin
            active <= 0;
            prefetch <= 0;
            i_req <= 0;
            waiting <= 0;
            filling <= 0;
            ready <= 0;
            responding <= 0;
        end else begin
            active <= !busy && access && cmd==0;
            responding <= respond;
            if (miss) waiting <= 1;
            else if (respond) waiting <= 0;
            if (i_accept) begin
                i_req <= 0;
                filling <= 1;
                beat <= 0;
                victim <= chosen;
                fill_addr <= transfer[31:6];
                fill_line <= i_line;
                prefetch <= 0;
                ready <= 0;
            end else if (!i_req) begin
                if (busy && !filling && !ready_cached) begin
                    prefetch <= 0;
                    i_req <= 1;
                end else if (!busy && can_offer) begin
                    offer <= next_probe;
                    next_victim <= rr[next_probe[6:0]];
                    prefetch <= 1;
                    i_req <= 1;
                end
            end
            if (filling && i_valid) begin
                beat <= beat + 1'b1;
                if (fill_line && beat[1:0]==3) ready[beat[3:2]] <= 1;
                if (i_last) begin
                    filling <= 0;
                    if (fill_line) rr[set_no] <= victim + 1'b1;
                end
            end
            if (invalidating) ready <= 0;
        end
    end
endmodule
