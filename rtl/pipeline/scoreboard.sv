module scoreboard
    import cache_pkg::*;
#(
    parameter int ENTRY_COUNT = 16
)
(
    input logic clk,
    input logic reset,

    // Allocate an instruction
    input logic alloc_valid,
    output logic alloc_ready,
    input logic [31:0] alloc_pc,
    input logic [4:0] alloc_rd,
    input logic alloc_reg_write,
    output logic [REQ_ID_WIDTH-1:0] alloc_id,

    // Source register queries
    input logic uses_rs1,
    input logic uses_rs2,
    input logic [4:0] rs1_addr,
    input logic [4:0] rs2_addr,
    input logic [31:0] rf_rs1_data,
    input logic [31:0] rf_rs2_data,

    output logic rs1_ready,
    output logic rs2_ready,
    output logic [31:0] rs1_data,
    output logic [31:0] rs2_data,

    // ALU completion
    input logic ex_complete_valid,
    input logic [REQ_ID_WIDTH-1:0] ex_complete_id,
    input logic [31:0] ex_complete_data,
    input logic ex_complete_error,

    // Memory completion
    input logic mem_complete_valid,
    input logic [REQ_ID_WIDTH-1:0] mem_complete_id,
    input logic [31:0] mem_complete_data,
    input logic mem_complete_error,

    // Oldest instruction
    output logic head_valid,
    output logic [REQ_ID_WIDTH-1:0] head_id,

    // In-order retirement
    output logic retire_valid,
    input logic retire_ready,
    output logic [31:0] retire_pc,
    output logic [4:0] retire_rd,
    output logic retire_reg_write,
    output logic [31:0] retire_data,
    output logic retire_error
);

localparam int ENTRY_BITS =
    (ENTRY_COUNT > 1) ? $clog2(ENTRY_COUNT) : 1;

localparam int COUNT_BITS = (ENTRY_COUNT > 0) ? $clog2(ENTRY_COUNT + 1) : 1;

// Each live instruction needs a distinct transaction ID
if (ENTRY_COUNT < 1 || ENTRY_COUNT > (1 << REQ_ID_WIDTH)) begin : invalid_entry_count
    $error("ENTRY_COUNT must be positive and fit the transaction ID space");
end

// Information about each issued instruction
typedef struct packed {
    logic valid;
    logic complete;
    logic [31:0] pc;
    logic [4:0] rd;
    logic reg_write;
    logic [31:0] result;
    logic error;
} completion_entry_t;

completion_entry_t entries [0:ENTRY_COUNT-1];

// Circular completion queue
logic [ENTRY_BITS-1:0] head;
logic [ENTRY_BITS-1:0] tail;
logic [COUNT_BITS-1:0] entry_count;

// Register scoreboard
logic reg_busy [0:31]; // Register has an outstanding writer

logic [ENTRY_BITS-1:0] reg_owner [0:31]; // Owning queue entry

always_comb begin
    rs1_ready = 1'b1;
    rs2_ready = 1'b1;

    rs1_data = '0;
    rs2_data = '0;

    // Check first source register
    if (uses_rs1 && rs1_addr != 0) begin
        if (reg_busy[rs1_addr]) begin

            // Forward completed result from the queue
            rs1_ready =
                entries[reg_owner[rs1_addr]].valid &&
                entries[reg_owner[rs1_addr]].complete &&
                !entries[reg_owner[rs1_addr]].error;

            if (rs1_ready) begin
                rs1_data = entries[reg_owner[rs1_addr]].result;
            end
        end
        else begin
            rs1_data = rf_rs1_data; // Read register file
        end
    end

    // Check second source register
    if (uses_rs2 && rs2_addr != 0) begin
        if (reg_busy[rs2_addr]) begin

            rs2_ready =
                entries[reg_owner[rs2_addr]].valid &&
                entries[reg_owner[rs2_addr]].complete &&
                !entries[reg_owner[rs2_addr]].error;

            if (rs2_ready) begin
                rs2_data = entries[reg_owner[rs2_addr]].result;
            end
        end
        else begin
            rs2_data = rf_rs2_data;
        end
    end
end

logic waw_hazard;
logic alloc_fire;
logic retire_fire;

// Prevent two outstanding writers to the same register
assign waw_hazard =
    alloc_reg_write &&
    alloc_rd != 0 &&
    reg_busy[alloc_rd];

// Allocate only when resources and operands are ready
assign alloc_ready =
    !reset &&
    (entry_count < COUNT_BITS'(ENTRY_COUNT) || retire_fire) &&
    !waw_hazard &&
    rs1_ready &&
    rs2_ready;

assign alloc_id = REQ_ID_WIDTH'(tail);
assign alloc_fire = alloc_valid && alloc_ready;

// Oldest instruction in the queue
assign head_valid =
    !reset && entry_count != 0 && entries[head].valid;

assign head_id = REQ_ID_WIDTH'(head);

// Only the oldest completed instruction may retire
assign retire_valid = head_valid && entries[head].complete;

assign retire_pc = entries[head].pc;
assign retire_rd = entries[head].rd;
assign retire_data = entries[head].result;
assign retire_error = retire_valid && entries[head].error;

assign retire_reg_write =
    retire_valid &&
    entries[head].reg_write &&
    !entries[head].error;

assign retire_fire = retire_valid && retire_ready;

completion_entry_t new_entry;

always_comb begin
    new_entry = '0;

    new_entry.valid = 1'b1;
    new_entry.pc = alloc_pc;
    new_entry.rd = alloc_rd;

    // x0 must never be written
    new_entry.reg_write = alloc_reg_write && alloc_rd != 0;
end

always_ff @(posedge clk) begin
    if (reset) begin

        head <= '0;
        tail <= '0;
        entry_count <= '0;

        // Clear completion queue
        for (int i = 0; i < ENTRY_COUNT; i++) begin
            entries[i] <= '0;
        end

        // Clear register dependencies
        for (int i = 0; i < 32; i++) begin
            reg_busy[i] <= 1'b0;
            reg_owner[i] <= '0;
        end
    end
    else begin

        // Allocate newly issued instruction
        if (alloc_fire) begin
            entries[tail] <= new_entry;

            // Mark destination register as busy
            if (new_entry.reg_write) begin
                reg_busy[alloc_rd] <= 1'b1;
                reg_owner[alloc_rd] <= tail;
            end

            // Advance circular queue tail
            if (tail == ENTRY_BITS'(ENTRY_COUNT - 1)) begin
                tail <= '0;
            end
            else begin
                tail <= tail + 1'b1;
            end
        end

        // Accept execution results
        for (int i = 0; i < ENTRY_COUNT; i++) begin
            if (entries[i].valid && !entries[i].complete) begin

                // ALU completion
                if (ex_complete_valid &&
                    ex_complete_id == REQ_ID_WIDTH'(i)) begin

                    entries[i].result <= ex_complete_data;
                    entries[i].error <= ex_complete_error;
                    entries[i].complete <= 1'b1;
                end

                // Memory completion
                else if (mem_complete_valid &&
                         mem_complete_id == REQ_ID_WIDTH'(i)) begin

                    entries[i].result <= mem_complete_data;
                    entries[i].error <= mem_complete_error;
                    entries[i].complete <= 1'b1;
                end
            end
        end

        // Retire oldest completed instruction
        if (retire_fire) begin

            // Release destination register
            if (entries[head].reg_write &&
                reg_owner[entries[head].rd] == head) begin

                reg_busy[entries[head].rd] <= 1'b0;
            end

            // A full queue can allocate the retiring slot on this edge
            if (!alloc_fire || tail != head) begin
                entries[head] <= '0;
            end

            // Advance circular queue head
            if (head == ENTRY_BITS'(ENTRY_COUNT - 1)) begin
                head <= '0;
            end
            else begin
                head <= head + 1'b1;
            end
        end

        // Track queue occupancy
        case ({alloc_fire, retire_fire})
            2'b10: entry_count <= entry_count + 1'b1;
            2'b01: entry_count <= entry_count - 1'b1;
            default: begin
                // Occupancy unchanged
            end
        endcase
    end
end

endmodule
