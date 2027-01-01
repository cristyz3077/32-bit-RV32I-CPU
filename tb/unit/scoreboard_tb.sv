`timescale 1ns/1ps

module scoreboard_tb
    import cache_pkg::*;
#(
    parameter int ENTRY_COUNT = 16
);

    logic clk;
    logic reset;

    // Allocate an instruction
    logic alloc_valid;
    logic alloc_ready;
    logic [31:0] alloc_pc;
    logic [4:0] alloc_rd;
    logic alloc_reg_write;
    logic [REQ_ID_WIDTH-1:0] alloc_id;

    // Source register queries
    logic uses_rs1;
    logic uses_rs2;
    logic [4:0] rs1_addr;
    logic [4:0] rs2_addr;
    logic [31:0] rf_rs1_data;
    logic [31:0] rf_rs2_data;

    logic rs1_ready;
    logic rs2_ready;
    logic [31:0] rs1_data;
    logic [31:0] rs2_data;

    // ALU completion
    logic ex_complete_valid;
    logic [REQ_ID_WIDTH-1:0] ex_complete_id;
    logic [31:0] ex_complete_data;
    logic ex_complete_error;

    // Memory completion
    logic mem_complete_valid;
    logic [REQ_ID_WIDTH-1:0] mem_complete_id;
    logic [31:0] mem_complete_data;
    logic mem_complete_error;

    // Oldest instruction
    logic head_valid;
    logic [REQ_ID_WIDTH-1:0] head_id;

    // In-order retirement
    logic retire_valid;
    logic retire_ready;
    logic [31:0] retire_pc;
    logic [4:0] retire_rd;
    logic retire_reg_write;
    logic [31:0] retire_data;
    logic retire_error;

    scoreboard #(.ENTRY_COUNT(ENTRY_COUNT)) dut (.*);

    typedef logic [REQ_ID_WIDTH-1:0] id_t;

    // Keep issued instructions in program order, independent of the RTL pointers
    typedef struct packed {
        id_t id;
        logic [31:0] pc;
        logic [4:0] rd;
        logic writes;
        logic memory;
        logic done;
        logic error;
        logic [31:0] data;
    } instruction_t;

    instruction_t queue [0:ENTRY_COUNT-1];
    logic [31:0] registers [0:31];
    bit memory_op;
    bit took_alloc;
    bit took_retire;
    int used;
    int issued;
    int retired;
    int flushed;
    int epoch_issued;
    int cycles;
    int groups;
    int wraps;
    int raw_stalls;
    int waw_stalls;
    int bypasses;
    int dual;
    int simultaneous;
    int replacements;
    int faults;
    int held;
    int seed;
    int count;
    int serial;
    int baseline;

    always #5 clk = ~clk;

    initial begin
        #2000000;
        $fatal(1, "Timeout after %0d groups", groups);
    end

    // A completed head must stay unchanged until retirement
    assert property (@(posedge clk) disable iff (reset)
        retire_valid && !retire_ready |=> retire_valid &&
        $stable({head_id, retire_pc, retire_rd, retire_reg_write, retire_data, retire_error}))
        else $fatal(1, "Retirement payload changed during a stall");

    assert property (@(posedge clk) disable iff (reset)
        alloc_valid && !alloc_ready |=> alloc_valid &&
        $stable({alloc_pc, alloc_rd, alloc_reg_write, uses_rs1, uses_rs2, rs1_addr, rs2_addr}))
        else $fatal(1, "Driver dropped or changed a stalled instruction");

    // Resolve operands by scanning issued instructions for the sole writer
    function automatic int writer(input logic [4:0] reg_num);
        int owner;
        owner = -1;
        for (int i = 0; i < used; i++) begin
            if (queue[i].writes && queue[i].rd == reg_num) begin
                if (owner >= 0 || reg_num == 0) begin
                    $fatal(1, "Multiple owners or illegal x0 writer");
                end
                owner = i;
            end
        end
        return owner;
    endfunction

    task automatic check_source(
        input bit enabled,
        input logic [4:0] addr,
        input logic [31:0] rf_data,
        input logic ready,
        input logic [31:0] value
    );
        int owner;
        bit available;
        logic [31:0] operand;
        available = 1;
        operand = 0;
        if (enabled && addr != 0) begin
            owner = writer(addr);
            if (owner < 0) begin
                operand = rf_data;
            end
            else begin
                available = queue[owner].done && !queue[owner].error;
                if (available) begin
                    operand = queue[owner].data;
                    if (alloc_valid) begin
                        bypasses++;
                    end
                end
            end
        end
        if (ready !== available || value !== operand) begin
            $fatal(1, "Cycle %0d x%0d expected ready/data %b/%h got %b/%h",
                cycles, addr, available, operand, ready, value);
        end
    endtask

    // Match completions by the entire transaction ID, including high bits
    task automatic complete(input id_t id, input logic [31:0] value, input bit fault);
        for (int i = 0; i < used; i++) begin
            if (queue[i].id == id && !queue[i].done) begin
                queue[i].done = 1;
                queue[i].data = value;
                queue[i].error = fault;
            end
        end
    endtask

    // Every live entry and every register owner must match the reference queue
    task automatic check_state;
        int owner;
        int pos;
        if (int'(dut.entry_count) != used || int'(dut.head) >= ENTRY_COUNT ||
            int'(dut.tail) != epoch_issued % ENTRY_COUNT || issued != retired + flushed + used) begin
            $fatal(1, "Cycle %0d invalid pointers or occupancy, expected %0d", cycles, used);
        end
        for (int slot = 0; slot < ENTRY_COUNT; slot++) begin
            pos = -1;
            for (int i = 0; i < used; i++) begin
                if (int'(queue[i].id) == slot) begin
                    if (pos >= 0) begin
                        $fatal(1, "Live slot %0d reused", slot);
                    end
                    pos = i;
                end
            end
            if (dut.entries[slot].valid !== (pos >= 0)) begin
                $fatal(1, "Slot %0d validity mismatch", slot);
            end
            if (pos >= 0) begin
                if (dut.entries[slot].pc !== queue[pos].pc ||
                    dut.entries[slot].rd !== queue[pos].rd ||
                    dut.entries[slot].reg_write !== queue[pos].writes ||
                    dut.entries[slot].complete !== queue[pos].done ||
                    dut.entries[slot].error !== queue[pos].error ||
                    dut.entries[slot].result !== queue[pos].data) begin
                    $fatal(1, "Cycle %0d entry %0d overwritten or incorrect", cycles, slot);
                end
            end
        end
        for (int i = 0; i < 32; i++) begin
            owner = writer(5'(i));
            if (dut.reg_busy[i] !== (owner >= 0) ||
                (owner >= 0 && int'(dut.reg_owner[i]) != int'(queue[owner].id))) begin
                $fatal(1, "Cycle %0d incorrect busy/owner for x%0d", cycles, i);
            end
        end
    endtask

    task automatic step;
        bit can_retire;
        bit can_issue;
        bit hazard;
        instruction_t incoming;

        rf_rs1_data = registers[rs1_addr];
        rf_rs2_data = registers[rs2_addr];
        #1;
        cycles++;
        can_retire = !reset && used > 0 && queue[0].done;
        took_retire = can_retire && retire_ready;
        hazard = alloc_reg_write && alloc_rd != 0 && writer(alloc_rd) >= 0;
        if (!reset) begin
            check_source(uses_rs1, rs1_addr, rf_rs1_data, rs1_ready, rs1_data);
            check_source(uses_rs2, rs2_addr, rf_rs2_data, rs2_ready, rs2_data);
        end
        can_issue = !reset && (used < ENTRY_COUNT || took_retire) &&
            !hazard && rs1_ready && rs2_ready;
        if (alloc_ready !== can_issue || alloc_id !== id_t'(epoch_issued % ENTRY_COUNT)) begin
            $fatal(1, "Cycle %0d used=%0d retiring=%b expected ready/id %b/%0d got %b/%0d",
                cycles, used, took_retire, can_issue, epoch_issued % ENTRY_COUNT, alloc_ready, alloc_id);
        end
        if (head_valid !== (!reset && used > 0) || (head_valid && head_id !== queue[0].id) ||
            retire_valid !== can_retire || retire_error !== (can_retire && queue[0].error) ||
            retire_reg_write !== (can_retire && queue[0].writes && !queue[0].error)) begin
            $fatal(1, "Cycle %0d incorrect head, retirement or register write", cycles);
        end
        if (can_retire && (retire_pc !== queue[0].pc || retire_rd !== queue[0].rd ||
            retire_data !== queue[0].data)) begin
            $fatal(1, "Cycle %0d retirement order or payload mismatch", cycles);
        end

        took_alloc = alloc_valid && can_issue;
        incoming = '0;
        incoming.pc = alloc_pc;
        incoming.rd = alloc_rd;
        incoming.writes = alloc_reg_write && alloc_rd != 0;
        incoming.id = alloc_id;
        incoming.memory = memory_op;
        @(posedge clk);
        if (reset) begin
            flushed += used;
            used = 0;
            epoch_issued = 0;
            for (int i = 0; i < 32; i++) begin
                registers[i] = 32'hcafe_0000 + i; // Deliberately nonzero x0 input
            end
        end
        else begin
            if (alloc_valid && hazard) begin
                waw_stalls++;
            end
            if (alloc_valid && (!rs1_ready || !rs2_ready)) begin
                raw_stalls++;
            end
            if (can_retire && !retire_ready) begin
                held++;
            end
            if (ex_complete_valid && mem_complete_valid) begin
                dual++;
            end
            if (took_alloc && took_retire) begin
                simultaneous++;
                if (used == ENTRY_COUNT) begin
                    replacements++;
                end
            end

            if (ex_complete_valid) begin
                complete(ex_complete_id, ex_complete_data, ex_complete_error);
            end
            if (mem_complete_valid) begin
                complete(mem_complete_id, mem_complete_data, mem_complete_error);
            end
            if (took_retire) begin
                if (queue[0].error) begin
                    faults++;
                end
                else if (queue[0].writes) begin
                    registers[queue[0].rd] = queue[0].data;
                end
                for (int i = 1; i < used; i++) begin
                    queue[i-1] = queue[i];
                end
                used--;
                retired++;
            end
            if (took_alloc) begin
                if (used >= ENTRY_COUNT) begin
                    $fatal(1, "Queue overflow");
                end
                queue[used] = incoming;
                used++;
                issued++;
                epoch_issued++;
                if (epoch_issued % ENTRY_COUNT == 0) begin
                    wraps++;
                end
            end
        end
        @(negedge clk);
        #1;
        check_state();
        if (took_alloc || reset) begin
            alloc_valid = 0;
        end
        ex_complete_valid = 0;
        mem_complete_valid = 0;
        retire_ready = 0;
    endtask

    task automatic restart;
        reset = 1;
        step();
        reset = 0;
        step();
    endtask

    task automatic offer(
        input logic [4:0] rd,
        input bit memory = 0,
        input bit writes = 1
    );
        serial++;
        alloc_valid = 1;
        alloc_pc = 32'h8000_0000 + serial*4;
        alloc_rd = rd;
        alloc_reg_write = writes;
        memory_op = memory;
        uses_rs1 = 0;
        uses_rs2 = 0;
        rs1_addr = 0;
        rs2_addr = 0;
    endtask

    task automatic issue(
        input logic [4:0] rd,
        input bit memory = 0,
        input bit writes = 1
    );
        offer(rd, memory, writes);
        step();
        if (!took_alloc) begin
            $fatal(1, "Unexpected stall issuing x%0d", rd);
        end
    endtask

    task automatic alu(input int pos, input bit fault = 0);
        ex_complete_valid = 1;
        ex_complete_id = queue[pos].id;
        ex_complete_data = queue[pos].pc ^ 32'ha5c3_24df;
        ex_complete_error = fault;
    endtask

    task automatic memory(input int pos, input bit fault = 0);
        mem_complete_valid = 1;
        mem_complete_id = queue[pos].id;
        mem_complete_data = queue[pos].pc ^ 32'h528f_7e25;
        mem_complete_error = fault;
    endtask

    // Bound draining time even if the random generator left a blocked offer
    task automatic drain;
        for (int i = 0; i < ENTRY_COUNT*4 + 8; i++) begin
            if (used == 0 && !alloc_valid) begin
                break;
            end
            retire_ready = 1;
            if (used > 0 && !queue[0].done) begin
                if (queue[0].memory) begin
                    memory(0);
                end
                else begin
                    alu(0);
                end
            end
            step();
        end
        if (used != 0 || alloc_valid || head_valid || retire_valid) begin
            $fatal(1, "Queue did not drain");
        end
    endtask

    task automatic passed(input string name);
        drain();
        groups++;
        $display("PASS %0d: %s", groups, name);
    endtask

    task automatic random_cycle;
        int start;
        int pos;
        int source;
        if (!alloc_valid && $urandom_range(7) != 0) begin
            offer(5'($urandom_range(15)), bit'($urandom), $urandom_range(5) != 0);
            uses_rs1 = $urandom_range(4) != 0;
            uses_rs2 = $urandom_range(2) != 0;
            rs1_addr = 5'($urandom_range(15));
            rs2_addr = 5'($urandom_range(15));
            if (used != 0) begin
                source = $urandom_range(used-1);
                case ($urandom_range(4))
                    0: alloc_rd = queue[source].rd;
                    1: rs1_addr = queue[source].rd;
                    2: rs2_addr = queue[source].rd;
                    default: begin
                        // Independent register choices
                    end
                endcase
            end
        end
        retire_ready = $urandom_range(3) != 0;
        if (used > 0) begin
            start = $urandom_range(used-1);
            for (int i = 0; i < used; i++) begin
                pos = (start+i) % used;
                if (!queue[pos].done) begin
                    if (queue[pos].memory && !mem_complete_valid && $urandom_range(6) == 0) begin
                        memory(pos, $urandom_range(23) == 0);
                    end
                    else if (!queue[pos].memory && !ex_complete_valid && $urandom_range(2) == 0) begin
                        alu(pos, $urandom_range(31) == 0);
                    end
                end
            end
        end
        step();
    endtask

    initial begin
        clk = 0;
        reset = 1;
        alloc_valid = 0;
        alloc_rd = 0;
        alloc_pc = 0;
        alloc_reg_write = 0;
        uses_rs1 = 0;
        uses_rs2 = 0;
        rs1_addr = 0;
        rs2_addr = 0;
        ex_complete_valid = 0;
        ex_complete_data = 0;
        ex_complete_id = 0;
        ex_complete_error = 0;
        mem_complete_valid = 0;
        mem_complete_data = 0;
        mem_complete_id = 0;
        mem_complete_error = 0;
        retire_ready = 0;
        seed = 2027;
        count = 20000;
        void'($value$plusargs("seed=%d", seed));
        void'($value$plusargs("count=%d", count));
        void'($urandom(seed));

        restart();
        issue(5, 1);
        offer(7);
        uses_rs1 = 1;
        uses_rs2 = 1;
        rs1_addr = 5;
        rs2_addr = 5;
        repeat (4) begin
            step();
        end
        memory(0);
        step();
        step(); // Forward the load while retirement is stalled
        if (ENTRY_COUNT == 1) begin
            retire_ready = 1;
            step(); // Reuse the retiring slot at depth one
        end
        if (!took_alloc) begin
            $fatal(1, "Consumer failed to issue");
        end
        passed("RAW stall, both operand paths and forwarding");

        restart();
        issue(12);
        offer(12, 1);
        alu(0);
        step();
        repeat (3) begin
            step();
        end
        retire_ready = 1;
        step(); // The older writer still owns x12 on this edge
        step();
        if (!took_alloc) begin
            $fatal(1, "WAW did not clear after retirement");
        end
        passed("WAW protection through retirement and reuse");

        restart();
        issue(0, 1);
        uses_rs1 = 1;
        uses_rs2 = 1;
        rs1_addr = 0;
        rs2_addr = 0;
        memory(0);
        step();
        repeat (3) begin
            step();
        end
        if (retire_reg_write || !rs1_ready || !rs2_ready || rs1_data != 0 || rs2_data != 0) begin
            $fatal(1, "x0 was modified");
        end
        drain();
        issue(8, 0, 0);
        alu(0);
        step();
        passed("x0 protection and non-writing instructions");

        restart();
        issue(3, 1);
        offer(4);
        rs1_addr = 3;
        rs2_addr = 3;
        uses_rs1 = 0;
        uses_rs2 = 0;
        memory(0, 1);
        step();
        if (ENTRY_COUNT == 1) begin
            retire_ready = 1;
            step();
        end
        alu(used-1, 1);
        step();
        passed("Unused operands, memory and ALU errors, write suppression");

        restart();
        issue(13, 1);
        offer(15);
        uses_rs2 = 1;
        rs2_addr = 13;
        memory(0, 1);
        step();
        repeat (6) begin
            step();
        end
        retire_ready = 1;
        step();
        step();
        if (!took_alloc) begin
            $fatal(1, "Faulting owner was not released");
        end
        passed("Failed result cannot forward, source recovers RF value");

        if (ENTRY_COUNT >= 3) begin
            restart();
            issue(1, 1);
            issue(2);
            alu(1);
            step();
            offer(3, 1);
            uses_rs1 = 1;
            rs1_addr = 2;
            step();
            if (!took_alloc || retire_valid) begin
                $fatal(1, "Younger ALU forwarding or oldest-load blocking failed");
            end
            memory(2);
            step();
            retire_ready = 1;
            step();
            memory(0);
            step();
            passed("Independent ALU, younger forwarding and reversed load completions");

            restart();
            issue(1, 1);
            issue(2);
            issue(3, 1);
            alu(1);
            memory(2);
            step();
            memory(0);
            step();
            repeat (9) begin
                step();
            end
            passed("Separate same-cycle completion ports and retirement backpressure");
        end

        restart();
        for (int i = 0; i < ENTRY_COUNT; i++) begin
            issue(5'(i+1), i[0]);
        end
        offer(31);
        repeat (5) begin
            step();
        end
        // Complete newest first with the queue full
        for (int i = ENTRY_COUNT-1; i >= 0; i--) begin
            if (queue[i].memory) begin
                memory(i);
            end
            else begin
                alu(i);
            end
            step();
        end
        for (int i = 0; i < ENTRY_COUNT; i++) begin
            retire_ready = 1;
            step();
            if (!took_alloc || !took_retire) begin
                $fatal(1, "Full queue replacement failed");
            end
            if (i+1 < ENTRY_COUNT) begin
                offer(5'(i+1));
            end
        end
        passed("Full queue, simultaneous replacement and wraparound");

        restart();
        issue(9, 1);
        memory(0);
        step();
        mem_complete_valid = 1;
        mem_complete_id = queue[0].id;
        mem_complete_error = 1;
        mem_complete_data = '1;
        ex_complete_valid = 1;
        ex_complete_id = id_t'('1);
        ex_complete_data = '1;
        step();
        reset = 1;
        retire_ready = 1;
        offer(10);
        memory(0);
        step();
        reset = 0;
        step();
        issue(9);
        restart();
        passed("Duplicate or inactive completions, reset with stalled and pending entries");

        baseline = issued;
        for (int i = 0; i < count; i++) begin
            random_cycle();
        end
        drain();
        if (issued <= baseline || issued != retired + flushed || flushed != 2 ||
            raw_stalls == 0 || waw_stalls == 0 || bypasses == 0 ||
            wraps < 4 || faults == 0 || replacements < ENTRY_COUNT ||
            (ENTRY_COUNT >= 3 && dual == 0)) begin
            $fatal(1, "Missing coverage or unbalanced instructions");
        end
        passed("Random dependencies, delayed completions, faults and backpressure");
        $display("PASS depth=%0d seed=%0d groups=%0d cycles=%0d issued=%0d retired=%0d reset=%0d",
            ENTRY_COUNT, seed, groups, cycles, issued, retired, flushed);
        $display("RAW=%0d WAW=%0d forwarding=%0d dual=%0d simultaneous=%0d full_reuse=%0d wraps=%0d errors=%0d held=%0d",
            raw_stalls, waw_stalls, bypasses, dual, simultaneous, replacements, wraps, faults, held);
        $finish;
    end
endmodule
