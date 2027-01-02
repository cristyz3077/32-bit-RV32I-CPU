`timescale 1ns/1ps

// Run from the repository root with Verilator --timing --assert.
// A uses -GL1D_MSHR_COUNT=1 -GL2_MSHR_COUNT=1 -GAXI_OUTSTANDING=1.
// B and C use the defaults. Select C with +pf=1. Use +seeds=N for mixed cases.
module cached_cpu_top_tb
    import cache_pkg::*;
#(
    parameter int L1D_MSHR_COUNT = 4,
    parameter int L2_MSHR_COUNT = 8,
    parameter int AXI_OUTSTANDING = 8
);

    logic clk;
    logic reset;
    logic prefetch_enable;

    logic reset_n;
    assign reset = !reset_n;

    logic retire_valid;
    logic [31:0] retire_pc;
    logic [4:0] retire_rd;
    logic retire_reg_write;
    logic [31:0] retire_data;

    // Fault reporting
    logic fault_valid;
    logic [31:0] fault_pc;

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

    cached_cpu_top #(
        .L1D_MSHR_COUNT(L1D_MSHR_COUNT),
        .L2_MSHR_COUNT(L2_MSHR_COUNT),
        .AXI_OUTSTANDING(AXI_OUTSTANDING)
    ) dut (.*);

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

    logic [31:0] image [0:255];
    localparam int DATA = 1024;
    localparam int SWEEP = 'h20000;
    localparam int WORDS = 65536;
    typedef logic [REQ_ID_WIDTH-1:0] id_t;
    typedef logic [63:0] beat_t;
    typedef logic [LINE_BITS-1:0] block_t;

    beat_t memory [0:WORDS/2-1];
    bit hold_reads;
    bit slow_first;
    logic [31:0] read_fault;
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
    bit read_taken;
    bit ack_taken;
    int reads;
    int writes;
    int r_errors;
    int writebacks;
    int reversed;
    int sweep_end;
    int cycles;
    int seed;
    int trial_seed;
    int peak_axi;
    int peak_bus;
    int axi_live;
    int bus_live;
    int ar_stalls;
    int aw_stalls;
    int w_stalls;
    bit mem_active [0:255];
    int noise;
    int peak_entries;
    int entry_sum;
    bit measuring;
    logic [31:0] stop_pc;
    logic [31:0] expected_fault;
    bit retired;
    int instructions;
    int last_retire;
    int hits [0:2];
    int misses [0:2];
    int peak_loads;
    int loads;

    int fetch_wait;
    int dependencies;
    int overlap;
    int redirects;
    int issued;
    int timely;
    int late;
    int installs;
    bit predicted [0:8191];
    bit load_id [0:255];
    bit first_d_lookup;
    int total_reordered;
    int total_overlap;
    int total_writes;
    int total_wb;
    int total_stalls;
    int total_redirects;
    int cases_passed;
    int peak_mshrs;
    int evicted;
    bit store_live;
    bit rebase_data;
    block_t published [0:31]; // Last line accepted from L1D
    block_t victim [0:255]; // Snapshot at L2 eviction
    int total_timely;
    int total_late;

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
    `STABLE(dut.cpu_i_req_valid, dut.cpu_i_req_ready, dut.cpu_i_req)
    `STABLE(dut.cpu_d_req_valid, dut.cpu_d_req_ready, dut.cpu_d_req)
    `undef STABLE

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
            aw_tail = 0;
            w_head = 0;
            w_tail = 0;
            w_beat = 0;
            ack_taken = 0;
            read_taken = 0;
            axi_live = 0;
            bus_live = 0;
        end
        else begin
            cycles++;
            if (dut.memory.l2.lookup_action == dut.memory.l2.LOOKUP_ALLOCATE &&
                dut.memory.l2.new_mshr.victim_dirty) begin
                victim[dut.memory.l2.new_mshr.mem_id] =
                    published[dut.memory.l2.new_mshr.victim_addr[9:5]];
            end
            if (dut.memory.mem_req_valid && dut.memory.mem_req_ready) begin
                if (mem_active[dut.memory.mem_req_id]) begin
                    $fatal(1, "Active memory ID reused");
                end
                mem_active[dut.memory.mem_req_id] = 1;
                axi_live++;
                if (axi_live > AXI_OUTSTANDING) begin
                    $fatal(1, "AXI slot overflow");
                end
                if (axi_live > peak_axi) begin
                    peak_axi = axi_live;
                end
            end
            if (dut.memory.mem_resp_valid && dut.memory.mem_resp_ready) begin
                if (!mem_active[dut.memory.mem_resp_id]) begin
                    $fatal(1, "Unmatched AXI master response");
                end
                mem_active[dut.memory.mem_resp_id] = 0;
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
                read_live[id] = 1;
                read_addr[id] = axi_araddr;
                due[id] = cycles + 12 + int'(noise[15:12]);
                if (slow_first && axi_araddr == DATA) begin
                    due[id] += 150; // Force younger lines to return first
                end
                order_num[id] = reads;
                read_beat[id] = 0;
                bus_live++;
            end
            if (axi_awvalid && axi_awready) begin
                id = int'(axi_awid);
                if (ack_live[id] || read_live[id] || !mem_active[id] ||
                    axi_awaddr < DATA || axi_awaddr >= 2048 || axi_awaddr[4:0] != 0 ||
                    axi_awlen != 3 || axi_awsize != 3 || axi_awburst != 1) begin
                    $fatal(1, "Invalid AW or write to instruction region %h", axi_awaddr);
                end
                aw_queue[aw_tail % 256] = id;
                aw_tail++;
                read_addr[id] = axi_awaddr;
                writes++;
                bus_live++;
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
                for (int b = 0; b < 4; b++) begin
                    if (w_queue[w_head % 256][b*64 +: 64] !== victim[id][b*64 +: 64]) begin
                        $fatal(1, "Bad dirty eviction at %h beat %0d", read_addr[id], b);
                    end
                    memory[wi+b] = w_queue[w_head % 256][b*64 +: 64];
                end
                ack_live[id] = 1;
                ack_due[id] = cycles + 4 + int'(noise[21:18]);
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
                    $fatal(1, "Unexpected B error");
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

        end
        else begin
            // Advance once per cycle, independent of the number of transactions
            noise = noise ^ (noise << 13);
            noise = noise ^ (noise >> 17);
            noise = noise ^ (noise << 5);
            axi_arready = noise[1:0] != 0;
            axi_awready = noise[3:2] != 0;
            axi_wready = noise[5:4] != 0;

            if (read_taken) begin
                axi_rvalid = 0;
            end
            if (ack_taken) begin
                axi_bvalid = 0;
            end
            start = int'(noise[10:8]) % L2_MSHR_COUNT;
            selected = -1;
            for (int i = 0; i < L2_MSHR_COUNT; i++) begin
                idx = (start+i) % L2_MSHR_COUNT;
                if (read_live[idx] && due[idx] <= cycles &&
                    selected < 0) begin
                    selected = idx;
                end
                if (!axi_bvalid && ack_live[idx] && ack_due[idx] <= cycles && noise[17:16] != 0) begin
                    axi_bvalid = 1;
                    axi_bid = id_t'(idx);
                    axi_bresp = 2'b00;
                end
            end
            if (!axi_rvalid && !hold_reads && selected >= 0 && noise[7:6] != 0) begin
                axi_rvalid = 1;
                axi_rid = id_t'(selected);
                axi_rdata = memory[int'(read_addr[selected][17:3])+read_beat[selected]];
                axi_rlast = read_beat[selected] == 3;
                axi_rresp = read_addr[selected] == read_fault && read_beat[selected] == 1 ? 2'b10 : 2'b00;
            end
        end
    end

    // Count each lookup once, including requests that merge on a miss
    always @(posedge clk) begin
        int line;
        int load_mshrs;
        int used;
        if (!reset && measuring) begin
            retired = retire_valid;
            if (cycles - last_retire > 5000 || cycles > 100000) begin
                $fatal(1, "No progress at PC %h cycle %0d", ref_pc, cycles);
            end
            if (retire_valid) begin
                if (fault_valid || retire_pc !== ref_pc || retire_pc == expected_fault ||
                    retire_reg_write !== ref_write ||
                    (ref_write && (retire_rd !== ref_rd || retire_data !== ref_data))) begin
                    $fatal(1, "Retire %0d got %h x%0d=%h we=%b expected %h x%0d=%h we=%b",
                        instructions, retire_pc, retire_rd, retire_data,
                        retire_reg_write, ref_pc, ref_rd, ref_data, ref_write);
                end
                if (store_live != reference_cpu.data_mem_write_enable) begin
                    $fatal(1, "Missing or unexpected store at PC %h", retire_pc);
                end
                store_live = 0;
                instructions++;
                last_retire = cycles;
            end
            if (fault_valid && (fault_pc !== expected_fault || fault_pc !== ref_pc ||
                retire_valid || retire_reg_write)) begin
                $fatal(1, "Imprecise fault PC %h expected %h", fault_pc, expected_fault);
            end
            if (dut.cpu.rf.regs[0] !== 0 || (retire_reg_write && (!retire_valid || retire_rd == 0))) begin
                $fatal(1, "Bad register write");
            end
            used = int'(dut.cpu.sb.entry_count);
            entry_sum += used;
            if (used > peak_entries) begin
                peak_entries = used;
            end
            if (!dut.cpu.if_valid) begin
                fetch_wait++;
            end
            if (dut.cpu.alloc_valid && (dut.cpu.sb.waw_hazard ||
                !dut.cpu.rs1_ready || !dut.cpu.rs2_ready)) begin
                dependencies++;
            end
            if (dut.cpu.redirect) begin
                redirects++;
            end
            if (dut.cpu.ex_complete_valid && loads != 0 && !dut.cpu.ex_complete_error &&
                !dut.cpu.ex_branch && !dut.cpu.ex_jump) begin
                overlap++;
            end
            load_mshrs = 0;
            for (int i = 0; i < L1D_MSHR_COUNT; i++) begin
                if (dut.memory.dcache.mshrs[i].valid && !dut.memory.dcache.mshrs[i].requests[0].write) begin
                    load_mshrs++;
                end
            end
            if (load_mshrs > peak_mshrs) begin
                peak_mshrs = load_mshrs;
            end
            if (dut.cpu_d_resp_valid && dut.cpu_d_resp_ready && load_id[dut.cpu_d_resp.id]) begin
                load_id[dut.cpu_d_resp.id] = 0;
                loads--;
            end
            if (dut.cpu_d_req_valid && dut.cpu_d_req_ready) begin
                if (!dut.cpu_d_req.write) begin
                    if (load_id[dut.cpu_d_req.id]) begin
                        $fatal(1, "Duplicate load ID");
                    end
                    load_id[dut.cpu_d_req.id] = 1;
                    loads++;
                    if (loads > peak_loads) begin
                        peak_loads = loads;
                    end
                end
                else if (expected_fault != NO_ERROR || dut.cpu_d_req.address < DATA ||
                    dut.cpu_d_req.address >= DATA + 1024) begin
                    $fatal(1, "Unexpected store %h", dut.cpu_d_req.address);
                end
                else begin
                    // Stores must be oldest and match the reference before modifying L1D
                    if (store_live || !reference_cpu.data_mem_write_enable ||
                        dut.cpu_d_req.address != reference_cpu.alu_result + (rebase_data ? DATA : 0) ||
                        dut.cpu_d_req.write_data !== reference_cpu.rs2_data ||
                        int'(dut.cpu_d_req.size) != int'(reference_cpu.funct3)) begin
                        $fatal(1, "Incorrect store before retirement at %h", ref_pc);
                    end
                    store_live = 1;
                end
                first_d_lookup = 1;
            end
            if (dut.memory.icache.state == dut.memory.icache.LOOKUP &&
                !dut.memory.icache.saved_req.write && dut.memory.icache.saved_req.size == SIZE_WORD &&
                dut.memory.icache.saved_req.address[1:0] == 0) begin
                if (dut.memory.icache.cache_hit) begin
                    hits[0]++;
                end
                else begin
                    misses[0]++;
                end
            end
            if (dut.memory.dcache.state == dut.memory.dcache.D_LOOKUP) begin
                if (first_d_lookup) begin
                    if (dut.memory.dcache.cache_hit) begin
                        hits[1]++;
                    end
                    else begin
                        misses[1]++;
                    end
                end
                first_d_lookup = 0;
            end
            // L2 read lookups include instruction next-line requests, excluding speculative L2 probes
            if (!dut.memory.l2.lookup_prefetch && !dut.memory.l2.lookup_req.write) begin
                case (dut.memory.l2.lookup_action)
                    dut.memory.l2.LOOKUP_HIT: hits[2]++;
                    dut.memory.l2.LOOKUP_MERGE: begin
                        misses[2]++;
                    end
                    dut.memory.l2.LOOKUP_ALLOCATE: misses[2]++;
                    default: begin
                    end
                endcase
            end

            // Credit only the first use before eviction. A merge is a late prediction.
            line = int'(dut.memory.l2.lookup_req.address[17:5]);
            if (dut.memory.l2.lookup_action == dut.memory.l2.LOOKUP_ALLOCATE ||
                dut.memory.l2.lookup_action == dut.memory.l2.LOOKUP_WRITE_MISS) begin
                if (dut.memory.l2.lookup_way_valid[dut.memory.l2.victim_way]) begin
                    predicted[dut.memory.l2.new_mshr.victim_addr[17:5]] = 0;
                end
                predicted[line] = dut.memory.l2.lookup_prefetch;
                if (dut.memory.l2.lookup_prefetch) begin
                    issued++;
                end
            end
            if (dut.memory.l2.lookup_action == dut.memory.l2.LOOKUP_HIT ||
                dut.memory.l2.lookup_action == dut.memory.l2.LOOKUP_MERGE) begin
                if (predicted[line] && !dut.memory.l2.lookup_req.write) begin
                    if (dut.memory.l2.lookup_action == dut.memory.l2.LOOKUP_HIT) begin
                        timely++;
                    end
                    else begin
                        late++;
                    end
                end
                predicted[line] = 0;
            end
            if (dut.memory.l2.mem_resp_fire && !dut.memory.mem_resp_error &&
                dut.memory.l2.mshrs[dut.memory.l2.mem_match_mshr].request_count == 0) begin
                installs++;
            end
        end
        if (!reset && dut.memory.l2_req_valid && dut.memory.l2_req_ready && dut.memory.l2_req.write) begin
            if (dut.memory.l2_req.address < DATA || dut.memory.l2_req.address >= DATA+1024) begin
                $fatal(1, "Invalid L1D write-back address");
            end
            for (int i = 0; i < 32; i++) begin
                if (dut.memory.l2_req.write_data[i*8 +: 8] !==
                    reference_cpu.dmem_inst.memory[int'(dut.memory.l2_req.address[9:0])+i]) begin
                    $fatal(1, "Bad L1D write-back %h byte %0d", dut.memory.l2_req.address, i);
                end
            end
            published[dut.memory.l2_req.address[9:5]] = dut.memory.l2_req.write_data;
            writebacks++;
        end
    end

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

    task automatic prepare;
        reset_n = 0;
        ref_reset_n = 0;
        measuring = 0;
        read_fault = NO_ERROR;
        expected_fault = NO_ERROR;
        hold_reads = 0;
        slow_first = 0;
        repeat (3) @(negedge clk);
        #1;
        ref_clk = 1;
        #1;
        ref_clk = 0;
        cycles = 0;
        instructions = 0;
        last_retire = 0;
        reads = 0;
        writes = 0;
        reversed = 0;
        writebacks = 0;
        r_errors = 0;
        ar_stalls = 0;
        aw_stalls = 0;
        w_stalls = 0;
        peak_bus = 0;
        peak_axi = 0;
        peak_loads = 0;
        peak_mshrs = 0;
        store_live = 0;
        peak_entries = 0;
        entry_sum = 0;
        loads = 0;
        first_d_lookup = 0;
        redirects = 0;
        overlap = 0;
        fetch_wait = 0;
        dependencies = 0;
        issued = 0;
        installs = 0;
        timely = 0;
        late = 0;
        for (int i = 0; i < 3; i++) begin
            hits[i] = 0;
            misses[i] = 0;
        end
        for (int i = 0; i < 256; i++) begin
            image[i] = END_LOOP;
            load_id[i] = 0;
        end
        for (int i = 0; i < 8192; i++) begin
            predicted[i] = 0;
        end
        for (int i = 0; i < 1024; i++) begin
            reference_cpu.dmem_inst.memory[i] = 0;
            memory[DATA/8+i/8][8*(i%8) +: 8] = 0;
        end
    endtask

    task automatic put_word(input int address, input logic [31:0] value);
        memory[address/8][address[2]*32 +: 32] = value;
    endtask

    // Keep all PCs, link values and control transfers intact. Relocate only
    // x0-relative data offsets in the cached image of the split-memory tests.
    function automatic logic [31:0] relocate(input logic [31:0] word);
        logic [31:0] result;
        result = word;
        if (word[6:0] == 7'h03 || word[6:0] == 7'h23) begin
            if (word[19:15] != 0 || word[31:30] != 0) begin
                $fatal(1, "Unsupported data relocation %h", word);
            end
            result[30] = 1; // Add 1024 to either I or S immediate
        end
        return result;
    endfunction

    task automatic start_case(input int words, input bit rebase = 0);
        int pc;
        if (words < 1 || words > 255) begin
            $fatal(1, "Bad image length %0d", words);
        end
        rebase_data = rebase;
        stop_pc = words * 4;
        for (int i = 0; i < 256; i++) begin
            reference_cpu.imem_inst.memory[i] = image[i];
            put_word(i*4, rebase ? relocate(image[i]) : image[i]);
        end

        // Jump to a separate verification page after the last measured retirement
        put_word(stop_pc, 32'h0002_006f); // JAL x0, +128 KiB
        pc = SWEEP + stop_pc;
        // A jump can execute ahead of the last load. Fill a full scoreboard
        // with NOPs first so no verification load can issue during measurement.
        repeat (16) begin
            put_word(pc, addi(0, 0, 0));
            pc += 4;
        end
        for (int tag = 1; tag <= 7; tag++) begin
            put_word(pc, (tag << 13) | 32'h0000_0f37); // LUI x30, tag * 2
            pc += 4;
            for (int line = 0; line < 32; line++) begin
                put_word(pc, lw(0, DATA + line*32) | (30 << 15));
                pc += 4;
            end
        end
        put_word(pc, END_LOOP);
        sweep_end = pc;
        noise = (seed * 32'h9e37_79b9) | 1;
        measuring = 1;
        ref_reset_n = 1;
        reset_n = 1;
    endtask

    task automatic advance;
        @(negedge clk);
        #1;
        if (retired && measuring) begin
            ref_clk = 1;
            #1;
            ref_clk = 0;
            #1;
            for (int i = 0; i < 32; i++) begin
                if (dut.cpu.rf.regs[i] !== reference_cpu.rf_inst.regs[i]) begin
                    $fatal(1, "Register x%0d differs after retirement %0d", i, instructions);
                end
            end
        end
    endtask

    function automatic real percent(input int part, input int total);
        return total == 0 ? 0.0 : (100.0 * part / total);
    endfunction

    // Measure from reset release through the last application retirement.
    // I/D/L2 give hits/misses. PF gives allocations/installs/timely uses/merges.
    task automatic report(input string name);
        $write("MEASURE %s seed=%0d cycles=%0d inst=%0d CPI=%.4f IPC=%.4f ",
            name, seed, cycles, instructions, real'(cycles)/instructions, real'(instructions)/cycles);
        $write("I=%0d/%0d D=%0d/%0d L2=%0d/%0d loads=%0d AXI=%0d bus=%0d ",
            hits[0], misses[0], hits[1], misses[1], hits[2], misses[2], peak_loads,
            peak_axi, peak_bus);
        $write("AR=%0d AW=%0d bytes=%0d PF=%0d/%0d/%0d/%0d SB=%0d/%.2f ",
            reads, writes, (reads+writes)*32, issued, installs, timely, late,
            peak_entries, real'(entry_sum)/cycles);
        $write("fetch=%0d dep=%0d overlap=%0d reverse=%0d ",
            fetch_wait, dependencies, overlap, reversed);
        $display("MSHR=%0d hits_pct=%.2f/%.2f/%.2f PF_pct=%.2f/%.2f",
            peak_mshrs, percent(hits[0], hits[0]+misses[0]), percent(hits[1], hits[1]+misses[1]),
            percent(hits[2], hits[2]+misses[2]), percent(timely+late, issued), percent(timely, installs));
    endtask

    task automatic run_case(input string name);
        int timeout;
        while (ref_pc != stop_pc && !fault_valid) begin
            advance();
        end
        if (fault_valid || loads != 0 || instructions == 0) begin
            $fatal(1, "%s fault=%b PC=%h ref=%h end=%h loads=%0d inst=%0d cycle=%0d",
                name, fault_valid, fault_pc, ref_pc, stop_pc, loads, instructions, cycles);
        end
        measuring = 0;
        evicted = writes;
        report(name);
        total_timely += timely;
        total_late += late;
        total_reordered += reversed;
        total_overlap += overlap;
        total_redirects += redirects;

        // Evict data through normal CPU loads. Allow all dirty victims to reach AXI.
        timeout = 0;
        while (!(retire_valid && retire_pc == sweep_end) || axi_live != 0) begin
            @(negedge clk);
            #1;
            timeout++;
            if (timeout > 30000 || fault_valid) begin
                $fatal(1, "%s eviction sweep timeout or fault at %h", name, retire_pc);
            end
        end
        for (int i = 0; i < 1024; i++) begin
            if (memory[DATA/8+i/8][8*(i%8) +: 8] !== reference_cpu.dmem_inst.memory[i]) begin
                $fatal(1, "%s byte %0d got %h expected %h", name, i,
                    memory[DATA/8+i/8][8*(i%8) +: 8], reference_cpu.dmem_inst.memory[i]);
            end
        end
        $display("PASS %s L1WB=%0d AW=%0d", name, writebacks, writes);
        total_stalls += ar_stalls + aw_stalls + w_stalls;
        total_writes += writes;
        total_wb += writebacks;
        cases_passed++;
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
        start_case(words, 1);
        run_case(name);
    endtask

    task automatic stream(input int kind);
        int n;
        int line;
        int permutation [0:31];
        int tmp;
        int choice;
        int mix;
        prepare();
        n = 0;
        mix = 41;
        for (int i = 0; i < 32; i++) begin
            permutation[i] = i;
            put_word(DATA+i*32, i*103+7);
            for (int j = 0; j < 4; j++) begin
                reference_cpu.dmem_inst.memory[i*32+j] = 8'((i*103+7) >> (8*j));
            end
        end
        for (int i = 31; i > 0; i--) begin
            mix = mix * 1664525 + 1013904223;
            choice = int'(mix[30:0]) % (i+1);
            tmp = permutation[choice];
            permutation[choice] = permutation[i];
            permutation[i] = tmp;
        end
        if (kind == 3) begin
            image[n++] = addi(31, 0, 8);
            for (int i = 0; i < 32; i++) begin
                image[n++] = addi(i%15+1, i%15+1, i+1);
            end
            image[n++] = addi(31, 31, -1);
            image[n++] = 32'hf60f_9ee3; // BNE x31, x0, -132
        end
        else begin
            for (int i = 0; i < 32; i++) begin
                line = kind == 2 ? permutation[i] : i;
                image[n++] = lw(i%24+1, DATA + line*32);
                image[n++] = addi(26, 26, 1);
                if (kind != 0) begin
                    for (int j = 0; j < 4; j++) begin
                        image[n++] = addi(27+j, 27+j, 1);
                    end
                end
            end
            image[n++] = addi(25, 8, 1);
        end
        start_case(n);
        case (kind)
            0: run_case("independent");
            1: run_case("stride");
            2: run_case("random");
            3: run_case("compute");
        endcase
    endtask

    task automatic random_case;
        int n;
        int offset;
        int rd;
        int rs;
        prepare();
        n = 0;
        trial_seed = seed;
        void'($urandom(trial_seed));
        for (int i = 0; i < 80; i++) begin
            offset = DATA + 4 * $urandom_range(255);
            rd = $urandom_range(30, 1);
            rs = $urandom_range(31);
            case ($urandom_range(5))
                0, 1: image[n++] = lw(rd, offset);
                2: image[n++] = sw(rs, offset);
                3: image[n++] = {7'b0, rd[4:0], rs[4:0], 3'b000, rd[4:0], 7'h33};
                4: begin
                    image[n++] = 32'h0000_0463; // BEQ x0, x0, +8
                    image[n++] = sw(rd, offset); // Wrong-path write
                end
                default: image[n++] = addi(rd, rs, $urandom_range(4095));
            endcase
        end
        image[n++] = sw(1, DATA);
        start_case(n);
        run_case("mixed");
    endtask

    task automatic check_fault(input bit fetch);
        prepare();
        image[0] = addi(6, 0, 42);
        image[1] = lw(1, DATA);
        image[2] = addi(2, 0, 17);
        image[3] = sw(2, DATA+4);
        read_fault = fetch ? 0 : DATA;
        expected_fault = fetch ? 0 : 4;
        start_case(4);
        while (!fault_valid) begin
            advance();
        end
        repeat (40) begin
            advance();
            if (!fault_valid || writes != 0 || dut.cpu.rf.regs[2] != 0 || dut.cpu_d_req_valid) begin
                $fatal(1, "Younger side effect or fault lost");
            end
        end
        if (r_errors == 0 || instructions != int'(!fetch)) begin
            $fatal(1, "Missing error or wrong retirement count");
        end
        $display("PASS precise AXI fault PC=%h", fault_pc);
    endtask

    initial begin
        int pf;
        int seeds;
        clk = 0;
        reset_n = 0;
        ref_clk = 0;
        ref_reset_n = 0;
        seed = 2027;
        pf = 0;
        seeds = 32;
        void'($value$plusargs("pf=%d", pf));
        void'($value$plusargs("seeds=%d", seeds));
        prefetch_enable = pf != 0;
        $display("L1D=%0d L2=%0d AXI=%0d stride=%b", L1D_MSHR_COUNT, L2_MSHR_COUNT,
            AXI_OUTSTANDING, prefetch_enable);

        // Coordinated reset with an accepted AR and no R beats
        prepare();
        hold_reads = 1;
        image[0] = addi(1, 0, 99);
        start_case(1);
        while (bus_live == 0) begin
            advance();
        end
        check_fault(1);
        check_fault(0);

        run_hex("cpu_full_test", 8);
        run_hex("cpu_alu_full_test", 19);
        run_hex("cpu_branch_false", 12);
        run_hex("cpu_branch_test", 15);
        run_hex("cpu_edge_test", 15);
        run_hex("cpu_jump_test", 10);
        run_hex("cpu_memory_test", 13);
        run_hex("cpu_upper_test", 4);
        run_hex("pipeline_hazard_test", 33);
        run_hex("program", 3);

        prepare();
        slow_first = 1;
        image[0] = lw(1, DATA);
        image[1] = lw(2, DATA+32);
        image[2] = addi(3, 0, 9);
        image[3] = addi(4, 3, 4);
        image[4] = addi(5, 1, 1);
        image[5] = sw(4, DATA);
        image[6] = lw(6, DATA);
        start_case(7);
        run_case("slow-load");
        if (overlap == 0 || (AXI_OUTSTANDING > 1 &&
            (peak_loads < 2 || reversed == 0 || peak_mshrs < 2))) begin
            $fatal(1, "Missing nonblocking execution coverage");
        end

        // Force a dirty line out of both levels and reload it before the sweep.
        // Loads to x0 create conflicts without importing aliased reference data.
        prepare();
        image[0] = addi(1, 0, 731);
        image[1] = sw(1, DATA);
        for (int tag = 1; tag <= 7; tag++) begin
            image[tag*2] = (tag << 13) | 32'h0000_0f37;
            image[tag*2+1] = lw(0, DATA) | (30 << 15);
        end
        image[16] = lw(2, DATA);
        start_case(17);
        run_case("dirty-reload");
        if (evicted == 0) begin
            $fatal(1, "No measured dirty eviction");
        end

        for (int kind = 0; kind < 4; kind++) begin
            stream(kind);
        end
        for (int i = 1; i <= seeds; i++) begin
            seed = i;
            random_case();
        end
        if (prefetch_enable && L2_MSHR_COUNT > 1 && (total_timely == 0 || total_late == 0)) begin
            $fatal(1, "Missing stride prefetch coverage");
        end
        if (total_writes == 0 || total_wb == 0 || total_stalls == 0 ||
            total_redirects == 0 || total_overlap == 0 ||
            (AXI_OUTSTANDING > 1 && total_reordered == 0)) begin
            $fatal(1, "Missing integration coverage");
        end
        $display("PASS cases=%0d seeds=%0d reversed=%0d overlap=%0d redirects=%0d L1WB=%0d AW=%0d stalled=%0d",
            cases_passed, seeds, total_reordered, total_overlap, total_redirects,
            total_wb, total_writes, total_stalls);
        $finish;
    end

endmodule
