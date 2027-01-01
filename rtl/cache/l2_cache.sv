module l2_cache
    import cache_pkg::*;
#(
    parameter int MSHR_COUNT = L2_MSHRS // Default: 8 outstanding line misses
)
(
    input logic clk,
    input logic reset,
    input logic prefetch_enable, // Enable next-stride speculation

    // Shared L1 request port
    input logic l1_req_valid, // An L1 cache has a request
    output logic l1_req_ready, // L2 can accept the request
    input line_req_t l1_req, // Source, ID, line address, write flag, and data

    // Shared L1 response port
    output logic l1_resp_valid, // L2 has a completed response
    input logic l1_resp_ready, // Destination L1 cache can accept it
    output line_resp_t l1_resp, // Original source and ID, line data, and error

    // Memory request port
    output logic mem_req_valid, // L2 has a refill or write-back request
    input logic mem_req_ready, // Memory adapter can accept it
    output logic [REQ_ID_WIDTH-1:0] mem_req_id, // Identifies the owning L2 MSHR
    output logic [ADDR_WIDTH-1:0] mem_req_addr, // Aligned line address
    output logic mem_req_write, // 0 = read line, 1 = write back dirty line
    output logic [LINE_BITS-1:0] mem_req_data, // Victim data for a write-back

    // Memory response port
    input logic mem_resp_valid, // Memory adapter has a response
    output logic mem_resp_ready, // L2 can accept the response
    input logic [REQ_ID_WIDTH-1:0] mem_resp_id, // ID from the memory request
    input logic [LINE_BITS-1:0] mem_resp_data, // Refilled line for a read
    input logic mem_resp_error // Error on a read or write-back
);

    // Only accepted, aligned L1D reads train the predictor
    logic demand_observed;
    logic prefetch_valid;
    logic prefetch_ready;
    logic [ADDR_WIDTH-1:0] prefetch_addr;
    logic prefetch_push;
    line_req_t prefetch_req;

    assign demand_observed = !reset && l1_req_valid && l1_req_ready &&
        !l1_req.write && l1_req.source == SOURCE_DCACHE &&
        l1_req.address[OFFSET_BITS-1:0] == '0;

    stride_prefetcher prefetcher (
        .clk(clk),
        .reset(reset),
        .enable(prefetch_enable && MSHR_COUNT > 1),
        .demand_valid(demand_observed),
        .demand_addr(l1_req.address),
        .prefetch_valid(prefetch_valid),
        .prefetch_ready(prefetch_ready),
        .prefetch_addr(prefetch_addr)
    );

    always_comb begin
        prefetch_req = '0;
        prefetch_req.address = prefetch_addr;
        prefetch_req.source = SOURCE_DCACHE;
    end

    // Cache storage
    logic [LINE_BITS-1:0] data_array [0:L2_SETS-1][0:L2_WAYS-1]; // 256 bits per line
    logic [L2_TAG_BITS-1:0] tag_array [0:L2_SETS-1][0:L2_WAYS-1]; // 19-bit tag per line
    logic valid_array [0:L2_SETS-1][0:L2_WAYS-1]; // Way contains a usable line
    logic dirty_array [0:L2_SETS-1][0:L2_WAYS-1]; // Line needs write-back on eviction
    logic reserved_array [0:L2_SETS-1][0:L2_WAYS-1]; // Way belongs to an active miss

    // Replacement and miss tracking
    logic [2:0] plru_array [0:L2_SETS-1]; // Three tree-PLRU bits per four-way set
    l2_mshr_entry_t mshrs [0:MSHR_COUNT-1]; // One entry per outstanding line miss

    // Pipeline registers
    line_req_t pending_req; // Request waiting for lookup
    logic pending_valid;
    logic pending_prefetch;

    line_req_t lookup_req; // Request currently being processed
    logic lookup_valid;
    logic lookup_prefetch;
    logic lookup_fresh; // Cache information is up to date

    logic [L2_INDEX_BITS-1:0] lookup_index;
    logic [L2_TAG_BITS-1:0] lookup_tag;

    assign lookup_index = lookup_req.address[12:5];
    assign lookup_tag = lookup_req.address[31:13];

    // Information read from all four ways
    logic [LINE_BITS-1:0] lookup_data [0:L2_WAYS-1];
    logic [L2_TAG_BITS-1:0] lookup_tags [0:L2_WAYS-1];
    logic lookup_way_valid [0:L2_WAYS-1];
    logic lookup_dirty [0:L2_WAYS-1];
    logic lookup_reserved [0:L2_WAYS-1];

    logic [L2_WAYS-1:0] way_hit; // Hit status of each way
logic cache_hit; // At least one way hits
logic [L2_WAY_BITS-1:0] hit_way; // Matching way

always_comb begin
    way_hit = '0;
    hit_way = '0;

    for (int i = 0; i < L2_WAYS; i++) begin
        if (lookup_way_valid[i] &&
            !lookup_reserved[i] &&
            lookup_tags[i] == lookup_tag) begin

            way_hit[i] = 1'b1; // Valid matching block
            hit_way = L2_WAY_BITS'(i); // Save matching way
        end
    end

    cache_hit = |way_hit; // OR all four hit bits
end

// Update PLRU after accessing a cache way
function automatic logic [2:0] update_plru(
    input logic [2:0] old_plru,
    input logic [L2_WAY_BITS-1:0] way
);
    logic [2:0] updated_plru;

    updated_plru = old_plru; // Preserve unaffected bits

    updated_plru[2] = ~way[1]; // Point away from accessed half

    if (way[1] == 1'b0) begin
        updated_plru[1] = ~way[0]; // Update left subtree
    end
    else begin
        updated_plru[0] = ~way[0]; // Update right subtree
    end

    return updated_plru;
endfunction

logic victim_found; // An available replacement way exists
logic [L2_WAY_BITS-1:0] victim_way; // Selected replacement way

logic [L2_WAY_BITS-1:0] preferred_way;
logic [L2_WAY_BITS-1:0] alternate_way;
logic [L2_WAY_BITS-1:0] victim_order [0:3];

always_comb begin
    // Follow the PLRU tree
    preferred_way[1] = plru_array[lookup_index][2];

    if (preferred_way[1] == 1'b0) begin
        preferred_way[0] = plru_array[lookup_index][1];
        alternate_way = {1'b1, plru_array[lookup_index][0]};
    end
    else begin
        preferred_way[0] = plru_array[lookup_index][0];
        alternate_way = {1'b0, plru_array[lookup_index][1]};
    end

    // Replacement priority
    victim_order[0] = preferred_way; // PLRU preferred way
    victim_order[1] = preferred_way ^ 2'b01; // Same subtree
    victim_order[2] = alternate_way; // Opposite subtree
    victim_order[3] = alternate_way ^ 2'b01; // Remaining way

    victim_found = 1'b0;
    victim_way = '0;

    // Prioritize empty ways
    for (int i = 0; i < L2_WAYS; i++) begin
        if (!victim_found &&
            !lookup_way_valid[i] &&
            !lookup_reserved[i]) begin

            victim_found = 1'b1;
            victim_way = L2_WAY_BITS'(i);
        end
    end

    // Otherwise select an available PLRU victim
    for (int i = 0; i < L2_WAYS; i++) begin
        if (!victim_found &&
            !lookup_reserved[victim_order[i]]) begin

            victim_found = 1'b1;
            victim_way = victim_order[i];
        end
    end
end

localparam int MSHR_INDEX_BITS =
    (MSHR_COUNT > 1) ? $clog2(MSHR_COUNT) : 1;

// Each outstanding miss needs a unique memory ID
if (MSHR_COUNT < 1 || MSHR_COUNT > (1 << REQ_ID_WIDTH)) begin : invalid_mshr_count
    $error("MSHR_COUNT must be positive and fit the memory ID space");
end

if (L2_WAYS != 4) begin : invalid_way_count
    $error("Tree PLRU requires four ways");
end

logic [ADDR_WIDTH-1:0] lookup_block_addr;

assign lookup_block_addr =
    {lookup_req.address[31:5], 5'b00000}; // Aligned block address

logic free_mshr_found; // At least one unused MSHR
logic [MSHR_INDEX_BITS-1:0] free_mshr;

logic matching_mshr_found; // Block is already being fetched or processed
logic [MSHR_INDEX_BITS-1:0] matching_mshr;

logic victim_pending; // Requested block is undergoing write-back
logic spare_mshr_found; // Keep one entry available for demand
logic speculative_mshr_active;

always_comb begin
    int free_count;

    free_count = 0;
    speculative_mshr_active = 1'b0;
    free_mshr_found = 1'b0;
    free_mshr = '0;

    matching_mshr_found = 1'b0;
    matching_mshr = '0;

    victim_pending = 1'b0;

    for (int i = 0; i < MSHR_COUNT; i++) begin

        if (!mshrs[i].valid) begin
            free_count++;
        end
        else if (mshrs[i].request_count == 0) begin
            speculative_mshr_active = 1'b1;
        end

        // Find an unused MSHR
        if (!mshrs[i].valid && !free_mshr_found) begin
            free_mshr_found = 1'b1;
            free_mshr = MSHR_INDEX_BITS'(i);
        end

        // Check whether the block already has an MSHR
        if (mshrs[i].valid &&
            mshrs[i].block_addr == lookup_block_addr) begin

            matching_mshr_found = 1'b1;
            matching_mshr = MSHR_INDEX_BITS'(i);
        end

        // Check whether the requested block is being written back
        if (mshrs[i].valid &&
            mshrs[i].victim_dirty &&
            mshrs[i].victim_addr == lookup_block_addr &&
            (mshrs[i].state == MSHR_WRITEBACK ||
             mshrs[i].state == MSHR_WAIT_WB)) begin

            victim_pending = 1'b1;
        end
    end

    spare_mshr_found = free_count >= 2;
end

logic merge_allowed; // Existing MSHR can accept another request

always_comb begin
    merge_allowed = 1'b0;

    if (matching_mshr_found && !lookup_req.write) begin
        if (mshrs[matching_mshr].request_count <
            L2_TARGET_COUNT_BITS'(L2_MSHR_TARGETS) &&
            mshrs[matching_mshr].state != MSHR_COMPLETE &&
            mshrs[matching_mshr].state != MSHR_IDLE) begin

            // Only merge reads with another read or a prefetch
            if (mshrs[matching_mshr].request_count == 0 ||
                !mshrs[matching_mshr].requests[0].write) begin

                merge_allowed = 1'b1;
            end
        end
    end
end

logic mem_candidate_found; // MSHR has a request to send
logic mem_candidate_demand; // Demand takes priority until a grant is registered
logic [MSHR_INDEX_BITS-1:0] mem_candidate;
logic [MSHR_INDEX_BITS-1:0] mem_arb_start; // Round-robin starting point
logic [MSHR_INDEX_BITS-1:0] mem_issue_mshr; // Selected MSHR

always_comb begin
    mem_candidate_found = 1'b0;
    mem_candidate_demand = 1'b0;
    mem_candidate = '0;

    for (int i = 0; i < MSHR_COUNT; i++) begin
        int idx;

        idx = int'(mem_arb_start) + i;

        if (idx >= MSHR_COUNT) begin
            idx = idx - MSHR_COUNT; // Wrap around
        end

        if (mshrs[idx].valid &&
            (mshrs[idx].state == MSHR_WRITEBACK ||
             mshrs[idx].state == MSHR_REFILL)) begin
            if (!mem_candidate_found ||
                (!mem_candidate_demand && mshrs[idx].request_count != 0)) begin

                mem_candidate_found = 1'b1;
                mem_candidate = MSHR_INDEX_BITS'(idx);
                mem_candidate_demand = mshrs[idx].request_count != 0;
            end
        end
    end
end

logic mem_req_fire; // Memory request accepted

assign mem_req_fire = mem_req_valid && mem_req_ready;

always_ff @(posedge clk) begin
    if (reset) begin
        mem_req_valid <= 1'b0;
        mem_req_id <= '0;
        mem_req_addr <= '0;
        mem_req_write <= 1'b0;
        mem_req_data <= '0;
        mem_issue_mshr <= '0;
        mem_arb_start <= '0;
    end
    else begin

        // Previous request accepted
        if (mem_req_fire) begin
            mem_req_valid <= 1'b0;

            // Start the next search after this MSHR
            if (mem_issue_mshr == MSHR_INDEX_BITS'(MSHR_COUNT - 1)) begin
                mem_arb_start <= '0;
            end
            else begin
                mem_arb_start <= mem_issue_mshr + 1'b1;
            end
        end

        // Prepare a new memory request
        else if (!mem_req_valid && mem_candidate_found) begin
            mem_req_valid <= 1'b1;
            mem_issue_mshr <= mem_candidate;
            mem_req_id <= mshrs[mem_candidate].mem_id;

            if (mshrs[mem_candidate].state == MSHR_WRITEBACK) begin
                mem_req_write <= 1'b1; // Write dirty victim
                mem_req_addr <= mshrs[mem_candidate].victim_addr;
                mem_req_data <= mshrs[mem_candidate].victim_data;
            end
            else begin
                mem_req_write <= 1'b0; // Read missing block
                mem_req_addr <= mshrs[mem_candidate].block_addr;
                mem_req_data <= '0;
            end
        end
    end
end

logic mem_match_found; // Response belongs to an active MSHR
logic [MSHR_INDEX_BITS-1:0] mem_match_mshr;
logic mem_resp_fire; // Matching response accepted

// Wait until an outgoing transaction has been accepted
assign mem_resp_ready = !reset &&
    !(mem_req_valid && mem_resp_id == mem_req_id);

assign mem_resp_fire =
    mem_resp_valid && mem_resp_ready && mem_match_found;

always_comb begin
    mem_match_found = 1'b0;
    mem_match_mshr = '0;

    for (int i = 0; i < MSHR_COUNT; i++) begin
        if (mshrs[i].valid &&
            mshrs[i].mem_id == mem_resp_id &&
            (mshrs[i].state == MSHR_WAIT_WB ||
             mshrs[i].state == MSHR_WAIT_REFILL)) begin

            mem_match_found = 1'b1;
            mem_match_mshr = MSHR_INDEX_BITS'(i);
        end
    end
end

logic [LINE_BITS-1:0] completion_data [0:MSHR_COUNT-1];
logic completion_error [0:MSHR_COUNT-1];

logic complete_found;
logic [MSHR_INDEX_BITS-1:0] complete_mshr;
logic resp_available; // L1 response register has space

assign resp_available = !l1_resp_valid || l1_resp_ready;

always_comb begin
    complete_found = 1'b0;
    complete_mshr = '0;

    for (int i = 0; i < MSHR_COUNT; i++) begin
        if (!complete_found &&
            mshrs[i].valid &&
            mshrs[i].state == MSHR_COMPLETE &&
            mshrs[i].request_count != 0) begin

            complete_found = 1'b1;
            complete_mshr = MSHR_INDEX_BITS'(i);
        end
    end
end

typedef enum logic [2:0] {
    LOOKUP_NONE,
    LOOKUP_ERROR,
    LOOKUP_HIT,
    LOOKUP_MERGE,
    LOOKUP_WRITE_MISS,
    LOOKUP_ALLOCATE,
    LOOKUP_PREFETCH_DROP
} lookup_action_t;

lookup_action_t lookup_action;

always_comb begin
    lookup_action = LOOKUP_NONE;

    if (lookup_valid && lookup_fresh &&
        !mem_resp_fire &&
        !(complete_found && resp_available)) begin

        if (lookup_prefetch) begin
            // Speculation never waits for a resource or displaces dirty data
            if (!prefetch_enable || l1_req_valid || lookup_req.address[4:0] != 0 ||
                cache_hit || matching_mshr_found || victim_pending ||
                !victim_found || !spare_mshr_found || speculative_mshr_active ||
                (lookup_way_valid[victim_way] && lookup_dirty[victim_way])) begin
                lookup_action = LOOKUP_PREFETCH_DROP;
            end
            else begin
                lookup_action = LOOKUP_ALLOCATE;
            end
        end

        else if (lookup_req.address[4:0] != 0) begin
            if (resp_available) begin
                lookup_action = LOOKUP_ERROR;
            end
        end

        else if (victim_pending) begin
            lookup_action = LOOKUP_NONE; // Wait for write-back
        end

        else if (matching_mshr_found) begin
            if (merge_allowed) begin
                lookup_action = LOOKUP_MERGE;
            end
        end

        else if (cache_hit) begin
            if (resp_available) begin
                lookup_action = LOOKUP_HIT;
            end
        end

        else if (victim_found) begin

            // Full-line write-back does not require a memory refill
            if (lookup_req.write &&
                !(lookup_way_valid[victim_way] &&
                  lookup_dirty[victim_way])) begin

                if (resp_available) begin
                    lookup_action = LOOKUP_WRITE_MISS;
                end
            end

            else if (free_mshr_found) begin
                lookup_action = LOOKUP_ALLOCATE;
            end
        end
    end
end

logic lookup_pop; // Current lookup is finished
logic lookup_load; // Move pending request into lookup
logic lookup_retry; // Read updated cache information
logic lookup_array_write; // Current action modifies cache storage

logic [L2_INDEX_BITS-1:0] lookup_read_index;

// An arriving demand can displace speculation even during a lookup retry
assign lookup_pop = lookup_action != LOOKUP_NONE ||
    (lookup_valid && lookup_prefetch && (!prefetch_enable || l1_req_valid));

assign lookup_array_write =
    (lookup_action == LOOKUP_HIT && lookup_req.write) ||
    (lookup_action == LOOKUP_WRITE_MISS) ||
    (lookup_action == LOOKUP_ALLOCATE);

assign lookup_load = pending_valid &&
    (!pending_prefetch || (prefetch_enable && !l1_req_valid)) &&
    (!lookup_valid || lookup_pop) &&
    !mem_resp_fire &&
    !lookup_array_write;

assign lookup_retry = lookup_valid &&
    !lookup_pop &&
    !lookup_fresh &&
    !mem_resp_fire;

assign lookup_read_index = lookup_retry ?
    lookup_index : pending_req.address[12:5];

assign l1_req_ready = !reset &&
    (!pending_valid || pending_prefetch || lookup_load);

// Drain disabled predictions and use idle input slots for speculation
assign prefetch_ready = !reset &&
    (!prefetch_enable || (!l1_req_valid && (!pending_valid || lookup_load)));

assign prefetch_push = prefetch_valid && prefetch_ready && prefetch_enable;

always_ff @(posedge clk) begin
    if (reset) begin
        pending_req <= '0;
        pending_valid <= 1'b0;
        pending_prefetch <= 1'b0;
        lookup_req <= '0;
        lookup_valid <= 1'b0;
        lookup_prefetch <= 1'b0;
        lookup_fresh <= 1'b0;
    end
    else begin

        // Move pending request into the lookup stage
        if (lookup_load) begin
            pending_valid <= 1'b0;
            lookup_req <= pending_req;
            lookup_prefetch <= pending_prefetch;
        end

        // Accept another incoming L1 request
        if (l1_req_valid && l1_req_ready) begin
            pending_req <= l1_req;
            pending_valid <= 1'b1;
            pending_prefetch <= 1'b0;
        end
        else if (prefetch_push) begin
            pending_req <= prefetch_req;
            pending_valid <= 1'b1;
            pending_prefetch <= 1'b1;
        end
        else if (!prefetch_enable && pending_prefetch) begin
            pending_valid <= 1'b0;
            pending_prefetch <= 1'b0;
        end

        // Current request has been processed
        if (lookup_pop) begin
            lookup_valid <= 1'b0;
            lookup_fresh <= 1'b0;
        end

        // Memory response may have changed cache contents
        if (mem_resp_fire && lookup_valid) begin
            lookup_fresh <= 1'b0;
        end

        // Synchronously read all four ways
        if (lookup_load || lookup_retry) begin

            for (int i = 0; i < L2_WAYS; i++) begin
                lookup_data[i] <= data_array[lookup_read_index][i];
                lookup_tags[i] <= tag_array[lookup_read_index][i];
                lookup_way_valid[i] <= valid_array[lookup_read_index][i];
                lookup_dirty[i] <= dirty_array[lookup_read_index][i];
                lookup_reserved[i] <= reserved_array[lookup_read_index][i];
            end

            lookup_valid <= 1'b1;
            lookup_fresh <= 1'b1;
        end
    end
end

l2_mshr_entry_t new_mshr;

localparam int TARGET_INDEX_BITS =
    (L2_MSHR_TARGETS > 1) ? $clog2(L2_MSHR_TARGETS) : 1;

always_comb begin
    new_mshr = '0;

    new_mshr.valid = 1'b1;
    new_mshr.block_addr = lookup_block_addr;
    if (!lookup_prefetch) begin
        new_mshr.requests[0] = lookup_req; // Original L1 request
        new_mshr.request_count = 1;
    end // A prefetch starts with zero waiting requests
    new_mshr.mem_id = REQ_ID_WIDTH'(free_mshr);

    new_mshr.victim_way = victim_way;

    new_mshr.victim_addr = {
        lookup_tags[victim_way],
        lookup_index,
        5'b00000
    };

    new_mshr.victim_data = lookup_data[victim_way];

    new_mshr.victim_dirty =
        lookup_way_valid[victim_way] &&
        lookup_dirty[victim_way];

    if (new_mshr.victim_dirty) begin
        new_mshr.state = MSHR_WRITEBACK;
    end
    else begin
        new_mshr.state = MSHR_REFILL;
    end
end

always_ff @(posedge clk) begin
    if (reset) begin
        l1_resp_valid <= 1'b0;
        l1_resp <= '0;

        // Reset cache metadata
        for (int s = 0; s < L2_SETS; s++) begin
            plru_array[s] <= '0;

            for (int w = 0; w < L2_WAYS; w++) begin
                valid_array[s][w] <= 1'b0;
                dirty_array[s][w] <= 1'b0;
                reserved_array[s][w] <= 1'b0;
            end
        end

        // Clear all outstanding misses
        for (int i = 0; i < MSHR_COUNT; i++) begin
            mshrs[i] <= '0;
            completion_data[i] <= '0;
            completion_error[i] <= 1'b0;
        end
    end
    else begin

        // L1 accepted the previous response
        if (l1_resp_valid && l1_resp_ready) begin
            l1_resp_valid <= 1'b0;
        end

        // Memory accepted our request
        if (mem_req_fire) begin
            if (mshrs[mem_issue_mshr].state == MSHR_WRITEBACK) begin
                mshrs[mem_issue_mshr].state <= MSHR_WAIT_WB;
            end
            else begin
                mshrs[mem_issue_mshr].state <= MSHR_WAIT_REFILL;
            end
        end

        if (mem_resp_fire) begin
            logic [L2_INDEX_BITS-1:0] set_idx;
            logic [L2_WAY_BITS-1:0] way;

            set_idx = mshrs[mem_match_mshr].block_addr[12:5];
            way = mshrs[mem_match_mshr].victim_way;

            // Dirty victim write-back completed
            if (mshrs[mem_match_mshr].state == MSHR_WAIT_WB) begin

                if (mem_resp_error) begin

                    // Restore original dirty victim
                    valid_array[set_idx][way] <= 1'b1;
                    dirty_array[set_idx][way] <= 1'b1;
                    reserved_array[set_idx][way] <= 1'b0;

                    completion_data[mem_match_mshr] <= '0;
                    completion_error[mem_match_mshr] <= 1'b1;

                    mshrs[mem_match_mshr].state <= MSHR_COMPLETE;
                end

                // L1 write-back already contains the entire new line
                else if (mshrs[mem_match_mshr].request_count != 0 &&
                         mshrs[mem_match_mshr].requests[0].write) begin

                    data_array[set_idx][way] <=
                        mshrs[mem_match_mshr].requests[0].write_data;

                    tag_array[set_idx][way] <=
                        mshrs[mem_match_mshr].block_addr[31:13];

                    valid_array[set_idx][way] <= 1'b1;
                    dirty_array[set_idx][way] <= 1'b1;
                    reserved_array[set_idx][way] <= 1'b0;

                    plru_array[set_idx] <=
                        update_plru(plru_array[set_idx], way);

                    completion_data[mem_match_mshr] <= '0;
                    completion_error[mem_match_mshr] <= 1'b0;

                    mshrs[mem_match_mshr].state <= MSHR_COMPLETE;
                end
                else begin
                    // Victim saved, request the missing block
                    mshrs[mem_match_mshr].victim_dirty <= 1'b0;
                    mshrs[mem_match_mshr].state <= MSHR_REFILL;
                end
            end

            // Missing block returned from main memory
            else if (mshrs[mem_match_mshr].state == MSHR_WAIT_REFILL) begin

                reserved_array[set_idx][way] <= 1'b0;

                if (!mem_resp_error) begin
                    data_array[set_idx][way] <= mem_resp_data;

                    tag_array[set_idx][way] <=
                        mshrs[mem_match_mshr].block_addr[31:13];

                    valid_array[set_idx][way] <= 1'b1;
                    dirty_array[set_idx][way] <= 1'b0;

                    plru_array[set_idx] <=
                        update_plru(plru_array[set_idx], way);

                    completion_data[mem_match_mshr] <= mem_resp_data;
                end
                else begin
                    valid_array[set_idx][way] <= 1'b0;
                    dirty_array[set_idx][way] <= 1'b0;
                    completion_data[mem_match_mshr] <= '0;
                end

                completion_error[mem_match_mshr] <= mem_resp_error;
                if (mshrs[mem_match_mshr].request_count == 0) begin
                    mshrs[mem_match_mshr] <= '0; // No L1 response for a pure prefetch
                end
                else begin
                    mshrs[mem_match_mshr].state <= MSHR_COMPLETE;
                end
            end
        end

        else if (complete_found && resp_available) begin

            // Return response to the original L1 cache
            l1_resp_valid <= 1'b1;

            l1_resp.id <= mshrs[complete_mshr].requests[0].id;
            l1_resp.source <= mshrs[complete_mshr].requests[0].source;
            l1_resp.read_data <= completion_data[complete_mshr];
            l1_resp.error <= completion_error[complete_mshr];

            // Last waiting request
            if (mshrs[complete_mshr].request_count == 1) begin
                mshrs[complete_mshr] <= '0; // Release MSHR
            end
            else begin

                // Move remaining requests forward
                for (int i = 0; i < L2_MSHR_TARGETS-1; i++) begin
                    mshrs[complete_mshr].requests[i] <=
                        mshrs[complete_mshr].requests[i+1];
                end

                mshrs[complete_mshr].request_count <=
                    mshrs[complete_mshr].request_count - 1'b1;
            end
        end

        else begin
            case (lookup_action)
                LOOKUP_PREFETCH_DROP: begin
                    // Discard prediction without responding to L1
                end

                LOOKUP_ERROR: begin
                    l1_resp_valid <= 1'b1;
                    l1_resp.id <= lookup_req.id;
                    l1_resp.source <= lookup_req.source;
                    l1_resp.read_data <= '0;
                    l1_resp.error <= 1'b1;
                end

                LOOKUP_HIT: begin
                    l1_resp_valid <= 1'b1;
                    l1_resp.id <= lookup_req.id;
                    l1_resp.source <= lookup_req.source;
                    l1_resp.error <= 1'b0;

                    if (lookup_req.write) begin
                        data_array[lookup_index][hit_way] <=
                            lookup_req.write_data;

                        dirty_array[lookup_index][hit_way] <= 1'b1;
                        l1_resp.read_data <= '0;
                    end
                    else begin
                        l1_resp.read_data <= lookup_data[hit_way];
                    end

                    plru_array[lookup_index] <=
                        update_plru(plru_array[lookup_index], hit_way);
                end

                LOOKUP_MERGE: begin

                    // Add another request to the existing MSHR
                    mshrs[matching_mshr].requests[
                        TARGET_INDEX_BITS'(
                            mshrs[matching_mshr].request_count
                        )
                    ] <= lookup_req;

                    mshrs[matching_mshr].request_count <=
                        mshrs[matching_mshr].request_count + 1'b1;
                end

                LOOKUP_WRITE_MISS: begin

                    // Install complete line without accessing memory
                    data_array[lookup_index][victim_way] <=
                        lookup_req.write_data;

                    tag_array[lookup_index][victim_way] <= lookup_tag;
                    valid_array[lookup_index][victim_way] <= 1'b1;
                    dirty_array[lookup_index][victim_way] <= 1'b1;

                    plru_array[lookup_index] <=
                        update_plru(plru_array[lookup_index], victim_way);

                    l1_resp_valid <= 1'b1;
                    l1_resp.id <= lookup_req.id;
                    l1_resp.source <= lookup_req.source;
                    l1_resp.read_data <= '0;
                    l1_resp.error <= 1'b0;
                end

                LOOKUP_ALLOCATE: begin

                    // Allocate a new outstanding cache miss
                    mshrs[free_mshr] <= new_mshr;

                    // Reserve selected way until miss completes
                    reserved_array[lookup_index][victim_way] <= 1'b1;
                    valid_array[lookup_index][victim_way] <= 1'b0;
                    dirty_array[lookup_index][victim_way] <= 1'b0;

                    completion_data[free_mshr] <= '0;
                    completion_error[free_mshr] <= 1'b0;
                end

                default: begin
                    // No lookup operation
                end

            endcase
        end
    end
end


endmodule
