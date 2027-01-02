`timescale 1ns/1ps

module cached_pipeline_cpu_tb;
    import cache_pkg::*;

    logic clk;
    logic reset_n;

    // Instruction cache interface
    logic cpu_i_req_valid;
    logic cpu_i_req_ready;
    cache_req_t cpu_i_req;
    logic cpu_i_resp_valid;
    logic cpu_i_resp_ready;
    cache_resp_t cpu_i_resp;

    // Data cache interface
    logic cpu_d_req_valid;
    logic cpu_d_req_ready;
    cache_req_t cpu_d_req;
    logic cpu_d_resp_valid;
    logic cpu_d_resp_ready;
    cache_resp_t cpu_d_resp;

    // Retirement information for verification
    logic retire_valid;
    logic [31:0] retire_pc;
    logic [4:0] retire_rd;
    logic retire_reg_write;
    logic [31:0] retire_data;

    // Fault reporting
    logic fault_valid;
    logic [31:0] fault_pc;

    cached_pipeline_cpu dut (.*);

    // Advance the original single-cycle CPU once per successful retirement
    logic ref_clk;
    logic ref_reset_n;
    logic [31:0] ref_pc;
    logic ref_write;
    logic [4:0] ref_rd;
    logic [31:0] ref_data;

    cpu_top reference_cpu (
        .clk(ref_clk),
        .reset_n(ref_reset_n),
        .debug_pc(ref_pc),
        .debug_reg_write(ref_write),
        .debug_rd_addr(ref_rd),
        .debug_writeback_data(ref_data)
    );

    localparam logic [31:0] END_LOOP = 32'h0000_006f;
    localparam logic [31:0] NO_ERROR = 32'hffff_ffff;
    localparam int ENTRIES = 16;

    logic [31:0] image [0:255];
    logic [7:0] ram [0:1023];

    typedef enum {
        NORMAL, OVERLAP, QUEUE_FULL, REDIRECT, LOAD_ERROR,
        STALLED_LOAD, STORE_ERROR, YOUNG_ERROR, WAITING_STORE, RESET_LIVE
    } scenario_t;

    scenario_t scenario;
    logic [31:0] stop_pc;
    logic [31:0] expected_fault;
    logic [31:0] i_fault_addr;
    logic [31:0] d_fault_addr;

    // Cache model transaction records
    bit i_active;
    cache_req_t i_request;
    int i_due;
    bit active [0:ENTRIES-1];
    cache_req_t transactions [0:ENTRIES-1];
    int due [0:ENTRIES-1];
    int sequence_num [0:ENTRIES-1];
    int delay_count;
    int data_live;
    int live_loads;
    int sent;
    int received;
    int i_sent;
    int i_received;
    bit i_taken;
    bit d_taken;
    bit retired;
    bit finished;
    bit observed_fault;
    bit blocked_d;
    bit blocked_i;
    bit stop_seen;

    // Performance counters
    int cycles;
    int instructions;
    int last_retire;
    int program_cycles;
    int fetch_stalls;
    int dependency_stalls;
    int measured_fetch;
    int measured_deps;
    int raw;
    int waw;
    int forwarded;
    int independent;
    int dual;
    int reordered;
    int peak_loads;
    int peak_entries;
    int full_stalls;
    int wraps;
    int redirects;
    int discards;
    int blocked_redirects;
    int d_stalls;
    int tests;
    int seed;
    int total_alu_mem;
    int total_reordered;
    int total_forward;
    int total_independent;
    int total_wraps;
    int total_discard;
    int total_blocked;
    int total_d_stalls;
    int max_loads;
    int max_entries;

    always #5 clk = ~clk;

    initial begin
        #5000000;
        $fatal(1, "Watchdog group=%0d pc=%h occupancy=%0d", tests+1, ref_pc, dut.sb.entry_count);
    end

    `define HOLD(valid, ready, payload) \
        assert property (@(posedge clk) disable iff (!reset_n) \
            valid && !ready |=> valid && $stable(payload)) \
            else $fatal(1, "Unstable handshake in group %0d at %t", tests+1, $time);

    `HOLD(cpu_i_req_valid, cpu_i_req_ready, cpu_i_req)
    `HOLD(cpu_d_req_valid, cpu_d_req_ready, cpu_d_req)
    `HOLD(cpu_i_resp_valid, cpu_i_resp_ready, cpu_i_resp)
    `HOLD(cpu_d_resp_valid, cpu_d_resp_ready, cpu_d_resp)
    `undef HOLD

    function automatic logic [31:0] load_value(input cache_req_t req);
        int a;
        a = int'(req.address);
        case (req.size)
            SIZE_BYTE: return {{24{req.sign_extend && ram[a][7]}}, ram[a]};
            SIZE_HALF: return {{16{req.sign_extend && ram[a+1][7]}}, ram[a+1], ram[a]};
            SIZE_WORD: return {ram[a+3], ram[a+2], ram[a+1], ram[a]};
            default: return '0;
        endcase
    endfunction

    function automatic bit misaligned(input cache_req_t req);
        return (req.size == SIZE_WORD && req.address[1:0] != 0) ||
               (req.size == SIZE_HALF && req.address[0]);
    endfunction

    // Evaluate handshakes using the signals sampled by the CPU
    always @(posedge clk) begin
        int id;
        int depth;
        bit failing;
        bit older_load;
        if (!reset_n) begin
            cycles = 0;
            instructions = 0;
            last_retire = 0;
            program_cycles = 0;
            fetch_stalls = 0;
            dependency_stalls = 0;
            raw = 0;
            waw = 0;
            forwarded = 0;
            independent = 0;
            dual = 0;
            reordered = 0;
            peak_loads = 0;
            peak_entries = 0;
            full_stalls = 0;
            wraps = 0;
            redirects = 0;
            discards = 0;
            blocked_redirects = 0;
            d_stalls = 0;
            sent = 0;
            received = 0;
            i_sent = 0;
            i_received = 0;
            data_live = 0;
            live_loads = 0;
            i_active = 0;
            retired = 0;
            finished = 0;
            observed_fault = 0;
            blocked_i = 0;
            blocked_d = 0;
            stop_seen = 0;
            i_taken = 0;
            d_taken = 0;
            delay_count = 0;
            for (int i = 0; i < ENTRIES; i++) begin
                active[i] = 0;
            end
        end
        else begin
            cycles++;
            retired = retire_valid;
            i_taken = cpu_i_resp_valid && cpu_i_resp_ready;
            d_taken = cpu_d_resp_valid && cpu_d_resp_ready;
            failing = (d_taken && cpu_d_resp.error) ||
                      (dut.ex_complete_valid && dut.ex_complete_error);
            if (cycles-last_retire > 2500 && !finished && !fault_valid) begin
                $fatal(1, "No retirement: group %0d PC %h EX %h active=%0d", tests+1, ref_pc, dut.ex_pc, data_live);
            end
            if (dut.rf.regs[0] !== 0 || (retire_reg_write && (!retire_valid || retire_rd == 0))) begin
                $fatal(1, "Bad RF enable or x0 modified");
            end
            if (retire_valid) begin
                if (fault_valid || retire_pc !== ref_pc || retire_pc == expected_fault ||
                    retire_reg_write !== ref_write ||
                    (ref_write && (retire_rd !== ref_rd || retire_data !== ref_data))) begin
                    $fatal(1, "Group %0d retirement %0d cycle %0d got %h x%0d=%h we=%b expected %h x%0d=%h we=%b",
                        tests+1, instructions, cycles, retire_pc, retire_rd, retire_data,
                        retire_reg_write, ref_pc, ref_rd, ref_data, ref_write);
                end
                last_retire = cycles;
                if (retire_pc == stop_pc) begin
                    finished = 1;
                end
                else begin
                    instructions++;
                    program_cycles = cycles;
                end
            end
            if (fault_valid) begin
                if (fault_pc !== expected_fault || ref_pc !== expected_fault || retire_valid || retire_reg_write) begin
                    $fatal(1, "Imprecise fault got %h expected %h oldest %h", fault_pc, expected_fault, ref_pc);
                end
                observed_fault = 1;
            end
            if ((stop_seen || failing || dut.halt_now || fault_valid) &&
                ((cpu_d_req_valid && !blocked_d) || (cpu_i_req_valid && !blocked_i) || dut.decode_fire)) begin
                $fatal(1, "New younger operation after known fault cycle=%0d PC=%h", cycles, dut.ex_pc);
            end
            if (failing || dut.halt_now) begin
                stop_seen = 1;
            end

            if (cpu_i_req_valid && cpu_i_req_ready) begin
                if (i_active || cpu_i_req.write || cpu_i_req.size != SIZE_WORD ||
                    cpu_i_req.id != 0 || cpu_i_req.address >= 1024 || cpu_i_req.address[1:0] != 0) begin
                    $fatal(1, "Invalid fetch %h", cpu_i_req);
                end
                i_active = 1;
                i_request = cpu_i_req;
                i_due = cycles + $urandom_range(6, 1);
                i_sent++;
            end
            if (i_taken) begin
                if (!i_active || cpu_i_resp.id != i_request.id) begin
                    $fatal(1, "Unexpected I-cache response");
                end
                if (dut.fetch_discard || dut.fetch_cancel) begin
                    discards++;
                end
                i_received++;
                i_active = 0;
            end
            if (dut.redirect) begin
                if (!cpu_i_req_valid && !i_active) begin
                    $fatal(1, "Expected a speculative sequential fetch");
                end
                redirects++;
                if (cpu_i_req_valid && !cpu_i_req_ready) begin
                    blocked_redirects++;
                end
            end
            if ((cpu_i_req_valid && !cpu_i_req_ready) ||
                (i_active && !cpu_i_resp_valid && !dut.fetch_discard)) begin
                fetch_stalls++;
            end

            if (d_taken) begin
                id = int'(cpu_d_resp.id);
                if (id >= ENTRIES || !active[id]) begin
                    $fatal(1, "Unexpected D-cache completion %0d", id);
                end
                if (transactions[id].write) begin
                    if (dut.head_id != cpu_d_resp.id || !dut.head_valid) begin
                        $fatal(1, "Non-head store acknowledged");
                    end
                    if (!cpu_d_resp.error) begin
                        for (int j = 0; j < (1 << int'(transactions[id].size)); j++) begin
                            ram[int'(transactions[id].address)+j] = transactions[id].write_data[j*8 +: 8];
                        end
                    end
                end
                else begin
                    for (int i = 0; i < ENTRIES; i++) begin
                        if (active[i] && sequence_num[i] < sequence_num[id]) begin
                            reordered++;
                            break;
                        end
                    end
                    live_loads--;
                end
                active[id] = 0;
                data_live--;
                received++;
            end
            if (cpu_d_req_valid && !cpu_d_req_ready) begin
                d_stalls++;
            end
            if (cpu_d_req_valid && cpu_d_req.write &&
                (!dut.head_valid || dut.head_id != cpu_d_req.id || data_live != 0 ||
                 stop_seen || fault_valid)) begin
                $fatal(1, "Premature store PC %h", dut.ex_pc);
            end
            if (cpu_d_req_valid && cpu_d_req_ready) begin
                id = int'(cpu_d_req.id);
                if (id >= ENTRIES || active[id] || cpu_d_req.address >= 1024 ||
                    !dut.sb.entries[id].valid || dut.sb.entries[id].pc != dut.ex_pc) begin
                    $fatal(1, "Bad memory issue %h PC=%h", cpu_d_req, dut.ex_pc);
                end
                if (cpu_d_req.write && (ref_pc != dut.ex_pc ||
                    !reference_cpu.data_mem_write_enable ||
                    reference_cpu.alu_result != cpu_d_req.address ||
                    reference_cpu.rs2_data != cpu_d_req.write_data)) begin
                    $fatal(1, "Store address, ordering or data mismatch at %h", dut.ex_pc);
                end
                active[id] = 1;
                transactions[id] = cpu_d_req;
                due[id] = cycles + $urandom_range(55, 2);
                sequence_num[id] = sent;
                sent++;
                data_live++;
                if (!cpu_d_req.write) begin
                    live_loads++;
                    if (live_loads > peak_loads) begin
                        peak_loads = live_loads;
                    end
                end
            end
            blocked_d = cpu_d_req_valid && !cpu_d_req_ready;
            blocked_i = cpu_i_req_valid && !cpu_i_req_ready;

            depth = int'(dut.sb.entry_count);
            if (depth > peak_entries) begin
                peak_entries = depth;
            end
            if (dut.alloc_valid && (!dut.rs1_ready || !dut.rs2_ready || dut.sb.waw_hazard)) begin
                dependency_stalls++;
                if (!dut.rs1_ready || !dut.rs2_ready) begin
                    raw++;
                end
                if (dut.sb.waw_hazard) begin
                    waw++;
                end
            end
            if (dut.alloc_valid && !dut.alloc_ready && depth == ENTRIES) begin
                full_stalls++;
            end
            if (dut.decode_fire) begin
                if (dut.alloc_id == REQ_ID_WIDTH'(ENTRIES-1)) begin
                    wraps++;
                end
                if ((dut.uses_rs1 && dut.sb.reg_busy[dut.rs1_addr]) ||
                    (dut.uses_rs2 && dut.sb.reg_busy[dut.rs2_addr])) begin
                    forwarded++;
                end
            end
            if (dut.ex_complete_valid && d_taken) begin
                if (dut.ex_complete_id == cpu_d_resp.id) begin
                    $fatal(1, "Duplicate completion ID");
                end
                dual++;
            end
            if (dut.ex_complete_valid && !dut.ex_error && !dut.ex_branch && !dut.ex_jump) begin
                older_load = 0;
                for (int i = 0; i < ENTRIES; i++) begin
                    if (active[i] && !transactions[i].write) begin
                        older_load = 1;
                    end
                end
                if (older_load) begin
                    independent++;
                end
            end

            // Exclude speculative fetches after the program's last retirement
            if (retire_valid && retire_pc != stop_pc) begin
                measured_fetch = fetch_stalls;
                measured_deps = dependency_stalls;
            end
        end
    end

    // Independent request stalls, variable latency and arbitrary D response order
    always @(negedge clk) begin
        int picked;
        int id;
        int start;
        bit eligible;
        if (!reset_n) begin
            cpu_i_req_ready = 0;
            cpu_d_req_ready = 0;
            cpu_i_resp_valid = 0;
            cpu_d_resp_valid = 0;
            cpu_i_resp = '0;
            cpu_d_resp = '0;
        end
        else begin
            cpu_i_req_ready = !i_active && $urandom_range(3) != 0;
            cpu_d_req_ready = $urandom_range(2) != 0;
            if (scenario == REDIRECT && dut.redirect) begin
                cpu_i_req_ready = dut.ex_jump && dut.ex_opcode == 7'b1101111;
            end
            if (scenario == STALLED_LOAD && dut.ex_pc == 4 && delay_count < 10) begin
                cpu_i_req_ready = 0; // Keep both cache requests held across the fault
                cpu_d_req_ready = 0;
                if (cpu_d_req_valid) begin
                    delay_count++;
                end
            end
            if (scenario == RESET_LIVE && sent != 0) begin
                cpu_d_req_ready = 0;
            end
            if (i_taken) begin
                cpu_i_resp_valid = 0;
            end
            if (d_taken) begin
                cpu_d_resp_valid = 0;
            end
            if (!cpu_i_resp_valid && i_active && cycles >= i_due) begin
                cpu_i_resp_valid = 1;
                cpu_i_resp = '0;
                cpu_i_resp.id = i_request.id;
                cpu_i_resp.read_data = image[i_request.address[9:2]];
                cpu_i_resp.error = i_request.address == i_fault_addr;
            end

            start = $urandom_range(ENTRIES-1);
            picked = -1;
            for (int i = 0; i < ENTRIES; i++) begin
                id = (start+i) % ENTRIES;
                if (active[id]) begin
                    eligible = cycles >= due[id];
                    case (scenario)
                        OVERLAP: begin
                            case (transactions[id].address)
                                0: eligible = cycles > 140;
                                4: eligible = dut.ex_valid && dut.ex_pc == 8;
                                8: eligible = cycles > 240;
                                default: begin
                                end
                            endcase
                        end
                        QUEUE_FULL: eligible = cycles > 440;
                        WAITING_STORE: eligible = dut.ex_valid && dut.ex_store;
                        LOAD_ERROR: eligible = dut.ex_valid && dut.ex_pc == 4;
                        STALLED_LOAD: eligible = delay_count >= 3;
                        YOUNG_ERROR: eligible = transactions[id].address == 0 ? cycles > 100 : 1;
                        RESET_LIVE: eligible = 0;
                        default: begin
                            // Use the randomized due cycle
                        end
                    endcase
                    if (eligible && picked < 0) begin
                        picked = id;
                    end
                end
            end
            if (!cpu_d_resp_valid && picked >= 0) begin
                cpu_d_resp_valid = 1;
                cpu_d_resp = '0;
                cpu_d_resp.id = REQ_ID_WIDTH'(picked);
                cpu_d_resp.error = transactions[picked].address == d_fault_addr ||
                                   misaligned(transactions[picked]);
                if (!transactions[picked].write && !cpu_d_resp.error) begin
                    cpu_d_resp.read_data = load_value(transactions[picked]);
                end
            end
        end
    end

    // A terminal self-loop lets the older pipeline instructions drain
    task automatic prepare;
        reset_n = 0;
        ref_reset_n = 0;
        scenario = NORMAL;
        i_fault_addr = NO_ERROR;
        d_fault_addr = NO_ERROR;
        expected_fault = NO_ERROR;
        for (int i = 0; i < 256; i++) begin
            image[i] = END_LOOP;
        end
        for (int i = 0; i < 1024; i++) begin
            ram[i] = 0;
            reference_cpu.dmem_inst.memory[i] = 0;
        end
        @(negedge clk);
        #2;
        ref_clk = 1;
        #1;
        ref_clk = 0;
    endtask

    task automatic start_case(input int words);
        stop_pc = words*4;
        for (int i = 0; i < 256; i++) begin
            reference_cpu.imem_inst.memory[i] = image[i];
        end
        ref_reset_n = 1;
        reset_n = 1;
    endtask

    task automatic advance;
        @(negedge clk);
        #1;
        if (retired) begin
            ref_clk = 1;
            #1;
            ref_clk = 0;
        end
        #1;
    endtask

    task automatic compare_state;
        for (int i = 0; i < 32; i++) begin
            if (dut.rf.regs[i] !== reference_cpu.rf_inst.regs[i]) begin
                $fatal(1, "Group %0d x%0d got %h expected %h", tests+1, i,
                    dut.rf.regs[i], reference_cpu.rf_inst.regs[i]);
            end
        end
        for (int i = 0; i < 1024; i++) begin
            if (ram[i] !== reference_cpu.dmem_inst.memory[i]) begin
                $fatal(1, "Group %0d memory byte %0d got %h expected %h",
                    tests+1, i, ram[i], reference_cpu.dmem_inst.memory[i]);
            end
        end
    endtask

    task automatic check_case(input string name);
        while (!finished && !fault_valid) begin
            advance();
        end
        if (expected_fault != NO_ERROR) begin
            if (!fault_valid || finished) begin
                $fatal(1, "Expected precise fault at %h", expected_fault);
            end
            // Allow older requests already presented to complete their handshake
            repeat (120) begin
                advance();
                if (!fault_valid || fault_pc !== expected_fault || retire_valid ||
                    retire_reg_write || dut.decode_fire) begin
                    $fatal(1, "Fault state changed without reset");
                end
            end
            if (data_live != 0 || i_active || cpu_d_req_valid || cpu_i_req_valid) begin
                $fatal(1, "Undrained traffic after fault");
            end
        end
        else if (fault_valid || instructions == 0 || sent != received || data_live != 0) begin
            $fatal(1, "Unexpected fault or unfinished memory operation");
        end
        compare_state();
        total_alu_mem += dual;
        total_reordered += reordered;
        total_forward += forwarded;
        total_independent += independent;
        total_wraps += wraps;
        total_discard += discards;
        total_blocked += blocked_redirects;
        total_d_stalls += d_stalls;
        if (peak_loads > max_loads) begin
            max_loads = peak_loads;
        end
        if (peak_entries > max_entries) begin
            max_entries = peak_entries;
        end
        tests++;
        if (expected_fault == NO_ERROR) begin
            $display("PASS %s inst=%0d cycles=%0d CPI=%.3f fetch_wait=%0d deps=%0d loads=%0d occupancy=%0d independent=%0d",
                name, instructions, program_cycles, real'(program_cycles)/instructions,
                measured_fetch, measured_deps, peak_loads, peak_entries, independent);
        end
        else begin
            $display("PASS %s fault_pc=%h retired_before_fault=%0d", name, fault_pc, instructions);
        end
    endtask

    task automatic run_hex(input string name, input int words);
        int file_handle;
        logic [31:0] word;
        prepare();
        file_handle = $fopen({"programs/", name, ".hex"}, "r");
        if (file_handle == 0) begin
            $fatal(1, "Cannot open program %s", name);
        end
        for (int i = 0; i < words; i++) begin
            if ($fscanf(file_handle, "%h", word) != 1) begin
                $fatal(1, "Missing instruction %0d in %s", i, name);
            end
            image[i] = word;
        end
        if ($fscanf(file_handle, "%h", word) == 1) begin
            $fatal(1, "Unexpected extra instructions in %s", name);
        end
        $fclose(file_handle);
        start_case(words);
        check_case(name);
    endtask

    // Generate small directed programs without requiring a RISC-V assembler
    function automatic logic [31:0] addi(input int rd, input int rs, input int imm);
        return {imm[11:0], rs[4:0], 3'b000, rd[4:0], 7'h13};
    endfunction

    function automatic logic [31:0] lw(input int rd, input int offset);
        return {offset[11:0], 5'b0, 3'b010, rd[4:0], 7'h03};
    endfunction

    function automatic logic [31:0] sw(input int rs, input int offset);
        return {offset[11:5], rs[4:0], 5'b0, 3'b010, offset[4:0], 7'h23};
    endfunction

    initial begin
        clk = 0;
        reset_n = 0;
        ref_clk = 0;
        ref_reset_n = 0;
        seed = 2027;
        void'($value$plusargs("seed=%d", seed));
        void'($urandom(seed));
        #1;
        $display("Seed %0d", seed);

        // A younger load must not launch on the same edge as an older error
        prepare();
        scenario = LOAD_ERROR;
        d_fault_addr = 0;
        expected_fault = 0;
        image[0] = lw(1, 0);
        image[1] = lw(2, 4);
        image[2] = sw(2, 8);
        start_case(3);
        check_case("Older load fault cancels younger issue");
        if (sent != 1) begin
            $fatal(1, "Younger load escaped after error");
        end

        run_hex("cpu_full_test", 8);
        run_hex("cpu_alu_full_test", 19);
        run_hex("cpu_branch_false", 12);
        run_hex("cpu_branch_test", 15);
        run_hex("cpu_edge_test", 15);
        run_hex("cpu_jump_test", 10);
        run_hex("cpu_memory_test", 13);
        run_hex("cpu_upper_test", 4);
        run_hex("pipeline_hazard_test", 33);

        prepare();
        scenario = OVERLAP;
        image[0] = lw(1, 0);
        image[1] = lw(2, 4);
        image[2] = addi(3, 0, 9);
        image[3] = 32'h0021_8233; // add x4, x3, x2
        image[4] = addi(6, 1, 5); // RAW on the slow load
        image[5] = lw(7, 8);
        image[6] = addi(7, 0, 28); // WAW on another load
        image[7] = sw(7, 16);
        image[8] = lw(8, 16);
        start_case(9);
        check_case("Reordered loads, independent EX, forwarding, dual completion and hazards");
        if (peak_loads < 2 || reordered == 0 || independent == 0 || dual == 0 ||
            forwarded == 0 || raw == 0 || waw == 0) begin
            $fatal(1, "Incomplete overlap coverage");
        end

        prepare();
        scenario = QUEUE_FULL;
        image[0] = lw(1, 0);
        for (int i = 1; i <= 22; i++) begin
            image[i] = addi(i+1, 0, i);
        end
        for (int i = 23; i < 90; i++) begin
            image[i] = addi(24, 24, 1);
        end
        image[90] = sw(24, 12);
        start_case(91);
        check_case("Queue exhaustion, retirement and repeated pointer wrap");
        if (peak_entries != ENTRIES || full_stalls == 0 || wraps < 5) begin
            $fatal(1, "Missing wrap or queue pressure");
        end

        prepare();
        scenario = REDIRECT;
        image[0] = 32'h0000_0463; // beq x0, x0, +8
        image[1] = sw(0, 4);
        image[2] = 32'h0080_02ef; // jal x5, +8
        image[3] = addi(8, 0, 99);
        image[4] = addi(9, 0, 29);
        image[5] = 32'h0004_8567; // jalr x10, 0(x9) clears bit zero
        image[6] = sw(5, 8);
        image[7] = addi(11, 10, 1);
        i_fault_addr = 12; // Fault on the discarded JAL fall-through
        start_case(8);
        check_case("Branch, JAL, JALR and discarded wrong-path fetch error");
        if (redirects < 3 || discards < 3 || blocked_redirects < 2 || sent != 0) begin
            $fatal(1, "Missing redirect paths");
        end

        prepare();
        scenario = STALLED_LOAD;
        d_fault_addr = 0;
        expected_fault = 0;
        image[0] = lw(1, 0);
        image[1] = lw(2, 4);
        image[2] = sw(2, 12);
        start_case(3);
        check_case("Drain stalled load after fault while preserving payload");
        if (sent != 2 || d_stalls < 8) begin
            $fatal(1, "Blocked load handshake lost");
        end

        prepare();
        scenario = YOUNG_ERROR;
        d_fault_addr = 4;
        expected_fault = 4;
        image[0] = lw(1, 0);
        image[1] = lw(2, 4);
        image[2] = addi(3, 0, 57);
        image[3] = sw(3, 8);
        start_case(4);
        check_case("Younger error waits behind successful older load");
        if (sent != 2 || instructions != 1) begin
            $fatal(1, "Imprecise load exception");
        end

        prepare();
        scenario = WAITING_STORE;
        image[0] = lw(1, 0);
        image[1] = addi(3, 0, 77);
        image[2] = sw(3, 8);
        d_fault_addr = 0;
        expected_fault = 0;
        start_case(3);
        check_case("Older load fails while younger store waits in EX");
        if (sent != 1 || independent == 0 || !observed_fault) begin
            $fatal(1, "Younger ALU or store escaped a fault");
        end

        prepare();
        scenario = STORE_ERROR;
        image[0] = addi(3, 0, 72);
        image[1] = sw(3, 4);
        image[2] = sw(3, 8);
        d_fault_addr = 4;
        expected_fault = 4;
        start_case(3);
        check_case("Failed store cannot change RAM or issue its successor");

        prepare();
        image[0] = addi(1, 0, 8);
        image[1] = addi(3, 0, 21);
        image[2] = sw(3, 0);
        i_fault_addr = 4;
        expected_fault = 4;
        start_case(3);
        check_case("I-cache error with younger store");

        prepare();
        image[0] = addi(1, 0, 8);
        image[1] = 32'h0020_02ef; // Misaligned JAL
        expected_fault = 4;
        start_case(2);
        check_case("Misaligned control transfer suppresses link write");

        prepare();
        image[0] = lw(1, 2);
        expected_fault = 0;
        start_case(1);
        check_case("Misaligned load error");

        prepare();
        image[0] = 32'h0000_3083; // Invalid load width
        start_case(1);
        expected_fault = 0;
        check_case("Invalid size faults locally");
        if (sent != 0) begin
            $fatal(1, "Invalid access reached memory");
        end

        prepare();
        scenario = RESET_LIVE;
        image[0] = lw(1, 0);
        image[1] = lw(2, 4);
        start_case(2);
        while (data_live == 0 || !blocked_d) begin
            advance();
        end
        prepare();
        image[0] = addi(0, 0, 77);
        image[1] = addi(5, 0, 18);
        image[2] = addi(6, 0, -1);
        image[3] = sw(6, 0);
        image[4] = lw(0, 0);
        image[5] = addi(7, 0, 3);
        start_case(6);
        check_case("Reset cancels active and stalled accesses, x0 remains zero");

        if (max_loads < 2 || max_entries < 16 || total_alu_mem == 0 ||
            total_forward == 0 || total_discard == 0 || total_blocked == 0 || total_wraps == 0) begin
            $fatal(1, "Missing coverage");
        end
        $display("PASS seed=%0d groups=%0d peak_loads=%0d occupancy=%0d simultaneous=%0d reordered=%0d forwarded=%0d independent=%0d wraps=%0d discarded=%0d stalled_redirects=%0d D_stalls=%0d",
            seed, tests, max_loads, max_entries, total_alu_mem, total_reordered,
            total_forward, total_independent, total_wraps, total_discard, total_blocked, total_d_stalls);
        $finish;
    end
endmodule
