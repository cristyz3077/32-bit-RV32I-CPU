`timescale 1ns/1ps

module cache_arbiter_tb;
    import cache_pkg::*;

    logic clk;
    logic reset;

    // L1 instruction cache
    logic ic_req_valid;
    logic ic_req_ready;
    line_req_t ic_req;
    logic ic_resp_valid;
    logic ic_resp_ready;
    line_resp_t ic_resp;

    // L1 data cache
    logic dc_req_valid;
    logic dc_req_ready;
    line_req_t dc_req;
    logic dc_resp_valid;
    logic dc_resp_ready;
    line_resp_t dc_resp;

    // Shared L2 interface
    logic l2_req_valid;
    logic l2_req_ready;
    line_req_t l2_req;
    logic l2_resp_valid;
    logic l2_resp_ready;
    line_resp_t l2_resp;

    cache_arbiter dut (.*);

    typedef logic [REQ_ID_WIDTH-1:0] id_t;
    typedef logic [REQ_ID_WIDTH:0] key_t;
    localparam int ID_COUNT = 1 << REQ_ID_WIDTH;

    // Independent one-entry FIFO and per-source response scoreboard
    line_req_t front;
    bit occupied;
    bit last_dcache;
    bit waiting [0:2*ID_COUNT-1];
    line_resp_t expected [0:2*ID_COUNT-1];
    bit took_ic;
    bit took_dc;
    bit took_resp;
    integer cycles;
    integer accepted;
    integer forwarded;
    integer returned;
    integer cancelled;
    integer outstanding;
    integer peak;
    integer replacements;
    integer contested;
    integer ic_grants;
    integer dc_grants;
    integer req_stalls;
    integer ic_stalls;
    integer dc_stalls;
    integer tests;
    integer serial;
    integer seed;
    integer random_cycles;
    integer before_count;
    integer before_ic;
    integer before_dc;
    integer before_replace;
    integer before_cycle;

    always #5 clk = ~clk;

    initial begin
        #2000000;
        $fatal(1, "Timeout in group %0d, outstanding=%0d", tests+1, outstanding);
    end

    // Sources must hold valid and all payload bits until acceptance
    `define CHECK_STALL(v, r, p) \
        assert property (@(posedge clk) disable iff (reset) \
            v && !r |=> v && $stable(p)) \
            else $fatal(1, "Stalled payload changed at %t", $time);

    `CHECK_STALL(ic_req_valid, ic_req_ready, ic_req)
    `CHECK_STALL(dc_req_valid, dc_req_ready, dc_req)
    `CHECK_STALL(l2_req_valid, l2_req_ready, l2_req)
    `CHECK_STALL(l2_resp_valid, l2_resp_ready, l2_resp)
    `CHECK_STALL(ic_resp_valid, ic_resp_ready, ic_resp)
    `CHECK_STALL(dc_resp_valid, dc_resp_ready, dc_resp)
    `undef CHECK_STALL

    always @(posedge clk) begin
        key_t key;
        bit retire;
        bit grant_dc;
        bit can_accept;
        bit to_dc;
        cycles++;
        took_ic = ic_req_valid && ic_req_ready;
        took_dc = dc_req_valid && dc_req_ready;
        took_resp = l2_resp_valid && l2_resp_ready;

        if (reset) begin
            if (ic_req_ready || dc_req_ready || l2_req_valid ||
                ic_resp_valid || dc_resp_valid || l2_resp_ready) begin
                $fatal(1, "Handshake enabled during reset");
            end
            if (occupied) begin
                cancelled++;
            end
            occupied = 0;
            last_dcache = 1; // I-cache gets the first tie after reset
            if (outstanding != 0) begin
                $fatal(1, "Unexpected outstanding response at reset");
            end
        end
        else begin
            // Compare the old head before accepting its replacement
            if (l2_req_valid !== occupied || (occupied && l2_req !== front)) begin
                $fatal(1, "Cycle %0d expected valid=%b request=%h got %b/%h",
                    cycles, occupied, front, l2_req_valid, l2_req);
            end
            retire = occupied && l2_req_ready;
            can_accept = !occupied || retire;
            grant_dc = dc_req_valid && (!ic_req_valid || !last_dcache);
            if (took_ic !== (can_accept && ic_req_valid && !grant_dc) ||
                took_dc !== (can_accept && grant_dc)) begin
                $fatal(1, "Lost grant, double grant or unfair selection at cycle %0d", cycles);
            end
            if (occupied && !l2_req_ready) begin
                req_stalls++;
            end

            // Route using the source even if both caches have the same ID
            to_dc = l2_resp.source == SOURCE_DCACHE;
            if (ic_resp_valid !== (l2_resp_valid && !to_dc) ||
                dc_resp_valid !== (l2_resp_valid && to_dc) ||
                (l2_resp_valid && l2_resp_ready !== (to_dc ? dc_resp_ready : ic_resp_ready))) begin
                $fatal(1, "Response valid or ready routed incorrectly at cycle %0d", cycles);
            end
            if (l2_resp_valid) begin
                key = {l2_resp.source, l2_resp.id};
                if (!waiting[key] || (to_dc ? dc_resp : ic_resp) !== expected[key]) begin
                    $fatal(1, "Wrong response for key %h at cycle %0d", key, cycles);
                end
                if (took_resp) begin
                    waiting[key] = 0;
                    outstanding--;
                    returned++;
                end
                else if (to_dc) begin
                    dc_stalls++;
                end
                else begin
                    ic_stalls++;
                end
            end

            if (retire) begin
                key = {front.source, front.id};
                if (waiting[key]) begin
                    $fatal(1, "Duplicate live transaction %h", key);
                end
                waiting[key] = 1;
                expected[key].id = front.id;
                expected[key].source = front.source;
                expected[key].error = front.address[9] && front.address[7];
                expected[key].read_data = front.write_data ^ {8{front.address}};
                forwarded++;
                outstanding++;
                if (outstanding > peak) begin
                    peak = outstanding;
                end
                occupied = 0;
            end

            if (took_ic || took_dc) begin
                if (retire) begin
                    replacements++;
                end
                if (ic_req_valid && dc_req_valid) begin
                    contested++;
                end
                if (took_ic) begin
                    front = ic_req;
                    front.source = SOURCE_ICACHE;
                    ic_grants++;
                end
                else begin
                    front = dc_req;
                    front.source = SOURCE_DCACHE;
                    dc_grants++;
                end
                occupied = 1;
                last_dcache = took_dc;
                accepted++;
            end
            if (accepted != forwarded + cancelled + int'(occupied) ||
                forwarded != returned + outstanding) begin
                $fatal(1, "Transaction imbalance");
            end
        end
    end

    // Drive requests after the falling edge
    task automatic tick;
        @(negedge clk);
        #1;
    endtask

    task automatic restart;
        reset = 1;
        tick();
        reset = 0;
        l2_req_ready = 1;
        ic_resp_ready = 1;
        dc_resp_ready = 1;
        tick();
        if (l2_req_valid) begin
            $fatal(1, "Request survived reset");
        end
    endtask

    task automatic request(input bit dc, input id_t id);
        line_req_t req;
        serial++;
        req = '0;
        req.id = id;
        req.address = 32'h8000_0000 + serial*32;
        req.write = dc && serial[1];
        for (int i = 0; i < 8; i++) begin
            req.write_data[i*32 +: 32] = $urandom;
        end
        // Deliberately supply the wrong source to check port tagging
        if (dc) begin
            req.source = SOURCE_ICACHE;
            dc_req = req;
            dc_req_valid = 1;
        end
        else begin
            req.source = SOURCE_DCACHE;
            ic_req = req;
            ic_req_valid = 1;
        end
    endtask

    task automatic advance;
        tick();
        if (took_ic) begin
            ic_req_valid = 0;
        end
        if (took_dc) begin
            dc_req_valid = 0;
        end
        if (took_resp) begin
            l2_resp_valid = 0;
        end
    endtask

    task automatic respond(input bit dc, input id_t id, input int stalls = 0);
        key_t key;
        key = {dc, id};
        if (!waiting[key]) begin
            $fatal(1, "Missing request %h", key);
        end
        l2_resp = expected[key];
        l2_resp_valid = 1;
        ic_resp_ready = dc;
        dc_resp_ready = !dc;
        repeat (stalls) begin
            advance();
        end
        ic_resp_ready = !dc; // Other cache must not block delivery
        dc_resp_ready = dc;
        advance();
        if (waiting[key]) begin
            $fatal(1, "Response blocked after ready");
        end
    endtask

    // Choose any outstanding transaction, allowing out-of-order completion
    task automatic choose_response;
        int start;
        int idx;
        if (!l2_resp_valid && outstanding > 0) begin
            start = $urandom_range(2*ID_COUNT-1);
            for (int i = 0; i < 2*ID_COUNT; i++) begin
                idx = (start+i) % (2*ID_COUNT);
                if (waiting[idx]) begin
                    l2_resp = expected[idx];
                    l2_resp_valid = 1;
                    break;
                end
            end
        end
    endtask

    task automatic drain;
        l2_req_ready = 1;
        ic_resp_ready = 1;
        dc_resp_ready = 1;
        while (ic_req_valid || dc_req_valid || occupied || outstanding != 0) begin
            choose_response();
            advance();
        end
        repeat (3) begin
            advance();
        end
    endtask

    task automatic contend(input bit stalls);
        before_ic = ic_grants;
        before_dc = dc_grants;
        before_count = contested;
        before_replace = replacements;
        before_cycle = cycles;
        for (int i = 0; i < 256; i++) begin
            if (!ic_req_valid) begin
                request(0, id_t'(ic_grants-before_ic));
            end
            if (!dc_req_valid) begin
                request(1, id_t'(dc_grants-before_dc));
            end
            if (stalls) begin
                l2_req_ready = 0;
                repeat (i % 11) begin
                    advance();
                end
                l2_req_ready = 1;
            end
            advance();
        end
        if (ic_grants-before_ic != 128 || dc_grants-before_dc != 128 ||
            contested-before_count != 256 || replacements-before_replace != 255) begin
            $fatal(1, "Unfair grant or missed replacement");
        end
        // Finish the losing request and retire the last registered request
        advance();
        advance();
        if (!stalls && (cycles-before_cycle != 258 || outstanding != 257)) begin
            $fatal(1, "Bubble in sustained throughput");
        end
        $display("Contention: 128 I and 128 D grants, %0d transfers in %0d output cycles",
            outstanding, cycles-before_cycle-1);
    endtask

    task automatic passed(input string name);
        drain();
        tests++;
        $display("PASS %0d: %s", tests, name);
    endtask

    initial begin
        clk = 0;
        reset = 1;
        ic_req_valid = 0;
        dc_req_valid = 0;
        ic_req = '0;
        dc_req = '0;
        l2_resp = '0;
        l2_resp_valid = 0;
        l2_req_ready = 0;
        ic_resp_ready = 0;
        dc_resp_ready = 0;
        seed = 2026;
        random_cycles = 20000;
        void'($value$plusargs("seed=%d", seed));
        void'($value$plusargs("cycles=%d", random_cycles));
        void'($urandom(seed));

        restart();
        request(0, 8'hfe);
        advance();
        advance();
        respond(0, 8'hfe);
        request(1, 8'hff);
        advance();
        advance();
        respond(1, 8'hff);
        passed("Independent I-cache and D-cache requests");

        restart();
        request(0, 42);
        request(1, 42);
        advance();
        if (!took_ic) begin
            $fatal(1, "Wrong initial tie winner");
        end
        advance();
        advance();
        respond(1, 42, 7);
        respond(0, 42, 9);
        passed("Simultaneous requests, same ID, reverse responses and independent stalls");

        restart();
        l2_req_ready = 0;
        request(1, 10);
        advance();
        request(0, 11);
        request(1, 12);
        repeat (20) begin
            advance();
        end
        l2_req_ready = 1;
        advance();
        if (!took_ic || !l2_req_valid || l2_req.id != 11) begin
            $fatal(1, "Replacement request missing");
        end
        advance();
        advance();
        passed("Stalled payload and simultaneous retirement and replacement");

        restart();
        l2_req_ready = 0;
        request(0, 67);
        advance();
        repeat (5) begin
            advance();
        end
        restart();
        request(1, 67);
        advance();
        advance();
        passed("Reset flushes pending request and allows ID reuse");

        restart();
        contend(0);
        passed("Round-robin fairness and sustained throughput");

        restart();
        contend(1);
        passed("Fairness under continuous contention with recurring L2 stalls");

        restart();
        before_count = contested;
        for (int i = 0; i < random_cycles; i++) begin
            id_t id;
            id = id_t'($urandom_range(31));
            if (!ic_req_valid && !waiting[{SOURCE_ICACHE, id}] &&
                !(occupied && front.source == SOURCE_ICACHE && front.id == id) &&
                $urandom_range(3) != 0) begin
                request(0, id);
            end
            if ($urandom_range(1) == 0) begin
                id = id_t'($urandom_range(31));
            end
            if (!dc_req_valid && !waiting[{SOURCE_DCACHE, id}] &&
                !(occupied && front.source == SOURCE_DCACHE && front.id == id) &&
                $urandom_range(3) != 0) begin
                request(1, id);
            end
            l2_req_ready = $urandom_range(3) != 0;
            ic_resp_ready = $urandom_range(3) != 0;
            dc_resp_ready = $urandom_range(3) != 0;
            if ($urandom_range(3) != 0) begin
                choose_response();
            end
            advance();
        end
        passed("Random requests, out-of-order responses and asymmetric stalls");

        if (accepted != forwarded + 1 || cancelled != 1 || returned != forwarded ||
            (random_cycles >= 1000 && (contested == before_count || req_stalls <= 25 ||
             ic_stalls <= 9 || dc_stalls <= 7))) begin
            $fatal(1, "Missing coverage or transaction imbalance");
        end
        $display("PASS seed=%0d random_cycles=%0d accepted=%0d forwarded=%0d returned=%0d cancelled=%0d",
            seed, random_cycles, accepted, forwarded, returned, cancelled);
        $display("contested=%0d replacements=%0d L2_stalls=%0d I_stalls=%0d D_stalls=%0d peak=%0d",
            contested, replacements, req_stalls, ic_stalls, dc_stalls, peak);
        $finish;
    end
endmodule
