// VIO uses the physical reset pins. JTAG is held in reset in the SRAM simulation.
module vio_0(
    input clk, input [15:0] probe_in0, input [31:0] probe_in1,
    input [1:0] probe_in2, probe_in3,
    output probe_out0, output [7:0] probe_out1, output [1:0] probe_out2
);
    assign probe_out0 = 1;
    assign probe_out1 = '1;
    assign probe_out2 = '1;
endmodule

module jtag_axi_wrap(
    input aclk, aresetn, m_axi_arready, m_axi_awready, m_axi_wready,
    input [3:0] m_axi_rid, m_axi_bid, input [31:0] m_axi_rdata,
    input [1:0] m_axi_rresp, m_axi_bresp,
    input m_axi_rlast, m_axi_rvalid, m_axi_bvalid,
    output [3:0] m_axi_awid, m_axi_arid, m_axi_awcache, m_axi_arcache, m_axi_wstrb,
    output [31:0] m_axi_awaddr, m_axi_araddr, m_axi_wdata,
    output [7:0] m_axi_awlen, m_axi_arlen,
    output [2:0] m_axi_awsize, m_axi_arsize, m_axi_awprot, m_axi_arprot,
    output [1:0] m_axi_awburst, m_axi_arburst,
    output m_axi_awlock, m_axi_arlock, m_axi_awvalid, m_axi_arvalid,
    output m_axi_wlast, m_axi_wvalid, m_axi_rready, m_axi_bready, core_rst_n
);
    assign {m_axi_awid, m_axi_awaddr, m_axi_awlen, m_axi_awsize, m_axi_awburst,
            m_axi_awlock, m_axi_awcache, m_axi_awprot, m_axi_awvalid} = '0;
    assign {m_axi_arid, m_axi_araddr, m_axi_arlen, m_axi_arsize, m_axi_arburst,
            m_axi_arlock, m_axi_arcache, m_axi_arprot, m_axi_arvalid} = '0;
    assign {m_axi_wdata, m_axi_wstrb, m_axi_wlast, m_axi_wvalid,
            m_axi_rready, m_axi_bready, core_rst_n} = '0;
endmodule

// Functional two-state model for the Xilinx FIFO primitive used by the crossbar.
// The UNISIM model uses procedural assign/deassign, unsupported by Verilator.
module SRLC32E(input CLK, CE, D, input [4:0] A, output Q, Q31);
    logic [31:0] data = '0;
    always @(posedge CLK) if (CE) data <= {data[30:0], D};
    assign Q = data[A];
    assign Q31 = data[31];
endmodule
