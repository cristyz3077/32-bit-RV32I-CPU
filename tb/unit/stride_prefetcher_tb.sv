`timescale 1ns/1ps

module stride_prefetcher_tb;
    import cache_pkg::*;

    logic clk;
    logic reset;
    logic enable;
    logic demand_valid;
    logic [ADDR_WIDTH-1:0] demand_addr;
    logic prefetch_valid;
    logic prefetch_ready;
    logic [ADDR_WIDTH-1:0] prefetch_addr;

    stride_prefetcher dut (.*);

    // Use full region numbers and signed integer line numbers in the model
    bit valid [0:7];
    int region [0:7];
    int previous [0:7];
    int stride [0:7];
    int confidence [0:7];
    bit pending;
    logic [31:0] predicted;

    int cycles;
    int observations;
    int stalled_observations;
    int accepted;
    int discarded;
    int replacements;
    int tests_passed;
    int seed;

    always #5 clk = ~clk;

    task automatic passed(input string name);
        tests_passed++;
        $display("PASS %0d: %s", tests_passed, name);
    endtask

    // Drive before the rising edge and check after nonblocking assignments
    task automatic step(
        input logic [31:0] addr,
        input bit observe = 1,
        input bit ready = 1,
        input bit enabled = 1,
        input bit clear = 0
    );
        int page;
        int index;
        int line;
        int delta;
        int target;
        bit predict;
        bit stalled;
        logic [31:0] held_addr;

        @(negedge clk);
        demand_addr = addr;
        demand_valid = observe;
        prefetch_ready = ready;
        enable = enabled;
        reset = clear;
        #1;

        stalled = pending && !ready;
        held_addr = prefetch_addr;
        if (prefetch_valid !== pending || (pending && prefetch_addr !== predicted)) begin
            $fatal(1, "Output changed before clock edge at cycle %0d", cycles);
        end

        @(posedge clk);
        cycles++;
        if (clear) begin
            pending = 0;
            predicted = 0;
            for (int i = 0; i < 8; i++) begin
                valid[i] = 0;
                region[i] = 0;
                previous[i] = 0;
                stride[i] = 0;
                confidence[i] = 0;
            end
        end
        else begin
            predict = 0;
            if (enabled && observe) begin
                observations++;
                if (stalled) begin
                    stalled_observations++;
                end
                page = int'(addr >> 12);
                index = page % 8;
                line = int'(addr >> 5);

                if (!valid[index] || region[index] != page) begin
                    valid[index] = 1;
                    region[index] = page;
                    previous[index] = line;
                    stride[index] = 0;
                    confidence[index] = 0;
                end
                else if (line != previous[index]) begin
                    delta = line - previous[index];
                    target = line + delta;
                    if (delta == stride[index]) begin
                        // Each 4 KiB region contains 128 lines
                        predict = target >= page * 128 && target < (page + 1) * 128;
                        if (confidence[index] < 3) begin
                            confidence[index]++;
                        end
                    end
                    else begin
                        stride[index] = delta;
                        confidence[index] = 1;
                    end
                    previous[index] = line;
                end
            end

            if (pending && ready) begin
                accepted++;
                if (predict) begin
                    replacements++;
                end
                pending = 0;
            end
            if (predict) begin
                if (stalled) begin
                    discarded++;
                end
                else begin
                    predicted = target * 32;
                    pending = 1;
                end
            end
        end

        #1;
        if (prefetch_valid !== pending || (pending && prefetch_addr !== predicted)) begin
            $fatal(1, "Cycle %0d demand %h expected %b/%h got %b/%h",
                cycles, addr, pending, predicted, prefetch_valid, prefetch_addr);
        end
        if (clear && prefetch_addr !== '0) begin
            $fatal(1, "Reset did not clear the output");
        end
        if (stalled && !clear && (!prefetch_valid || prefetch_addr !== held_addr)) begin
            $fatal(1, "Stalled prediction changed");
        end

        // Check every entry, including observations made while L2 is stalled
        for (int i = 0; i < 8; i++) begin
            if (dut.valid_array[i] !== valid[i] ||
                int'(dut.tag_array[i]) !== region[i] / 8 ||
                int'(dut.last_line[i]) !== previous[i] ||
                int'($signed(dut.stride_array[i])) !== stride[i] ||
                int'(dut.confidence_array[i]) !== confidence[i]) begin
                $fatal(1, "Cycle %0d demand %h table mismatch in entry %0d", cycles, addr, i);
            end
        end
    endtask

    task automatic check_prediction(input logic [31:0] addr);
        if (!prefetch_valid || prefetch_addr !== addr) begin
            $fatal(1, "Expected prediction %h at cycle %0d", addr, cycles);
        end
    endtask

    initial begin
        clk = 0;
        reset = 1;
        enable = 0;
        demand_addr = 0;
        demand_valid = 0;
        prefetch_ready = 0;
        seed = 2026;
        void'($value$plusargs("seed=%d", seed));
        $display("Seed %0d", seed);
        void'($urandom(seed));
        if (ADDR_WIDTH != 32 || LINE_BYTES != 32 || OFFSET_BITS != 5 ||
            $size(dut.valid_array) != 8) begin
            $fatal(1, "Unexpected prefetcher geometry");
        end

        step(0, 1, 0, 1, 1);
        step('h1000);
        step('h1020);
        step('h1040);
        check_prediction('h1060);
        passed("Sequential stride and first prediction on third access");

        step('h1060);
        check_prediction('h1080);
        step('h1080);
        check_prediction('h10a0);
        passed("Accept old prediction and replace it in one cycle");

        for (int i = 5; i < 20; i++) begin
            step('h1000 + 32*i);
        end
        if (dut.confidence_array[1] !== 2'd3) begin
            $fatal(1, "Confidence did not saturate");
        end
        passed("Confidence saturates and stays at three");

        step('h2007);
        step('h2083);
        step('h211f);
        check_prediction('h2180);
        passed("Four-line stride with different byte offsets");

        step('h3fe0);
        step('h3f80);
        step('h3f20);
        check_prediction('h3ec0);
        passed("Signed descending stride");

        step('h3f21);
        step('h3f3f);
        step('h3ec4);
        check_prediction('h3e60);
        passed("Repeated same-line accesses preserve history");

        step('h3f00);
        step('h3f40);
        check_prediction('h3f80);
        step('h3f20);
        step('h3f00);
        check_prediction('h3ee0);
        passed("Stride changes and confidence restart");

        step(0, 0, 1, 1, 1);
        for (int i = 0; i < 8; i++) begin
            step(i*4096 + 512);
            step(i*4096 + 512 + 32*(i+1));
        end
        for (int i = 0; i < 8; i++) begin
            step(i*4096 + 512 + 64*(i+1));
            check_prediction(i*4096 + 512 + 96*(i+1));
        end
        passed("Independent training in all eight entries");

        step('h8000);
        step('h8020);
        step('h8040);
        check_prediction('h8060);
        step('h0260);
        step('h0280);
        step('h02a0);
        check_prediction('h02c0);
        passed("Index collision replaces tag and clears history");

        step(0, 0, 1, 1, 1);
        step(32'hffff_ffa0);
        step(32'hffff_ffc0);
        step(32'hffff_ffe0);
        step('h40);
        step('h20);
        step(0);
        step('h4fa0);
        step('h4fc0);
        step('h4fe0);
        step('h5040);
        step('h5020);
        step('h5000);
        passed("Upper and lower address limits and both region boundaries");

        step('h6000);
        step('h6020);
        step('h6040, 1, 1, 0);
        step('h60e0, 0);
        step('h6040);
        check_prediction('h6060);
        step('h6060, 1, 0, 0);
        check_prediction('h6060);
        step('h6060, 1, 1, 0);
        passed("Disable freezes learning and allows a pending request to drain");

        step('h6060, 1, 0);
        check_prediction('h6080);
        step('h60a0, 1, 0);
        step('h60e0, 1, 0);
        step('h6120, 1, 0);
        step('h6160, 1, 0);
        check_prediction('h6080);
        step('h61a0);
        check_prediction('h61e0);
        passed("Output held while demand learns a new stride every cycle");

        step('h61e0, 1, 0, 1, 1);
        step('h6220);
        step('h6260);
        step('h62a0);
        check_prediction('h62e0);
        passed("Reset during a stall clears prediction and all history");

        for (int burst = 0; burst < 1000; burst++) begin
            int page;
            int line;
            int delta;
            int length;
            page = $urandom_range(15);
            if ($urandom_range(3) == 0) begin
                page = $urandom_range(1048575);
            end
            line = $urandom_range(127);
            delta = int'($urandom_range(16)) - 8;
            length = $urandom_range(16, 3);
            for (int i = 0; i < length; i++) begin
                step((page << 12) | (line << 5) | $urandom_range(31),
                    $urandom_range(7) != 0, $urandom_range(2) != 0,
                    $urandom_range(9) != 0, $urandom_range(255) == 0);
                line = (line + delta) & 127;
            end
        end
        step(0, 0);
        if (pending || stalled_observations == 0 || discarded == 0 || replacements == 0) begin
            $fatal(1, "Missing handshake coverage");
        end
        passed("Randomized bursts, collisions, resets, enables and backpressure");
        $display("cycles=%0d observations=%0d stalled_observations=%0d accepted=%0d replacements=%0d dropped=%0d",
            cycles, observations, stalled_observations, accepted, replacements, discarded);
        $display("PASS %0d groups", tests_passed);
        $finish;
    end
endmodule
