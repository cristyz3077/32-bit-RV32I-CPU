module cached_cpu_top
    import cache_pkg::*;
#(
    parameter int SCOREBOARD_ENTRIES = 16,
    parameter int L1D_MSHR_COUNT = L1_D_MSHRS,
    parameter int L2_MSHR_COUNT = L2_MSHRS,
    parameter int AXI_OUTSTANDING = L2_MSHR_COUNT,
    parameter logic [31:0] RESET_PC = 32'h00000000
)
(
    input logic clk,
    input logic reset_n,
    input logic prefetch_enable,

    // Retirement information
    output logic retire_valid,
    output logic [31:0] retire_pc,
    output logic [4:0] retire_rd,
    output logic retire_reg_write,
    output logic [31:0] retire_data,

    // Fault reporting
    output logic fault_valid,
    output logic [31:0] fault_pc,

    // AXI read address channel
    output logic axi_arvalid,
    input logic axi_arready,
    output logic [REQ_ID_WIDTH-1:0] axi_arid,
    output logic [ADDR_WIDTH-1:0] axi_araddr,
    output logic [7:0] axi_arlen,
    output logic [2:0] axi_arsize,
    output logic [1:0] axi_arburst,
    output logic axi_arlock,
    output logic [3:0] axi_arcache,
    output logic [2:0] axi_arprot,
    output logic [3:0] axi_arqos,

    // AXI read data channel
    input logic axi_rvalid,
    output logic axi_rready,
    input logic [REQ_ID_WIDTH-1:0] axi_rid,
    input logic [63:0] axi_rdata,
    input logic [1:0] axi_rresp,
    input logic axi_rlast,

    // AXI write address channel
    output logic axi_awvalid,
    input logic axi_awready,
    output logic [REQ_ID_WIDTH-1:0] axi_awid,
    output logic [ADDR_WIDTH-1:0] axi_awaddr,
    output logic [7:0] axi_awlen,
    output logic [2:0] axi_awsize,
    output logic [1:0] axi_awburst,
    output logic axi_awlock,
    output logic [3:0] axi_awcache,
    output logic [2:0] axi_awprot,
    output logic [3:0] axi_awqos,

    // AXI write data channel
    output logic axi_wvalid,
    input logic axi_wready,
    output logic [63:0] axi_wdata,
    output logic [7:0] axi_wstrb,
    output logic axi_wlast,

    // AXI write response channel
    input logic axi_bvalid,
    output logic axi_bready,
    input logic [REQ_ID_WIDTH-1:0] axi_bid,
    input logic [1:0] axi_bresp
);

logic reset;

assign reset = !reset_n; // Convert active-low reset to active-high

// CPU to instruction cache
logic cpu_i_req_valid;
logic cpu_i_req_ready;
cache_req_t cpu_i_req;

logic cpu_i_resp_valid;
logic cpu_i_resp_ready;
cache_resp_t cpu_i_resp;

// CPU to data cache
logic cpu_d_req_valid;
logic cpu_d_req_ready;
cache_req_t cpu_d_req;

logic cpu_d_resp_valid;
logic cpu_d_resp_ready;
cache_resp_t cpu_d_resp;

cached_pipeline_cpu #(
    .SCOREBOARD_ENTRIES(SCOREBOARD_ENTRIES),
    .RESET_PC(RESET_PC)
) cpu (
    .clk(clk),
    .reset_n(reset_n),

    // Instruction cache interface
    .cpu_i_req_valid(cpu_i_req_valid),
    .cpu_i_req_ready(cpu_i_req_ready),
    .cpu_i_req(cpu_i_req),

    .cpu_i_resp_valid(cpu_i_resp_valid),
    .cpu_i_resp_ready(cpu_i_resp_ready),
    .cpu_i_resp(cpu_i_resp),

    // Data cache interface
    .cpu_d_req_valid(cpu_d_req_valid),
    .cpu_d_req_ready(cpu_d_req_ready),
    .cpu_d_req(cpu_d_req),

    .cpu_d_resp_valid(cpu_d_resp_valid),
    .cpu_d_resp_ready(cpu_d_resp_ready),
    .cpu_d_resp(cpu_d_resp),

    // Retirement information
    .retire_valid(retire_valid),
    .retire_pc(retire_pc),
    .retire_rd(retire_rd),
    .retire_reg_write(retire_reg_write),
    .retire_data(retire_data),

    // Fault reporting
    .fault_valid(fault_valid),
    .fault_pc(fault_pc)
);

memory_subsystem #(
    .L1D_MSHR_COUNT(L1D_MSHR_COUNT),
    .L2_MSHR_COUNT(L2_MSHR_COUNT),
    .AXI_OUTSTANDING(AXI_OUTSTANDING)
) memory (
    .clk(clk),
    .reset(reset),
    .prefetch_enable(prefetch_enable),

    // Instruction cache interface
    .cpu_i_req_valid(cpu_i_req_valid),
    .cpu_i_req_ready(cpu_i_req_ready),
    .cpu_i_req(cpu_i_req),

    .cpu_i_resp_valid(cpu_i_resp_valid),
    .cpu_i_resp_ready(cpu_i_resp_ready),
    .cpu_i_resp(cpu_i_resp),

    // Data cache interface
    .cpu_d_req_valid(cpu_d_req_valid),
    .cpu_d_req_ready(cpu_d_req_ready),
    .cpu_d_req(cpu_d_req),

    .cpu_d_resp_valid(cpu_d_resp_valid),
    .cpu_d_resp_ready(cpu_d_resp_ready),
    .cpu_d_resp(cpu_d_resp),

    // AXI read address
    .axi_arvalid(axi_arvalid),
    .axi_arready(axi_arready),
    .axi_arid(axi_arid),
    .axi_araddr(axi_araddr),
    .axi_arlen(axi_arlen),
    .axi_arsize(axi_arsize),
    .axi_arburst(axi_arburst),
    .axi_arlock(axi_arlock),
    .axi_arcache(axi_arcache),
    .axi_arprot(axi_arprot),
    .axi_arqos(axi_arqos),

    // AXI read data
    .axi_rvalid(axi_rvalid),
    .axi_rready(axi_rready),
    .axi_rid(axi_rid),
    .axi_rdata(axi_rdata),
    .axi_rresp(axi_rresp),
    .axi_rlast(axi_rlast),

    // AXI write address
    .axi_awvalid(axi_awvalid),
    .axi_awready(axi_awready),
    .axi_awid(axi_awid),
    .axi_awaddr(axi_awaddr),
    .axi_awlen(axi_awlen),
    .axi_awsize(axi_awsize),
    .axi_awburst(axi_awburst),
    .axi_awlock(axi_awlock),
    .axi_awcache(axi_awcache),
    .axi_awprot(axi_awprot),
    .axi_awqos(axi_awqos),

    // AXI write data
    .axi_wvalid(axi_wvalid),
    .axi_wready(axi_wready),
    .axi_wdata(axi_wdata),
    .axi_wstrb(axi_wstrb),
    .axi_wlast(axi_wlast),

    // AXI write response
    .axi_bvalid(axi_bvalid),
    .axi_bready(axi_bready),
    .axi_bid(axi_bid),
    .axi_bresp(axi_bresp)
);

endmodule