`timescale 1ns/1ps

module l1_dcache_tb
    import cache_pkg::*;
#(
    parameter int MSHR_COUNT = L1_D_MSHRS
);

logic clk;
logic reset;

// CPU interface
logic cpu_req_valid;
logic cpu_req_ready;
cache_req_t cpu_req;
logic cpu_resp_valid;
logic cpu_resp_ready;
cache_resp_t cpu_resp;

// L2 interface
logic l2_req_valid;
logic l2_req_ready;
line_req_t l2_req;
logic l2_resp_valid;
logic l2_resp_ready;
line_resp_t l2_resp;

l1_dcache #(.MSHR_COUNT(MSHR_COUNT)) dut (.*);

always #5 clk = ~clk;

// Blocks A through D use the same set
localparam logic [31:0] A = 32'h8000_0020;
localparam logic [31:0] B = A + 32'h800;
localparam logic [31:0] C = B + 32'h800;
localparam logic [31:0] D = C + 32'h800;
localparam logic [31:0] X = A + 32;
localparam logic [31:0] Y = X + 32;
localparam logic [31:0] Z = Y + 32;
localparam logic [31:0] W = Z + 32;

typedef logic [REQ_ID_WIDTH-1:0] id_t;
typedef logic [LINE_BITS-1:0] block_t;

id_t next_id;
id_t first_id;
id_t second_id;
id_t third_id;
id_t fourth_id;
id_t wb_id;
block_t modified;
integer tests_passed;
integer accepted;
integer returned;
integer issued;
integer completed;
integer cancelled_cpu;
integer cancelled_l2;

bit waiting [0:255];
cache_resp_t expected [0:255];
bit outstanding [0:255];
line_req_t pending [0:255];
logic cpu_stalled;
logic l2_stalled;
cache_resp_t held_resp;
line_req_t held_req;
logic store_active;
integer cpu_count;
integer l2_count;

// Different data for every word in a block
function automatic block_t memory_line(input logic [31:0] address);
    block_t line;
    for (int i = 0; i < LINE_BYTES / 4; i++) begin
        line[i*32 +: 32] = (address + i*4) ^ 32'h8a72_81f3;
    end
    return line;
endfunction

// Track accepted requests and check every response by ID
always @(posedge clk) begin
    if (reset) begin
        cancelled_cpu += cpu_count;
        cancelled_l2 += l2_count;
        cpu_count = 0;
        l2_count = 0;
        store_active = 0;
        cpu_stalled = 0;
        l2_stalled = 0;
        for (int i = 0; i < 256; i++) begin
            waiting[i] = 0;
            outstanding[i] = 0;
        end
    end
    else begin
        if ($test$plusargs("trace")) begin
            $display("%t state %d req=%b/%b %h resp=%b/%b %h L2=%b/%b %h R=%b/%b", $time,
                dut.state, cpu_req_valid, cpu_req_ready, cpu_req, cpu_resp_valid, cpu_resp_ready,
                cpu_resp, l2_req_valid, l2_req_ready, l2_req.address, l2_resp_valid, l2_resp_ready);
        end
        if (cpu_stalled && (!cpu_resp_valid || cpu_resp !== held_resp)) begin
            $fatal(1, "CPU response changed under backpressure");
        end
        if (l2_stalled && (!l2_req_valid || l2_req !== held_req)) begin
            $fatal(1, "L2 request changed under backpressure");
        end
        cpu_stalled = cpu_resp_valid && !cpu_resp_ready;
        l2_stalled = l2_req_valid && !l2_req_ready;
        held_resp = cpu_resp;
        held_req = l2_req;

        if (cpu_req_valid && cpu_req_ready) begin
            if (waiting[cpu_req.id] || store_active || (cpu_req.write && cpu_count != 0)) begin
                $fatal(1, "Duplicate or unordered CPU request %0d", cpu_req.id);
            end
            waiting[cpu_req.id] = 1;
            store_active = cpu_req.write;
            accepted++;
            cpu_count++;
        end

        if (cpu_resp_valid) begin
            if (!waiting[cpu_resp.id] || cpu_resp !== expected[cpu_resp.id]) begin
                $fatal(1, "Unexpected CPU response %h, expected %h at %t",
                    cpu_resp, expected[cpu_resp.id], $time);
            end
            if (cpu_resp_ready) begin
                waiting[cpu_resp.id] = 0;
                store_active = 0;
                returned++;
                cpu_count--;
            end
        end

        if (l2_req_valid && l2_req_ready) begin
            if (outstanding[l2_req.id] || int'(l2_req.id) >= MSHR_COUNT ||
                l2_req.source !== SOURCE_DCACHE || l2_req.address[4:0] !== 0) begin
                $fatal(1, "Bad L2 request %h", l2_req);
            end
            for (int i = 0; i < MSHR_COUNT; i++) begin
                if (outstanding[i] && pending[i].address == l2_req.address) begin
                    $fatal(1, "Duplicate outstanding block %h", l2_req.address);
                end
            end
            pending[l2_req.id] = l2_req;
            outstanding[l2_req.id] = 1;
            issued++;
            l2_count++;
        end

        if (l2_resp_valid && l2_resp_ready) begin
            if (!outstanding[l2_resp.id] || l2_resp.source !== SOURCE_DCACHE) begin
                $fatal(1, "Unmatched L2 response %0d", l2_resp.id);
            end
            outstanding[l2_resp.id] = 0;
            completed++;
            l2_count--;
        end
    end
end

// Compare all reservations against their live MSHR owners every cycle
always @(negedge clk) begin
    logic [L1_WAYS-1:0] owners [0:L1_SETS-1];
    if (!reset) begin
        for (int s = 0; s < L1_SETS; s++) begin
            owners[s] = '0;
        end
        for (int i = 0; i < MSHR_COUNT; i++) begin
            if (dut.mshrs[i].valid && dut.mshrs[i].state != MSHR_COMPLETE) begin
                if (owners[dut.mshrs[i].block_addr[10:5]][dut.mshrs[i].victim_way]) begin
                    $fatal(1, "Two MSHRs reserved the same way");
                end
                owners[dut.mshrs[i].block_addr[10:5]][dut.mshrs[i].victim_way] = 1;
            end
        end
        for (int s = 0; s < L1_SETS; s++) begin
            for (int w = 0; w < L1_WAYS; w++) begin
                if (owners[s][w] !== dut.reserved_array[s][w]) begin
                    $fatal(1, "Reservation mismatch set %0d way %0d", s, w);
                end
            end
        end
    end
end

initial begin
    #100000;
    $fatal(1, "Timeout after %0d tests, CPU pending %0d L2 pending %0d",
        tests_passed, cpu_count, l2_count);
end

task automatic tick;
    @(negedge clk);
    #1; // Sample after the reservation monitor
endtask

task automatic restart;
    reset = 1;
    tick();
    if (cpu_req_ready || l2_req_valid || cpu_resp_valid || l2_resp_ready) begin
        $fatal(1, "Interface active during reset");
    end
    reset = 0;
    #1;
endtask

task automatic passed(input string name);
    repeat (4) begin
        if (cpu_count != 0 || l2_count != 0 || l2_req_valid ||
            cpu_resp_valid || !cpu_req_ready || dut.mshr_busy) begin
            $fatal(1, "Unfinished traffic in %s at %t", name, $time);
        end
        tick();
    end
    tests_passed++;
    $display("PASS %0d: %s", tests_passed, name);
endtask

// Hold the CPU request until accepted
task automatic send_req(
    input logic [31:0] address,
    input logic [31:0] result,
    input access_size_t size = SIZE_WORD,
    input logic sign_extend = 0,
    input logic write = 0,
    input logic [31:0] data = 0,
    input logic error = 0
);
    next_id++;
    cpu_req = '0;
    cpu_req.id = next_id;
    cpu_req.address = address;
    cpu_req.size = size;
    cpu_req.sign_extend = sign_extend;
    cpu_req.write = write;
    cpu_req.write_data = data;
    expected[next_id].id = next_id;
    expected[next_id].read_data = result;
    expected[next_id].error = error;
    cpu_req_valid = 1;
    #1;
    while (!cpu_req_ready) begin
        tick();
    end
    tick();
    cpu_req_valid = 0;
    cpu_req = '0;
endtask

task automatic receive_cpu(input id_t id, input int stalls = 0);
    while (!cpu_resp_valid) begin
        tick();
    end
    if (cpu_resp.id !== id) begin
        $fatal(1, "Expected CPU ID %0d, got %0d", id, cpu_resp.id);
    end
    repeat (stalls) begin
        tick();
    end
    cpu_resp_ready = 1;
    tick();
    cpu_resp_ready = 0;
endtask

task automatic accept_line(
    input logic [31:0] address,
    output id_t id,
    input logic write = 0,
    input block_t data = '0,
    input int stalls = 0
);
    while (!l2_req_valid) begin
        if (cpu_resp_valid && cpu_count == 1) begin
            $fatal(1, "Unexpected hit at %h", address);
        end
        tick();
    end
    if (l2_req.address !== address || l2_req.write !== write || l2_req.write_data !== data) begin
        $fatal(1, "Expected L2 %h write=%b data=%h, got %h", address, write, data, l2_req);
    end
    id = l2_req.id;
    repeat (stalls) begin
        tick();
    end
    l2_req_ready = 1;
    tick();
    l2_req_ready = 0;
endtask

task automatic reply(input id_t id, input block_t data, input logic error = 0);
    if (!outstanding[id]) begin
        $fatal(1, "No L2 request for ID %0d", id);
    end
    l2_resp = '0;
    l2_resp.id = id;
    l2_resp.read_data = data;
    l2_resp.error = error;
    l2_resp.source = SOURCE_DCACHE;
    l2_resp_valid = 1;
    #1;
    while (!l2_resp_ready) begin
        tick();
    end
    tick();
    l2_resp_valid = 0;
    l2_resp = '0;
endtask

task automatic miss(input logic [31:0] address);
    id_t id;
    send_req(address, address ^ 32'h8a72_81f3);
    accept_line(address & 32'hffff_ffe0, id);
    reply(id, memory_line(address & 32'hffff_ffe0));
    receive_cpu(next_id);
endtask

task automatic hit(
    input logic [31:0] address,
    input logic [31:0] result,
    input access_size_t size = SIZE_WORD,
    input logic sign_extend = 0
);
    send_req(address, result, size, sign_extend);
    receive_cpu(next_id);
endtask

task automatic store_hit(
    input logic [31:0] address,
    input access_size_t size,
    input logic [31:0] data
);
    send_req(address, 0, size, 0, 1, data);
    receive_cpu(next_id);
endtask

task automatic no_issue(input int cycles);
    repeat (cycles) begin
        if (l2_req_valid || cpu_resp_valid) begin
            $fatal(1, "Unexpected request or early completion at %t", $time);
        end
        tick();
    end
endtask

initial begin
    clk = 0;
    reset = 1;
    cpu_req_valid = 0;
    cpu_req = '0;
    cpu_resp_ready = 0;
    l2_req_ready = 0;
    l2_resp_valid = 0;
    l2_resp = '0;
    tests_passed = 0;
    next_id = 8'h40;
    accepted = 0;
    returned = 0;
    issued = 0;
    completed = 0;
    cancelled_cpu = 0;
    cancelled_l2 = 0;
    cpu_count = 0;
    l2_count = 0;

    restart();
    miss(A);
    hit(A + 28, (A + 28) ^ 32'h8a72_81f3);
    passed("Cold miss, refill and hit");

    hit(A, 32'hffff_ffd3, SIZE_BYTE, 1);
    hit(A, 32'h0000_00d3, SIZE_BYTE);
    hit(A, 32'hffff_81d3, SIZE_HALF, 1);
    hit(A, 32'h0000_81d3, SIZE_HALF);
    hit(A + 2, 32'h0000_0a72, SIZE_HALF, 1);
    hit(A + 3, 32'h0000_000a, SIZE_BYTE, 1);
    store_hit(A + 31, SIZE_BYTE, 32'hdead_be81);
    hit(A + 28, 32'h8172_81cf);
    store_hit(A + 30, SIZE_HALF, 32'hffff_80a5);
    hit(A + 28, 32'h80a5_81cf);
    store_hit(A + 4, SIZE_WORD, 32'hc001_d00d);
    hit(A + 4, 32'hc001_d00d);
    passed("LB LBU LH LHU LW SB SH SW, sign extension and last-byte boundaries");

    modified = memory_line(A);
    modified[255:240] = 16'h80a5;
    modified[63:32] = 32'hc001_d00d;
    miss(B);
    begin
        send_req(C, C ^ 32'h8a72_81f3);
        accept_line(A, wb_id, 1, modified, 5);
        no_issue(3);
        reply(wb_id, '0);
        accept_line(C, first_id);
        if (first_id != wb_id) begin
            $fatal(1, "Write-back and refill IDs differ");
        end
        reply(first_id, memory_line(C));
        receive_cpu(next_id);
    end
    hit(B, B ^ 32'h8a72_81f3);
    miss(D); // C is clean and least recently used
    hit(B, B ^ 32'h8a72_81f3);
    passed("Dirty eviction, full block write-back, clean eviction and LRU");

    restart();
    send_req(A + 7, 0, SIZE_BYTE, 0, 1, 32'hbeef_00ac);
    accept_line(A, first_id);
    reply(first_id, memory_line(A));
    receive_cpu(next_id, 3);
    hit(A + 4, 32'hac72_81d7);
    send_req(B + 30, 0, SIZE_HALF, 0, 1, 32'hbeef_abcd);
    accept_line(B, first_id);
    reply(first_id, memory_line(B));
    receive_cpu(next_id);
    hit(B + 28, 32'habcd_89cf);
    modified = memory_line(A);
    modified[63:56] = 8'hac;
    send_req(C, 0, SIZE_WORD, 0, 1, 32'h1234_5678);
    accept_line(A, wb_id, 1, modified);
    reply(wb_id, '0);
    accept_line(C, first_id);
    reply(first_id, memory_line(C));
    receive_cpu(next_id);
    hit(C, 32'h1234_5678);
    hit(C + 8, (C + 8) ^ 32'h8a72_81f3);
    passed("Write-allocate SB SH SW, preserve untouched bytes and evict dirty store miss");

    restart();
    send_req(A, A ^ 32'h8a72_81f3);
    accept_line(A, first_id);
    send_req(A + 1, 32'hffff_ff81, SIZE_BYTE, 1);
    send_req(A + 2, 32'h0000_0a72, SIZE_HALF);
    send_req(A + 12, (A + 12) ^ 32'h8a72_81f3);
    send_req(A + 28, (A + 28) ^ 32'h8a72_81f3);
    repeat (5) begin
        if (cpu_req_ready || l2_req_valid || cpu_resp_valid ||
            dut.mshrs[0].request_count != 4) begin
            $fatal(1, "Full merge queue did not hold the fifth request");
        end
        tick();
    end
    reply(first_id, memory_line(A));
    receive_cpu(next_id - 4, 4);
    // The retried hit may pass older loads. The scoreboard checks all five IDs.
    repeat (4) begin
        while (!cpu_resp_valid) begin
            tick();
        end
        receive_cpu(cpu_resp.id);
    end
    passed("Four merged requests, fifth waits and retries without another refill");

    restart();
    miss(A);
    send_req(X, X ^ 32'h8a72_81f3);
    accept_line(X, first_id, 0, '0, 5);
    hit(A, A ^ 32'h8a72_81f3);
    send_req(Y, Y ^ 32'h8a72_81f3);
    if (MSHR_COUNT == 1) begin
        no_issue(6);
        reply(first_id, memory_line(X));
        receive_cpu(next_id - 2);
        accept_line(Y, second_id);
        reply(second_id, memory_line(Y));
        receive_cpu(next_id);
        passed("Hit-under-miss, one MSHR exhausted and reused");
    end
    else begin
        accept_line(Y, second_id);
        send_req(Z, Z ^ 32'h8a72_81f3);
        accept_line(Z, third_id);
        send_req(W, W ^ 32'h8a72_81f3);
        accept_line(W, fourth_id);
        if (l2_count != 4) begin
            $fatal(1, "Expected four outstanding transactions");
        end
        hit(A, A ^ 32'h8a72_81f3);
        send_req(B, B ^ 32'h8a72_81f3);
        no_issue(6);
        reply(third_id, memory_line(Z));
        receive_cpu(next_id - 3);
        accept_line(B, wb_id);
        if (wb_id != third_id) begin
            $fatal(1, "Released MSHR was not reused");
        end
        reply(fourth_id, memory_line(W));
        receive_cpu(next_id - 2);
        reply(second_id, memory_line(Y));
        receive_cpu(next_id - 4);
        reply(wb_id, memory_line(B));
        receive_cpu(next_id);
        reply(first_id, memory_line(X));
        receive_cpu(next_id - 6);
        passed("Four misses, hit-under-miss, miss-under-miss, exhaustion and out-of-order recovery");

        restart();
        miss(A);
        miss(B);
        send_req(C, C ^ 32'h8a72_81f3);
        accept_line(C, first_id);
        send_req(D, D ^ 32'h8a72_81f3);
        accept_line(D, second_id);
        send_req(A, A ^ 32'h8a72_81f3);
        no_issue(6);
        reply(second_id, memory_line(D));
        receive_cpu(next_id - 1);
        accept_line(A, third_id);
        reply(first_id, memory_line(C));
        receive_cpu(next_id - 2);
        reply(third_id, memory_line(A));
        receive_cpu(next_id);
        hit(C, C ^ 32'h8a72_81f3);
        passed("Reserved LRU fallback, both ways busy, third same-set miss recovers");

        restart();
        miss(A);
        miss(B);
        hit(A, A ^ 32'h8a72_81f3); // Make way 1 the LRU way
        send_req(C, C ^ 32'h8a72_81f3);
        accept_line(C, first_id);
        if (dut.mshrs[int'(first_id)].victim_way !== 1) begin
            $fatal(1, "Expected way 1 as the victim");
        end
        send_req(D, D ^ 32'h8a72_81f3);
        accept_line(D, second_id);
        if (dut.mshrs[int'(second_id)].victim_way !== 0) begin
            $fatal(1, "Expected alternate way 0");
        end
        reply(second_id, memory_line(D));
        reply(first_id, memory_line(C));
        receive_cpu(next_id, 5);
        receive_cpu(next_id - 1);
        hit(C, C ^ 32'h8a72_81f3);
        hit(D, D ^ 32'h8a72_81f3);
        passed("Reverse LRU fallback and consecutive same-set returns under CPU stalls");
    end

    restart();
    miss(A);
    send_req(X, 0, SIZE_WORD, 0, 0, 0, 1);
    accept_line(X, first_id);
    send_req(X + 4, 0, SIZE_WORD, 0, 0, 0, 1);
    no_issue(3);
    reply(first_id, '1, 1);
    receive_cpu(next_id - 1, 4);
    receive_cpu(next_id);
    miss(X);
    send_req(Y, 0, SIZE_WORD, 0, 1, 32'hffff_ffff, 1);
    accept_line(Y, first_id);
    reply(first_id, '1, 1);
    receive_cpu(next_id);
    miss(Y);
    passed("Merged load errors and store refill failure, retry original data");

    restart();
    miss(A);
    store_hit(A, SIZE_WORD, 32'h1122_3344);
    miss(B);
    modified = memory_line(A);
    modified[31:0] = 32'h1122_3344;
    send_req(C, 0, SIZE_WORD, 0, 0, 0, 1);
    accept_line(A, wb_id, 1, modified);
    send_req(A, 32'h1122_3344);
    no_issue(6);
    reply(wb_id, '0, 1);
    receive_cpu(next_id - 1);
    receive_cpu(next_id);
    hit(B, B ^ 32'h8a72_81f3);
    send_req(C, C ^ 32'h8a72_81f3);
    accept_line(A, wb_id, 1, modified);
    reply(wb_id, '0);
    accept_line(C, first_id);
    reply(first_id, memory_line(C));
    receive_cpu(next_id);
    passed("Failed write-back restores victim, waiting load gets dirty data and retry succeeds");

    restart();
    miss(A);
    store_hit(A, SIZE_WORD, 32'h1122_3344);
    miss(B);
    send_req(C, C ^ 32'h8a72_81f3);
    accept_line(A, wb_id, 1, modified);
    send_req(A, 32'h1122_3344);
    no_issue(5);
    reply(wb_id, '0);
    accept_line(C, first_id);
    if (MSHR_COUNT > 1) begin
        accept_line(A, second_id);
        reply(second_id, modified);
        receive_cpu(next_id);
        reply(first_id, memory_line(C));
        receive_cpu(next_id - 1);
    end
    else begin
        reply(first_id, memory_line(C));
        receive_cpu(next_id - 1);
        accept_line(A, second_id);
        reply(second_id, modified);
        receive_cpu(next_id);
    end
    passed("Dirty victim access waits for successful write-back");

    restart();
    miss(A);
    store_hit(A, SIZE_WORD, 32'h1122_3344);
    miss(B);
    send_req(C, 0, SIZE_WORD, 0, 0, 0, 1);
    accept_line(A, wb_id, 1, modified);
    reply(wb_id, '0);
    accept_line(C, first_id);
    reply(first_id, '1, 1);
    receive_cpu(next_id);
    hit(B, B ^ 32'h8a72_81f3);
    send_req(A, 32'h1122_3344);
    accept_line(A, first_id);
    reply(first_id, modified); // L2 retained the successful write-back
    receive_cpu(next_id);
    hit(A, 32'h1122_3344);
    passed("Failed refill after successful write-back, reload dirty bytes from L2");

    restart();
    send_req(A, A ^ 32'h8a72_81f3);
    accept_line(A, first_id);
    cpu_req = '0;
    cpu_req.id = next_id + 1'b1;
    cpu_req.address = A;
    cpu_req.write = 1;
    cpu_req.size = SIZE_WORD;
    cpu_req.write_data = 32'h7777_8888;
    cpu_req_valid = 1;
    #1;
    repeat (4) begin
        if (cpu_req_ready) begin
            $fatal(1, "Store passed a pending miss");
        end
        tick();
    end
    reply(first_id, memory_line(A));
    receive_cpu(next_id, 4);
    next_id++;
    expected[next_id].id = next_id;
    expected[next_id].read_data = 0;
    expected[next_id].error = 0;
    tick();
    cpu_req_valid = 0;
    cpu_req = '0;
    cpu_req.id = next_id + 1'b1;
    cpu_req.address = A;
    cpu_req.size = SIZE_WORD;
    cpu_req_valid = 1;
    expected[cpu_req.id].id = cpu_req.id;
    expected[cpu_req.id].error = 0;
    expected[cpu_req.id].read_data = 32'h7777_8888;
    receive_cpu(next_id, 5);
    next_id++;
    tick();
    cpu_req_valid = 0;
    cpu_req = '0;
    receive_cpu(next_id);
    passed("Held store waits for older response, younger load sees updated data");

    restart();
    send_req(A + 1, 0, SIZE_HALF, 0, 0, 0, 1);
    receive_cpu(next_id);
    send_req(A + 2, 0, SIZE_WORD, 0, 1, '1, 1);
    receive_cpu(next_id);
    miss(A);
    send_req(A + 31, 0, SIZE_HALF, 0, 1, '1, 1);
    receive_cpu(next_id);
    send_req(A + 3, 0, SIZE_WORD, 0, 0, 0, 1);
    receive_cpu(next_id);
    hit(A, A ^ 32'h8a72_81f3);
    passed("Misaligned loads and stores on misses and hits");

    restart();
    send_req(A, A ^ 32'h8a72_81f3);
    accept_line(A, first_id);
    l2_resp_valid = 1;
    l2_resp.source = SOURCE_ICACHE;
    l2_resp.id = first_id;
    #1;
    if (l2_resp_ready) begin
        $fatal(1, "Accepted instruction cache response");
    end
    l2_resp.source = SOURCE_DCACHE;
    l2_resp.id = 8'hff;
    #1;
    if (l2_resp_ready) begin
        $fatal(1, "Accepted unknown ID");
    end
    l2_resp_valid = 0;
    send_req(A + 4, (A + 4) ^ 32'h8a72_81f3);
    tick(); // Present response while lookup owns the array port
    l2_resp.id = first_id;
    #1;
    if (l2_resp_ready) begin
        $fatal(1, "Expected lookup conflict");
    end
    reply(first_id, memory_line(A));
    receive_cpu(next_id - 1, 5);
    receive_cpu(next_id);
    passed("L2 source and ID filtering, response held across lookup and CPU stalls");

    restart();
    miss(A);
    send_req(X, X ^ 32'h8a72_81f3);
    accept_line(X, first_id);
    send_req(A, A ^ 32'h8a72_81f3);
    repeat (2) begin
        tick();
    end
    reply(first_id, memory_line(X));
    receive_cpu(next_id, 5);
    receive_cpu(next_id - 1);
    hit(X, X ^ 32'h8a72_81f3);
    passed("Refill completes behind stalled CPU hit without overwriting the response");

    restart();
    send_req(A, A ^ 32'h8a72_81f3);
    accept_line(A, first_id);
    restart();
    no_issue(4);
    miss(A);
    send_req(A, A ^ 32'h8a72_81f3);
    repeat (3) begin
        tick();
    end
    restart();
    miss(A);
    passed("Reset cancels a miss and stalled hit, invalidates cached lines");


    if (accepted != returned + cancelled_cpu || issued != completed + cancelled_l2 ||
        cancelled_cpu != 2 || cancelled_l2 != 1) begin
        $fatal(1, "Unbalanced transactions");
    end
    $display("PASS MSHRs=%0d groups=%0d CPU accepted=%0d returned=%0d reset=%0d L2 issued=%0d completed=%0d reset=%0d",
        MSHR_COUNT, tests_passed, accepted, returned, cancelled_cpu, issued, completed, cancelled_l2);
    $finish;
end
endmodule
