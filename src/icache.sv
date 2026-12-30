// Four banks return an aligned fetch block. One AXI transaction can be
// outstanding. A killed request drains normally, without entering the FIFO.
module icache(
    input logic clk, resetn,
    input logic access, cached,
    input logic [31:0] addr,
    input logic [2:0] cmd,
    output logic busy,
    output logic [127:0] data,
    output logic i_req,i_line,
    output logic [31:0] i_addr,
    input logic i_accept,i_valid,i_last,
    input logic [31:0] i_data
);
    typedef enum logic [2:0] {LOOK, SEND, WAIT_R, RETRY, BYPASS} state_t;
    state_t state;
    logic [31:0] pa, uncached;
    logic active, line;
    logic [3:0] beat;
    logic [1:0] victim;
    logic [1:0] rr [0:127];
    wire [6:0] set_no = pa[12:6];
    wire [31:0] read_addr = state == RETRY ? pa : addr;
    wire [6:0] read_set = read_addr[12:6];
    wire [3:0] hits;
    wire [127:0] from_way [0:3];
    wire refill = state == WAIT_R && i_valid && line;
    wire invalidating = access && cmd != 0;
    wire miss = state == LOOK && active && (!line || !(|hits));
    assign busy = (state != LOOK && state != BYPASS) || miss;
    assign i_req = state == SEND;
    assign i_addr = line ? {pa[31:6],6'b0} : pa;
    assign i_line = line;
    assign data = state == BYPASS ? {4{uncached}} :
                  from_way[0] | from_way[1] | from_way[2] | from_way[3];

    for (genvar w=0; w<4; w++) begin : ways
        (* ram_style="distributed" *) logic [18:0] tags [0:127];
        logic [127:0] present;
        logic [18:0] tag;
        logic valid_bit;
        always_ff @(posedge clk) begin
            tag <= tags[read_set];
            valid_bit <= present[read_set];
            if (refill && i_last && victim==w) tags[set_no] <= pa[31:13];
            if (!resetn || (invalidating && cmd==4)) present <= 0;
            else if (refill && i_last && victim==w) present[set_no] <= 1;
            else if (invalidating && (cmd==3 || addr[1:0]==w))
                present[addr[12:6]] <= 0;
        end
        assign hits[w] = valid_bit && tag==pa[31:13];
        for (genvar b=0; b<4; b++) begin : banks
            (* ram_style="block" *) logic [31:0] mem [0:511];
            logic [31:0] dout;
            always_ff @(posedge clk) begin
                dout <= mem[read_addr[12:4]];
                if (refill && victim==w && beat[1:0]==b)
                    mem[{set_no,beat[3:2]}] <= i_data;
            end
            assign from_way[w][32*b+:32] = dout & {32{hits[w]}};
        end
    end
    // Initialize only the replacement pointers. Data and tag arrays need no reset.
    initial for (int i=0; i<128; i++) rr[i]=0;
    always_ff @(posedge clk) begin
        if (!resetn) begin
            state <= LOOK;
            active <= 0;
        end else begin
            if (!busy) begin
                state <= LOOK;
                active <= access && cmd==0;
                pa <= addr;
                line <= cached;
            end
            if (miss) begin
                victim <= rr[set_no];
                state <= SEND;
            end
            if (i_accept) begin
                state <= WAIT_R;
                beat <= 0;
            end
            if (state==WAIT_R && i_valid) begin
                beat <= beat + 1'b1;
                uncached <= i_data;
                if (i_last) begin
                    state <= line ? RETRY : BYPASS;
                    if (line) rr[set_no] <= victim + 1'b1;
                end
            end
            if (state==RETRY) state <= LOOK;
        end
    end
endmodule
