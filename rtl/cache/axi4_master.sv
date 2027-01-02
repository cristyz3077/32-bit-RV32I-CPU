module axi4_master
    import cache_pkg::*;
#(
    parameter int MAX_OUTSTANDING = L2_MSHRS
)
(
    input logic clk,
    input logic reset,

    // L2 memory request
    input logic mem_req_valid,
    output logic mem_req_ready,
    input logic [REQ_ID_WIDTH-1:0] mem_req_id,
    input logic [ADDR_WIDTH-1:0] mem_req_addr,
    input logic mem_req_write, // 1 = write, 0 = read
    input logic [LINE_BITS-1:0] mem_req_data,

    // L2 memory response
    output logic mem_resp_valid,
    input logic mem_resp_ready,
    output logic [REQ_ID_WIDTH-1:0] mem_resp_id,
    output logic [LINE_BITS-1:0] mem_resp_data,
    output logic mem_resp_error,

    // AXI read address channel (AR)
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

    // AXI read data channel (R)
    input logic axi_rvalid,
    output logic axi_rready,
    input logic [REQ_ID_WIDTH-1:0] axi_rid,
    input logic [63:0] axi_rdata,
    input logic [1:0] axi_rresp,
    input logic axi_rlast,

    // AXI write address channel (AW)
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

    // AXI write data channel (W)
    output logic axi_wvalid,
    input logic axi_wready,
    output logic [63:0] axi_wdata,
    output logic [7:0] axi_wstrb,
    output logic axi_wlast,

    // AXI write response channel (B)
    input logic axi_bvalid,
    output logic axi_bready,
    input logic [REQ_ID_WIDTH-1:0] axi_bid,
    input logic [1:0] axi_bresp
);

localparam int AXI_DATA_WIDTH = 64; // 64-bit data bus
localparam int AXI_BEAT_BYTES = AXI_DATA_WIDTH / 8; // 8 bytes
localparam int AXI_BEATS = LINE_BYTES / AXI_BEAT_BYTES; // 4 beats

// Every active transaction needs a unique L2 ID
if (MAX_OUTSTANDING < 1 || MAX_OUTSTANDING > (1 << REQ_ID_WIDTH)) begin : invalid_table_size
    $error("MAX_OUTSTANDING must be positive and fit the request ID space");
end

// One aligned cache line per four-beat burst
if (ADDR_WIDTH != 32 || LINE_BYTES != 32 || LINE_BITS != 4 * AXI_DATA_WIDTH ||
    OFFSET_BITS != 5 || AXI_BEATS != 4) begin : invalid_geometry
    $error("AXI master requires 32-bit addresses and 32-byte cache lines");
end

// Read burst configuration
assign axi_arlen = 8'(AXI_BEATS - 1); // Four transfers: length = beats - 1
assign axi_arsize = 3'($clog2(AXI_BEAT_BYTES)); // 2^3 = 8 bytes per beat
assign axi_arburst = 2'b01; // Incrementing addresses
assign axi_arlock = 1'b0; // Normal access
assign axi_arcache = 4'b0011;
assign axi_arprot = 3'b000;
assign axi_arqos = 4'b0000;

// Write burst configuration
assign axi_awlen = 8'(AXI_BEATS - 1);
assign axi_awsize = 3'($clog2(AXI_BEAT_BYTES));
assign axi_awburst = 2'b01;
assign axi_awlock = 1'b0;
assign axi_awcache = 4'b0011;
assign axi_awprot = 3'b000;
assign axi_awqos = 4'b0000;

assign axi_wstrb = 8'b11111111; // Write all eight bytes

localparam int SLOT_BITS =
    (MAX_OUTSTANDING > 1) ? $clog2(MAX_OUTSTANDING) : 1;

localparam int BEAT_INDEX_BITS = $clog2(AXI_BEATS);

// Information stored for each outstanding AXI transaction
typedef struct packed {
    logic valid; // Transaction slot is occupied
    logic write; // Read or write transaction
    logic [REQ_ID_WIDTH-1:0] id; // Original L2 transaction ID

    logic address_sent; // AR or AW handshake completed
    logic write_done; // All write beats transferred
    logic complete; // Transaction completed
    logic error; // AXI response error

    logic [BEAT_INDEX_BITS:0] beat_count; // Number of read beats received
    logic [LINE_BITS-1:0] read_data; // Assembled cache line
} axi_transaction_t;

axi_transaction_t transactions [0:MAX_OUTSTANDING-1];

logic free_slot_found;
logic [SLOT_BITS-1:0] free_slot;
logic duplicate_id; // Transaction ID already in use

always_comb begin
    free_slot_found = 1'b0;
    free_slot = '0;
    duplicate_id = 1'b0;

    for (int i = 0; i < MAX_OUTSTANDING; i++) begin

        // Find unused transaction entry
        if (!transactions[i].valid && !free_slot_found) begin
            free_slot_found = 1'b1;
            free_slot = SLOT_BITS'(i);
        end

        // Prevent reuse of active transaction ID
        if (transactions[i].valid &&
            transactions[i].id == mem_req_id) begin

            duplicate_id = 1'b1;
        end
    end
end

logic [SLOT_BITS-1:0] read_slot; // Transaction owning AR channel
logic [SLOT_BITS-1:0] write_slot; // Transaction owning AW and W channels

logic [LINE_BITS-1:0] write_line; // Complete cache line to write
logic [BEAT_INDEX_BITS-1:0] write_beat; // Current write beat

// Select one 64-bit section of the cache line
assign axi_wdata =
    write_line[write_beat * AXI_DATA_WIDTH +: AXI_DATA_WIDTH];

// Mark the final beat
assign axi_wlast =
    axi_wvalid && write_beat == BEAT_INDEX_BITS'(AXI_BEATS - 1);

logic aligned_request;
logic mem_req_fire;

assign aligned_request =
    mem_req_addr[OFFSET_BITS-1:0] == '0;

// Accept if a transaction slot and the required channel are available
assign mem_req_ready =
    !reset &&
    free_slot_found &&
    !duplicate_id &&
    (!aligned_request ||
     (mem_req_write ?
        (!axi_awvalid && !axi_wvalid) :
        !axi_arvalid));

assign mem_req_fire = mem_req_valid && mem_req_ready;

logic ar_fire;
logic aw_fire;
logic w_fire;
logic r_fire;
logic b_fire;

assign ar_fire = axi_arvalid && axi_arready;
assign aw_fire = axi_awvalid && axi_awready;
assign w_fire = axi_wvalid && axi_wready;
assign r_fire = axi_rvalid && axi_rready;
assign b_fire = axi_bvalid && axi_bready;

// Each transaction has its own response storage
assign axi_rready = !reset;
assign axi_bready = !reset;

logic read_match_found;
logic [SLOT_BITS-1:0] read_match;

logic write_match_found;
logic [SLOT_BITS-1:0] write_match;

always_comb begin
    read_match_found = 1'b0;
    read_match = '0;

    write_match_found = 1'b0;
    write_match = '0;

    for (int i = 0; i < MAX_OUTSTANDING; i++) begin

        // Match incoming read beat
        if (transactions[i].valid &&
            !transactions[i].write &&
            transactions[i].address_sent &&
            !transactions[i].complete &&
            transactions[i].id == axi_rid) begin

            read_match_found = 1'b1;
            read_match = SLOT_BITS'(i);
        end

        // Match incoming write acknowledgment
        if (transactions[i].valid &&
            transactions[i].write &&
            transactions[i].address_sent &&
            transactions[i].write_done &&
            !transactions[i].complete &&
            transactions[i].id == axi_bid) begin

            write_match_found = 1'b1;
            write_match = SLOT_BITS'(i);
        end
    end
end

axi_transaction_t new_transaction;

always_comb begin
    new_transaction = '0;

    new_transaction.valid = 1'b1;
    new_transaction.id = mem_req_id;
    new_transaction.write = mem_req_write;

    // Reject misaligned addresses without accessing AXI
    if (!aligned_request) begin
        new_transaction.complete = 1'b1;
        new_transaction.error = 1'b1;
    end
end

logic complete_found;
logic [SLOT_BITS-1:0] complete_slot;
logic [SLOT_BITS-1:0] response_slot;
logic [SLOT_BITS-1:0] response_arb_start;

logic mem_resp_fire;

assign mem_resp_fire = mem_resp_valid && mem_resp_ready;

always_comb begin
    complete_found = 1'b0;
    complete_slot = '0;

    for (int i = 0; i < MAX_OUTSTANDING; i++) begin
        int idx;

        idx = int'(response_arb_start) + i;

        if (idx >= MAX_OUTSTANDING) begin
            idx = idx - MAX_OUTSTANDING;
        end

        // Skip transaction already occupying response register
        if (!complete_found &&
            transactions[idx].valid &&
            transactions[idx].complete &&
            !(mem_resp_valid && SLOT_BITS'(idx) == response_slot)) begin

            complete_found = 1'b1;
            complete_slot = SLOT_BITS'(idx);
        end
    end
end

always_ff @(posedge clk) begin
    if (reset) begin

        // Reset AXI request channels
        axi_arvalid <= 1'b0;
        axi_arid <= '0;
        axi_araddr <= '0;

        axi_awvalid <= 1'b0;
        axi_awid <= '0;
        axi_awaddr <= '0;

        axi_wvalid <= 1'b0;

        read_slot <= '0;
        write_slot <= '0;
        write_line <= '0;
        write_beat <= '0;

        // Reset L2 response
        mem_resp_valid <= 1'b0;
        mem_resp_id <= '0;
        mem_resp_data <= '0;
        mem_resp_error <= 1'b0;

        response_slot <= '0;
        response_arb_start <= '0;

        // Clear transaction table
        for (int i = 0; i < MAX_OUTSTANDING; i++) begin
            transactions[i] <= '0;
        end
    end
    else begin

        // Accept new L2 memory request
        if (mem_req_fire) begin
            transactions[free_slot] <= new_transaction;

            if (aligned_request) begin

                if (mem_req_write) begin

                    // Launch write address channel
                    axi_awvalid <= 1'b1;
                    axi_awid <= mem_req_id;
                    axi_awaddr <= mem_req_addr;

                    // Launch write data independently
                    axi_wvalid <= 1'b1;
                    write_line <= mem_req_data;
                    write_beat <= '0;
                    write_slot <= free_slot;
                end
                else begin

                    // Launch read address channel
                    axi_arvalid <= 1'b1;
                    axi_arid <= mem_req_id;
                    axi_araddr <= mem_req_addr;
                    read_slot <= free_slot;
                end
            end
        end

        // Read address accepted
        if (ar_fire) begin
            axi_arvalid <= 1'b0;
            transactions[read_slot].address_sent <= 1'b1;
        end

        // Write address accepted
        if (aw_fire) begin
            axi_awvalid <= 1'b0;
            transactions[write_slot].address_sent <= 1'b1;
        end

        // Write data beat accepted
        if (w_fire) begin
            if (axi_wlast) begin
                axi_wvalid <= 1'b0;
                transactions[write_slot].write_done <= 1'b1;
            end
            else begin
                write_beat <= write_beat + 1'b1;
            end
        end

        // Receive one AXI read beat
        if (r_fire && read_match_found) begin

            // Store up to four beats
            if (transactions[read_match].beat_count <
                (BEAT_INDEX_BITS + 1)'(AXI_BEATS)) begin

                transactions[read_match].read_data[
                    transactions[read_match].beat_count *
                    AXI_DATA_WIDTH +: AXI_DATA_WIDTH
                ] <= axi_rdata;

                transactions[read_match].beat_count <=
                    transactions[read_match].beat_count + 1'b1;
            end

            // Detect memory errors and incorrect burst length
            if (axi_rresp != 2'b00 ||
                axi_rlast !=
                (transactions[read_match].beat_count ==
                 (BEAT_INDEX_BITS + 1)'(AXI_BEATS - 1))) begin

                transactions[read_match].error <= 1'b1;
            end

            // Final read beat received
            if (axi_rlast) begin
                transactions[read_match].complete <= 1'b1;
            end
        end

        // Receive write acknowledgment
        if (b_fire && write_match_found) begin
            transactions[write_match].complete <= 1'b1;
            transactions[write_match].error <= axi_bresp != 2'b00;
        end

        // L2 accepted completed response
        if (mem_resp_fire) begin
            mem_resp_valid <= 1'b0;
            transactions[response_slot] <= '0; // Release transaction
        end

        // Prepare next completed response
        if ((!mem_resp_valid || mem_resp_ready) &&
            complete_found) begin

            mem_resp_valid <= 1'b1;
            mem_resp_id <= transactions[complete_slot].id;
            mem_resp_data <= transactions[complete_slot].read_data;
            mem_resp_error <= transactions[complete_slot].error;

            response_slot <= complete_slot;

            // Advance round-robin priority
            if (complete_slot == SLOT_BITS'(MAX_OUTSTANDING - 1)) begin
                response_arb_start <= '0;
            end
            else begin
                response_arb_start <= complete_slot + 1'b1;
            end
        end
    end
end

endmodule
