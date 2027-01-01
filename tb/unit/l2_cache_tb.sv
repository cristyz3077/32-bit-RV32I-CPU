`timescale 1ns/1ps

module l2_cache_tb
    import cache_pkg::*;
#(
    parameter int MSHR_COUNT = L2_MSHRS
);

logic clk;
logic reset;

logic l1_req_valid;
logic l1_req_ready;
line_req_t l1_req;
logic l1_resp_valid;
logic l1_resp_ready;
line_resp_t l1_resp;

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

l2_cache #(.MSHR_COUNT(MSHR_COUNT)) dut (.*);

typedef logic [LINE_BITS-1:0] line_t;
typedef logic [REQ_ID_WIDTH-1:0] id_t;
typedef logic [REQ_ID_WIDTH:0] key_t;

// Addresses A through F share one set
localparam logic [31:0] A = 32'h8000_0020;
localparam logic [31:0] B = A + 8192;
localparam logic [31:0] C = B + 8192;
localparam logic [31:0] D = C + 8192;
localparam logic [31:0] E = D + 8192;
localparam logic [31:0] F = E + 8192;
localparam logic [31:0] X = A + 32;
localparam int SLOT_COUNT = 4096;

function automatic line_t pattern(input logic [31:0] addr);
    line_t line;
    for (int i = 0; i < 8; i++) begin
        line[i*32 +: 32] = (addr + i*4) ^ 32'h9d43_07ca;
    end
    return line;
endfunction

// L1 sees writes in request order. Memory sees them only after write-back.
line_t model [0:SLOT_COUNT-1];
line_t memory [0:SLOT_COUNT-1];
bit waiting [0:511];
line_resp_t expected [0:511];
line_req_t original [0:511];
bit active [0:MSHR_COUNT-1];
logic [31:0] address [0:MSHR_COUNT-1];
logic writing [0:MSHR_COUNT-1];
line_t payload [0:MSHR_COUNT-1];
integer due [0:MSHR_COUNT-1];
integer cycle;
integer accepted;
integer returned;
integer reads;
integer writes;
integer replies;
integer cancelled;
integer flushed;
integer groups;
integer in_flight;
integer pending;
integer peak;
integer cursor;
integer first_hit;
integer last_hit;
integer first_request;
integer baseline;
integer seed;
integer random_count;
integer max_delay;
logic random_mode;
logic measure;
logic stall_mem;
logic stall_l1;

logic stuck_req;
logic stuck_resp;
logic stuck_input;
logic [REQ_ID_WIDTH+ADDR_WIDTH+LINE_BITS:0] held_req;
line_resp_t held_resp;
line_req_t held_input;
id_t next_id_mem;
id_t ids [0:7];
id_t next_id;

always #5 clk = ~clk;

initial begin
    #2000000;
    $fatal(1, "Timeout in group %0d, L1 pending %0d, memory pending %0d", groups+1, pending, in_flight);
end

// Compare the registered grant with a separate circular priority scan
always @(posedge clk) begin
    int chosen;
    int idx;
    key_t key;
    if (reset) begin
        flushed += pending;
        cancelled += in_flight;
        pending = 0;
        in_flight = 0;
        cursor = 0;
        stuck_req = 0;
        stuck_resp = 0;
        stuck_input = 0;
        for (int i = 0; i < 512; i++) begin
            waiting[i] = 0;
        end
        for (int i = 0; i < MSHR_COUNT; i++) begin
            active[i] = 0;
        end
        for (int i = 0; i < SLOT_COUNT; i++) begin
            memory[i] = pattern(32'h8000_0000 + i*32);
            model[i] = memory[i];
        end
    end
    else begin
        cycle++;
        if (stuck_req && (!mem_req_valid ||
            {mem_req_id, mem_req_addr, mem_req_write, mem_req_data} !== held_req)) begin
            $fatal(1, "Memory request changed during stall");
        end
        if (stuck_resp && (!l1_resp_valid || l1_resp !== held_resp)) begin
            $fatal(1, "L1 response changed during stall");
        end
        if (stuck_input && (!l1_req_valid || l1_req !== held_input)) begin
            $fatal(1, "L1 driver changed a stalled request");
        end
        stuck_req = mem_req_valid && !mem_req_ready;
        stuck_resp = l1_resp_valid && !l1_resp_ready;
        stuck_input = l1_req_valid && !l1_req_ready;
        held_req = {mem_req_id, mem_req_addr, mem_req_write, mem_req_data};
        held_resp = l1_resp;
        held_input = l1_req;

        if (l1_req_valid && l1_req_ready) begin
            key = {l1_req.source, l1_req.id};
            if (waiting[key]) begin
                $fatal(1, "Reused live L1 key %h", key);
            end
            waiting[key] = 1;
            original[key] = l1_req;
            expected[key] = '0;
            expected[key].id = l1_req.id;
            expected[key].source = l1_req.source;
            expected[key].error = |l1_req.address[4:0];
            if (!expected[key].error) begin
                if (l1_req.write) begin
                    model[l1_req.address[16:5]] = l1_req.write_data;
                end
                else begin
                    expected[key].read_data = model[l1_req.address[16:5]];
                end
            end
            accepted++;
            pending++;
        end

        if (l1_resp_valid) begin
            key = {l1_resp.source, l1_resp.id};
            if (!waiting[key] || l1_resp !== expected[key]) begin
                $fatal(1, "Cycle %0d key %h address %h got %h expected %h",
                    cycle, key, original[key].address, l1_resp, expected[key]);
            end
            if (l1_resp_ready) begin
                waiting[key] = 0;
                returned++;
                pending--;
                if (measure) begin
                    if (first_hit == 0) begin
                        first_hit = cycle;
                    end
                    last_hit = cycle;
                end
            end
        end

        if (!mem_req_valid) begin
            chosen = -1;
            for (int i = 0; i < MSHR_COUNT; i++) begin
                idx = (cursor + i) % MSHR_COUNT;
                if (chosen < 0 && dut.mshrs[idx].valid &&
                    (dut.mshrs[idx].state == MSHR_WRITEBACK ||
                     dut.mshrs[idx].state == MSHR_REFILL)) begin
                    chosen = idx;
                end
            end
            if (chosen >= 0 && (!dut.mem_candidate_found || int'(dut.mem_candidate) != chosen)) begin
                $fatal(1, "Wrong round-robin winner");
            end
        end
        if (mem_req_valid && mem_req_ready) begin
            idx = int'(mem_req_id);
            if (idx >= MSHR_COUNT || active[idx] || mem_req_addr[4:0] != 0 ||
                mem_req_addr[31:17] != 15'h4000) begin
                $fatal(1, "Illegal transaction %h ID %0d", mem_req_addr, idx);
            end
            for (int i = 0; i < MSHR_COUNT; i++) begin
                if (active[i] && address[i] == mem_req_addr) begin
                    $fatal(1, "Duplicate memory transaction %h", mem_req_addr);
                end
            end
            if (mem_req_write) begin
                if (mem_req_data !== model[mem_req_addr[16:5]]) begin
                    $fatal(1, "Bad write-back %h, got %h expected %h",
                        mem_req_addr, mem_req_data, model[mem_req_addr[16:5]]);
                end
                writes++;
            end
            else begin
                if (dut.mshrs[idx].requests[0].write ||
                    dut.mshrs[idx].block_addr !== mem_req_addr) begin
                    $fatal(1, "Unnecessary or misdirected refill %h", mem_req_addr);
                end
                reads++;
            end
            active[idx] = 1;
            address[idx] = mem_req_addr;
            writing[idx] = mem_req_write;
            payload[idx] = mem_req_data;
            due[idx] = cycle + (random_mode ? $urandom_range(max_delay, 1) : 1);
            cursor = (idx + 1) % MSHR_COUNT;
            in_flight++;
            if (in_flight > peak) begin
                peak = in_flight;
            end
        end

        if (mem_resp_valid && mem_resp_ready) begin
            idx = int'(mem_resp_id);
            if (idx >= MSHR_COUNT || !active[idx]) begin
                $fatal(1, "Unknown memory response %0d", idx);
            end
            if (writing[idx] && !mem_resp_error) begin
                memory[address[idx][16:5]] = payload[idx];
            end
            active[idx] = 0;
            in_flight--;
            replies++;
        end
    end
end

// Reconstruct all reservations and reject duplicate block owners
always @(negedge clk) begin
    bit [3:0] owners [0:L2_SETS-1];
    if (!reset) begin
        for (int s = 0; s < L2_SETS; s++) begin
            owners[s] = '0;
        end
        for (int i = 0; i < MSHR_COUNT; i++) begin
            if (dut.mshrs[i].valid) begin
                if (dut.mshrs[i].request_count == 0 ||
                    int'(dut.mshrs[i].request_count) > L2_MSHR_TARGETS) begin
                    $fatal(1, "Invalid merge count");
                end
                for (int j = 0; j < i; j++) begin
                    if (dut.mshrs[j].valid && dut.mshrs[i].block_addr == dut.mshrs[j].block_addr) begin
                        $fatal(1, "Duplicate block owners");
                    end
                end
                if (dut.mshrs[i].state != MSHR_COMPLETE) begin
                    if (owners[dut.mshrs[i].block_addr[12:5]][dut.mshrs[i].victim_way]) begin
                        $fatal(1, "Duplicate victim reservation");
                    end
                    owners[dut.mshrs[i].block_addr[12:5]][dut.mshrs[i].victim_way] = 1;
                end
            end
        end
        for (int s = 0; s < L2_SETS; s++) begin
            for (int w = 0; w < L2_WAYS; w++) begin
                if (dut.reserved_array[s][w] !== owners[s][w] ||
                    (owners[s][w] && dut.valid_array[s][w])) begin
                    $fatal(1, "Stale reservation set %0d way %0d", s, w);
                end
            end
        end
    end
end

// Drive memory on falling edges, independent of the L1 request stream
always @(negedge clk) begin
    int idx;
    int start;
    if (reset) begin
        mem_resp_valid = 0;
        mem_req_ready = 0;
        l1_resp_ready = 0;
    end
    else begin
        mem_req_ready = !stall_mem && (!random_mode || $urandom_range(3) != 0);
        l1_resp_ready = !stall_l1 && (!random_mode || $urandom_range(3) != 0);
        if (mem_resp_valid && mem_resp_ready) begin
            mem_resp_valid = 0;
        end
        if (random_mode && !mem_resp_valid) begin
            start = $urandom_range(MSHR_COUNT-1);
            for (int i = 0; i < MSHR_COUNT; i++) begin
                idx = (start + i) % MSHR_COUNT;
                if (!mem_resp_valid && active[idx] && due[idx] <= cycle) begin
                    mem_resp_valid = 1;
                    mem_resp_id = id_t'(idx);
                    mem_resp_error = 0;
                    mem_resp_data = memory[address[idx][16:5]];
                end
            end
        end
    end
end

task automatic tick;
    @(negedge clk);
    #1;
endtask

task automatic restart;
    reset = 1;
    stall_mem = 0;
    stall_l1 = 0;
    random_mode = 0;
    tick();
    if (mem_req_valid || l1_resp_valid || l1_req_ready || mem_resp_ready) begin
        $fatal(1, "Reset failed");
    end
    reset = 0;
    tick();
endtask

task automatic send(
    input logic [31:0] addr,
    input logic write = 0,
    input line_t data = '0,
    input cache_source_t source = SOURCE_DCACHE,
    input logic error = 0
);
    key_t key;
    next_id++;
    key = {source, next_id};
    while (waiting[key]) begin
        tick();
    end
    l1_req = '0;
    l1_req.address = addr;
    l1_req.write = write;
    l1_req.write_data = data;
    l1_req.id = next_id;
    l1_req.source = source;
    l1_req_valid = 1;
    #1;
    while (!l1_req_ready) begin
        tick();
    end
    tick();
    l1_req_valid = 0;
    if (error) begin
        expected[key].error = 1;
        expected[key].read_data = '0;
    end
endtask

task automatic drain;
    while (pending != 0 || in_flight != 0) begin
        tick();
    end
    repeat (3) begin
        if (mem_req_valid || l1_resp_valid || dut.lookup_valid || dut.pending_valid) begin
            $fatal(1, "Extra traffic after drain");
        end
        tick();
    end
endtask

task automatic passed(input string name);
    drain();
    groups++;
    $display("PASS %0d: %s", groups, name);
endtask

task automatic find_transaction(
    input logic [31:0] addr,
    output id_t id,
    input logic write = 0
);
    bit found;
    found = 0;
    while (!found) begin
        for (int i = 0; i < MSHR_COUNT; i++) begin
            if (active[i] && address[i] == addr && writing[i] == write) begin
                found = 1;
                id = id_t'(i);
            end
        end
        if (!found) begin
            tick();
        end
    end
endtask

task automatic reply(input id_t id, input logic error = 0);
    if (!active[int'(id)]) begin
        $fatal(1, "Missing transaction %0d", id);
    end
    mem_resp_valid = 1;
    mem_resp_id = id;
    mem_resp_error = error;
    mem_resp_data = error ? '1 : memory[address[int'(id)][16:5]];
    #1;
    while (!mem_resp_ready) begin
        tick();
    end
    tick();
    if (active[int'(id)]) begin
        $fatal(1, "Reply was not consumed");
    end
endtask

task automatic cold(input logic [31:0] addr);
    id_t id;
    send(addr);
    find_transaction(addr, id);
    reply(id);
    drain();
endtask

task automatic fill_set(input logic dirty);
    restart();
    for (int i = 0; i < 4; i++) begin
        if (dirty && i == 0) begin
            send(A + i*8192, 1, ~pattern(A + i*8192));
            drain();
        end
        else begin
            cold(A + i*8192);
        end
    end
endtask

task automatic blocked(input int cycles);
    repeat (cycles) begin
        if (mem_req_valid || l1_resp_valid) begin
            $fatal(1, "Unexpected traffic while blocked %h at %0d", mem_req_addr, cycle);
        end
        tick();
    end
endtask

initial begin
    clk = 0;
    reset = 1;
    l1_req_valid = 0;
    l1_req = '0;
    mem_resp_valid = 0;
    mem_resp_data = '0;
    mem_resp_error = 0;
    mem_resp_id = 0;
    next_id = 0;
    max_delay = 25;
    seed = 2026;
    random_count = 500;
    void'($value$plusargs("seed=%d", seed));
    void'($value$plusargs("count=%d", random_count));
    void'($urandom(seed));

    restart();
    cold(A);
    baseline = reads;
    send(A);
    send(A, 0, '0, SOURCE_ICACHE);
    passed("Cold refill and hits from both L1 caches");
    if (reads != baseline || writes != 0) begin
        $fatal(1, "Hit issued a memory request");
    end

    fill_set(0);
    send(A); // Touch left subtree, select way 2 in the right subtree
    drain();
    cold(E);
    send(A);
    send(B);
    send(D);
    drain();
    cold(C);
    passed("Clean PLRU eviction after a hit");

    fill_set(1);
    send(E, 1, '1);
    find_transaction(A, ids[0], 1);
    reply(ids[0]);
    send(E);
    send(E, 1, pattern(X));
    send(E);
    passed("Full-line write allocation, dirty eviction and read after write");

    restart();
    send(A);
    find_transaction(A, ids[0]);
    send(A, 1, ~pattern(A));
    send(A, 0, '0, SOURCE_ICACHE);
    blocked(5);
    reply(ids[0]);
    drain();
    send(A, 1, pattern(B));
    send(A, 1, pattern(C));
    send(A);
    passed("Read miss followed by ordered writes and dependent reads");

    if (MSHR_COUNT >= 3) begin
        fill_set(1);
        send(E);
        find_transaction(A, ids[0], 1);
        stall_mem = 1;
        tick();
        send(X);
        send(X + 32);
        repeat (7) begin
            tick();
        end
        reply(ids[0]); // Refill now competes with two younger requests
        stall_mem = 0;
        find_transaction(X, ids[1]);
        find_transaction(X + 32, ids[2]);
        find_transaction(E, ids[0]);
        reply(ids[2]);
        reply(ids[0]);
        reply(ids[1]);
        passed("Round-robin contention after write-back and held memory grant");
    end

    restart();
    cold(A);
    send(X);
    find_transaction(X, ids[0]);
    send(A);
    repeat (6) begin
        tick();
    end
    if (pending != 1 || !waiting[{SOURCE_DCACHE, next_id - 1'b1}]) begin
        $fatal(1, "Hit did not pass outstanding miss");
    end
    reply(ids[0]);
    passed("Hit under miss");

    restart();
    baseline = reads;
    send(A);
    find_transaction(A, ids[0]);
    next_id--; // Same ID, different source
    send(A, 0, '0, SOURCE_ICACHE);
    send(A);
    send(A);
    send(A);
    blocked(7);
    if (dut.mshrs[0].request_count != 4 || reads != baseline + 1) begin
        $fatal(1, "Merge limit or duplicate refill");
    end
    reply(ids[0]);
    passed("Four merged targets, identical cross-cache IDs and fifth request retry");

    restart();
    for (int i = 0; i < MSHR_COUNT; i++) begin
        send(X + i*32);
        find_transaction(X + i*32, ids[i]);
    end
    send(X + 256);
    blocked(6);
    if (in_flight != MSHR_COUNT) begin
        $fatal(1, "MSHR capacity mismatch");
    end
    reply(ids[MSHR_COUNT-1]);
    find_transaction(X + 256, next_id_mem);
    reply(next_id_mem);
    for (int i = MSHR_COUNT-2; i >= 0; i--) begin
        reply(ids[i]);
    end
    passed("Exhaustion, reuse and out-of-order responses");

    if (MSHR_COUNT >= 4) begin
        restart();
        for (int i = 0; i < 4; i++) begin
            send(A + i*8192);
            find_transaction(A + i*8192, ids[i]);
        end
        send(E);
        blocked(6);
        reply(ids[2]);
        find_transaction(E, ids[4]);
        reply(ids[1]);
        reply(ids[3]);
        reply(ids[0]);
        reply(ids[4]);
        send(E);
        passed("All four ways reserved, same-set retry and fresh lookup");
    end

    fill_set(1);
    send(E);
    find_transaction(A, ids[0], 1);
    send(A);
    blocked(5);
    reply(ids[0]);
    find_transaction(E, ids[0]);
    reply(ids[0]);
    find_transaction(A, ids[1]);
    reply(ids[1]);
    passed("Dirty victim waits for write-back before reread");

    fill_set(1);
    send(E, 0, '0, SOURCE_DCACHE, 1);
    find_transaction(A, ids[0], 1);
    send(A);
    blocked(4);
    reply(ids[0], 1);
    drain();
    send(A);
    drain();
    send(B);
    drain();
    send(D);
    drain();
    send(E);
    find_transaction(A, ids[0], 1);
    reply(ids[0]);
    find_transaction(E, ids[0]);
    reply(ids[0]);
    passed("Write-back failure restores dirty victim, retry preserves data");

    restart();
    send(A, 0, '0, SOURCE_ICACHE, 1);
    find_transaction(A, ids[0]);
    send(A, 0, '0, SOURCE_DCACHE, 1);
    blocked(4);
    reply(ids[0], 1);
    drain();
    cold(A);
    passed("Merged refill errors and retry");

    restart();
    stall_mem = 1;
    stall_l1 = 1;
    tick();
    send(A);
    repeat (8) begin
        tick();
    end
    if (!mem_req_valid) begin
        $fatal(1, "Expected stalled memory request");
    end
    stall_mem = 0;
    find_transaction(A, ids[0]);
    reply(ids[0]);
    send(A);
    send(A);
    repeat (8) begin
        tick();
    end
    if (!l1_resp_valid || l1_req_ready) begin
        $fatal(1, "Expected stalled L1 response and full pipeline");
    end
    stall_l1 = 0;
    passed("Backpressure on both output ports and full input pipeline");

    send(A + 1);
    send(A + 31, 1, '1);
    send(A);
    passed("Unaligned reads and writes rejected without corruption");

    restart();
    send(A);
    find_transaction(A, ids[0]);
    restart();
    blocked(4);
    cold(A);
    passed("Reset cancels outstanding transactions");

    measure = 1;
    first_hit = 0;
    baseline = reads;
    first_request = cycle + 1;
    for (int i = 0; i < 64; i++) begin
        send(A, 0, '0, cache_source_t'(i[0]));
    end
    drain();
    measure = 0;
    $display("64 hits in %0d response cycles, latency %0d cycles", last_hit-first_hit+1, first_hit-first_request);
    if (last_hit-first_hit != 63 || first_hit-first_request != 3 || reads != baseline) begin
        $fatal(1, "Hit stream stalled");
    end
    passed("Pipelined read throughput");

    restart();
    random_mode = 1;
    for (int i = 0; i < random_count; i++) begin
        logic [31:0] addr;
        logic write;
        addr = 32'h8000_0000 + $urandom_range(11)*8192 + $urandom_range(7)*32;
        write = $urandom_range(3) == 0;
        if (write) begin
            drain();
        end
        send(addr, write, pattern(addr ^ $urandom), write ? SOURCE_DCACHE : cache_source_t'($urandom_range(1)));
    end
    drain();
    random_mode = 0;
    passed("Random reads, writes, stalls and delayed memory returns");

    if (accepted != returned + flushed || reads + writes != replies + cancelled ||
        flushed != 1 || cancelled != 1 || peak != MSHR_COUNT) begin
        $fatal(1, "Transaction imbalance");
    end
    $display("PASS MSHRs=%0d groups=%0d L1=%0d returned=%0d reads=%0d writes=%0d replies=%0d peak=%0d",
        MSHR_COUNT, groups, accepted, returned, reads, writes, replies, peak);
    $finish;
end
endmodule
