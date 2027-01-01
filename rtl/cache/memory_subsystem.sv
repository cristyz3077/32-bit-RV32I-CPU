module memory_subsystem
    import cache_pkg::*;
#(
    parameter int L1D_MSHR_COUNT = L1_D_MSHRS,
    parameter int L2_MSHR_COUNT = L2_MSHRS,
    parameter int AXI_OUTSTANDING = L2_MSHR_COUNT
)
(
    input logic clk,
    input logic reset,
    input logic prefetch_enable,

    // CPU instruction interface
    input logic cpu_i_req_valid,
    output logic cpu_i_req_ready,
    input cache_req_t cpu_i_req,

    output logic cpu_i_resp_valid,
    input logic cpu_i_resp_ready,
    output cache_resp_t cpu_i_resp,

    // CPU data interface
    input logic cpu_d_req_valid,
    output logic cpu_d_req_ready,
    input cache_req_t cpu_d_req,

    output logic cpu_d_resp_valid,
    input logic cpu_d_resp_ready,
    output cache_resp_t cpu_d_resp,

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

// L1 instruction cache to arbiter
logic ic_req_valid;
logic ic_req_ready;
line_req_t ic_req;

logic ic_resp_valid;
logic ic_resp_ready;
line_resp_t ic_resp;

// L1 data cache to arbiter
logic dc_req_valid;
logic dc_req_ready;
line_req_t dc_req;

logic dc_resp_valid;
logic dc_resp_ready;
line_resp_t dc_resp;

// Arbiter to L2
logic l2_req_valid;
logic l2_req_ready;
line_req_t l2_req;

logic l2_resp_valid;
logic l2_resp_ready;
line_resp_t l2_resp;

// L2 to AXI master
logic mem_req_valid;
logic mem_req_ready;
logic [REQ_ID_WIDTH-1:0] mem_req_id;
logic [ADDR_WIDTH-1:0] mem_req_addr;
logic mem_req_write;
logic [LINE_BITS-1:0] mem_req_data;

logic mem_resp_valid;
logic mem_resp_ready;
logic [REQ_ID_WIDTH-1:0] mem_resp_id;
logic [LINE_BITS-1:0] mem_resp_data;
logic mem_resp_error;

// Instruction cache
l1_icache icache (
    .clk(clk),
    .reset(reset),

    .cpu_req_valid(cpu_i_req_valid),
    .cpu_req_ready(cpu_i_req_ready),
    .cpu_req(cpu_i_req),

    .cpu_resp_valid(cpu_i_resp_valid),
    .cpu_resp_ready(cpu_i_resp_ready),
    .cpu_resp(cpu_i_resp),

    .l2_req_valid(ic_req_valid),
    .l2_req_ready(ic_req_ready),
    .l2_req(ic_req),

    .l2_resp_valid(ic_resp_valid),
    .l2_resp_ready(ic_resp_ready),
    .l2_resp(ic_resp)
);

// Data cache
l1_dcache #(
    .MSHR_COUNT(L1D_MSHR_COUNT)
) dcache (
    .clk(clk),
    .reset(reset),

    .cpu_req_valid(cpu_d_req_valid),
    .cpu_req_ready(cpu_d_req_ready),
    .cpu_req(cpu_d_req),

    .cpu_resp_valid(cpu_d_resp_valid),
    .cpu_resp_ready(cpu_d_resp_ready),
    .cpu_resp(cpu_d_resp),

    .l2_req_valid(dc_req_valid),
    .l2_req_ready(dc_req_ready),
    .l2_req(dc_req),

    .l2_resp_valid(dc_resp_valid),
    .l2_resp_ready(dc_resp_ready),
    .l2_resp(dc_resp)
);

cache_arbiter arbiter (
    .clk(clk),
    .reset(reset),

    .ic_req_valid(ic_req_valid),
    .ic_req_ready(ic_req_ready),
    .ic_req(ic_req),

    .ic_resp_valid(ic_resp_valid),
    .ic_resp_ready(ic_resp_ready),
    .ic_resp(ic_resp),

    .dc_req_valid(dc_req_valid),
    .dc_req_ready(dc_req_ready),
    .dc_req(dc_req),

    .dc_resp_valid(dc_resp_valid),
    .dc_resp_ready(dc_resp_ready),
    .dc_resp(dc_resp),

    .l2_req_valid(l2_req_valid),
    .l2_req_ready(l2_req_ready),
    .l2_req(l2_req),

    .l2_resp_valid(l2_resp_valid),
    .l2_resp_ready(l2_resp_ready),
    .l2_resp(l2_resp)
);

l2_cache #(
    .MSHR_COUNT(L2_MSHR_COUNT)
) l2 (
    .clk(clk),
    .reset(reset),
    .prefetch_enable(prefetch_enable),

    .l1_req_valid(l2_req_valid),
    .l1_req_ready(l2_req_ready),
    .l1_req(l2_req),

    .l1_resp_valid(l2_resp_valid),
    .l1_resp_ready(l2_resp_ready),
    .l1_resp(l2_resp),

    .mem_req_valid(mem_req_valid),
    .mem_req_ready(mem_req_ready),
    .mem_req_id(mem_req_id),
    .mem_req_addr(mem_req_addr),
    .mem_req_write(mem_req_write),
    .mem_req_data(mem_req_data),

    .mem_resp_valid(mem_resp_valid),
    .mem_resp_ready(mem_resp_ready),
    .mem_resp_id(mem_resp_id),
    .mem_resp_data(mem_resp_data),
    .mem_resp_error(mem_resp_error)
);

axi4_master #(
    .MAX_OUTSTANDING(AXI_OUTSTANDING)
) axi_master (
    .clk(clk),
    .reset(reset),

    .mem_req_valid(mem_req_valid),
    .mem_req_ready(mem_req_ready),
    .mem_req_id(mem_req_id),
    .mem_req_addr(mem_req_addr),
    .mem_req_write(mem_req_write),
    .mem_req_data(mem_req_data),

    .mem_resp_valid(mem_resp_valid),
    .mem_resp_ready(mem_resp_ready),
    .mem_resp_id(mem_resp_id),
    .mem_resp_data(mem_resp_data),
    .mem_resp_error(mem_resp_error),

    // Read address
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

    // Read data
    .axi_rvalid(axi_rvalid),
    .axi_rready(axi_rready),
    .axi_rid(axi_rid),
    .axi_rdata(axi_rdata),
    .axi_rresp(axi_rresp),
    .axi_rlast(axi_rlast),

    // Write address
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

    // Write data
    .axi_wvalid(axi_wvalid),
    .axi_wready(axi_wready),
    .axi_wdata(axi_wdata),
    .axi_wstrb(axi_wstrb),
    .axi_wlast(axi_wlast),

    // Write response
    .axi_bvalid(axi_bvalid),
    .axi_bready(axi_bready),
    .axi_bid(axi_bid),
    .axi_bresp(axi_bresp)
);

endmodule