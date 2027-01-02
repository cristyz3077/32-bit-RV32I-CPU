`timescale 1ns/1ps

module memory_subsystem_tb
    import cache_pkg::*;
#(
    parameter int L1D_MSHR_COUNT = 4,
    parameter int L2_MSHR_COUNT = 8,
    parameter int AXI_OUTSTANDING = 8
);

    logic clk;
    logic reset;
    logic prefetch_enable;

    // CPU instruction interface
    logic cpu_i_req_valid;
    logic cpu_i_req_ready;
    cache_req_t cpu_i_req;

    logic cpu_i_resp_valid;
    logic cpu_i_resp_ready;
    cache_resp_t cpu_i_resp;

    // CPU data interface
    logic cpu_d_req_valid;
    logic cpu_d_req_ready;
    cache_req_t cpu_d_req;

    logic cpu_d_resp_valid;
    logic cpu_d_resp_ready;
    cache_resp_t cpu_d_resp;

    // AXI read address channel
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

    // AXI read data channel
    logic axi_rvalid;
    logic axi_rready;
    logic [REQ_ID_WIDTH-1:0] axi_rid;
    logic [63:0] axi_rdata;
    logic [1:0] axi_rresp;
    logic axi_rlast;

    // AXI write address channel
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

    // AXI write data channel
    logic axi_wvalid;
    logic axi_wready;
    logic [63:0] axi_wdata;
    logic [7:0] axi_wstrb;
    logic axi_wlast;

    // AXI write response channel
    logic axi_bvalid;
    logic axi_bready;
    logic [REQ_ID_WIDTH-1:0] axi_bid;
    logic [1:0] axi_bresp;

    memory_subsystem #(
        .L1D_MSHR_COUNT(L1D_MSHR_COUNT),
        .L2_MSHR_COUNT(L2_MSHR_COUNT),
        .AXI_OUTSTANDING(AXI_OUTSTANDING)
    ) dut (.*);

    localparam logic [31:0] CODE = 32'h0000_0000;
    localparam logic [31:0] DATA = 32'h0002_0000;
    localparam logic [31:0] NO_FAULT = 32'hffff_ffff;
    localparam int WORDS = 65536;

    typedef logic [REQ_ID_WIDTH-1:0] id_t;
    typedef logic [63:0] beat_t;
    typedef logic [LINE_BITS-1:0] block_t;

    // Only the CPU updates the reference. Only AXI writes update the backing store.
    logic [31:0] reference [0:WORDS-1];
    beat_t memory [0:WORDS/2-1];
    block_t published [0:WORDS/8-1]; // Most recent CPU bytes sent to L2
    block_t victim_image [0:255]; // Freeze the version selected for eviction
    logic [31:0] victim_address [0:255];

    function automatic logic [31:0] initial_word(input int word_index);
        return (word_index * 32'h9e37_79b9) ^ 32'h835a_d137;
    endfunction

    function automatic logic aligned(input cache_req_t req);
        case (req.size)
            SIZE_BYTE: return 1;
            SIZE_HALF: return !req.address[0];
            SIZE_WORD: return req.address[1:0] == 0;
            default: return 0;
        endcase
    endfunction

    // Build loads from the addressed bytes, independently of the RTL line shifter
    function automatic logic [31:0] load_word(input cache_req_t req);
        logic [31:0] word;
        logic [7:0] byte_value;
        logic [15:0] half_value;
        word = reference[req.address[17:2]];
        byte_value = word[req.address[1:0]*8 +: 8];
        half_value = word[req.address[1]*16 +: 16];
        case (req.size)
            SIZE_BYTE: return req.sign_extend ? 32'($signed(byte_value)) : 32'(byte_value);
            SIZE_HALF: return req.sign_extend ? 32'($signed(half_value)) : 32'(half_value);
            default: return word;
        endcase
    endfunction

    function automatic cache_req_t request(
        input logic [31:0] addr,
        input access_size_t size = SIZE_WORD,
        input bit store = 0,
        input logic [31:0] value = 0,
        input bit sext = 0
    );
        cache_req_t req;
        req = '0;
        req.address = addr;
        req.size = size;
        req.write = store;
        req.write_data = value;
        req.sign_extend = sext;
        return req;
    endfunction

    bit random_stalls;
    bit hold_reads;
    bit reverse_order;
    logic [31:0] read_fault;
    logic [31:0] write_fault;
    bit read_live [0:255];
    logic [31:0] read_addr [0:255];
    int due [0:255];
    int order_num [0:255];
    int read_beat [0:255];
    int aw_queue [0:255];
    block_t w_queue [0:255];
    int aw_head;
    int aw_tail;
    int w_head;
    int w_tail;
    int w_beat;
    bit ack_live [0:255];
    int ack_due [0:255];
    bit ack_error [0:255];
    bit read_taken;
    bit ack_taken;
    int reads;
    int writes;
    int r_errors;
    int b_errors;
    int writebacks;
    int reversed;
    int concurrent;
    int matching_ids;
    int duplicate_ids;
    int cycles;
    int last_event;
    int tests;
    int seed;
    int count;

    bit busy [0:1][0:255];
    int issued_at [0:1][0:255];
    cache_req_t original [0:1][0:255];
    logic [31:0] expected [0:1][0:255];
    bit expect_error [0:1][0:255];
    bit took_i;
    bit took_d;
    bit want_i_error;
    bit want_d_error;
    id_t i_id;
    id_t d_id;
    int pending [0:1];
    int issued [0:1];
    int finished [0:1];
    int cancelled [0:1];
    int errors [0:1];
    int latency [0:1];
    int longest [0:1];
    int shortest [0:1];
    int hits [0:2];
    int misses [0:2];
    int merged;
    int l2_merged;
    int i_buffer;
    int spec_alloc;
    int spec_installed;
    int peak_d;
    int peak_l2;
    int peak_axi;
    int peak_bus;
    int axi_live;
    int bus_live;
    int ar_stalls;
    int aw_stalls;
    int w_stalls;
    int cpu_stalls;
    int d_full;
    int l2_full;
    int conflicts;
    int hit_under;
    int cancelled_axi;
    int completed_axi;
    int started_axi;
    bit first_d_lookup;
    bit mem_active [0:255];
    bit line_active [0:511];
    integer line_count;
    logic [31:0] watched;
    int watched_reads;
    int watched_writes;
    int watched_l1_writes;

    always #5 clk = ~clk;

    `define STABLE(v,r,p) \
        assert property (@(posedge clk) disable iff (reset) \
            v && !r |=> v && $stable(p)) \
            else $fatal(1, "Payload changed during stall at %t", $time);

    `STABLE(axi_arvalid, axi_arready, {axi_arid, axi_araddr, axi_arlen, axi_arsize, axi_arburst})
    `STABLE(axi_awvalid, axi_awready, {axi_awid, axi_awaddr, axi_awlen, axi_awsize, axi_awburst})
    `STABLE(axi_wvalid, axi_wready, {axi_wdata, axi_wstrb, axi_wlast})
    `STABLE(axi_rvalid, axi_rready, {axi_rid, axi_rdata, axi_rresp, axi_rlast})
    `STABLE(axi_bvalid, axi_bready, {axi_bid, axi_bresp})
    `STABLE(cpu_i_resp_valid, cpu_i_resp_ready, cpu_i_resp)
    `STABLE(cpu_d_resp_valid, cpu_d_resp_ready, cpu_d_resp)
    `STABLE(dut.l2_req_valid, dut.l2_req_ready, dut.l2_req)
    `STABLE(dut.l2_resp_valid, dut.l2_resp_ready, dut.l2_resp)
    `STABLE(dut.mem_req_valid, dut.mem_req_ready,
        {dut.mem_req_id, dut.mem_req_addr, dut.mem_req_write, dut.mem_req_data})
    `undef STABLE

    // CPU reference checks, keyed separately for the two interfaces
    task automatic observe_request(input bit port, input cache_req_t req, input bit fault);
        // A directed merge test reads a single immutable code block through both ports
        if (busy[port][req.id] || req.address[31:18] != 0 ||
            (req.address[17] != port && !(port && !req.write && req.address[31:5] == 27'hd0))) begin
            $fatal(1, "Duplicate ID or incorrect region %h", req);
        end
        busy[port][req.id] = 1;
        original[port][req.id] = req;
        issued_at[port][req.id] = cycles;
        expect_error[port][req.id] = fault || !aligned(req) ||
            (!port && (req.write || req.size != SIZE_WORD));
        expected[port][req.id] = req.write ? 0 : load_word(req);
        if (busy[!port][req.id]) begin
            matching_ids++;
        end
        pending[port]++;
        issued[port]++;
    endtask

    task automatic check_response(input bit port, input cache_resp_t resp);
        cache_req_t req;
        int delay_cycles;
        int index;
        req = original[port][resp.id];
        if (!busy[port][resp.id] || resp.error !== expect_error[port][resp.id] ||
            (!resp.error && resp.read_data !== expected[port][resp.id])) begin
            $fatal(1, "Cycle %0d group %0d port %0d ID %0d addr %h size %d write %b data %h expected %h error %b expected %b",
                cycles, tests+1, port, resp.id, req.address, req.size, req.write,
                resp.read_data, expected[port][resp.id], resp.error, expect_error[port][resp.id]);
        end
        if (resp.error) begin
            errors[port]++;
        end
        else if (req.write) begin
            index = int'(req.address[17:2]);
            for (int j = 0; j < (1 << int'(req.size)); j++) begin
                reference[index][(int'(req.address[1:0])+j)*8 +: 8] = req.write_data[j*8 +: 8];
            end
        end
        delay_cycles = cycles - issued_at[port][resp.id];
        latency[port] += delay_cycles;
        if (delay_cycles > longest[port]) begin
            longest[port] = delay_cycles;
        end
        if (delay_cycles < shortest[port]) begin
            shortest[port] = delay_cycles;
        end
        busy[port][resp.id] = 0;
        pending[port]--;
        finished[port]++;
        last_event = cycles;
    endtask

    // Compare valid line transfers and track the arbiter's two ID namespaces
    always @(posedge clk) begin
        int key;
        if (reset) begin
            for (int p = 0; p < 2; p++) begin
                cancelled[p] += pending[p];
                pending[p] = 0;
                for (int i = 0; i < 256; i++) begin
                    busy[p][i] = 0;
                end
            end
            for (int i = 0; i < 512; i++) begin
                line_active[i] = 0;
            end
            line_count = 0;
            watched_l1_writes = 0;
            first_d_lookup = 0;
            last_event = cycles;
            took_i = 0;
            took_d = 0;
        end
        else begin
            cycles++;
            took_i = cpu_i_req_valid && cpu_i_req_ready;
            took_d = cpu_d_req_valid && cpu_d_req_ready;
            if (took_i) begin
                observe_request(0, cpu_i_req, want_i_error);
            end
            if (took_d) begin
                observe_request(1, cpu_d_req, want_d_error);
                first_d_lookup = 1;
            end
            if (took_i && took_d) begin
                concurrent++;
            end
            if (cpu_i_resp_valid && cpu_i_resp_ready) begin
                check_response(0, cpu_i_resp);
            end
            if (cpu_d_resp_valid && cpu_d_resp_ready) begin
                check_response(1, cpu_d_resp);
            end
            if ((cpu_i_resp_valid && !cpu_i_resp_ready) || (cpu_d_resp_valid && !cpu_d_resp_ready)) begin
                cpu_stalls++;
            end
            if (dut.l2_req_valid && dut.l2_req_ready) begin
                key = int'({dut.l2_req.source, dut.l2_req.id});
                if (line_active[key] || dut.l2_req.address[4:0] != 0) begin
                    $fatal(1, "Repeated or unaligned L1 transaction %h", dut.l2_req);
                end
                if (line_active[key ^ 256]) begin
                    duplicate_ids++;
                end
                line_active[key] = 1;
                line_count++;
                if (dut.l2_req.write) begin
                    if (dut.l2_req.source != SOURCE_DCACHE || !dut.l2_req.address[17]) begin
                        $fatal(1, "Write-back outside data region");
                    end
                    for (int j = 0; j < 8; j++) begin
                        int word_idx;
                        word_idx = int'(dut.l2_req.address[17:2]) + j;
                        if (dut.l2_req.write_data[j*32 +: 32] !== reference[word_idx]) begin
                            $fatal(1, "Bad L1 write-back %h word %0d", dut.l2_req.address, j);
                        end
                        published[dut.l2_req.address[17:5]][j*32 +: 32] = reference[word_idx];
                    end
                    writebacks++;
                    if (dut.l2_req.address == watched) begin
                        watched_l1_writes++;
                    end
                end
            end
            if (dut.l2_resp_valid && dut.l2_resp_ready) begin
                key = int'({dut.l2_resp.source, dut.l2_resp.id});
                if (!line_active[key]) begin
                    $fatal(1, "Unsolicited L2 response %h", key);
                end
                line_active[key] = 0;
                line_count--;
            end
            if (cycles - last_event > 3000 || cycles > 500000) begin
                $fatal(1, "Timeout group %0d cycle %0d pending I/D %0d/%0d L2 %0d AXI %0d",
                    tests+1, cycles, pending[0], pending[1], line_count, axi_live);
            end
        end
    end

    // AXI memory accepts write addresses and write bursts independently
    always @(posedge clk) begin
        int id;
        int wi;
        int ri;
        int older;
        if (reset) begin
            for (int i = 0; i < 256; i++) begin
                read_live[i] = 0;
                ack_live[i] = 0;
                mem_active[i] = 0;
            end
            aw_head = 0;
            watched_reads = 0;
            watched_writes = 0;
            aw_tail = 0;
            w_head = 0;
            w_tail = 0;
            w_beat = 0;
            ack_taken = 0;
            read_taken = 0;
            cancelled_axi += axi_live;
            axi_live = 0;
            bus_live = 0;
        end
        else begin
            // A newer copy may already be dirty in L1 when this victim reaches AXI
            if (dut.l2.lookup_action == dut.l2.LOOKUP_ALLOCATE && dut.l2.new_mshr.victim_dirty) begin
                victim_address[dut.l2.new_mshr.mem_id] = dut.l2.new_mshr.victim_addr;
                victim_image[dut.l2.new_mshr.mem_id] = published[dut.l2.new_mshr.victim_addr[17:5]];
            end
            if (dut.mem_req_valid && dut.mem_req_ready) begin
                if (dut.mem_req_write && dut.mem_req_addr !== victim_address[dut.mem_req_id]) begin
                    $fatal(1, "Unexpected dirty victim address");
                end
                if (mem_active[dut.mem_req_id]) begin
                    $fatal(1, "Active memory ID reused");
                end
                mem_active[dut.mem_req_id] = 1;
                started_axi++;
                axi_live++;
                if (axi_live > AXI_OUTSTANDING) begin
                    $fatal(1, "AXI slot overflow");
                end
                if (axi_live > peak_axi) begin
                    peak_axi = axi_live;
                end
            end
            if (dut.mem_resp_valid && dut.mem_resp_ready) begin
                if (!mem_active[dut.mem_resp_id]) begin
                    $fatal(1, "Unmatched AXI master response");
                end
                mem_active[dut.mem_resp_id] = 0;
                completed_axi++;
                axi_live--;
            end

            if (axi_arvalid && !axi_arready) begin
                ar_stalls++;
            end
            if (axi_awvalid && !axi_awready) begin
                aw_stalls++;
            end
            if (axi_wvalid && !axi_wready) begin
                w_stalls++;
            end
            if (axi_arvalid && axi_arready) begin
                id = int'(axi_arid);
                if (read_live[id] || ack_live[id] || !mem_active[id] ||
                    axi_araddr[31:18] != 0 || axi_araddr[4:0] != 0 ||
                    axi_arlen != 3 || axi_arsize != 3 || axi_arburst != 1) begin
                    $fatal(1, "Invalid AR address %h or ID %0d", axi_araddr, id);
                end
                reads++;
                if (axi_araddr == watched) begin
                    watched_reads++;
                end
                read_live[id] = 1;
                read_addr[id] = axi_araddr;
                due[id] = cycles + $urandom_range(15, 3);
                order_num[id] = reads;
                read_beat[id] = 0;
                bus_live++;
            end
            if (axi_awvalid && axi_awready) begin
                id = int'(axi_awid);
                if (ack_live[id] || read_live[id] || !mem_active[id] ||
                    axi_awaddr[31:17] != 1 || axi_awaddr[4:0] != 0 ||
                    axi_awlen != 3 || axi_awsize != 3 || axi_awburst != 1) begin
                    $fatal(1, "Invalid AW or write to instruction region %h", axi_awaddr);
                end
                aw_queue[aw_tail % 256] = id;
                aw_tail++;
                read_addr[id] = axi_awaddr;
                writes++;
                bus_live++;
                if (axi_awaddr == watched) begin
                    watched_writes++;
                end
            end
            if (axi_wvalid && axi_wready) begin
                if (axi_wstrb != '1 || axi_wlast != (w_beat == 3)) begin
                    $fatal(1, "Invalid W burst");
                end
                w_queue[w_tail % 256][w_beat*64 +: 64] = axi_wdata;
                if (axi_wlast) begin
                    w_tail++;
                    w_beat = 0;
                end
                else begin
                    w_beat++;
                end
            end
            if (aw_head != aw_tail && w_head != w_tail) begin
                id = aw_queue[aw_head % 256];
                wi = int'(read_addr[id][17:3]);
                ack_error[id] = read_addr[id] == write_fault;
                for (int b = 0; b < 4; b++) begin
                    beat_t beat;
                    beat = w_queue[w_head % 256][b*64 +: 64];
                    if (beat !== victim_image[id][b*64 +: 64]) begin
                        $fatal(1, "Bad dirty data addr %h beat %0d got %h expected %h",
                            read_addr[id], b, beat, victim_image[id][b*64 +: 64]);
                    end
                    if (!ack_error[id]) begin
                        memory[wi+b] = beat;
                    end
                end
                ack_live[id] = 1;
                ack_due[id] = cycles + $urandom_range(12, 2);
                aw_head++;
                w_head++;
            end
            read_taken = axi_rvalid && axi_rready;
            ack_taken = axi_bvalid && axi_bready;
            if (read_taken) begin
                ri = int'(axi_rid);
                if (!read_live[ri] || axi_rlast != (read_beat[ri] == 3)) begin
                    $fatal(1, "Invalid read response %0d", ri);
                end
                if (axi_rresp != 0) begin
                    r_errors++;
                end
                read_beat[ri]++;
                if (axi_rlast) begin
                    older = 0;
                    for (int i = 0; i < L2_MSHR_COUNT; i++) begin
                        if (read_live[i] && order_num[i] < order_num[ri]) begin
                            older++;
                        end
                    end
                    if (older != 0) begin
                        reversed++;
                    end
                    read_live[ri] = 0;
                    bus_live--;
                end
            end
            if (ack_taken) begin
                if (!ack_live[axi_bid]) begin
                    $fatal(1, "Unmatched B response");
                end
                if (axi_bresp != 0) begin
                    b_errors++;
                end
                ack_live[axi_bid] = 0;
                bus_live--;
            end
            if (bus_live > peak_bus) begin
                peak_bus = bus_live;
            end
        end
    end

    // Select individual beats from eligible bursts, allowing interleaving
    always @(negedge clk) begin
        int start;
        int idx;
        int selected;
        if (reset) begin
            axi_arready = 0;
            axi_awready = 0;
            axi_wready = 0;
            axi_rvalid = 0;
            axi_bvalid = 0;
            cpu_i_resp_ready = 0;
            cpu_d_resp_ready = 0;
        end
        else begin
            axi_arready = $urandom_range(3) != 0;
            axi_awready = $urandom_range(2) != 0;
            axi_wready = $urandom_range(2) != 0;
            cpu_i_resp_ready = !random_stalls || $urandom_range(2) != 0;
            cpu_d_resp_ready = !random_stalls || $urandom_range(2) != 0;

            if (read_taken) begin
                axi_rvalid = 0;
            end
            if (ack_taken) begin
                axi_bvalid = 0;
            end
            start = $urandom_range(L2_MSHR_COUNT-1);
            selected = -1;
            for (int i = 0; i < L2_MSHR_COUNT; i++) begin
                idx = (start+i) % L2_MSHR_COUNT;
                if (read_live[idx] && due[idx] <= cycles &&
                    (selected < 0 || (reverse_order && order_num[idx] > order_num[selected]))) begin
                    selected = idx;
                end
                if (!axi_bvalid && ack_live[idx] && ack_due[idx] <= cycles && $urandom_range(2) != 0) begin
                    axi_bvalid = 1;
                    axi_bid = id_t'(idx);
                    axi_bresp = ack_error[idx] ? 2'b10 : 2'b00;
                end
            end
            if (!axi_rvalid && !hold_reads && selected >= 0 && $urandom_range(3) != 0) begin
                axi_rvalid = 1;
                axi_rid = id_t'(selected);
                axi_rdata = memory[int'(read_addr[selected][17:3])+read_beat[selected]];
                axi_rlast = read_beat[selected] == 3;
                axi_rresp = read_addr[selected] == read_fault && read_beat[selected] == 1 ? 2'b10 : 2'b00;
            end
        end
    end

    // Count the first lookup per CPU request, excluding invalid accesses
    always @(posedge clk) begin
        int d_used;
        int l2_used;
        if (!reset) begin
            if (dut.icache.state == dut.icache.LOOKUP &&
                !dut.icache.saved_req.write && dut.icache.saved_req.size == SIZE_WORD &&
                dut.icache.saved_req.address[1:0] == 0) begin
                if (dut.icache.cache_hit) begin
                    hits[0]++;
                end
                else begin
                    misses[0]++;
                end
            end
            if (dut.icache.state == dut.icache.LOOKUP || dut.icache.state == dut.icache.WAIT_PREFETCH) begin
                if (dut.icache.pf_buffer_valid && dut.icache.pf_buffer_addr == dut.icache.demand_block &&
                    !dut.icache.cache_hit && aligned(dut.icache.saved_req)) begin
                    i_buffer++;
                end
            end
            if (dut.dcache.state == dut.dcache.D_LOOKUP) begin
                if (first_d_lookup && aligned(dut.dcache.saved_req)) begin
                    if (dut.dcache.cache_hit) begin
                        hits[1]++;
                        if (dut.dcache.mshr_busy) begin
                            hit_under++;
                        end
                    end
                    else begin
                        misses[1]++;
                    end
                end
                first_d_lookup = 0;
                if (dut.dcache.matching_mshr_found &&
                    dut.dcache.mshrs[dut.dcache.matching_mshr_idx].request_count <
                    L1_TARGET_COUNT_BITS'(L1_MSHR_TARGETS) &&
                    !dut.dcache.victim_conflict && aligned(dut.dcache.saved_req) &&
                    !dut.dcache.saved_req.write && !dut.dcache.mshrs[dut.dcache.matching_mshr_idx].requests[0].write &&
                    dut.dcache.mshrs[dut.dcache.matching_mshr_idx].state != MSHR_COMPLETE) begin
                    merged++;
                end
                if (!dut.dcache.free_mshr_found && !dut.dcache.cache_hit &&
                    !dut.dcache.matching_mshr_found) begin
                    d_full++;
                end
                if (!dut.dcache.victim_available && !dut.dcache.cache_hit) begin
                    conflicts++;
                end
            end
            // L2 read lookups include instruction next-line requests, excluding speculative L2 probes
            if (!dut.l2.lookup_prefetch && !dut.l2.lookup_req.write) begin
                case (dut.l2.lookup_action)
                    dut.l2.LOOKUP_HIT: hits[2]++;
                    dut.l2.LOOKUP_MERGE: begin
                        misses[2]++;
                        l2_merged++;
                    end
                    dut.l2.LOOKUP_ALLOCATE: misses[2]++;
                    default: begin
                    end
                endcase
            end
            if (dut.l2.lookup_prefetch && dut.l2.lookup_action == dut.l2.LOOKUP_ALLOCATE) begin
                spec_alloc++;
            end
            if (dut.l2.mem_resp_fire && !dut.mem_resp_error &&
                dut.l2.mshrs[dut.l2.mem_match_mshr].request_count == 0) begin
                spec_installed++;
            end
            d_used = 0;
            l2_used = 0;
            for (int i = 0; i < L1D_MSHR_COUNT; i++) begin
                if (dut.dcache.mshrs[i].valid) begin
                    d_used++;
                end
            end
            for (int i = 0; i < L2_MSHR_COUNT; i++) begin
                if (dut.l2.mshrs[i].valid) begin
                    l2_used++;
                end
            end
            if (d_used > peak_d) begin
                peak_d = d_used;
            end
            if (l2_used > peak_l2) begin
                peak_l2 = l2_used;
            end
            if (l2_used == L2_MSHR_COUNT) begin
                l2_full++;
            end
        end
    end

    // Drive each port independently and hold its request through stalls
    task automatic tick;
        @(negedge clk);
        #1;
    endtask

    task automatic restart(input bit enable = 0);
        reset = 1;
        cpu_i_req_valid = 0;
        cpu_d_req_valid = 0;
        cpu_i_req = '0;
        cpu_d_req = '0;
        hold_reads = 0;
        reverse_order = 0;
        random_stalls = 0;
        prefetch_enable = enable;
        read_fault = NO_FAULT;
        write_fault = NO_FAULT;
        watched = NO_FAULT;
        for (int i = 0; i < WORDS; i++) begin
            reference[i] = initial_word(i);
            published[i/8][i%8*32 +: 32] = initial_word(i);
        end
        for (int i = 0; i < WORDS/2; i++) begin
            memory[i] = {initial_word(2*i+1), initial_word(2*i)};
        end
        tick();
        if (cpu_i_req_ready || cpu_d_req_ready || cpu_i_resp_valid ||
            cpu_d_resp_valid || axi_awvalid || axi_arvalid || axi_wvalid) begin
            $fatal(1, "Reset failed");
        end
        reset = 0;
        tick();
    endtask

    task automatic fetch(input logic [31:0] addr, input bit fault = 0,
        input access_size_t size = SIZE_WORD, input bit store = 0);
        i_id++;
        cpu_i_req = request(addr, size, store);
        cpu_i_req.id = i_id;
        want_i_error = fault;
        cpu_i_req_valid = 1;
        do begin
            tick();
        end while (!took_i);
        cpu_i_req_valid = 0;
        want_i_error = 0;
    endtask

    task automatic access_d(input cache_req_t req, input bit fault = 0);
        d_id++;
        while (busy[1][d_id]) begin
            tick();
        end
        cpu_d_req = req;
        cpu_d_req.id = d_id;
        want_d_error = fault;
        cpu_d_req_valid = 1;
        do begin
            tick();
        end while (!took_d);
        cpu_d_req_valid = 0;
        want_d_error = 0;
        cpu_d_req = '0;
    endtask

    task automatic wait_data;
        while (pending[1] != 0) begin
            tick();
        end
    endtask

    task automatic drain;
        int idle;
        idle = 0;
        while (idle < 10) begin
            tick();
            if (pending[0] != 0 || pending[1] != 0 || axi_live != 0 || line_count != 0 ||
                dut.icache.pf_state != dut.icache.PF_IDLE || dut.l2.lookup_valid ||
                dut.l2.pending_valid || dut.l2.prefetch_valid ||
                dut.l2.speculative_mshr_active || dut.mem_req_valid || dut.l2_req_valid) begin
                idle = 0;
            end
            else begin
                idle++;
            end
        end
        if (bus_live != 0 || aw_head != aw_tail || w_head != w_tail || w_beat != 0) begin
            $fatal(1, "Undrained AXI burst");
        end
    endtask

    task automatic data_op(input cache_req_t req, input bit fault = 0);
        access_d(req, fault);
        wait_data();
    endtask

    function automatic int in_use();
        int used_count;
        used_count = 0;
        for (int i = 0; i < L1D_MSHR_COUNT; i++) begin
            if (dut.dcache.mshrs[i].valid) begin
                used_count++;
            end
        end
        return used_count;
    endfunction

    task automatic passed(input string name);
        drain();
        tests++;
        $display("PASS %0d %s (%0d cycles)", tests, name, cycles);
    endtask

    localparam logic [31:0] A = DATA + 32;
    localparam logic [31:0] HOT = DATA + 320;
    localparam logic [31:0] STRIDE = DATA + 3072;
    integer stream_reads [0:1];
    integer stream_misses [0:1];
    integer stream_delay [0:1];

    task automatic stream(input bit enabled);
        int start_reads;
        int start_misses;
        int start_latency;
        restart(enabled);
        start_reads = reads;
        start_misses = misses[2];
        start_latency = latency[1];
        for (int i = 0; i < 32; i++) begin
            data_op(request(STRIDE + i*32));
            drain(); // Let each next-line prediction arrive
        end
        stream_reads[enabled] = reads-start_reads;
        stream_misses[enabled] = misses[2]-start_misses;
        stream_delay[enabled] = latency[1]-start_latency;
        $display("STRIDE enable=%b L2_misses=%0d AR=%0d demand_cycles=%0d",
            enabled, stream_misses[enabled], stream_reads[enabled], stream_delay[enabled]);
        if (stream_reads[enabled] != 32 ||
            stream_misses[enabled] != ((enabled && L2_MSHR_COUNT > 1) ? 3 : 32)) begin
            $fatal(1, "Unexpected stream traffic");
        end
    endtask

    // Separate random streams keep both CPU traces independent of memory timing
    function automatic int unsigned next_random(input int unsigned value);
        value ^= value << 13;
        value ^= value >> 17;
        return value ^ (value << 5);
    endfunction

    // Cycle many distinct lines through a small group of sets to force evictions
    task automatic random_fetches;
        int unsigned rng;
        rng = seed ^ 32'hc0de_1234;
        for (int i = 0; i < count; i++) begin
            logic [31:0] addr;
            rng = next_random(rng);
            addr = CODE + (rng % 12)*8192 + int'(rng[15:10])*32;
            for (int j = 0; j < 3; j++) begin
                fetch(addr + j*4);
                rng = next_random(rng);
                repeat (rng % 3) begin
                    tick();
                end
            end
        end
    endtask

    task automatic random_data;
        int unsigned rng;
        rng = seed ^ 32'hdbad_f00d;
        for (int i = 0; i < count; i++) begin
            logic [31:0] addr;
            access_size_t size;
            bit store;
            rng = next_random(rng);
            store = rng % 5 == 0;
            size = access_size_t'(int'(rng[17:10]) % 3);
            addr = DATA + (int'(rng[31:24]) % 12)*8192 + int'(rng[21:18])*32 +
                ((int'(rng[9:5]) >> int'(size)) << int'(size));
            rng = next_random(rng);
            access_d(request(addr, size, store, rng, rng[31]));
            if (i % 5 == 0) begin
                access_d(request(addr & 32'hffff_fffc));
            end
            repeat (rng % 5) begin
                tick();
            end
        end
    endtask

    // Evict the workload's dirty lines through normal accesses before checking RAM
    task automatic check_evictions;
        prefetch_enable = 0;
        for (int tag = 12; tag < 16; tag++) begin
            for (int s = 0; s < 16; s++) begin
                data_op(request(DATA + tag*8192 + s*32));
            end
        end
        // Four cold code tags replace any remaining L2 copies in those sets
        for (int tag = 12; tag < 16; tag++) begin
            for (int s = 0; s < 16; s++) begin
                fetch(CODE + tag*8192 + s*32);
            end
            drain();
        end
        for (int i = 0; i < WORDS/2; i++) begin
            if (memory[i] !== {reference[2*i+1], reference[2*i]}) begin
                $fatal(1, "Backing memory mismatch at %h", i*8);
            end
        end
    endtask

    initial begin
        int start_reads;
        int start_hits;
        int start_merged;
        int start_hits_l2;
        int start_conflicts;
        int start_d_full;
        int start_spec;
        int start_reverse;
        clk = 0;
        reset = 1;
        i_id = 0;
        d_id = 0;
        shortest[0] = 9999;
        shortest[1] = 9999;
        seed = 2027;
        count = 900;
        void'($value$plusargs("seed=%d", seed));
        void'($value$plusargs("count=%d", count));
        void'($urandom(seed));
        $display("CONFIG D=%0d L2=%0d AXI=%0d seed=%0d bursts=%0d",
            L1D_MSHR_COUNT, L2_MSHR_COUNT, AXI_OUTSTANDING, seed, count);

        restart();
        hold_reads = 1;
        fork
            begin
                fetch(CODE+12);
            end
            begin
                access_d(request(A));
            end
        join
        repeat (24) begin
            tick();
        end
        if (concurrent == 0 || matching_ids == 0 || duplicate_ids == 0) begin
            $fatal(1, "Missing same-ID contention");
        end
        hold_reads = 0;
        drain();
        for (int i = 0; i < 16; i++) begin
            fetch(i*4);
        end
        passed("Concurrent cold misses, identical IDs, instruction words and next-line buffer");

        restart();
        data_op(request(A+28, SIZE_WORD, 1, 32'h80ff_7e81));
        for (int i = 0; i < 4; i++) begin
            data_op(request(A+28+i, SIZE_BYTE, 0, 0, 1));
            data_op(request(A+28+i, SIZE_BYTE));
        end
        data_op(request(A+30, SIZE_HALF, 0, 0, 1));
        data_op(request(A+30, SIZE_HALF));
        data_op(request(A+31, SIZE_BYTE, 1, 32'hff12_348f));
        data_op(request(A+28, SIZE_HALF, 1, 32'h7eac_8001));
        data_op(request(A+28));
        data_op(request(A+30, SIZE_HALF, 0, 0, 1));
        data_op(request(A+30, SIZE_HALF));
        data_op(request(A+2048, SIZE_BYTE, 1, 32'hfa));
        data_op(request(A+2048, SIZE_BYTE, 0, 0, 1));
        data_op(request(A+4096+30, SIZE_HALF, 1, 32'hacdc_beef));
        data_op(request(A+4096+30, SIZE_HALF));
        passed("Subword signed/unsigned loads, stores and write allocation");

        restart();
        watched = A;
        data_op(request(A));
        data_op(request(A+2048));
        data_op(request(A+4096));
        start_reads = reads;
        start_hits_l2 = hits[2];
        data_op(request(A));
        if (reads != start_reads || hits[2] != start_hits_l2+1 || watched_reads != 1) begin
            $fatal(1, "Expected L2 hit on clean L1 eviction");
        end
        passed("Clean L1 conflict followed by L2 hit");

        restart();
        watched = A;
        data_op(request(A, SIZE_WORD, 1, 32'hface_8031));
        data_op(request(A+31, SIZE_BYTE, 1, '1));
        data_op(request(A+2, SIZE_HALF, 1, 32'hbeef));
        data_op(request(A+2048));
        data_op(request(A+4096));
        if (watched_l1_writes != 1 || watched_writes != 0) begin
            $fatal(1, "Incorrect first-level eviction");
        end
        for (int i = 1; i <= 3; i++) begin
            data_op(request(A+i*8192));
        end
        write_fault = A;
        data_op(request(A+4*8192), 1);
        if (b_errors == 0 || watched_writes != 1 ||
            memory[A/8] !== {initial_word(A/4+1), initial_word(A/4)}) begin
            $fatal(1, "Failed write-back handling");
        end
        write_fault = NO_FAULT;
        data_op(request(A+4*8192));
        if (watched_writes != 2 || memory[A/8] !== {reference[A/4+1], reference[A/4]}) begin
            $fatal(1, "Dirty victim lost on retry");
        end
        data_op(request(A));
        data_op(request(A+28));
        if (watched_reads != 2) begin
            $fatal(1, "Evicted line did not reload from AXI");
        end
        passed("Dirty L1D to L2 to AXI, BRESP error, retry and reload");

        restart();
        watched = A;
        data_op(request(HOT));
        hold_reads = 1;
        start_hits = hit_under;
        start_merged = merged;
        access_d(request(A));
        access_d(request(A+4));
        access_d(request(A+8));
        access_d(request(A+12));
        access_d(request(HOT));
        repeat (18) begin
            tick();
        end
        if (hit_under == start_hits || pending[1] != 4 || merged-start_merged != 3 ||
            watched_reads != 1) begin
            $fatal(1, "Hit-under-miss or target merging failed");
        end
        hold_reads = 0;
        passed("Hit under miss, four targets and one memory read");

        restart();
        start_d_full = d_full;
        start_reverse = reversed;
        hold_reads = 1;
        for (int i = 0; i <= L1D_MSHR_COUNT; i++) begin
            access_d(request(A+i*32));
        end
        repeat (42) begin
            tick();
        end
        if (d_full == start_d_full || in_use() != L1D_MSHR_COUNT ||
            axi_live != (AXI_OUTSTANDING == 1 ? 1 : L1D_MSHR_COUNT)) begin
            $fatal(1, "Exhaustion coverage failed: MSHRs %0d slots %0d", in_use(), axi_live);
        end
        hold_reads = 0;
        reverse_order = 1;
        drain();
        if (AXI_OUTSTANDING > 1 && reversed == start_reverse) begin
            $fatal(1, "No out-of-order completion");
        end
        passed("Demand MSHR exhaustion, overlapping misses and recovery");

        restart();
        hold_reads = 1;
        start_conflicts = conflicts;
        access_d(request(A));
        access_d(request(A+8192));
        if (L1D_MSHR_COUNT > 1) begin
            access_d(request(A+16384));
        end
        repeat (22) begin
            tick();
        end
        if (L1D_MSHR_COUNT > 1 && conflicts == start_conflicts) begin
            $fatal(1, "Missing same-set conflict");
        end
        hold_reads = 0;
        passed("Same-set misses wait for reserved ways");

        restart();
        watched = 32'h1a00;
        hold_reads = 1;
        start_merged = l2_merged;
        fetch(watched);
        access_d(request(watched + 4));
        repeat (32) begin
            tick();
        end
        if (l2_merged == start_merged || watched_reads != 1) begin
            $fatal(1, "Read-only cross-port merge failed");
        end
        hold_reads = 0;
        passed("Two read-only ports merge into one shared L2 refill");

        if (L2_MSHR_COUNT == 8 && L1D_MSHR_COUNT == 4) begin
            restart(1);
            // Keep an I-cache next-line request and an unrelated fetch in flight
            fetch(1024);
            while (pending[0] != 0) begin
                tick();
            end
            hold_reads = 1;
            fetch(2048);
            for (int i = 0; i < 4; i++) begin
                access_d(request(DATA + i*32));
            end
            repeat (40) begin
                tick();
            end
            if (line_count != 6 || (AXI_OUTSTANDING == 1 && !dut.mem_req_valid)) begin
                $fatal(1, "Did not create six concurrent L1 misses");
            end
            hold_reads = 0;
            passed("Concurrent I-cache lookahead, fetch and four data misses");
        end

        restart();
        start_reads = reads;
        fetch(CODE+1);
        fetch(CODE, 0, SIZE_HALF);
        fetch(CODE, 0, SIZE_WORD, 1);
        access_d(request(A+1, SIZE_HALF));
        access_d(request(A+2, SIZE_WORD, 1, '1));
        access_d(request(A+31, SIZE_HALF, 1, '1));
        drain();
        if (reads != start_reads) begin
            $fatal(1, "Invalid request escaped L1");
        end
        read_fault = A;
        access_d(request(A), 1);
        access_d(request(A+4), 1);
        drain();
        read_fault = CODE + 512;
        fetch(CODE+512, 1);
        drain();
        read_fault = NO_FAULT;
        data_op(request(A));
        fetch(CODE+512);
        passed("Misalignment, invalid instruction access, read errors, retries");

        restart();
        hold_reads = 1;
        fetch(1024);
        access_d(request(A));
        while (bus_live == 0) begin
            tick();
        end
        repeat (9) begin
            tick();
        end
        restart();
        fetch(1024);
        access_d(request(A));
        passed("Coordinated reset with live traffic and ID reuse");

        start_spec = spec_alloc;
        stream(0);
        if (spec_alloc != start_spec) begin
            $fatal(1, "Stride predictor active while disabled");
        end
        stream(1);
        passed("Sequential stride comparison with L2 prediction disabled and enabled");

        restart(1);
        random_stalls = 1;
        fork
            begin
                random_fetches();
            end
            begin
                random_data();
            end
        join
        drain();
        random_stalls = 0;
        passed("Random concurrent I/D traffic and independent AXI stalls");

        check_evictions();
        passed("Conflict sweep verifies every final byte against backing memory");

        if (issued[0] != finished[0] + cancelled[0] || issued[1] != finished[1] + cancelled[1] ||
            started_axi != completed_axi + cancelled_axi || cancelled[0] != 1 || cancelled[1] != 1 ||
            peak_d != L1D_MSHR_COUNT || (AXI_OUTSTANDING == 1 && peak_axi != 1) ||
            cpu_stalls == 0 || ar_stalls == 0 || w_stalls == 0 || aw_stalls == 0 || i_buffer == 0) begin
            $fatal(1, "Accounting or coverage failure");
        end
        for (int i = 0; i < 3; i++) begin
            $display("CACHE %0d hits=%0d misses=%0d hit_pct=%.2f", i, hits[i], misses[i],
                100.0*hits[i]/(hits[i]+misses[i]));
        end
        for (int i = 0; i < 2; i++) begin
            $display("CPU %0d accepted=%0d returned=%0d reset=%0d errors=%0d min=%0d avg=%.2f max=%0d",
                i, issued[i], finished[i], cancelled[i], errors[i], shortest[i],
                real'(latency[i])/finished[i], longest[i]);
        end
        $display("AXI accepted=%0d completed=%0d reset=%0d reads=%0d writes=%0d peak=%0d bus_peak=%0d reordered=%0d Rerr=%0d Berr=%0d",
            started_axi, completed_axi, cancelled_axi, reads, writes, peak_axi, peak_bus, reversed, r_errors, b_errors);
        $display("COVERAGE same_CPU_ID=%0d same_L1_ID=%0d simultaneous=%0d I_buffer=%0d L1_writebacks=%0d merged_D=%0d merged_L2=%0d hit_under=%0d",
            matching_ids, duplicate_ids, concurrent, i_buffer, writebacks, merged, l2_merged, hit_under);
        $display("PRESSURE D_peak=%0d L2_peak=%0d D_full=%0d L2_full=%0d conflicts=%0d stride_alloc=%0d stride_install=%0d stalls_AR_AW_W_CPU=%0d/%0d/%0d/%0d",
            peak_d, peak_l2, d_full, l2_full, conflicts, spec_alloc, spec_installed,
            ar_stalls, aw_stalls, w_stalls, cpu_stalls);
        $display("PASS CONFIG %0d/%0d/%0d seed=%0d groups=%0d cycles=%0d",
            L1D_MSHR_COUNT, L2_MSHR_COUNT, AXI_OUTSTANDING, seed, tests, cycles);
        $finish;
    end
endmodule
