`timescale 1ns/1ps

module l1_icache_tb;
    import cache_pkg::*;

    logic clk;
    logic reset;
    logic cpu_req_valid;
    logic cpu_req_ready;
    cache_req_t cpu_req;
    logic cpu_resp_valid;
    logic cpu_resp_ready;
    cache_resp_t cpu_resp;
    logic l2_req_valid;
    logic l2_req_ready;
    line_req_t l2_req;
    logic l2_resp_valid;
    logic l2_resp_ready;
    line_resp_t l2_resp;

    localparam logic [REQ_ID_WIDTH-1:0] DEMAND_ID = 0;
    localparam logic [REQ_ID_WIDTH-1:0] PREFETCH_ID = 1;

    logic [REQ_ID_WIDTH-1:0] cpu_id;
    logic demand_active;
    logic prefetch_active;
    logic [ADDR_WIDTH-1:0] demand_addr;
    logic [ADDR_WIDTH-1:0] prefetch_addr;
    integer tests_passed;

    l1_icache dut (.*);

    always #5 clk = ~clk;

    initial begin
        #20000;
        $fatal(1, "Timeout waiting for a handshake");
    end

    // Each word has a unique value, including words in the same block.
    function automatic logic [31:0] memory_word(input logic [31:0] address);
        return address ^ 32'h5a3c_91e7;
    endfunction

    // Check every accepted request, including unexpected duplicates.
    always @(posedge clk) begin
        if (reset) begin
            demand_active <= 1'b0;
            prefetch_active <= 1'b0;
        end
        else begin
            if (l2_req_valid && l2_req_ready) begin
                if (l2_req.write !== 1'b0 || l2_req.source !== SOURCE_ICACHE ||
                    l2_req.address[OFFSET_BITS-1:0] !== '0) begin
                    $fatal(1, "Invalid L2 request %h", l2_req);
                end

                case (l2_req.id)
                    DEMAND_ID: begin
                        if (demand_active || (prefetch_active && prefetch_addr == l2_req.address)) begin
                            $fatal(1, "Duplicate demand %h", l2_req.address);
                        end
                        demand_active <= 1'b1;
                        demand_addr <= l2_req.address;
                    end

                    PREFETCH_ID: begin
                        if (prefetch_active || (demand_active && demand_addr == l2_req.address)) begin
                            $fatal(1, "Duplicate prefetch %h", l2_req.address);
                        end
                        prefetch_active <= 1'b1;
                        prefetch_addr <= l2_req.address;
                    end

                    default: $fatal(1, "Unknown L2 ID");
                endcase
            end

            if (l2_resp_valid && l2_resp_ready) begin
                if (l2_resp.id == DEMAND_ID) begin
                    demand_active <= 1'b0;
                end
                else begin
                    prefetch_active <= 1'b0;
                end
            end
        end
    end

    task automatic passed(input string name);
        tests_passed++;
        $display("PASS %0d: %s", tests_passed, name);
    endtask

    // Drive on falling edges so inputs settle before the DUT samples them.
    task automatic reset_cache;
        reset = 1'b1;
        @(negedge clk);
        if (cpu_req_ready !== 0 || cpu_resp_valid !== 0 ||
            l2_req_valid !== 0 || l2_resp_ready !== 0) begin
            $fatal(1, "Handshake during reset");
        end
        reset = 1'b0;
        #1;
    endtask

    task automatic fetch(
        input logic [31:0] address,
        input access_size_t size = SIZE_WORD,
        input logic write = 1'b0
    );
        if (cpu_req_ready !== 1'b1) begin
            $fatal(1, "CPU blocked at %h", address);
        end
        cpu_id++;
        cpu_req = '0;
        cpu_req.id = cpu_id;
        cpu_req.address = address;
        cpu_req.size = size;
        cpu_req.write = write;
        cpu_req_valid = 1'b1;
        @(negedge clk);
        cpu_req_valid = 1'b0;
        cpu_req = 'x; // Only the saved request should be used
        @(negedge clk);
    endtask

    task automatic check_cpu(
        input logic [31:0] address,
        input logic error = 1'b0,
        input int stalls = 0
    );
        cache_resp_t expected;
        expected.id = cpu_id;
        expected.error = error;
        expected.read_data = error ? '0 : memory_word(address);
        for (int i = 0; i <= stalls; i++) begin
            if (cpu_resp_valid !== 1 || cpu_resp !== expected || cpu_req_ready !== 0) begin
                $fatal(1, "CPU %h expected %h, got %h valid=%b", address, expected, cpu_resp, cpu_resp_valid);
            end
            cpu_resp_ready = (i == stalls);
            @(negedge clk);
        end
        cpu_resp_ready = 1'b0;
        if (cpu_resp_valid !== 0 || cpu_req_ready !== 1) begin
            $fatal(1, "CPU response did not retire");
        end
    endtask

    task automatic accept_line(
        input logic [31:0] address,
        input logic [REQ_ID_WIDTH-1:0] id,
        input int stalls = 0
    );
        line_req_t expected;
        expected = '0;
        expected.address = address;
        expected.id = id;
        expected.source = SOURCE_ICACHE;
        repeat (3) begin
            if (l2_req_valid === 0) begin
                @(negedge clk);
            end
        end
        for (int i = 0; i <= stalls; i++) begin
            if (l2_req_valid !== 1 || l2_req !== expected) begin
                $fatal(1, "Expected L2 ID %d address %h, got %h valid=%b", id, address, l2_req, l2_req_valid);
            end
            l2_req_ready = (i == stalls);
            @(negedge clk);
        end
        l2_req_ready = 1'b0;
    endtask

    task automatic reply(
        input logic [REQ_ID_WIDTH-1:0] id,
        input logic error = 1'b0
    );
        logic [31:0] address;
        logic [LINE_BITS-1:0] line;
        address = (id == DEMAND_ID) ? demand_addr : prefetch_addr;
        for (int i = 0; i < LINE_BYTES / 4; i++) begin
            line[i * 32 +: 32] = memory_word(address + i * 4);
        end
        l2_resp = '0;
        l2_resp.id = id;
        l2_resp.source = SOURCE_ICACHE;
        l2_resp.read_data = error ? '1 : line;
        l2_resp.error = error;
        l2_resp_valid = 1'b1;
        #1;
        if (l2_resp_ready !== 1 || (id == DEMAND_ID ? demand_active : prefetch_active) !== 1) begin
            $fatal(1, "Unexpected response handshake for ID %d", id);
        end
        @(negedge clk);
        l2_resp_valid = 1'b0;
        l2_resp = '0;
    endtask

    task automatic miss(input logic [31:0] address);
        fetch(address);
        accept_line(address & 32'hffff_ffe0, DEMAND_ID);
        reply(DEMAND_ID);
        check_cpu(address);
    endtask

    task automatic hit(input logic [31:0] address);
        fetch(address);
        check_cpu(address);
    endtask

    task automatic quiet;
        repeat (3) begin
            if (l2_req_valid !== 0 || cpu_resp_valid !== 0 || cpu_req_ready !== 1) begin
                $fatal(1, "Unexpected traffic, L2 address %h", l2_req.address);
            end
            @(negedge clk);
        end
    endtask

    task automatic start_prefetch;
        reset_cache();
        miss('h100c);
        accept_line('h1020, PREFETCH_ID);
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
        cpu_id = 8'hf0;

        reset_cache();
        miss('h100c);
        for (int i = 0; i < 8; i++) begin
            hit('h1000 + i * 4);
        end
        accept_line('h1020, PREFETCH_ID, 3);
        hit('h101c);
        passed("Cold miss, all eight word offsets and hits during stalled and outstanding prefetch");

        // A, B and C map to set 0. Touch A to make B the victim.
        miss('h1800);
        hit('h1004);
        miss('h2000);
        hit('h1008);
        miss('h1800);
        passed("Two-way LRU eviction with a prefetch outstanding");

        start_prefetch();
        fetch('h3008);
        accept_line('h3000, DEMAND_ID, 3);
        reply(DEMAND_ID);
        reply(PREFETCH_ID);
        check_cpu('h3008, 0, 4);
        if (dut.pf_buffer_valid !== 1 || dut.valid_array[1][0] !== 0 ||
            dut.valid_array[1][1] !== 0) begin
            $fatal(1, "Speculative line entered cache early");
        end
        hit('h1028);
        if (dut.pf_buffer_valid !== 0 || dut.valid_array[1][0] !== 1) begin
            $fatal(1, "Buffer promotion failed");
        end
        accept_line('h1040, PREFETCH_ID);
        hit('h103c);
        passed("Demand first, CPU backpressure, buffer promotion and sequential prefetch");

        start_prefetch();
        fetch('h4004);
        accept_line('h4000, DEMAND_ID);
        reply(PREFETCH_ID);
        if (cpu_resp_valid !== 0 || dut.pf_buffer_valid !== 1) begin
            $fatal(1, "Prefetch completed unrelated demand");
        end
        reply(DEMAND_ID);
        check_cpu('h4004);
        accept_line('h4020, PREFETCH_ID);
        passed("Prefetch first with two outstanding requests");

        reset_cache();
        miss('h1000);
        fetch('h1024);
        accept_line('h1020, PREFETCH_ID);
        repeat (4) begin
            if (l2_req_valid !== 0 || cpu_resp_valid !== 0 || cpu_req_ready !== 0) begin
                $fatal(1, "Duplicate request or early response during merge");
            end
            @(negedge clk);
        end
        reply(PREFETCH_ID);
        @(negedge clk);
        check_cpu('h1024);
        passed("Merge while prefetch is queued and waiting");

        start_prefetch();
        fetch('h1030);
        reply(PREFETCH_ID, 1);
        accept_line('h1020, DEMAND_ID);
        reply(DEMAND_ID);
        check_cpu('h1030);
        passed("Failed merged prefetch retries as a demand");

        start_prefetch();
        reply(PREFETCH_ID, 1);
        quiet();
        fetch('h1020);
        accept_line('h1020, DEMAND_ID);
        reply(DEMAND_ID, 1);
        check_cpu('h1020, 1);
        quiet();
        miss('h1020);
        passed("Prefetch error ignored, demand error returned and failed line retried");

        reset_cache();
        fetch('h5000);
        accept_line('h5000, DEMAND_ID);
        l2_resp_valid = 1;
        l2_resp.source = SOURCE_DCACHE;
        l2_resp.id = DEMAND_ID;
        #1;
        if (l2_resp_ready !== 0) begin
            $fatal(1, "Accepted another cache's response");
        end
        l2_resp.source = SOURCE_ICACHE;
        l2_resp.id = PREFETCH_ID;
        #1;
        if (l2_resp_ready !== 0) begin
            $fatal(1, "Accepted inactive prefetch ID");
        end
        l2_resp.id = 8'hff;
        #1;
        if (l2_resp_ready !== 0) begin
            $fatal(1, "Accepted unknown transaction");
        end
        l2_resp_valid = 0;
        reply(DEMAND_ID);
        check_cpu('h5000);
        passed("L2 response source and active ID filtering");

        reset_cache();
        fetch('h1000, SIZE_WORD, 1);
        check_cpu('h1000, 1);
        fetch('h1000, SIZE_BYTE);
        check_cpu('h1000, 1);
        fetch('h1000, SIZE_HALF);
        check_cpu('h1000, 1);
        for (int i = 1; i <= 3; i++) begin
            fetch('h1000 + i);
            check_cpu('h1000 + i, 1);
        end
        quiet();
        miss('h1000);
        fetch('h1002);
        check_cpu('h1002, 1);
        hit('h1000);
        passed("Writes, byte and halfword reads, misalignment on misses and hits");

        start_prefetch();
        fetch('h8000);
        accept_line('h8000, DEMAND_ID);
        reset_cache();
        quiet();
        miss('h100c);
        passed("Reset clears outstanding transactions and invalidates cache");

        // Evict the original line while its next line is still in flight.
        start_prefetch();
        miss('h1800);
        miss('h2000);
        fetch('h1000);
        accept_line('h1000, DEMAND_ID);
        reply(PREFETCH_ID);
        reply(DEMAND_ID);
        check_cpu('h1000);
        quiet();
        hit('h1020);
        passed("Refill preserves an already buffered next line");

        reset_cache();
        fetch('h601c);
        @(negedge clk);
        if (l2_req_valid !== 1 || l2_req.address !== 'h6000 || l2_req.id !== DEMAND_ID) begin
            $fatal(1, "Expected demand request");
        end
        // Present the reply in the request handshake cycle and hold it until ready.
        l2_resp = '0;
        l2_resp.read_data = {memory_word('h601c), 224'b0};
        l2_req_ready = 1;
        l2_resp_valid = 1;
        #1;
        if (l2_resp_ready !== 0) begin
            $fatal(1, "Response accepted before request");
        end
        @(negedge clk);
        l2_req_ready = 0;
        if (l2_resp_ready !== 1) begin
            $fatal(1, "Held L2 response blocked");
        end
        @(negedge clk);
        l2_resp_valid = 0;
        l2_resp = '0;
        // Hold a second request across the first CPU response.
        cpu_req = '0;
        cpu_req.address = 'h601c;
        cpu_req.id = cpu_id + 1'b1;
        cpu_req.size = SIZE_WORD;
        cpu_req_valid = 1;
        check_cpu('h601c, 0, 3);
        cpu_id++;
        @(negedge clk);
        cpu_req_valid = 0;
        @(negedge clk);
        check_cpu('h601c);
        accept_line('h6020, PREFETCH_ID);
        reply(PREFETCH_ID);
        quiet();
        passed("Held CPU request and early L2 response accepted once");

        $display("All %0d instruction cache tests passed", tests_passed);
        $finish;
    end
endmodule
