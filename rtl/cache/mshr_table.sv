module mshr_table #(
    parameter int NUM_MSHRS = cache_pkg::L1_D_MSHRS,
    parameter int WAITERS = 4,
    parameter int LINE_BYTES = cache_pkg::LINE_BYTES,
    parameter int WAY_BITS = 1,
    localparam int ID_BITS = (NUM_MSHRS > 1) ? $clog2(NUM_MSHRS) : 1,
    localparam int COUNT_BITS = $clog2(WAITERS + 1),
    localparam int OFFSET_BITS = $clog2(LINE_BYTES)
) (
    input logic clk,
    input logic reset_n,

    // Requests that miss in the cache or target an already pending line
    input logic miss_valid,
    output logic miss_ready,
    input logic [cache_pkg::CACHE_REQ_BITS-1:0] miss_req,
    input logic [WAY_BITS-1:0] miss_way,
    output logic pending_match,
    output logic [ID_BITS-1:0] miss_entry_id,

    // One aligned line-refill request per allocated entry
    output logic issue_valid,
    input logic issue_ready,
    output logic [ID_BITS-1:0] issue_id,
    output logic [31:0] issue_address,
    output logic [WAY_BITS-1:0] issue_way,

    // A refill has been installed/staged by the cache controller
    input logic fill_valid,
    output logic fill_ready,
    input logic [ID_BITS-1:0] fill_id,

    // Replay waiting requests in arrival order within each line
    output logic replay_valid,
    input logic replay_ready,
    output logic [ID_BITS-1:0] replay_id,
    output logic [cache_pkg::CACHE_REQ_BITS-1:0] replay_req,
    output logic [WAY_BITS-1:0] replay_way,
    output logic replay_last,

    output logic [ID_BITS:0] active_entries
);

    import cache_pkg::*;

    typedef enum logic [1:0] {
        FREE,
        QUEUED,
        IN_FLIGHT,
        REPLAY
    } mshr_state_t;

    mshr_state_t state [0:NUM_MSHRS-1];
    logic [31:0] line_address [0:NUM_MSHRS-1];
    logic [WAY_BITS-1:0] target_way [0:NUM_MSHRS-1];
    logic [COUNT_BITS-1:0] waiter_count [0:NUM_MSHRS-1];
    logic [COUNT_BITS-1:0] replay_head [0:NUM_MSHRS-1];

    logic [CACHE_REQ_BITS-1:0] waiters [0:NUM_MSHRS-1][0:WAITERS-1];

    cache_req_t decoded_req;
    logic [31:0] aligned_address;

    assign decoded_req = miss_req;
    assign aligned_address = {decoded_req.address[31:OFFSET_BITS],
                              {OFFSET_BITS{1'b0}}};

    // Search the whole table before allocating any free entry.
    // A request matching a full or replaying entry must wait;
    // it must not allocate another entry for that line.
    integer match_index;
    integer free_index;

    always @* begin
        match_index = -1;
        free_index = -1;
        active_entries = '0;

        for (integer i = 0; i < NUM_MSHRS; i = i + 1) begin
            if (state[i] == FREE) begin
                if (free_index == -1) begin
                    free_index = i;
                end
            end
            else begin
                active_entries = active_entries + 1'b1;
                if (line_address[i] == aligned_address) begin
                    match_index = i;
                end
            end
        end

        pending_match = (match_index != -1);
        miss_ready = 1'b0;
        miss_entry_id = '0;

        if (reset_n) begin
            if (match_index != -1) begin
                miss_entry_id = ID_BITS'(match_index);
                if ((state[match_index] == QUEUED ||
                     state[match_index] == IN_FLIGHT) &&
                    waiter_count[match_index] < WAITERS) begin
                    miss_ready = 1'b1;
                end
            end
            else if (free_index != -1) begin
                miss_ready = 1'b1;
                miss_entry_id = ID_BITS'(free_index);
            end
        end
    end

    // Round-robin arbitration, with a lock when the receiver stalls.
    // This keeps ready/valid payloads stable until the handshake.
    logic issue_locked;
    logic [ID_BITS-1:0] issue_lock_id;
    logic [ID_BITS-1:0] issue_rr;
    integer issue_pick;

    logic replay_locked;
    logic [ID_BITS-1:0] replay_lock_id;
    logic [ID_BITS-1:0] replay_rr;
    integer replay_pick;

    always @* begin
        issue_pick = -1;

        if (issue_locked) begin
            issue_pick = int'(issue_lock_id);
        end
        else begin
            for (integer i = 0; i < NUM_MSHRS; i = i + 1) begin
                if (issue_pick == -1 &&
                    state[(int'(issue_rr) + i) % NUM_MSHRS] == QUEUED) begin
                    issue_pick = (int'(issue_rr) + i) % NUM_MSHRS;
                end
            end
        end

        issue_valid = reset_n && (issue_pick != -1);
        issue_id = '0;
        issue_address = '0;
        issue_way = '0;

        if (issue_valid) begin
            issue_id = ID_BITS'(issue_pick);
            issue_address = line_address[issue_pick];
            issue_way = target_way[issue_pick];
        end
    end

    // Responses can return in any order. A response is accepted only
    // for a request that has already completed the issue handshake.
    always @* begin
        fill_ready = 1'b0;

        if (reset_n && int'(fill_id) < NUM_MSHRS) begin
            if (state[fill_id] == IN_FLIGHT) begin
                fill_ready = 1'b1;
            end
        end
    end

    always @* begin
        replay_pick = -1;

        if (replay_locked) begin
            replay_pick = int'(replay_lock_id);
        end
        else begin
            for (integer i = 0; i < NUM_MSHRS; i = i + 1) begin
                if (replay_pick == -1 &&
                    state[(int'(replay_rr) + i) % NUM_MSHRS] == REPLAY) begin
                    replay_pick = (int'(replay_rr) + i) % NUM_MSHRS;
                end
            end
        end

        replay_valid = reset_n && (replay_pick != -1);
        replay_id = '0;
        replay_req = '0;
        replay_way = '0;
        replay_last = 1'b0;

        if (replay_valid) begin
            replay_id = ID_BITS'(replay_pick);
            replay_req = waiters[replay_pick][replay_head[replay_pick]];
            replay_way = target_way[replay_pick];
            replay_last = (replay_head[replay_pick] + 1 == waiter_count[replay_pick]);
        end
    end

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            for (integer i = 0; i < NUM_MSHRS; i = i + 1) begin
                state[i] <= FREE;
                line_address[i] <= '0;
                target_way[i] <= '0;
                waiter_count[i] <= '0;
                replay_head[i] <= '0;
            end

            issue_locked <= 1'b0;
            issue_lock_id <= '0;
            issue_rr <= '0;
            replay_locked <= 1'b0;
            replay_lock_id <= '0;
            replay_rr <= '0;
        end
        else begin
            if (miss_valid && miss_ready) begin
                if (pending_match) begin
                    // Merge into the existing line's FIFO
                    waiters[miss_entry_id][waiter_count[miss_entry_id]] <= miss_req;
                    waiter_count[miss_entry_id] <= waiter_count[miss_entry_id] + 1'b1;
                end
                else begin
                    state[miss_entry_id] <= QUEUED;
                    line_address[miss_entry_id] <= aligned_address;
                    target_way[miss_entry_id] <= miss_way;
                    waiters[miss_entry_id][0] <= miss_req;
                    waiter_count[miss_entry_id] <= 1;
                    replay_head[miss_entry_id] <= '0;
                end
            end

            if (issue_valid) begin
                if (issue_ready) begin
                    state[issue_id] <= IN_FLIGHT;
                    issue_locked <= 1'b0;
                    issue_rr <= (int'(issue_id) == NUM_MSHRS - 1) ? '0 : issue_id + 1'b1;
                end
                else begin
                    issue_locked <= 1'b1;
                    issue_lock_id <= issue_id;
                end
            end

            if (fill_valid && fill_ready) begin
                state[fill_id] <= REPLAY;
            end

            if (replay_valid) begin
                if (replay_ready) begin
                    replay_locked <= 1'b0;
                    replay_rr <= (int'(replay_id) == NUM_MSHRS - 1) ? '0 : replay_id + 1'b1;

                    if (replay_last) begin
                        // Release only after the final replay handshake.
                        state[replay_id] <= FREE;
                        waiter_count[replay_id] <= '0;
                        replay_head[replay_id] <= '0;
                    end
                    else begin
                        replay_head[replay_id] <= replay_head[replay_id] + 1'b1;
                    end
                end
                else begin
                    replay_locked <= 1'b1;
                    replay_lock_id <= replay_id;
                end
            end
        end
    end

endmodule
