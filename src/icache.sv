// One line fill may remain outstanding after the requested 16-byte group
// is ready. Hits to other ways continue while the remaining beats drain.
module icache(
    input logic clk, resetn,
    input logic access, cached,
    input logic [31:0] addr,
    input logic [2:0] cmd,
    output logic busy, filling,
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
    wire [127:0] from_way [0:3];
    wire refill = filling && i_valid && fill_line;
    wire invalidating = access && cmd != 0;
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
    assign i_addr = line ? {pa[31:6],6'b0} : pa;
    assign i_line = line;
    assign data = responding ? result :
                  from_way[0] | from_way[1] | from_way[2] | from_way[3];

    for (genvar w=0; w<4; w++) begin : ways
        (* ram_style="distributed" *) logic [18:0] tags [0:127];
        logic [127:0] present;
        logic [18:0] tag;
        logic valid_bit;
        always_ff @(posedge clk) begin
            tag <= tags[read_set];
            valid_bit <= present[read_set];
            if (refill && i_last && victim==w) tags[set_no] <= fill_addr[25:7];
            if (!resetn || (invalidating && cmd==4)) present <= 0;
            else if (refill && i_last && victim==w) present[set_no] <= 1;
            else if (i_accept && line && rr[pa[12:6]]==w)
                present[pa[12:6]] <= 0;
            else if (invalidating && (cmd==3 || addr[1:0]==w))
                present[addr[12:6]] <= 0;
        end
        assign hits[w] = valid_bit && tag==pa[31:13];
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
    always_ff @(posedge clk) begin
        if (!busy) begin
            pa <= addr;
            line <= cached;
        end
        if (refill) groups[beat[3:2]][32*beat[1:0]+:32] <= i_data;
        if (respond) result <= ready_single ? {4{i_data}} : groups[pa[5:4]];
        if (!resetn) begin
            active <= 0;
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
                victim <= rr[pa[12:6]];
                fill_addr <= pa[31:6];
                fill_line <= line;
                ready <= 0;
            end else if (busy && !filling && !ready_cached)
                i_req <= 1;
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
