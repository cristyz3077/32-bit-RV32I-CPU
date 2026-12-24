`timescale 1ns/1ps

module mshr_table_tb;

    import cache_pkg::*;

    logic clk = 0;
    logic reset_n = 0;
    always #5 clk = ~clk;

    logic miss_valid;
    logic miss_ready;
    cache_req_t miss_req;
    logic miss_way;
    logic pending_match;
    logic [1:0] miss_entry_id;
    logic issue_valid;
    logic issue_ready;
    logic [1:0] issue_id;
    logic [31:0] issue_address;
    logic issue_way;
    logic fill_valid;
    logic fill_ready;
    logic [1:0] fill_id;
    logic replay_valid;
    logic replay_ready;
    logic [1:0] replay_id;
    cache_req_t replay_req;
    logic replay_way;
    logic replay_last;
    logic [2:0] active_entries;

    mshr_table dut (
        .clk(clk),
        .reset_n(reset_n),
        .miss_valid(miss_valid),
        .miss_ready(miss_ready),
        .miss_req(miss_req),
        .miss_way(miss_way),
        .pending_match(pending_match),
        .miss_entry_id(miss_entry_id),
        .issue_valid(issue_valid),
        .issue_ready(issue_ready),
        .issue_id(issue_id),
        .issue_address(issue_address),
        .issue_way(issue_way),
        .fill_valid(fill_valid),
        .fill_ready(fill_ready),
        .fill_id(fill_id),
        .replay_valid(replay_valid),
        .replay_ready(replay_ready),
        .replay_id(replay_id),
        .replay_req(replay_req),
        .replay_way(replay_way),
        .replay_last(replay_last),
        .active_entries(active_entries)
    );

    task automatic tick;
        @(posedge clk);
        #1;
    endtask

    task automatic prepare_req(
        input logic [7:0] id,
        input logic [31:0] addr,
        input logic is_write
    );
        miss_req.id = id;
        miss_req.address = addr;
        miss_req.write = is_write;
        miss_req.size = SIZE_WORD;
        miss_req.sign_extend = !is_write;
        miss_req.write_data = 32'hdead0000 | {24'd0, id};
        miss_way = id[0];
        miss_valid = 1;
        #1;
    endtask

    task automatic submit(
        input logic [7:0] id,
        input logic [31:0] addr,
        input logic is_write,
        input logic merged,
        input logic [1:0] entry
    );
        prepare_req(id, addr, is_write);
        if (miss_ready !== 1'b1 || pending_match !== merged ||
            miss_entry_id !== entry) begin
            $fatal(1, "Bad allocation/merge: request %0d", id);
        end
        tick();
        miss_valid = 0;
    endtask

    task automatic issue_line(
        input logic [1:0] entry,
        input logic [31:0] addr,
        input logic way
    );
        issue_ready = 1;
        #1;
        if (issue_valid !== 1'b1 || issue_id !== entry ||
            issue_address !== addr || issue_way !== way) begin
            $fatal(1, "Bad issue: expected entry %0d address %h", entry, addr);
        end
        tick();
        issue_ready = 0;
    endtask

    task automatic refill(input logic [1:0] entry);
        fill_id = entry;
        fill_valid = 1;
        #1;
        if (fill_ready !== 1'b1) begin
            $fatal(1, "Refill not accepted for entry %0d", entry);
        end
        tick();
        fill_valid = 0;
    endtask

    task automatic replay(
        input logic [1:0] entry,
        input logic [7:0] id,
        input logic [31:0] addr,
        input logic is_write,
        input logic way,
        input logic last
    );
        replay_ready = 1;
        #1;
        if (replay_valid !== 1'b1 || replay_id !== entry ||
            replay_req.id !== id || replay_req.address !== addr ||
            replay_req.write !== is_write || replay_req.size !== SIZE_WORD ||
            replay_req.sign_extend !== !is_write ||
            replay_req.write_data !== (32'hdead0000 | {24'd0, id}) ||
            replay_way !== way || replay_last !== last) begin
            $fatal(1, "Bad replay: expected request %0d entry %0d", id, entry);
        end
        tick();
        replay_ready = 0;
    endtask

    // Payloads must remain stable at every edge under backpressure.
    logic issue_stalled;
    logic replay_stalled;
    logic [34:0] prior_issue;
    logic [CACHE_REQ_BITS+3:0] prior_replay;

    always @(posedge clk) begin
        if (!reset_n) begin
            issue_stalled <= 0;
            replay_stalled <= 0;
        end
        else begin
            if (issue_stalled &&
                (issue_valid !== 1'b1 ||
                 {issue_id, issue_address, issue_way} !== prior_issue)) begin
                $fatal(1, "Issue changed while stalled");
            end
            if (replay_stalled &&
                (replay_valid !== 1'b1 ||
                 {replay_id, replay_req, replay_way, replay_last} !== prior_replay)) begin
                $fatal(1, "Replay changed while stalled");
            end
            issue_stalled <= issue_valid && !issue_ready;
            replay_stalled <= replay_valid && !replay_ready;
            prior_issue <= {issue_id, issue_address, issue_way};
            prior_replay <= {replay_id, replay_req, replay_way, replay_last};
        end
    end

    initial begin
        miss_valid = 0;
        miss_req = '0;
        miss_way = 0;
        issue_ready = 0;
        fill_valid = 0;
        fill_id = 0;
        replay_ready = 0;

        tick();
        tick();
        reset_n = 1;
        #1;
        if (active_entries !== 0 || issue_valid || replay_valid) begin
            $fatal(1, "Reset did not clear table");
        end

        // Fill all four entries while the issue channel is stalled.
        submit(8'd1, 32'h104, 0, 0, 0);
        submit(8'd2, 32'h208, 0, 0, 1);
        submit(8'd3, 32'h30c, 0, 0, 2);
        submit(8'd4, 32'h414, 0, 0, 3);

        if (active_entries !== 4) begin
            $fatal(1, "Expected four distinct outstanding misses");
        end
        prepare_req(8'd9, 32'h500, 0);
        if (miss_ready || pending_match) begin
            $fatal(1, "Full table accepted a new line");
        end
        tick();
        miss_valid = 0;

        // Merge a store and load into the existing A-line entry.
        submit(8'd5, 32'h108, 1, 1, 0);
        submit(8'd6, 32'h108, 0, 1, 0);

        // Early refill must not be accepted before issue.
        fill_id = 0;
        #1;
        if (fill_ready) begin
            $fatal(1, "Accepted an unissued refill");
        end

        issue_line(0, 32'h100, 1);
        issue_line(1, 32'h200, 0);
        issue_line(2, 32'h300, 1);
        issue_line(3, 32'h400, 0);
        #1;
        if (issue_valid) begin
            $fatal(1, "More than one refill request for a line");
        end

        // Fourth waiter fills the queue; a fifth must backpressure,
        // rather than allocate a duplicate MSHR or overwrite a waiter.
        submit(8'd7, 32'h11c, 0, 1, 0);
        prepare_req(8'd8, 32'h100, 0);
        if (miss_ready || !pending_match) begin
            $fatal(1, "Full waiter queue did not backpressure");
        end
        tick();
        miss_valid = 0;

        // B returns before A. Hold replay B under backpressure.
        refill(1);
        tick();
        refill(0);

        // Replaying lines can't accept new waiters.
        prepare_req(8'd8, 32'h100, 0);
        if (miss_ready || !pending_match) begin
            $fatal(1, "Replaying line accepted a new miss");
        end
        miss_valid = 0;

        replay(1, 8'd2, 32'h208, 0, 0, 1);
        replay(0, 8'd1, 32'h104, 0, 1, 0);
        replay(0, 8'd5, 32'h108, 1, 1, 0);
        replay(0, 8'd6, 32'h108, 0, 1, 0);
        replay(0, 8'd7, 32'h11c, 0, 1, 1);

        // Response to a released entry must not be accepted.
        fill_id = 0;
        #1;
        if (fill_ready) begin
            $fatal(1, "Accepted duplicate refill");
        end

        refill(3);
        replay(3, 8'd4, 32'h414, 0, 0, 1);
        refill(2);
        replay(2, 8'd3, 32'h30c, 0, 1, 1);

        if (active_entries !== 0) begin
            $fatal(1, "Entries not released after replay");
        end

        // Reuse an entry, then reset while it is outstanding.
        submit(8'd9, 32'h500, 0, 0, 0);
        issue_line(0, 32'h500, 1);
        reset_n = 0;
        tick();
        reset_n = 1;
        #1;
        if (active_entries !== 0 || issue_valid || replay_valid) begin
            $fatal(1, "Reset did not cancel outstanding entries");
        end

        $display("PASS: MSHR allocation, merge, saturation, out-of-order refill, ordered replay, and reset");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "MSHR test timed out");
    end

endmodule
