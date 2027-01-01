module stride_prefetcher
    import cache_pkg::*;
(
    input logic clk,
    input logic reset,
    input logic enable, // Enable or disable prefetching

    // Observe demand memory requests
    input logic demand_valid, // New demand access
    input logic [ADDR_WIDTH-1:0] demand_addr,

    // Send predicted address to L2
    output logic prefetch_valid,
    input logic prefetch_ready,
    output logic [ADDR_WIDTH-1:0] prefetch_addr
);

// Prediction table specifications
localparam int TABLE_ENTRIES = 8;
localparam int TABLE_INDEX_BITS = $clog2(TABLE_ENTRIES);
localparam int REGION_BITS = 12; // 4 KiB memory regions
localparam int REGION_TAG_BITS =
    ADDR_WIDTH - REGION_BITS - TABLE_INDEX_BITS;

localparam int LINE_ADDR_BITS = ADDR_WIDTH - OFFSET_BITS;

// Stride prediction table
logic valid_array [0:TABLE_ENTRIES-1]; // Valid prediction entry

logic [REGION_TAG_BITS-1:0]
    tag_array [0:TABLE_ENTRIES-1]; // Memory region tag

logic [LINE_ADDR_BITS-1:0]
    last_line [0:TABLE_ENTRIES-1]; // Previous accessed cache line

logic signed [LINE_ADDR_BITS:0]
    stride_array [0:TABLE_ENTRIES-1]; // Distance between accesses

logic [1:0] confidence_array [0:TABLE_ENTRIES-1]; // Confidence level

logic [TABLE_INDEX_BITS-1:0] table_index;
logic [REGION_TAG_BITS-1:0] region_tag;
logic [LINE_ADDR_BITS-1:0] observed_line;
logic region_hit;

assign table_index = demand_addr[14:12]; // Select prediction entry
assign region_tag = demand_addr[31:15]; // Identify memory region

assign observed_line =
    demand_addr[ADDR_WIDTH-1:OFFSET_BITS]; // Convert address to line number

assign region_hit =
    valid_array[table_index] &&
    tag_array[table_index] == region_tag;

// Calculate distance from previous accessed line
logic signed [LINE_ADDR_BITS:0] observed_stride;

assign observed_stride =
    $signed({1'b0, observed_line}) -
    $signed({1'b0, last_line[table_index]});

logic signed [LINE_ADDR_BITS+1:0] predicted_line;
logic [ADDR_WIDTH-1:0] candidate_addr;
logic candidate_valid;

// Predict next line using detected stride
assign predicted_line =
    $signed({2'b00, observed_line}) +
    $signed({observed_stride[LINE_ADDR_BITS], observed_stride});

// Convert predicted line number back into a byte address
assign candidate_addr = {
    predicted_line[LINE_ADDR_BITS-1:0],
    {OFFSET_BITS{1'b0}}
};

assign candidate_valid =
    enable &&
    demand_valid &&
    region_hit &&
    observed_stride != 0 &&
    observed_stride == stride_array[table_index] &&
    confidence_array[table_index] >= 2'd1 &&

    // Prevent address overflow and underflow
    predicted_line[LINE_ADDR_BITS+1:LINE_ADDR_BITS] == 2'b00 &&

    // Avoid speculative accesses across 4 KiB region boundaries
    candidate_addr[31:12] == demand_addr[31:12];

// Update prediction table
always_ff @(posedge clk) begin
    if (reset) begin
        for (int i = 0; i < TABLE_ENTRIES; i++) begin
            valid_array[i] <= 1'b0;
            tag_array[i] <= '0;
            last_line[i] <= '0;
            stride_array[i] <= '0;
            confidence_array[i] <= '0;
        end
    end

    else if (enable && demand_valid) begin

        // First access to memory region
        if (!region_hit) begin
            valid_array[table_index] <= 1'b1;
            tag_array[table_index] <= region_tag;
            last_line[table_index] <= observed_line;
            stride_array[table_index] <= '0;
            confidence_array[table_index] <= '0;
        end

        // Ignore repeated accesses to the same block
        else if (observed_stride != 0) begin
            last_line[table_index] <= observed_line;

            // Matching stride increases confidence
            if (observed_stride == stride_array[table_index]) begin
                if (confidence_array[table_index] != 2'd3) begin
                    confidence_array[table_index] <=
                        confidence_array[table_index] + 1'b1;
                end
            end

            // Learn a new stride
            else begin
                stride_array[table_index] <= observed_stride;
                confidence_array[table_index] <= 2'd1;
            end
        end
    end
end

always_ff @(posedge clk) begin
    if (reset) begin
        prefetch_valid <= 1'b0;
        prefetch_addr <= '0;
    end
    else begin

        // L2 accepted previous prefetch request
        if (prefetch_valid && prefetch_ready) begin
            prefetch_valid <= 1'b0;
        end

        // Generate prediction when output register is available
        if (candidate_valid &&
            (!prefetch_valid || prefetch_ready)) begin

            prefetch_valid <= 1'b1;
            prefetch_addr <= candidate_addr;
        end
    end
end

endmodule
