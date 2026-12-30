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
    typedef enum logic [2:0] {IDLE, LOOKUP, STREAM, REPLAY, BYPASS} state_t;
    state_t state;
    logic [25:0] line, following;
    logic [1:0] remaining;
    wire want_cached = d_line && !d_write;
    // Only prefetch after two strides. Detect an alternating source and
    // destination stream as well as a single ascending stream. On the
    // competition RAM every unused burst delays the following demand.
    logic [25:0] prev [0:3];
    logic [3:0] history;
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
    logic [1:0] order [0:3];
    logic [1:0] count,head,tail;
    wire [1:0] owner = order[head];

    wire [3:0] hits, prefetched, conflicts;
    for (genvar i=0;i<4;i++) begin : lookup
        assign hits[i] = present[i] && bases[i] == line;
        assign prefetched[i] = present[i] && bases[i] == following;
        assign conflicts[i] = present[i] && bases[i] == d_addr[31:6];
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
    wire issue_demand = state == LOOKUP && !(|hits);
    wire try_ahead = remaining != 0 && following[25:6] == line[25:6] &&
                     !(state == IDLE && d_req) && state != BYPASS && !issue_demand;
    wire issue_extra = try_ahead && !(|prefetched);
    wire reserve = (issue_demand || issue_extra) && !invalidate &&
                   !launch && count < 3 && |free_lanes;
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
    assign d_valid = state == REPLAY || direct ||
                     ((state == STREAM || state == BYPASS) && m_valid);
    assign d_last = d_valid && (state == REPLAY ? &reply_word : m_last);
    assign d_data = state == REPLAY ? words[{active,reply_word}] : m_data;
    always_ff @(posedge clk) begin
        if (received) words[{owner,word_no}] <= m_data;
        if (!resetn) begin
            state <= IDLE;
            head <= 0;
            tail <= 0;
            count <= 0;
            launch <= 0;
            present <= 0;
            filling <= 0;
            remaining <= 0;
            word_no <= 0;
            reply_word <= 0;
        end else begin
            if (reserve) begin
                launch <= 1;
                launch_line <= issue_demand ? line : following;
                allocated <= alloc;
                bases[alloc] <= issue_demand ? line : following;
                present[alloc] <= 1;
                filling[alloc] <= 1;
            end
            if (push) begin
                launch <= 0;
                order[tail] <= allocated;
                tail <= tail + 1'b1;
            end
            if (received) word_no <= word_no + 1'b1;
            if (pop) begin
                head <= head + 1'b1;
                word_no <= 0;
                filling[owner] <= 0;
            end
            count <= count + {1'b0,push} - {1'b0,pop};
            if (try_ahead && (|prefetched || reserve)) begin
                remaining <= remaining - 1'b1;
                following <= following + 1'b1;
            end
            case (state)
                IDLE: if (d_accept) begin
                    if (want_cached) begin
                        state <= LOOKUP;
                        line <= d_addr[31:6];
                        following <= d_addr[31:6] + 1'b1;
                        remaining <= stream ? AHEAD[1:0] : 0;
                    end else begin
                        state <= BYPASS;
                        remaining <= 0;
                        if (d_write) present <= present & ~conflicts;
                    end
                end
                LOOKUP: if (direct) begin
                    active <= owner;
                    state <= STREAM;
                end else if (|hits && !filling[match] && !invalidate) begin
                    active <= match;
                    reply_word <= 0;
                    state <= REPLAY;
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
