// Each cache keeps at most one transaction in flight. The address is captured
// on accept. Write data starts the following cycle and advances on d_next.
module axi_master (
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

    input  logic        i_req, i_line,
    input  logic [31:0] i_addr,
    output logic        i_accept, i_valid, i_last,
    output logic [31:0] i_data,
    input  logic        d_req, d_line, d_write,
    input  logic [31:0] d_addr,
    input  logic [1:0]  d_size,
    input  logic [31:0] d_wdata,
    input  logic [3:0]  d_strb,
    output logic        d_accept, d_valid, d_last,
    output logic [31:0] d_data,
    output logic        d_next
);
    localparam logic [3:0] I_ID = 4'd0, D_ID = 4'd1;
    wire d_read = d_req && !d_write;
    wire can_read = !arvalid || arready;
    assign i_accept = aresetn && i_req && can_read && !d_read;
    assign d_accept = aresetn && d_req && (d_write ? !awvalid : can_read);

    // ChipLab's AXI3 bridge consumes the low four bits of each LEN.
    assign arburst = 2'b01;
    assign arlock  = 2'b00;
    assign arcache = 4'b0000;
    assign arprot  = 3'b000;
    assign awburst = 2'b01;
    assign awlock  = 2'b00;
    assign awcache = 4'b0000;
    assign awprot  = 3'b000;
    assign awid = D_ID;
    assign wid  = D_ID;

    always_ff @(posedge aclk) begin
        if (!aresetn) arvalid <= 1'b0;
        else if (can_read) begin
            arvalid <= d_read || i_req;
            arid    <= d_read ? D_ID : I_ID;
            araddr  <= d_read ? d_addr : i_addr;
            arlen   <= (d_read ? d_line : i_line) ? 8'd15 : 8'd0;
            arsize  <= d_read && !d_line ? {1'b0, d_size} : 3'd2;
        end
    end

    // Separate holding registers allow either AXI write channel to stall.
    logic sending;
    logic [3:0] remaining;
    assign d_next = sending && (!wvalid || wready);
    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            awvalid <= 1'b0;
            wvalid  <= 1'b0;
            sending <= 1'b0;
        end else begin
            if (awready) awvalid <= 1'b0;
            if (wready)  wvalid  <= 1'b0;
            if (d_accept && d_write) begin
                awvalid   <= 1'b1;
                awaddr    <= d_addr;
                awlen     <= d_line ? 8'd15 : 8'd0;
                awsize    <= d_line ? 3'd2 : {1'b0, d_size};
                remaining <= d_line ? 4'd15 : 4'd0;
                sending   <= 1'b1;
            end
            if (d_next) begin
                wvalid    <= 1'b1;
                wdata     <= d_wdata;
                wstrb     <= d_strb;
                wlast     <= remaining == 0;
                remaining <= remaining - 1'b1;
                sending   <= remaining != 0;
            end
        end
    end

    // The return ports are always sinks, including for a discarded I-fill.
    // R and B can complete together when they belong to different caches.
    assign rready = 1'b1;
    assign bready = 1'b1;
    always_ff @(posedge aclk) begin
        i_data <= rdata;
        d_data <= rdata;
        i_valid <= aresetn && rvalid && rid == I_ID;
        i_last  <= aresetn && rvalid && rid == I_ID && rlast;
        d_valid <= aresetn && (bvalid || (rvalid && rid == D_ID));
        d_last  <= aresetn && (bvalid || (rvalid && rid == D_ID && rlast));
    end
endmodule
