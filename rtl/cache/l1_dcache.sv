module l1_dcache
    import cache_pkg::*;
#(
    parameter int MSHR_COUNT = L1_D_MSHRS // Number of outstanding misses
)
(
    input logic clk,
    input logic reset,

    // CPU interface
    input logic cpu_req_valid, // CPU has a load/store request
    output logic cpu_req_ready, // Cache can accept the request
    input cache_req_t cpu_req, // Request information

    output logic cpu_resp_valid, // Completed memory request
    input logic cpu_resp_ready, // CPU can accept the response
    output cache_resp_t cpu_resp, // Returned data and request ID

    // L2 interface
    output logic l2_req_valid, // Block refill or write-back request
    input logic l2_req_ready, // L2 can accept the request
    output line_req_t l2_req, // Block request information

    input logic l2_resp_valid, // L2 has completed a request
    output logic l2_resp_ready, // L1 can accept the response
    input line_resp_t l2_resp // Returned block or write-back acknowledgment
);
// Cache storage
logic [LINE_BITS-1:0] data_array [0:L1_SETS-1][0:L1_WAYS-1]; // Cache block data
logic [L1_TAG_BITS-1:0] tag_array [0:L1_SETS-1][0:L1_WAYS-1]; // Block tags
logic valid_array [0:L1_SETS-1][0:L1_WAYS-1]; // Valid blocks
logic dirty_array [0:L1_SETS-1][0:L1_WAYS-1]; // Modified blocks
logic reserved_array [0:L1_SETS-1][0:L1_WAYS-1]; // Ways reserved by outstanding misses
logic lru_array [0:L1_SETS-1]; // Replacement way  

// MSHR table
l1_mshr_entry_t mshrs [0:MSHR_COUNT-1]; // Tracks outstanding cache misses

logic [LINE_BITS-1:0] refill_data [0:MSHR_COUNT-1]; // Returned block for each MSHR
logic refill_error [0:MSHR_COUNT-1]; // Error status of each miss

localparam int MSHR_INDEX_BITS =
    (MSHR_COUNT > 1) ? $clog2(MSHR_COUNT) : 1; // Bits needed to select an MSHR

// Each outstanding miss needs a unique L2 request ID
if (MSHR_COUNT < 1 || MSHR_COUNT > (1 << REQ_ID_WIDTH)) begin : invalid_mshr_count
    $error("MSHR_COUNT must be positive and fit the L2 transaction ID space");
end

function automatic logic valid_access(
    input cache_req_t req
);
    case (req.size)
        SIZE_BYTE: return 1'b1; // Byte can use any address
        SIZE_HALF: return req.address[0] == 1'b0; // Halfword alignment
        SIZE_WORD: return req.address[1:0] == 2'b00; // Word alignment
        default: return 1'b0; // Invalid access size
    endcase
endfunction

function automatic logic [31:0] load_data(
    input logic [LINE_BITS-1:0] line,
    input logic [OFFSET_BITS-1:0] offset,
    input access_size_t size,
    input logic sign_extend
);
    logic [LINE_BITS-1:0] shifted;

    shifted = line >> (offset * 8); // Move requested bytes to the lowest bits

    case (size)
        SIZE_BYTE: begin
            if (sign_extend) begin
                return {{24{shifted[7]}}, shifted[7:0]}; // LB
            end
            else begin
                return {24'b0, shifted[7:0]}; // LBU
            end
        end

        SIZE_HALF: begin
            if (sign_extend) begin
                return {{16{shifted[15]}}, shifted[15:0]}; // LH
            end
            else begin
                return {16'b0, shifted[15:0]}; // LHU
            end
        end

        SIZE_WORD: return shifted[31:0]; // LW

        default: return '0;
    endcase
endfunction

function automatic logic [LINE_BITS-1:0] store_data(
    input logic [LINE_BITS-1:0] line,
    input logic [OFFSET_BITS-1:0] offset,
    input access_size_t size,
    input logic [31:0] write_data
);
    logic [LINE_BITS-1:0] updated_line;

    updated_line = line; // Preserve all existing bytes

    case (size)
        SIZE_BYTE: updated_line[offset*8 +: 8] = write_data[7:0]; // SB
        SIZE_HALF: updated_line[offset*8 +: 16] = write_data[15:0]; // SH
        SIZE_WORD: updated_line[offset*8 +: 32] = write_data; // SW
        default: updated_line = line; // No modification
    endcase

    return updated_line; // Return modified cache block
endfunction

// CPU request controller
typedef enum logic [1:0] {
    D_IDLE, // Wait for a CPU request
    D_READ, // Read cache storage
    D_LOOKUP // Process hit or miss
} dcache_state_t;

dcache_state_t state;

cache_req_t saved_req; // Store the accepted CPU request

logic [L1_TAG_BITS-1:0] saved_tag;
logic [L1_INDEX_BITS-1:0] saved_index;
logic [OFFSET_BITS-1:0] saved_offset;
logic [ADDR_WIDTH-1:0] block_addr;

assign saved_tag = saved_req.address[31:11]; // Tag
assign saved_index = saved_req.address[10:5]; // Set index
assign saved_offset = saved_req.address[4:0]; // Byte offset

assign block_addr = {saved_req.address[31:5], 5'b0}; // Aligned block address

// Cache lookup registers
logic [LINE_BITS-1:0] lookup_data [0:L1_WAYS-1]; // Data from both ways
logic [L1_TAG_BITS-1:0] lookup_tag [0:L1_WAYS-1]; // Tags from both ways
logic lookup_valid [0:L1_WAYS-1]; // Valid bits
logic lookup_dirty [0:L1_WAYS-1]; // Dirty bits
logic lookup_reserved [0:L1_WAYS-1]; // Reserved ways

logic lookup_read_en; // Permission to read cache storage

assign lookup_read_en = !reset && state == D_READ &&
    !(l2_resp_valid && l2_resp_ready); // Avoid conflicting with a refill

always_ff @(posedge clk) begin
    if (!reset) begin
        if (cpu_req_valid && cpu_req_ready) begin
            saved_req <= cpu_req; // Save accepted CPU request
        end

        if (lookup_read_en) begin
            for (int i = 0; i < L1_WAYS; i++) begin
                lookup_data[i] <= data_array[saved_index][i];
                lookup_tag[i] <= tag_array[saved_index][i];
                lookup_valid[i] <= valid_array[saved_index][i];
                lookup_dirty[i] <= dirty_array[saved_index][i];
                lookup_reserved[i] <= reserved_array[saved_index][i];
            end
        end
    end
end

// Hit detection
logic [L1_WAYS-1:0] way_hit; // Matching cache ways
logic cache_hit; // At least one valid match
logic [L1_WAY_BITS-1:0] hit_way; // Matching way

always_comb begin
    way_hit = '0;
    hit_way = '0;

    for (int i = 0; i < L1_WAYS; i++) begin
        if (lookup_valid[i] &&
            !lookup_reserved[i] &&
            lookup_tag[i] == saved_tag) begin

            way_hit[i] = 1'b1; // Valid matching block
            hit_way = L1_WAY_BITS'(i); // Save matching way
        end
    end

    cache_hit = |way_hit; // Check whether any way hits
end

// Victim selection
logic victim_available; // At least one replaceable way
logic [L1_WAY_BITS-1:0] victim_way; // Selected replacement way
logic [L1_WAY_BITS-1:0] other_way; // Alternate way if LRU is reserved

assign other_way = lru_array[saved_index] ^ 1'b1;

always_comb begin
    victim_available = 1'b0;
    victim_way = '0;

    if (!lookup_valid[0] && !lookup_reserved[0]) begin
        victim_way = 0; // Prefer invalid way 0
        victim_available = 1'b1;
    end
    else if (!lookup_valid[1] && !lookup_reserved[1]) begin
        victim_way = 1; // Prefer invalid way 1
        victim_available = 1'b1;
    end
    else if (!lookup_reserved[lru_array[saved_index]]) begin
        victim_way = lru_array[saved_index]; // Prefer LRU way
        victim_available = 1'b1;
    end
    else if (!lookup_reserved[other_way]) begin
        victim_way = other_way; // Use the other way
        victim_available = 1'b1;
    end
end

// MSHR search
logic free_mshr_found; // Available MSHR entry
logic [MSHR_INDEX_BITS-1:0] free_mshr_idx; // Free entry index

logic matching_mshr_found; // Outstanding miss to the same block
logic [MSHR_INDEX_BITS-1:0] matching_mshr_idx; // Matching entry index

logic mshr_busy; // At least one outstanding miss
logic victim_conflict; // Address belongs to a pending dirty write-back

always_comb begin
    free_mshr_found = 1'b0;
    free_mshr_idx = '0;

    matching_mshr_found = 1'b0;
    matching_mshr_idx = '0;

    mshr_busy = 1'b0;
    victim_conflict = 1'b0;

    for (int i = 0; i < MSHR_COUNT; i++) begin

        if (!mshrs[i].valid && !free_mshr_found) begin
            free_mshr_found = 1'b1; // Find first available entry
            free_mshr_idx = MSHR_INDEX_BITS'(i);
        end

        if (mshrs[i].valid) begin
            mshr_busy = 1'b1; // An outstanding miss exists

            if (mshrs[i].block_addr == block_addr) begin
                matching_mshr_found = 1'b1; // Same missing block
                matching_mshr_idx = MSHR_INDEX_BITS'(i);
            end

            if (mshrs[i].victim_dirty &&
                mshrs[i].victim_addr == block_addr &&
                (mshrs[i].state == MSHR_WRITEBACK ||
                 mshrs[i].state == MSHR_WAIT_WB)) begin

                victim_conflict = 1'b1; // Old dirty data not written back yet
            end
        end
    end
end 

// New MSHR allocation information
l1_mshr_entry_t new_entry;

always_comb begin
    new_entry = '0; // Initialize new entry
    new_entry.valid = 1'b1;
    new_entry.block_addr = block_addr; // Block requested by CPU

    new_entry.requests[0] = saved_req; // First waiting CPU request
    new_entry.request_count = 1;

    new_entry.line_id = REQ_ID_WIDTH'(free_mshr_idx); // MSHR index becomes L2 ID

    new_entry.victim_way = victim_way; // Reserved replacement way
    new_entry.victim_addr = {lookup_tag[victim_way], saved_index, 5'b0};
    new_entry.victim_data = lookup_data[victim_way]; // Save old block
    new_entry.victim_dirty = lookup_valid[victim_way] &&
                            lookup_dirty[victim_way];

    if (new_entry.victim_dirty) begin
        new_entry.state = MSHR_WRITEBACK; // Write dirty block back first
    end
    else begin
        new_entry.state = MSHR_REFILL; // Request missing block directly
    end
end

logic store_pending; // A store is currently being processed
logic resp_slot_free; // CPU response register is available

assign resp_slot_free = !cpu_resp_valid || cpu_resp_ready;

// Loads may overlap, but stores wait for older requests
assign cpu_req_ready = !reset &&
                       state == D_IDLE &&
                       !store_pending &&
                       (!cpu_req.write ||
                        (!mshr_busy && !cpu_resp_valid));

// L2 request register
logic tx_valid; // Request waiting for L2
line_req_t tx_req;
logic [MSHR_INDEX_BITS-1:0] tx_mshr_idx; // Owner of request

logic issue_found;
logic [MSHR_INDEX_BITS-1:0] issue_idx;

always_comb begin
    issue_found = 1'b0;
    issue_idx = '0;

    for (int i = 0; i < MSHR_COUNT; i++) begin
        if (!issue_found && mshrs[i].valid &&
            (mshrs[i].state == MSHR_WRITEBACK ||
             mshrs[i].state == MSHR_REFILL)) begin

            issue_found = 1'b1; // Find MSHR ready to send
            issue_idx = MSHR_INDEX_BITS'(i);
        end
    end
end

assign l2_req_valid = !reset && tx_valid;
assign l2_req = tx_req; // Hold stable until accepted

// Find MSHR corresponding to L2 response
logic response_found;
logic [MSHR_INDEX_BITS-1:0] response_idx;

always_comb begin
    response_found = 1'b0;
    response_idx = '0;

    for (int i = 0; i < MSHR_COUNT; i++) begin
        if (mshrs[i].valid &&
            mshrs[i].line_id == l2_resp.id &&
            (mshrs[i].state == MSHR_WAIT_WB ||
             mshrs[i].state == MSHR_WAIT_REFILL)) begin

            response_found = 1'b1;
            response_idx = MSHR_INDEX_BITS'(i);
        end
    end
end

assign l2_resp_ready = !reset &&
                       state != D_LOOKUP &&
                       response_found &&
                       l2_resp.source == SOURCE_DCACHE;

l1_mshr_entry_t response_entry; // MSHR receiving the response

logic [L1_INDEX_BITS-1:0] response_set;
logic [L1_TAG_BITS-1:0] response_tag;
logic [LINE_BITS-1:0] installed_line;

assign response_entry = mshrs[response_idx];

assign response_set = response_entry.block_addr[10:5];
assign response_tag = response_entry.block_addr[31:11];

always_comb begin
    installed_line = l2_resp.read_data; // Returned cache block

    if (response_entry.requests[0].write) begin
        installed_line = store_data(
            l2_resp.read_data,
            response_entry.requests[0].address[4:0],
            response_entry.requests[0].size,
            response_entry.requests[0].write_data
        ); // Apply pending store before installing block
    end
end

// Find an MSHR ready to complete CPU requests
logic complete_found;
logic [MSHR_INDEX_BITS-1:0] complete_idx;
cache_req_t complete_req;

always_comb begin
    complete_found = 1'b0;
    complete_idx = '0;

    for (int i = 0; i < MSHR_COUNT; i++) begin
        if (!complete_found &&
            mshrs[i].valid &&
            mshrs[i].state == MSHR_COMPLETE &&
            mshrs[i].request_count != 0) begin

            complete_found = 1'b1;
            complete_idx = MSHR_INDEX_BITS'(i);
        end
    end
end

assign complete_req = mshrs[complete_idx].requests[0]; // Oldest waiting request

// Main cache controller
always_ff @(posedge clk) begin

    if (reset) begin
        state <= D_IDLE;
        store_pending <= 1'b0;

        cpu_resp_valid <= 1'b0;
        cpu_resp <= '0;

        tx_valid <= 1'b0;
        tx_req <= '0;
        tx_mshr_idx <= '0;

        // Reset cache metadata
        for (int i = 0; i < L1_SETS; i++) begin
            lru_array[i] <= 1'b0;

            for (int j = 0; j < L1_WAYS; j++) begin
                valid_array[i][j] <= 1'b0;
                dirty_array[i][j] <= 1'b0;
                reserved_array[i][j] <= 1'b0;
            end
        end

        // Clear all outstanding misses
        for (int i = 0; i < MSHR_COUNT; i++) begin
            mshrs[i] <= '0;
            refill_error[i] <= 1'b0;
        end
    end

    else begin

        // CPU response handshake
        if (cpu_resp_valid && cpu_resp_ready) begin
            cpu_resp_valid <= 1'b0;

            if (store_pending) begin
                store_pending <= 1'b0; // Store completed
            end
        end

        // L2 request controller
        if (tx_valid) begin

            if (l2_req_ready) begin
                tx_valid <= 1'b0; // L2 accepted request

                if (tx_req.write) begin
                    mshrs[tx_mshr_idx].state <= MSHR_WAIT_WB;
                end
                else begin
                    mshrs[tx_mshr_idx].state <= MSHR_WAIT_REFILL;
                end
            end
        end

        else if (issue_found) begin
            tx_valid <= 1'b1;
            tx_mshr_idx <= issue_idx;

            tx_req.id <= mshrs[issue_idx].line_id;
            tx_req.source <= SOURCE_DCACHE;

            if (mshrs[issue_idx].state == MSHR_WRITEBACK) begin
                tx_req.address <= mshrs[issue_idx].victim_addr;
                tx_req.write <= 1'b1;
                tx_req.write_data <= mshrs[issue_idx].victim_data;
            end
            else begin
                tx_req.address <= mshrs[issue_idx].block_addr;
                tx_req.write <= 1'b0;
                tx_req.write_data <= '0;
            end
        end

        // L2 response controller
        if (l2_resp_valid && l2_resp_ready) begin

            if (response_entry.state == MSHR_WAIT_WB) begin

                if (l2_resp.error) begin
                    // Restore dirty victim if write-back failed
                    valid_array[response_set][response_entry.victim_way] <= 1'b1;
                    dirty_array[response_set][response_entry.victim_way] <= 1'b1;
                    reserved_array[response_set][response_entry.victim_way] <= 1'b0;

                    refill_error[response_idx] <= 1'b1;
                    mshrs[response_idx].state <= MSHR_COMPLETE;
                end
                else begin
                    // Dirty victim is safely written back
                    mshrs[response_idx].state <= MSHR_REFILL;
                end
            end

            else if (response_entry.state == MSHR_WAIT_REFILL) begin

                refill_error[response_idx] <= l2_resp.error;

                if (!l2_resp.error) begin
                    // Install returned block
                    data_array[response_set][response_entry.victim_way] <= installed_line;
                    tag_array[response_set][response_entry.victim_way] <= response_tag;
                    valid_array[response_set][response_entry.victim_way] <= 1'b1;

                    // Store misses install a dirty block
                    dirty_array[response_set][response_entry.victim_way] <=
                        response_entry.requests[0].write;

                    lru_array[response_set] <=
                        response_entry.victim_way ^ 1'b1;

                    refill_data[response_idx] <= installed_line;
                end

                // Release reserved way
                reserved_array[response_set][response_entry.victim_way] <= 1'b0;
                mshrs[response_idx].state <= MSHR_COMPLETE;
            end
        end

        // Complete pending MSHR requests
        if (state != D_LOOKUP && complete_found && resp_slot_free) begin

            cpu_resp_valid <= 1'b1;
            cpu_resp.id <= complete_req.id;
            cpu_resp.error <= refill_error[complete_idx];

            if (refill_error[complete_idx] || complete_req.write) begin
                cpu_resp.read_data <= '0;
            end
            else begin
                cpu_resp.read_data <= load_data(
                    refill_data[complete_idx],
                    complete_req.address[4:0],
                    complete_req.size,
                    complete_req.sign_extend
                );
            end

            if (mshrs[complete_idx].request_count == 1) begin
                // Last waiting request moved to response register
                mshrs[complete_idx].valid <= 1'b0;
                mshrs[complete_idx].state <= MSHR_IDLE;
                mshrs[complete_idx].request_count <= 0;
            end
            else begin
                // Move remaining requests forward
                for (int j = 0; j < L1_MSHR_TARGETS-1; j++) begin
                    mshrs[complete_idx].requests[j] <=
                        mshrs[complete_idx].requests[j+1];
                end

                mshrs[complete_idx].request_count <=
                    mshrs[complete_idx].request_count - 1'b1;
            end
        end

        // CPU request controller
        case (state)

            D_IDLE: begin
                if (cpu_req_valid && cpu_req_ready) begin

                    if (cpu_req.write) begin
                        store_pending <= 1'b1;
                    end

                    state <= D_READ; // Read cache storage
                end
            end

            D_READ: begin
                if (lookup_read_en) begin
                    state <= D_LOOKUP; // Cache lookup ready
                end
            end

            D_LOOKUP: begin

                if (!valid_access(saved_req)) begin

                    if (resp_slot_free) begin
                        cpu_resp_valid <= 1'b1;
                        cpu_resp.id <= saved_req.id;
                        cpu_resp.error <= 1'b1;
                        cpu_resp.read_data <= '0;

                        state <= D_IDLE;
                    end
                    else begin
                        state <= D_READ; // Retry later
                    end
                end

                else if (victim_conflict) begin
                    state <= D_READ; // Wait for dirty write-back
                end

                else if (cache_hit) begin

                    if (resp_slot_free) begin
                        cpu_resp_valid <= 1'b1;
                        cpu_resp.id <= saved_req.id;
                        cpu_resp.error <= 1'b0;

                        if (saved_req.write) begin

                            // Store hit
                            data_array[saved_index][hit_way] <= store_data(
                                lookup_data[hit_way],
                                saved_offset,
                                saved_req.size,
                                saved_req.write_data
                            );

                            dirty_array[saved_index][hit_way] <= 1'b1;
                            cpu_resp.read_data <= '0;
                        end
                        else begin

                            // Load hit
                            cpu_resp.read_data <= load_data(
                                lookup_data[hit_way],
                                saved_offset,
                                saved_req.size,
                                saved_req.sign_extend
                            );
                        end

                        lru_array[saved_index] <= hit_way ^ 1'b1;
                        state <= D_IDLE;
                    end
                    else begin
                        state <= D_READ;
                    end
                end

                else if (matching_mshr_found) begin

                    // Merge compatible loads to the same missing block
                    if (!saved_req.write &&
                        !mshrs[matching_mshr_idx].requests[0].write &&
                        mshrs[matching_mshr_idx].state != MSHR_COMPLETE &&
                        mshrs[matching_mshr_idx].request_count <
                            L1_TARGET_COUNT_BITS'(L1_MSHR_TARGETS)) begin

                        mshrs[matching_mshr_idx].requests[
                            mshrs[matching_mshr_idx].request_count
                        ] <= saved_req;

                        mshrs[matching_mshr_idx].request_count <=
                            mshrs[matching_mshr_idx].request_count + 1'b1;

                        state <= D_IDLE;
                    end
                    else begin
                        state <= D_READ; // Cannot merge yet
                    end
                end

                else if (free_mshr_found && victim_available) begin

                    // Allocate new cache miss
                    mshrs[free_mshr_idx] <= new_entry;
                    refill_error[free_mshr_idx] <= 1'b0;

                    // Reserve selected way
                    reserved_array[saved_index][victim_way] <= 1'b1;
                    valid_array[saved_index][victim_way] <= 1'b0;
                    dirty_array[saved_index][victim_way] <= 1'b0;

                    state <= D_IDLE; // Accept another CPU request
                end

                else begin
                    state <= D_READ; // No available MSHR or way
                end
            end

            default: begin
                state <= D_IDLE;
            end

        endcase
    end
end
endmodule
