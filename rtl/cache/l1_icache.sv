module l1_icache
    import cache_pkg::*;
(
    input logic clk,
    input logic reset,
    // CPU interface
    input logic cpu_req_valid, //CPU request 
    output logic cpu_req_ready, //I-Ccache is ready
    input cache_req_t cpu_req, //all the reqeust infos

    output logic cpu_resp_valid, //I-Cache instruction for CPU
    input logic cpu_resp_ready, //CPU is ready to receive it 
    output cache_resp_t cpu_resp, // all the instruction infos

    // L2 interface
    output logic l2_req_valid,
    input logic l2_req_ready,
    output line_req_t l2_req,

    input logic l2_resp_valid,
    output logic l2_resp_ready,
    input line_resp_t l2_resp
);
// Cache storage
logic [LINE_BITS-1:0] data_array [0:L1_SETS-1][0:L1_WAYS-1]; //Stores the 256-bit data bloack for each way in each set
logic [L1_TAG_BITS-1:0] tag_array [0:L1_SETS-1][0:L1_WAYS-1]; //Stores the 21-bit tag of each cache block
logic valid_array [0:L1_SETS-1][0:L1_WAYS-1]; //valid bit
logic lru_array [0:L1_SETS-1]; //LRU

logic [L1_INDEX_BITS-1:0] req_index; // Set index of incoming CPU request
assign req_index = cpu_req.address[10:5]; // Extract index from incoming address

// Save the accepted CPU request
cache_req_t saved_req; // Holds the CPU request while the cache processes it

logic [L1_TAG_BITS-1:0] saved_tag; // Tag of the saved request
logic [L1_INDEX_BITS-1:0] saved_index; // Set of the saved request
logic [OFFSET_BITS-1:0] saved_offset; // Byte offset of the saved request

assign saved_tag = saved_req.address[31:11]; // Extract tag
assign saved_index = saved_req.address[10:5]; // Extract index
assign saved_offset = saved_req.address[4:0]; // Extract offset

// Cache lookup
logic [L1_WAYS-1:0] way_hit; // Indicates which way contains the requested block
logic cache_hit; // 1 if either way hits
logic [L1_WAY_BITS-1:0] hit_way; // Way containing the requested block
logic [L1_WAY_BITS-1:0] victim_way; // Way selected for replacement

logic [LINE_BITS-1:0] lookup_data [0:L1_WAYS-1]; // Data read from each way
logic [L1_TAG_BITS-1:0] lookup_tag [0:L1_WAYS-1]; // Tag read from each way
logic lookup_valid [0:L1_WAYS-1]; // Valid bit read from each way

// Demand fetch states
typedef enum logic [2:0] {
    IDLE, // Wait for CPU request
    LOOKUP, // Check cache
    REFILL_REQ, // Request missing block
    WAIT_REFILL, // Wait for L2 response
    WAIT_PREFETCH, // Wait for matching in-flight prefetch
    RESPOND // Return instruction
} icache_state_t;

// Prefetch states
typedef enum logic [1:0] {
    PF_IDLE, // No active prefetch
    PF_PENDING, // Next block is scheduled
    PF_SEND, // Request queued for L2
    PF_WAIT // Waiting for prefetched data
} prefetch_state_t;

icache_state_t state;
prefetch_state_t pf_state;

// Independent L2 transaction IDs
localparam logic [REQ_ID_WIDTH-1:0] DEMAND_ID = 0;
localparam logic [REQ_ID_WIDTH-1:0] PREFETCH_ID = 1;

// Prefetch storage
logic [ADDR_WIDTH-1:0] prefetch_addr; // Requested prefetch address
logic pf_buffer_valid; // Prefetched block is available
logic [ADDR_WIDTH-1:0] pf_buffer_addr; // Buffered block address
logic [LINE_BITS-1:0] pf_buffer_data; // Buffered 256-bit block

// L2 request register
logic tx_valid; // Pending L2 request
line_req_t tx_req; // Holds request until L2 accepts it

logic [ADDR_WIDTH-1:0] demand_block; // Aligned demand address

assign demand_block = {saved_tag, saved_index, {OFFSET_BITS{1'b0}}};

// Synchronous CPU lookup

always_ff @(posedge clk) begin
    if (!reset && cpu_req_valid && cpu_req_ready) begin
        saved_req <= cpu_req; // Save incoming CPU request

        for (int i = 0; i < L1_WAYS; i++) begin
            lookup_data[i] <= data_array[req_index][i]; // Read data
            lookup_tag[i] <= tag_array[req_index][i]; // Read tag
            lookup_valid[i] <= valid_array[req_index][i]; // Read valid bit
        end
    end
end

//Hit and miss detection
always_comb begin
    way_hit = '0; // Assume neither way hits
    hit_way = '0; 

    for (int i = 0; i < L1_WAYS; i++) begin
        if (lookup_valid[i] && lookup_tag[i] == saved_tag) begin
            way_hit[i] = 1'b1; // Valid block with matching tag
            hit_way = L1_WAY_BITS'(i); // Save the matching way
        end
    end

    cache_hit = |way_hit; // Hit if at least one way matches
end
// LRU victim 
always_comb begin
    victim_way = lru_array[saved_index]; // LRU
    if (!lookup_valid[0]) begin
        victim_way = 0;
    end
    else if (!lookup_valid[1]) begin
        victim_way = 1;
    end
end

assign cpu_req_ready = !reset && state == IDLE; // Independent of prefetch state
assign cpu_resp_valid = !reset && state == RESPOND;

assign l2_req_valid = !reset && tx_valid;
assign l2_req = tx_req;

// Accept responses belonging to active transactions
assign l2_resp_ready = !reset &&
    l2_resp.source == SOURCE_ICACHE &&
    ((l2_resp.id == DEMAND_ID && state == WAIT_REFILL) ||
     (l2_resp.id == PREFETCH_ID && pf_state == PF_WAIT));

function automatic logic [31:0] instruction_word(
    input logic [LINE_BITS-1:0] line,
    input logic [OFFSET_BITS-1:0] offset
);
    return line[offset[OFFSET_BITS-1:2] * 32 +: 32];
endfunction

always_ff @(posedge clk) begin
    if (reset) begin
        state <= IDLE;
        pf_state <= PF_IDLE;

        cpu_resp <= '0;
        tx_valid <= 1'b0;
        tx_req <= '0;

        prefetch_addr <= '0;
        pf_buffer_valid <= 1'b0;
        pf_buffer_addr <= '0;
        pf_buffer_data <= '0;

        for (int i = 0; i < L1_SETS; i++) begin
            lru_array[i] <= 1'b0;

            for (int j = 0; j < L1_WAYS; j++) begin
                valid_array[i][j] <= 1'b0;
            end
        end
    end
    else begin

        // L2 request arbitration
        if (tx_valid) begin
            if (l2_req_ready) begin
                tx_valid <= 1'b0; // L2 accepted request

                if (tx_req.id == DEMAND_ID) begin
                    state <= WAIT_REFILL;
                end
                else begin
                    pf_state <= PF_WAIT;
                end
            end
        end
        else if (state == REFILL_REQ) begin
            tx_valid <= 1'b1; // Demand requests have priority
            tx_req.id <= DEMAND_ID;
            tx_req.address <= demand_block;
            tx_req.write <= 1'b0;
            tx_req.write_data <= '0;
            tx_req.source <= SOURCE_ICACHE;
        end
        else if (pf_state == PF_PENDING &&
                 (state == RESPOND ||
                 (state == IDLE && !cpu_req_valid))) begin
            tx_valid <= 1'b1; // Launch speculative request
            tx_req.id <= PREFETCH_ID;
            tx_req.address <= prefetch_addr;
            tx_req.write <= 1'b0;
            tx_req.write_data <= '0;
            tx_req.source <= SOURCE_ICACHE;

            pf_buffer_valid <= 1'b0; // Discard old speculative block
            pf_state <= PF_SEND;
        end

        // Prefetch response handling
        if (l2_resp_valid && l2_resp_ready &&
            l2_resp.id == PREFETCH_ID) begin

            pf_buffer_valid <= !l2_resp.error; // Ignore failed prefetches
            pf_buffer_addr <= prefetch_addr;
            pf_buffer_data <= l2_resp.read_data;
            pf_state <= PF_IDLE;
        end

        // Demand fetch controller
        case (state)

            IDLE: begin
                if (cpu_req_valid && cpu_req_ready) begin
                    state <= LOOKUP;
                end
            end

            LOOKUP, WAIT_PREFETCH: begin
                cpu_resp.id <= saved_req.id; // Preserve CPU request ID

                if (saved_req.write ||
                    saved_req.size != SIZE_WORD ||
                    saved_offset[1:0] != 2'b00) begin

                    cpu_resp.read_data <= '0;
                    cpu_resp.error <= 1'b1;
                    state <= RESPOND;
                end
                else if (cache_hit) begin
                    cpu_resp.read_data <=
                        instruction_word(lookup_data[hit_way], saved_offset);

                    cpu_resp.error <= 1'b0;
                    lru_array[saved_index] <= ~hit_way;
                    state <= RESPOND;
                end
                else if (pf_buffer_valid &&
                         pf_buffer_addr == demand_block) begin

                    // Promote prefetched block into the cache
                    data_array[saved_index][victim_way] <= pf_buffer_data;
                    tag_array[saved_index][victim_way] <= saved_tag;
                    valid_array[saved_index][victim_way] <= 1'b1;
                    lru_array[saved_index] <= ~victim_way;

                    cpu_resp.read_data <=
                        instruction_word(pf_buffer_data, saved_offset);

                    cpu_resp.error <= 1'b0;
                    pf_buffer_valid <= 1'b0;
                    state <= RESPOND;

                    // Continue prefetching sequential blocks
                    prefetch_addr <= demand_block + LINE_BYTES;
                    pf_state <= PF_PENDING;
                end
                else if ((pf_state == PF_SEND ||
                          pf_state == PF_WAIT) &&
                         prefetch_addr == demand_block) begin

                    state <= WAIT_PREFETCH; // Avoid duplicate L2 request
                end
                else begin
                    // Cancel an unissued prefetch for the same block
                    if (pf_state == PF_PENDING &&
                        prefetch_addr == demand_block) begin
                        pf_state <= PF_IDLE;
                    end

                    state <= REFILL_REQ;
                end
            end

            REFILL_REQ: begin
                // L2 arbiter handles the request
            end

            WAIT_REFILL: begin
                if (l2_resp_valid && l2_resp_ready &&
                    l2_resp.id == DEMAND_ID) begin

                    cpu_resp.error <= l2_resp.error;

                    if (!l2_resp.error) begin
                        data_array[saved_index][victim_way] <= l2_resp.read_data;
                        tag_array[saved_index][victim_way] <= saved_tag;
                        valid_array[saved_index][victim_way] <= 1'b1;
                        lru_array[saved_index] <= ~victim_way;

                        cpu_resp.read_data <=
                            instruction_word(l2_resp.read_data, saved_offset);

                        // Keep a buffered next line across unrelated demand refills
                        if ((pf_state == PF_IDLE || pf_state == PF_PENDING) &&
                            !(pf_buffer_valid && pf_buffer_addr == demand_block + LINE_BYTES)) begin
                            prefetch_addr <= demand_block + LINE_BYTES;
                            pf_state <= PF_PENDING;
                        end
                    end
                    else begin
                        cpu_resp.read_data <= '0;
                    end

                    state <= RESPOND;
                end
            end

            RESPOND: begin
                if (cpu_resp_valid && cpu_resp_ready) begin
                    state <= IDLE;
                end
            end

            default: state <= IDLE;

        endcase
    end
end

endmodule
