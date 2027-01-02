module cached_pipeline_cpu
    import cache_pkg::*;
#(
    parameter int SCOREBOARD_ENTRIES = 16,
    parameter logic [31:0] RESET_PC = 32'h00000000
)
(
    input logic clk,
    input logic reset_n,

    // Instruction cache interface
    output logic cpu_i_req_valid,
    input logic cpu_i_req_ready,
    output cache_req_t cpu_i_req,

    input logic cpu_i_resp_valid,
    output logic cpu_i_resp_ready,
    input cache_resp_t cpu_i_resp,

    // Data cache interface
    output logic cpu_d_req_valid,
    input logic cpu_d_req_ready,
    output cache_req_t cpu_d_req,

    input logic cpu_d_resp_valid,
    output logic cpu_d_resp_ready,
    input cache_resp_t cpu_d_resp,

    // Retirement information for verification
    output logic retire_valid,
    output logic [31:0] retire_pc,
    output logic [4:0] retire_rd,
    output logic retire_reg_write,
    output logic [31:0] retire_data,

    // Fault reporting
    output logic fault_valid,
    output logic [31:0] fault_pc
);

logic reset;

assign reset = !reset_n;

typedef enum logic [1:0] {
    FETCH_IDLE,
    FETCH_REQ,
    FETCH_WAIT
} fetch_state_t;

fetch_state_t fetch_state;

logic [31:0] next_pc; // Next instruction address
logic [31:0] fetch_addr; // Address of outstanding fetch
logic fetch_discard; // Discard wrong-path fetch response

// IF/ID instruction buffer
logic if_valid;
logic [31:0] if_pc;
logic [31:0] if_instruction;
logic if_error;

// Pipeline control
logic decode_fire;
logic redirect;
logic [31:0] redirect_target;
logic halt_now;
logic fetch_cancel;

logic fault_pending; // An error is waiting for older instructions to retire
logic stop_issue;
logic i_req_held; // Preserve a stalled request until acceptance
logic d_req_held;

assign fetch_cancel = redirect || stop_issue;

assign cpu_i_req_valid =
    !reset && fetch_state == FETCH_REQ &&
    (!stop_issue || i_req_held);

assign cpu_i_resp_ready =
    !reset && fetch_state == FETCH_WAIT;

always_comb begin
    cpu_i_req = '0;

    cpu_i_req.id = '0; // One outstanding instruction fetch
    cpu_i_req.address = fetch_addr;
    cpu_i_req.write = 1'b0;
    cpu_i_req.size = SIZE_WORD;
    cpu_i_req.sign_extend = 1'b0;
end

always_ff @(posedge clk) begin
    if (reset) begin
        fetch_state <= FETCH_IDLE;
        next_pc <= RESET_PC;
        fetch_addr <= '0;
        fetch_discard <= 1'b0;
        i_req_held <= 1'b0;

        if_valid <= 1'b0;
        if_pc <= '0;
        if_instruction <= '0;
        if_error <= 1'b0;
    end
    else begin

        i_req_held <= cpu_i_req_valid && !cpu_i_req_ready;

        // Decode consumed previous instruction
        if (decode_fire) begin
            if_valid <= 1'b0;
        end

        case (fetch_state)

            FETCH_IDLE: begin

                // Reserve space for the instruction response
                if (!fetch_cancel &&
                    (!if_valid || decode_fire)) begin

                    fetch_addr <= next_pc;
                    next_pc <= next_pc + 32'd4;

                    fetch_discard <= 1'b0;
                    fetch_state <= FETCH_REQ;
                end
            end

            FETCH_REQ: begin

                // Wait until I-cache accepts request
                if (cpu_i_req_valid && cpu_i_req_ready) begin
                    fetch_state <= FETCH_WAIT;
                end
                else if (stop_issue && !i_req_held) begin
                    fetch_state <= FETCH_IDLE;
                end
            end

            FETCH_WAIT: begin

                // Receive instruction from I-cache
                if (cpu_i_resp_valid && cpu_i_resp_ready) begin

                    if (!fetch_discard && !fetch_cancel) begin
                        if_valid <= 1'b1;
                        if_pc <= fetch_addr;
                        if_instruction <= cpu_i_resp.read_data;
                        if_error <= cpu_i_resp.error;
                    end

                    fetch_discard <= 1'b0;
                    fetch_state <= FETCH_IDLE;
                end
            end

            default: begin
                fetch_state <= FETCH_IDLE;
            end

        endcase

        // Flush wrong-path instructions or stop after a fault
        if (fetch_cancel) begin
            if_valid <= 1'b0;

            if (fetch_state != FETCH_IDLE) begin
                fetch_discard <= 1'b1;
            end
        end

        // Update PC following branch or jump
        if (redirect) begin
            next_pc <= redirect_target;
        end
    end
end

logic [6:0] opcode;
logic [4:0] rs1_addr;
logic [4:0] rs2_addr;
logic [4:0] rd_addr;
logic [2:0] funct3;
logic [6:0] funct7;

assign opcode = if_instruction[6:0];
assign rs1_addr = if_instruction[19:15];
assign rs2_addr = if_instruction[24:20];
assign rd_addr = if_instruction[11:7];
assign funct3 = if_instruction[14:12];
assign funct7 = if_instruction[31:25];

// Decode control signals
logic reg_write;
logic mem_write;
logic mem_to_reg;
logic alu_src;
logic branch;
logic jump;

logic [31:0] immediate;

// Reuse existing immediate generator
imm_gen imm (
    .instruction(if_instruction),
    .immediate(immediate)
);

// Reuse existing control unit
control_unit control (
    .opcode(opcode),
    .reg_write(reg_write),
    .mem_write(mem_write),
    .mem_to_reg(mem_to_reg),
    .alu_src(alu_src),
    .branch(branch),
    .jump(jump)
);

// Source register usage
logic uses_rs1;
logic uses_rs2;

assign uses_rs1 =
    !if_error &&
    (opcode == 7'b0110011 ||
     opcode == 7'b0010011 ||
     opcode == 7'b0000011 ||
     opcode == 7'b0100011 ||
     opcode == 7'b1100011 ||
     opcode == 7'b1100111);

assign uses_rs2 =
    !if_error &&
    (opcode == 7'b0110011 ||
     opcode == 7'b0100011 ||
     opcode == 7'b1100011);

logic [31:0] rf_rs1_data;
logic [31:0] rf_rs2_data;

register_file rf (
    .clk(clk),
    .reset_n(reset_n),

    .rs1_addr(rs1_addr),
    .rs2_addr(rs2_addr),

    .rs1_data(rf_rs1_data),
    .rs2_data(rf_rs2_data),

    // Only retired instructions update architectural registers
    .rd_addr(retire_rd),
    .wr_data(retire_data),
    .rf_wr_en(retire_valid && retire_reg_write)
);

// Scoreboard allocation
logic alloc_valid;
logic alloc_ready;
logic [REQ_ID_WIDTH-1:0] alloc_id;

// Forwarded register operands
logic rs1_ready;
logic rs2_ready;
logic [31:0] rs1_data;
logic [31:0] rs2_data;

// Execution completion
logic ex_complete_valid;
logic [REQ_ID_WIDTH-1:0] ex_complete_id;
logic [31:0] ex_complete_data;
logic ex_complete_error;

// Oldest outstanding instruction
logic head_valid;
logic [REQ_ID_WIDTH-1:0] head_id;

// Retirement control
logic sb_retire_valid;
logic sb_retire_ready;
logic sb_retire_error;
logic sb_reg_write;

// Execution stage availability
logic ex_valid;
logic store_pending;

assign alloc_valid =
    if_valid &&
    !ex_valid &&
    !store_pending &&
    !fetch_cancel;

assign decode_fire = alloc_valid && alloc_ready;

scoreboard #(
    .ENTRY_COUNT(SCOREBOARD_ENTRIES)
) sb (
    .clk(clk),
    .reset(reset),

    // Instruction allocation
    .alloc_valid(alloc_valid),
    .alloc_ready(alloc_ready),
    .alloc_pc(if_pc),
    .alloc_rd(rd_addr),
    .alloc_reg_write(reg_write && !if_error),
    .alloc_id(alloc_id),

    // Register dependencies
    .uses_rs1(uses_rs1),
    .uses_rs2(uses_rs2),
    .rs1_addr(rs1_addr),
    .rs2_addr(rs2_addr),
    .rf_rs1_data(rf_rs1_data),
    .rf_rs2_data(rf_rs2_data),

    .rs1_ready(rs1_ready),
    .rs2_ready(rs2_ready),
    .rs1_data(rs1_data),
    .rs2_data(rs2_data),

    // Execution results
    .ex_complete_valid(ex_complete_valid),
    .ex_complete_id(ex_complete_id),
    .ex_complete_data(ex_complete_data),
    .ex_complete_error(ex_complete_error),

    // Data cache results
    .mem_complete_valid(cpu_d_resp_valid && cpu_d_resp_ready),
    .mem_complete_id(cpu_d_resp.id),
    .mem_complete_data(cpu_d_resp.read_data),
    .mem_complete_error(cpu_d_resp.error),

    // Oldest instruction
    .head_valid(head_valid),
    .head_id(head_id),

    // In-order retirement
    .retire_valid(sb_retire_valid),
    .retire_ready(sb_retire_ready),
    .retire_pc(retire_pc),
    .retire_rd(retire_rd),
    .retire_reg_write(sb_reg_write),
    .retire_data(retire_data),
    .retire_error(sb_retire_error)
);

logic [REQ_ID_WIDTH-1:0] ex_id;
logic [31:0] ex_pc;
logic [31:0] ex_rs1;
logic [31:0] ex_rs2;
logic [31:0] ex_immediate;

logic [6:0] ex_opcode;
logic [2:0] ex_funct3;
logic [6:0] ex_funct7;

logic ex_alu_src;
logic ex_branch;
logic ex_jump;
logic ex_load;
logic ex_store;
logic ex_error;

logic d_req_fire;

always_ff @(posedge clk) begin
    if (reset) begin
        ex_valid <= 1'b0;
        ex_id <= '0;
        ex_pc <= '0;
        ex_rs1 <= '0;
        ex_rs2 <= '0;
        ex_immediate <= '0;

        ex_opcode <= '0;
        ex_funct3 <= '0;
        ex_funct7 <= '0;

        ex_alu_src <= 1'b0;
        ex_branch <= 1'b0;
        ex_jump <= 1'b0;
        ex_load <= 1'b0;
        ex_store <= 1'b0;
        ex_error <= 1'b0;
    end
    else begin

        // Release execution stage after completion or memory issue
        if (ex_complete_valid || d_req_fire) begin
            ex_valid <= 1'b0;
        end

        // Capture newly issued instruction
        if (decode_fire) begin
            ex_valid <= 1'b1;
            ex_id <= alloc_id;
            ex_pc <= if_pc;

            ex_rs1 <= rs1_data;
            ex_rs2 <= rs2_data;
            ex_immediate <= immediate;

            ex_opcode <= opcode;
            ex_funct3 <= funct3;
            ex_funct7 <= funct7;

            ex_alu_src <= alu_src;
            ex_branch <= branch;
            ex_jump <= jump;

            ex_load <= mem_to_reg && !if_error;
            ex_store <= mem_write && !if_error;
            ex_error <= if_error;
        end
    end
end

logic [31:0] ex_alu_a;
logic [31:0] ex_alu_b;
logic [31:0] ex_alu_result;
logic [3:0] ex_alu_op;

// Select first ALU operand
assign ex_alu_a =
    (ex_opcode == 7'b0010111) ? ex_pc : // AUIPC
    (ex_opcode == 7'b0110111) ? 32'd0 : // LUI
    ex_rs1;

// Select immediate or second register
assign ex_alu_b = ex_alu_src ? ex_immediate : ex_rs2;

alu_control ex_control (
    .opcode(ex_opcode),
    .funct3(ex_funct3),
    .funct7(ex_funct7),
    .alu_op(ex_alu_op)
);

alu ex_alu (
    .A(ex_alu_a),
    .B(ex_alu_b),
    .alu_op(ex_alu_op),
    .Result(ex_alu_result)
);

logic branch_taken;
logic control_transfer;
logic target_error;

always_comb begin
    branch_taken = 1'b0;

    if (ex_branch) begin
        case (ex_funct3)
            3'b000: branch_taken = ex_rs1 == ex_rs2;
            3'b001: branch_taken = ex_rs1 != ex_rs2;
            3'b100: branch_taken = $signed(ex_rs1) < $signed(ex_rs2);
            3'b101: branch_taken = $signed(ex_rs1) >= $signed(ex_rs2);
            3'b110: branch_taken = ex_rs1 < ex_rs2;
            3'b111: branch_taken = ex_rs1 >= ex_rs2;
            default: branch_taken = 1'b0;
        endcase
    end
end

assign control_transfer =
    ex_valid && !ex_error && (ex_jump || branch_taken);

// Calculate branch or jump destination
assign redirect_target =
    (ex_opcode == 7'b1100111) ?
    ((ex_rs1 + ex_immediate) & 32'hfffffffe) :
    ex_pc + ex_immediate;

// RV32I requires word-aligned instruction addresses
assign target_error =
    control_transfer && redirect_target[1:0] != 0;

assign redirect =
    control_transfer && !target_error &&
    !stop_issue;

logic memory_instruction;
logic invalid_memory_size;
logic store_allowed;

assign memory_instruction = ex_load || ex_store;

// Stores must wait until they are the oldest instruction
assign store_allowed = head_valid && head_id == ex_id;

// Validate supported load and store types
always_comb begin
    invalid_memory_size = 1'b0;

    if (ex_load) begin
        case (ex_funct3)
            3'b000, 3'b001, 3'b010,
            3'b100, 3'b101: invalid_memory_size = 1'b0;
            default: invalid_memory_size = 1'b1;
        endcase
    end
    else if (ex_store) begin
        case (ex_funct3)
            3'b000, 3'b001, 3'b010:
                invalid_memory_size = 1'b0;
            default: invalid_memory_size = 1'b1;
        endcase
    end
end

always_comb begin
    cpu_d_req = '0;

    cpu_d_req.id = ex_id; // Scoreboard entry ID
    cpu_d_req.address = ex_alu_result;
    cpu_d_req.write = ex_store;
    cpu_d_req.write_data = ex_rs2;
    cpu_d_req.sign_extend = !ex_funct3[2];

    case (ex_funct3[1:0])
        2'b00: cpu_d_req.size = SIZE_BYTE;
        2'b01: cpu_d_req.size = SIZE_HALF;
        2'b10: cpu_d_req.size = SIZE_WORD;
        default: cpu_d_req.size = SIZE_WORD;
    endcase
end

assign cpu_d_req_valid =
    !reset &&
    (!stop_issue || d_req_held) &&
    ex_valid &&
    memory_instruction &&
    !ex_error &&
    !invalid_memory_size &&
    (!ex_store || store_allowed);

assign d_req_fire =
    cpu_d_req_valid && cpu_d_req_ready;

// Scoreboard provides storage for outstanding responses
assign cpu_d_resp_ready = !reset;

logic [REQ_ID_WIDTH-1:0] store_id;

always_ff @(posedge clk) begin
    if (reset) begin
        store_pending <= 1'b0;
        store_id <= '0;
    end
    else begin

        // Store accepted by D-cache
        if (d_req_fire && ex_store) begin
            store_pending <= 1'b1;
            store_id <= ex_id;
        end

        // Store acknowledgment received
        if (cpu_d_resp_valid &&
            cpu_d_resp_ready &&
            store_pending &&
            cpu_d_resp.id == store_id) begin

            store_pending <= 1'b0;
        end
    end
end

// Non-memory instructions complete through EX
assign ex_complete_valid =
    !reset &&
    ex_valid &&
    (!memory_instruction ||
     ex_error ||
     invalid_memory_size);

assign ex_complete_id = ex_id;

// JAL and JALR write the return address
assign ex_complete_data =
    ex_jump ? ex_pc + 32'd4 : ex_alu_result;

assign ex_complete_error =
    ex_error || target_error || invalid_memory_size;

// Stop younger issue immediately, even if the fault is not at the head yet
logic completion_fault;

assign completion_fault =
    (ex_complete_valid && ex_complete_error) ||
    (cpu_d_resp_valid && cpu_d_resp_ready && cpu_d_resp.error);

assign stop_issue = completion_fault || fault_pending || halt_now || fault_valid;

always_ff @(posedge clk) begin
    if (reset) begin
        fault_pending <= 1'b0;
        d_req_held <= 1'b0;
    end
    else begin
        if (completion_fault) begin
            fault_pending <= 1'b1;
        end

        // Already presented loads must finish the ready/valid handshake
        d_req_held <= cpu_d_req_valid && !cpu_d_req_ready;
    end
end

// Stop retirement when oldest instruction faults
assign halt_now =
    sb_retire_valid && sb_retire_error;

assign sb_retire_ready =
    !reset && !fault_valid && !halt_now;

// Report successful retirement
assign retire_valid =
    sb_retire_valid && sb_retire_ready;

assign retire_reg_write =
    retire_valid && sb_reg_write;

// Record faulting instruction
always_ff @(posedge clk) begin
    if (reset) begin
        fault_valid <= 1'b0;
        fault_pc <= '0;
    end
    else if (halt_now && !fault_valid) begin
        fault_valid <= 1'b1;
        fault_pc <= retire_pc;
    end
end

endmodule

