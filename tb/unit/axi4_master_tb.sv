`timescale 1ns/1ps

module axi4_master_tb
    import cache_pkg::*;
#(
    parameter int MAX_OUTSTANDING = L2_MSHRS
);

logic clk;
logic reset;

// L2 interface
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

// AXI read channels
logic axi_arvalid;
logic axi_arready;
logic [REQ_ID_WIDTH-1:0] axi_arid;
logic [ADDR_WIDTH-1:0] axi_araddr;
logic [7:0] axi_arlen;
logic [2:0] axi_arsize;
logic [1:0] axi_arburst;
logic axi_arlock;
logic [3:0] axi_arcache;
logic [2:0] axi_arprot;
logic [3:0] axi_arqos;
logic axi_rvalid;
logic axi_rready;
logic [REQ_ID_WIDTH-1:0] axi_rid;
logic [63:0] axi_rdata;
logic [1:0] axi_rresp;
logic axi_rlast;

// AXI write channels
logic axi_awvalid;
logic axi_awready;
logic [REQ_ID_WIDTH-1:0] axi_awid;
logic [ADDR_WIDTH-1:0] axi_awaddr;
logic [7:0] axi_awlen;
logic [2:0] axi_awsize;
logic [1:0] axi_awburst;
logic axi_awlock;
logic [3:0] axi_awcache;
logic [2:0] axi_awprot;
logic [3:0] axi_awqos;
logic axi_wvalid;
logic axi_wready;
logic [63:0] axi_wdata;
logic [7:0] axi_wstrb;
logic axi_wlast;
logic axi_bvalid;
logic axi_bready;
logic [REQ_ID_WIDTH-1:0] axi_bid;
logic [1:0] axi_bresp;

axi4_master #(.MAX_OUTSTANDING(MAX_OUTSTANDING)) dut (.*);

typedef logic [7:0] id_t;
typedef logic [255:0] line_t;
localparam logic [31:0] BASE = 32'h8000_0000;

function automatic line_t pattern(input logic [31:0] addr);
    line_t line;
    for (int i = 0; i < 8; i++) begin
        line[i*32 +: 32] = (addr + i*4) ^ 32'hdc7b_2651;
    end
    return line;
endfunction

// Transaction scoreboard indexed by the original L2 ID
bit live [0:255];
bit write [0:255];
bit addressed [0:255];
bit done [0:255];
bit error [0:255];
logic [31:0] addr [0:255];
line_t data [0:255];
line_t result [0:255];
integer beats [0:255];
integer due [0:255];

// Independent memory and expected readback data
line_t memory [0:255];
line_t reference [0:255];
line_t write_buffer [0:255];
id_t w_owner;

// Reconstruct first-free allocation and circular completion order
integer slots [0:MAX_OUTSTANDING-1];
integer cursor;
integer response_id;
integer cycles;
integer tests;
integer requests;
integer responses;
integer cancelled;
integer outstanding;
integer peak;
integer peak_reads;
integer peak_writes;
integer ar_count;
integer aw_count;
integer w_count;
integer r_count;
integer b_count;
integer simultaneous;
integer read_faults;
integer write_faults;
integer interleaves;
integer stalls;
integer bad_lengths;
integer seed;
integer count;
integer baseline;
integer start_requests;
integer start_responses;
id_t previous_read;
bit reading;
bit random_mode;
bit hold_ar;
bit hold_aw;
bit hold_w;
bit hold_resp;

always #5 clk = ~clk;

initial begin
    #2000000;
    $fatal(1, "Watchdog: group %0d outstanding=%0d", tests+1, outstanding);
end

// Check all payload fields until the corresponding handshake
`define CHECK_STALL(valid, ready, payload) \
    assert property (@(posedge clk) disable iff (reset) \
        valid && !ready |=> valid && $stable(payload)) \
        else $fatal(1, "Payload changed while stalled at %t", $time);

`CHECK_STALL(axi_arvalid, axi_arready, {axi_arid, axi_araddr, axi_arlen, axi_arsize,
    axi_arburst, axi_arlock, axi_arcache, axi_arprot, axi_arqos})
`CHECK_STALL(axi_awvalid, axi_awready, {axi_awid, axi_awaddr, axi_awlen, axi_awsize,
    axi_awburst, axi_awlock, axi_awcache, axi_awprot, axi_awqos})
`CHECK_STALL(axi_wvalid, axi_wready, {axi_wdata, axi_wstrb, axi_wlast})
`CHECK_STALL(mem_resp_valid, mem_resp_ready, {mem_resp_id, mem_resp_data, mem_resp_error})
`CHECK_STALL(mem_req_valid, mem_req_ready, {mem_req_id, mem_req_addr, mem_req_write, mem_req_data})
`CHECK_STALL(axi_rvalid, axi_rready, {axi_rid, axi_rdata, axi_rresp, axi_rlast})
`CHECK_STALL(axi_bvalid, axi_bready, {axi_bid, axi_bresp})
`undef CHECK_STALL

always @(posedge clk) begin
    int free_slot;
    int winner;
    int idx;
    int id;
    int reads_waiting;
    int writes_waiting;
    if (reset) begin
        cancelled += outstanding;
        outstanding = 0;
        response_id = -1;
        cursor = 0;
        reading = 0;
        for (int i = 0; i < MAX_OUTSTANDING; i++) begin
            slots[i] = -1;
        end
        for (int i = 0; i < 256; i++) begin
            live[i] = 0;
            done[i] = 0;
            memory[i] = pattern(BASE + i*32);
            reference[i] = memory[i];
        end
    end
    else begin
        cycles++;
        free_slot = -1;
        winner = -1;
        reads_waiting = 0;
        writes_waiting = 0;
        for (int i = 0; i < MAX_OUTSTANDING; i++) begin
            if (slots[i] < 0 && free_slot < 0) begin
                free_slot = i;
            end
            idx = (cursor+i) % MAX_OUTSTANDING;
            id = slots[idx];
            if (id >= 0) begin
                if (winner < 0 && id != response_id && done[id]) begin
                    winner = idx;
                end
                if (addressed[id] && !done[id]) begin
                    if (!write[id]) begin
                        reads_waiting++;
                    end
                    else if (beats[id] == 4) begin
                        writes_waiting++;
                    end
                end
            end
        end
        if (reads_waiting > peak_reads) begin
            peak_reads = reads_waiting;
        end
        if (writes_waiting > peak_writes) begin
            peak_writes = writes_waiting;
        end

        // The response register holds its slot until L2 accepts the result
        if (mem_resp_valid !== (response_id >= 0)) begin
            $fatal(1, "Response valid mismatch at cycle %0d expected ID %0d", cycles, response_id);
        end
        if (mem_resp_valid) begin
            id = int'(mem_resp_id);
            if (id != response_id || !live[id] || !done[id] ||
                mem_resp_data !== result[id] || mem_resp_error !== error[id]) begin
                $fatal(1, "Bad response ID %0d expected %0d data %h expected %h error %b expected %b",
                    id, response_id, mem_resp_data, result[id], mem_resp_error, error[id]);
            end
            if (mem_resp_ready) begin
                live[id] = 0;
                for (int i = 0; i < MAX_OUTSTANDING; i++) begin
                    if (slots[i] == id) begin
                        slots[i] = -1;
                    end
                end
                outstanding--;
                responses++;
            end
        end
        if (!mem_resp_valid || mem_resp_ready) begin
            response_id = -1;
            if (winner >= 0) begin
                response_id = slots[winner];
                cursor = (winner + 1) % MAX_OUTSTANDING;
            end
        end

        if (axi_arvalid) begin
            id = int'(axi_arid);
            if (!live[id] || write[id] || addressed[id] || done[id] ||
                axi_araddr !== addr[id] || axi_araddr[4:0] != 0 ||
                {axi_arlen, axi_arsize, axi_arburst, axi_arlock, axi_arcache,
                 axi_arprot, axi_arqos} !== {8'd3, 3'd3, 2'b01, 1'b0, 4'b0011, 3'b0, 4'b0}) begin
                $fatal(1, "Bad AR burst ID %0d at %h", id, axi_araddr);
            end
            if (axi_arready) begin
                addressed[id] = 1;
                ar_count++;
            end
        end
        if (axi_awvalid) begin
            id = int'(axi_awid);
            if (!live[id] || !write[id] || addressed[id] || done[id] ||
                axi_awaddr !== addr[id] || axi_awaddr[4:0] != 0 ||
                {axi_awlen, axi_awsize, axi_awburst, axi_awlock, axi_awcache,
                 axi_awprot, axi_awqos} !== {8'd3, 3'd3, 2'b01, 1'b0, 4'b0011, 3'b0, 4'b0}) begin
                $fatal(1, "Bad AW burst ID %0d at %h", id, axi_awaddr);
            end
            if (axi_awready) begin
                addressed[id] = 1;
                aw_count++;
            end
        end
        if (axi_wvalid) begin
            id = int'(w_owner);
            if (!live[id] || !write[id] || done[id] || beats[id] >= 4 ||
                axi_wdata !== data[id][beats[id]*64 +: 64] ||
                axi_wstrb !== 8'hff || axi_wlast !== (beats[id] == 3)) begin
                $fatal(1, "Incorrect W payload for ID %0d beat %0d", id, beats[id]);
            end
            if (axi_wready) begin
                write_buffer[id][beats[id]*64 +: 64] = axi_wdata;
                beats[id]++;
                w_count++;
            end
        end

        // Injected unknown IDs must have no effect on active transactions
        if (axi_rvalid && axi_rready) begin
            id = int'(axi_rid);
            if (live[id] && !write[id] && addressed[id] && !done[id]) begin
                if (reading && previous_read != axi_rid && !done[previous_read]) begin
                    interleaves++;
                end
                previous_read = axi_rid;
                reading = 1;
                if (beats[id] < 4) begin
                    if (axi_rdata !== reference[addr[id][12:5]][beats[id]*64 +: 64]) begin
                        $fatal(1, "Memory model data mismatch");
                    end
                    result[id][beats[id]*64 +: 64] = axi_rdata;
                end
                if (axi_rresp != 0 || axi_rlast != (beats[id] == 3)) begin
                    error[id] = 1;
                end
                if (axi_rresp != 0) begin
                    read_faults++;
                end
                if (axi_rlast) begin
                    if (beats[id] != 3) begin
                        bad_lengths++;
                    end
                    done[id] = 1;
                end
                beats[id]++;
                r_count++;
            end
        end
        if (axi_bvalid && axi_bready) begin
            id = int'(axi_bid);
            if (live[id] && write[id] && addressed[id] && beats[id] == 4 && !done[id]) begin
                error[id] = axi_bresp != 0;
                done[id] = 1;
                if (error[id]) begin
                    write_faults++;
                end
                else begin
                    memory[addr[id][12:5]] = write_buffer[id];
                    reference[addr[id][12:5]] = data[id];
                end
                b_count++;
            end
        end
        if (axi_rvalid && axi_rready && axi_bvalid && axi_bready &&
            live[axi_rid] && !write[axi_rid] && addressed[axi_rid] &&
            live[axi_bid] && write[axi_bid] && addressed[axi_bid] && beats[axi_bid] == 4) begin
            simultaneous++;
        end

        if (mem_req_valid && mem_req_ready) begin
            id = int'(mem_req_id);
            if (live[id] || free_slot < 0 || outstanding >= MAX_OUTSTANDING) begin
                $fatal(1, "Premature ID reuse or table overflow ID %0d", id);
            end
            slots[free_slot] = id;
            live[id] = 1;
            write[id] = mem_req_write;
            addr[id] = mem_req_addr;
            data[id] = mem_req_data;
            addressed[id] = 0;
            beats[id] = 0;
            done[id] = |mem_req_addr[4:0];
            error[id] = done[id];
            result[id] = '0;
            due[id] = cycles + $urandom_range(15, 2);
            if (mem_req_write && !done[id]) begin
                w_owner = mem_req_id;
                write_buffer[id] = '0;
            end
            outstanding++;
            requests++;
            if (outstanding > peak) begin
                peak = outstanding;
            end
        end
        if ((axi_arvalid && !axi_arready) || (axi_awvalid && !axi_awready) ||
            (axi_wvalid && !axi_wready) || (mem_resp_valid && !mem_resp_ready)) begin
            stalls++;
        end
    end
end

// Random memory model. AW and W may arrive in either order.
// Schedule read beats and write acknowledgments independently by ID.
always @(negedge clk) begin
    int start;
    int id;
    if (reset) begin
        axi_arready = 0;
        axi_awready = 0;
        axi_wready = 0;
        axi_rvalid = 0;
        axi_bvalid = 0;
        mem_resp_ready = 0;
    end
    else begin
        axi_arready = !hold_ar && (!random_mode || $urandom_range(2) != 0);
        axi_awready = !hold_aw && (!random_mode || $urandom_range(2) != 0);
        axi_wready = !hold_w && (!random_mode || $urandom_range(2) != 0);
        mem_resp_ready = !hold_resp && (!random_mode || $urandom_range(3) == 0);
        if (axi_rvalid && axi_rready) begin
            axi_rvalid = 0;
        end
        if (axi_bvalid && axi_bready) begin
            axi_bvalid = 0;
        end
        if (random_mode) begin
            start = $urandom_range(MAX_OUTSTANDING-1);
            for (int i = 0; i < MAX_OUTSTANDING; i++) begin
                id = slots[(start+i) % MAX_OUTSTANDING];
                if (id >= 0 && addressed[id] && !done[id] && due[id] <= cycles) begin
                    if (!write[id] && !axi_rvalid && $urandom_range(3) != 0) begin
                        axi_rvalid = 1;
                        axi_rid = id_t'(id);
                        axi_rdata = memory[addr[id][12:5]][beats[id]*64 +: 64];
                        axi_rlast = beats[id] == 3;
                        axi_rresp = $urandom_range(63) == 0 ? 2'b10 : 2'b00;
                    end
                    if (write[id] && beats[id] == 4 && !axi_bvalid && $urandom_range(3) != 0) begin
                        axi_bvalid = 1;
                        axi_bid = id_t'(id);
                        axi_bresp = $urandom_range(31) == 0 ? 2'b11 : 2'b00;
                    end
                end
            end
        end
    end
end

// Sample after the memory driver and DUT have settled
task automatic tick;
    @(negedge clk);
    #1;
endtask

task automatic restart;
    reset = 1;
    hold_ar = 0;
    hold_aw = 0;
    hold_w = 0;
    hold_resp = 0;
    random_mode = 0;
    tick();
    if (mem_req_ready || mem_resp_valid || axi_arvalid || axi_awvalid ||
        axi_wvalid || axi_rready || axi_bready) begin
        $fatal(1, "Reset failed");
    end
    reset = 0;
    tick();
endtask

task automatic issue(
    input id_t id,
    input bit store = 0,
    input logic [31:0] address = BASE + int'(id)*32,
    input line_t payload = '0
);
    mem_req_valid = 1;
    mem_req_id = id;
    mem_req_addr = address;
    mem_req_write = store;
    mem_req_data = payload;
    #1;
    while (!mem_req_ready) begin
        tick();
    end
    tick();
    mem_req_valid = 0;
endtask

task automatic wait_address(input id_t id);
    while (!addressed[id] || (write[id] && beats[id] != 4)) begin
        tick();
    end
endtask

task automatic read_beat(input id_t id, input bit last, input logic [1:0] status = 0);
    axi_rvalid = 1;
    axi_rid = id;
    axi_rdata = beats[id] < 4 ? memory[addr[id][12:5]][beats[id]*64 +: 64] : '1;
    axi_rlast = last;
    axi_rresp = status;
    #1;
    while (!axi_rready) begin
        tick();
    end
    tick();
endtask

task automatic read_burst(input id_t id, input int length = 4, input int fault = -1);
    wait_address(id);
    for (int i = 0; i < length; i++) begin
        read_beat(id, i == length-1, i == fault ? 2'b10 : 2'b00);
    end
endtask

task automatic ack(input id_t id, input logic [1:0] status = 0);
    wait_address(id);
    axi_bvalid = 1;
    axi_bid = id;
    axi_bresp = status;
    tick();
endtask

task automatic drain;
    while (outstanding != 0) begin
        tick();
    end
    repeat (3) begin
        if (mem_resp_valid || axi_arvalid || axi_awvalid || axi_wvalid) begin
            $fatal(1, "Extra output after retirement");
        end
        tick();
    end
endtask

task automatic passed(input string name);
    drain();
    tests++;
    $display("PASS %0d: %s", tests, name);
endtask

initial begin
    clk = 0;
    reset = 1;
    mem_req_valid = 0;
    mem_req_addr = '0;
    mem_req_id = '0;
    mem_req_write = 0;
    mem_req_data = '0;
    axi_rvalid = 0;
    axi_rid = 0;
    axi_rdata = '0;
    axi_rresp = 0;
    axi_rlast = 0;
    axi_bvalid = 0;
    axi_bid = 0;
    axi_bresp = 0;
    seed = 2026;
    count = 2000;
    void'($value$plusargs("seed=%d", seed));
    void'($value$plusargs("count=%d", count));
    void'($urandom(seed));
    restart();

    issue(8'hff, 0, 32'hffff_ffe0);
    read_burst(8'hff);
    passed("Cold read at the last aligned 32-bit address");

    hold_w = 1;
    tick();
    issue(11, 1, BASE+32, ~pattern(BASE));
    repeat (6) begin
        tick();
    end
    if (!addressed[11] || beats[11] != 0) begin
        $fatal(1, "AW failed to run ahead of W");
    end
    hold_w = 0;
    ack(11);
    drain();
    issue(11, 0, BASE+32);
    read_burst(11);
    passed("Address first, stalled W, full strobes and readback");

    hold_aw = 1;
    tick();
    issue(17, 1, BASE+64, pattern(32'h1234_5678));
    repeat (7) begin
        tick();
    end
    if (addressed[17] || beats[17] != 4 || !axi_awvalid) begin
        $fatal(1, "W did not finish before AW");
    end
    hold_aw = 0;
    ack(17);
    passed("All four data beats before address acceptance");

    baseline = ar_count + aw_count + w_count;
    issue(3, 0, BASE+1);
    issue(4, 1, BASE+16, '1);
    issue(5, 0, BASE+31);
    drain();
    if (baseline != ar_count + aw_count + w_count) begin
        $fatal(1, "Misaligned access issued AXI traffic");
    end
    passed("Misaligned reads and writes rejected locally");

    issue(6);
    read_burst(6, 4, 1);
    drain();
    issue(7, 1, BASE+128, '1);
    ack(7, 2'b11);
    drain();
    issue(8, 0, BASE+128);
    read_burst(8);
    passed("Sticky read error and failed write acknowledgment");

    issue(8'h81);
    read_burst(8'h81, 2);
    drain();
    issue(8'h81);
    read_burst(8'h81, 9);
    drain();
    issue(8'h81);
    read_burst(8'h81);
    passed("Early and late RLAST, bounded assembly and ID reuse");

    issue(63);
    wait_address(63);
    axi_bid = 63; // Wrong channel
    axi_bvalid = 1;
    axi_rid = 62; // Unknown ID
    axi_rvalid = 1;
    axi_rlast = 1;
    tick();
    repeat (4) begin
        tick();
    end
    read_burst(63);
    drain();
    issue(64, 1, BASE, '1);
    wait_address(64);
    axi_bid = 65;
    axi_bvalid = 1;
    axi_rid = 64;
    axi_rvalid = 1;
    tick();
    ack(64);
    passed("Unknown and wrong-channel responses ignored");

    // Keep the duplicate valid until the first response has retired
    hold_resp = 1;
    tick();
    issue(44);
    wait_address(44);
    mem_req_valid = 1;
    mem_req_id = 44;
    mem_req_addr = BASE;
    mem_req_write = 1;
    mem_req_data = ~pattern(BASE);
    read_burst(44);
    repeat (8) begin
        if (mem_req_ready || !live[44]) begin
            $fatal(1, "Duplicate ID accepted before L2 retirement");
        end
        tick();
    end
    hold_resp = 0;
    while (!mem_req_ready) begin
        tick();
    end
    tick();
    mem_req_valid = 0;
    ack(44);
    passed("Duplicate ID blocked across response stalls, then reused");

    hold_ar = 1;
    tick();
    issue(1);
    repeat (5) begin
        tick();
    end
    if (!axi_arvalid) begin
        $fatal(1, "Missing stalled AR");
    end
    hold_ar = 0;
    read_burst(1);
    passed("AR backpressure");

    hold_resp = 1;
    tick();
    for (int i = 0; i < MAX_OUTSTANDING; i++) begin
        issue(id_t'(80+i));
    end
    wait_address(id_t'(79+MAX_OUTSTANDING));
    if (outstanding != MAX_OUTSTANDING) begin
        $fatal(1, "Table did not fill");
    end
    mem_req_valid = 1;
    mem_req_id = 200;
    mem_req_addr = BASE+6400;
    for (int beat = 0; beat < 4; beat++) begin
        for (int i = MAX_OUTSTANDING-1; i >= 0; i--) begin
            read_beat(id_t'(80+i), beat == 3);
            if (mem_req_ready) begin
                $fatal(1, "Accepted request while table full");
            end
        end
    end
    repeat (6) begin
        tick();
    end
    if (int'(mem_resp_id) != 79 + MAX_OUTSTANDING || !mem_resp_valid) begin
        $fatal(1, "First out-of-order completion lost");
    end
    hold_resp = 0;
    while (!mem_req_ready) begin
        tick();
    end
    tick();
    mem_req_valid = 0;
    read_burst(200);
    passed("Full read table, reverse interleaving, circular arbitration and reuse");

    for (int i = 0; i < MAX_OUTSTANDING; i++) begin
        issue(id_t'(100+i), 1, BASE+i*32, pattern(i));
    end
    wait_address(id_t'(99+MAX_OUTSTANDING));
    for (int i = MAX_OUTSTANDING-1; i >= 0; i--) begin
        ack(id_t'(100+i));
    end
    passed("All write responses outstanding, newest acknowledgment first");

    if (MAX_OUTSTANDING > 1) begin
        hold_aw = 1;
        tick();
        issue(21, 1, BASE+96, '1);
        issue(22);
        wait_address(22);
        repeat (3) begin
            read_beat(22, 0);
        end
        hold_aw = 0;
        wait_address(21);
        hold_resp = 1;
        tick();
        axi_bvalid = 1;
        axi_bid = 21;
        axi_bresp = 0;
        read_beat(22, 1);
        if (!done[21] || !done[22]) begin
            $fatal(1, "Concurrent completions lost");
        end
        repeat (6) begin
            tick();
        end
        hold_resp = 0;
        passed("Parallel read and write, concurrent final R and B with L2 stalled");
    end

    issue(19);
    wait_address(19);
    read_beat(19, 0);
    if (MAX_OUTSTANDING > 1) begin
        issue(20, 1, BASE+96, '1);
    end
    restart();
    issue(19);
    read_burst(19);
    passed("Reset clears partial bursts and releases IDs");

    hold_resp = 1;
    tick();
    issue(9, 0, BASE+3);
    repeat (4) begin
        tick();
    end
    if (!mem_resp_valid || !mem_resp_error) begin
        $fatal(1, "Missing pending local error");
    end
    restart();
    issue(9);
    read_burst(9);
    passed("Reset flushes a buffered response under backpressure");

    random_mode = 1;
    start_requests = requests;
    start_responses = responses;
    for (int i = 0; i < count; i++) begin
        id_t id;
        line_t line;
        id = id_t'($urandom_range(31));
        for (int j = 0; j < 8; j++) begin
            line[j*32 +: 32] = $urandom;
        end
        issue(id, $urandom_range(1) == 1, BASE + int'(id)*32, line);
    end
    drain();
    random_mode = 0;
    if (requests-start_requests != count || responses-start_responses != count) begin
        $fatal(1, "Random traffic imbalance");
    end
    passed("Random traffic, response delays, errors, reordering and independent stalls");

    if (requests != responses + cancelled || outstanding != 0 ||
        cancelled != (MAX_OUTSTANDING == 1 ? 2 : 3) ||
        read_faults == 0 || write_faults == 0 ||
        peak != MAX_OUTSTANDING || peak_reads != MAX_OUTSTANDING ||
        peak_writes != MAX_OUTSTANDING || bad_lengths != 2 || stalls == 0 ||
        (MAX_OUTSTANDING > 1 && (interleaves == 0 || simultaneous == 0))) begin
        $fatal(1, "Incomplete coverage or transaction imbalance");
    end
    $display("PASS limit=%0d groups=%0d requests=%0d responses=%0d cancelled=%0d peak=%0d peak_reads=%0d peak_writes=%0d",
        MAX_OUTSTANDING, tests, requests, responses, cancelled, peak, peak_reads, peak_writes);
    $display("AR=%0d AW=%0d W=%0d R=%0d B=%0d stall_cycles=%0d interleaved=%0d concurrent_R_B=%0d",
        ar_count, aw_count, w_count, r_count, b_count, stalls, interleaves, simultaneous);
    $display("seed=%0d random_requests=%0d R_errors=%0d B_errors=%0d malformed=%0d",
        seed, count, read_faults, write_faults, bad_lengths);
    $finish;
end
endmodule
