module cache_arbiter
    import cache_pkg::*;
(
    input logic clk,
    input logic reset,

    // L1 instruction cache
    input logic ic_req_valid,
    output logic ic_req_ready,
    input line_req_t ic_req,

    output logic ic_resp_valid,
    input logic ic_resp_ready,
    output line_resp_t ic_resp,

    // L1 data cache
    input logic dc_req_valid,
    output logic dc_req_ready,
    input line_req_t dc_req,

    output logic dc_resp_valid,
    input logic dc_resp_ready,
    output line_resp_t dc_resp,

    // Shared L2 interface
    output logic l2_req_valid,
    input logic l2_req_ready,
    output line_req_t l2_req,

    input logic l2_resp_valid,
    output logic l2_resp_ready,
    input line_resp_t l2_resp
);

// Request holding register
line_req_t held_req;
logic held_valid;

// Round-robin arbitration
logic prefer_dcache;
logic select_dcache;
logic req_available;

line_req_t selected_req;

assign req_available = !held_valid || l2_req_ready;

always_comb begin

    // Select one requesting L1 cache
    if (ic_req_valid && dc_req_valid) begin
        select_dcache = prefer_dcache;
    end
    else begin
        select_dcache = dc_req_valid;
    end

    // Preserve request information and identify source
    if (select_dcache) begin
        selected_req = dc_req;
        selected_req.source = SOURCE_DCACHE;
    end
    else begin
        selected_req = ic_req;
        selected_req.source = SOURCE_ICACHE;
    end
end

// Selected cache can submit a request
assign ic_req_ready =
    !reset && req_available &&
    ic_req_valid && !select_dcache;

assign dc_req_ready =
    !reset && req_available &&
    dc_req_valid && select_dcache;

// Registered request to L2
assign l2_req_valid = !reset && held_valid;
assign l2_req = held_req;

always_ff @(posedge clk) begin
    if (reset) begin
        held_req <= '0;
        held_valid <= 1'b0;
        prefer_dcache <= 1'b0;
    end
    else begin

        // L2 accepted previous request
        if (l2_req_valid && l2_req_ready) begin
            held_valid <= 1'b0;
        end

        // Accept new instruction or data cache request
        if ((ic_req_valid && ic_req_ready) ||
            (dc_req_valid && dc_req_ready)) begin

            held_req <= selected_req;
            held_valid <= 1'b1;

            // Give other cache priority next time
            prefer_dcache <= !select_dcache;
        end
    end
end

// Route response back to its original L1 cache
assign ic_resp = l2_resp;
assign dc_resp = l2_resp;

always_comb begin
    ic_resp_valid = 1'b0;
    dc_resp_valid = 1'b0;
    l2_resp_ready = 1'b0;

    if (!reset && l2_resp_valid) begin
        case (l2_resp.source)

            SOURCE_ICACHE: begin
                ic_resp_valid = 1'b1;
                l2_resp_ready = ic_resp_ready;
            end

            SOURCE_DCACHE: begin
                dc_resp_valid = 1'b1;
                l2_resp_ready = dc_resp_ready;
            end

            default: begin
                l2_resp_ready = 1'b0;
            end

        endcase
    end
end

endmodule
