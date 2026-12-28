package cache_pkg; //shared specifications used by different cache modules 

//General specifications 
localparam int ADDR_WIDTH = 32; //32-bit memory address
localparam int LINE_BYTES = 32; //blocksize = 32 bytes 
localparam int LINE_BITS = LINE_BYTES * 8; 

//L1 cache specifications 
localparam int L1_BYTES = 4096;  //Capacity of each L1 cache = 4kiB
localparam int L1_WAYS = 2;
localparam int L1_SETS = L1_BYTES / (LINE_BYTES * L1_WAYS); //64 sets
localparam int L1_D_MSHRS = 4; // Track 4 L1 data cache misses 

//L2 cache specifications 
localparam int L2_BYTES = 32768; //32 KiB 
localparam int L2_WAYS = 4; 
localparam int L2_SETS = L2_BYTES / (LINE_BYTES * L2_WAYS); //256 sets
localparam int L2_MSHRS = 8;

// Address bits
localparam int OFFSET_BITS = $clog2(LINE_BYTES); //5 bit
// L1 cache
localparam int L1_INDEX_BITS = $clog2(L1_SETS); // L1 = 6 bits (index)
localparam int L1_TAG_BITS = ADDR_WIDTH - L1_INDEX_BITS - OFFSET_BITS; //tag 21 bits
// L2 cache
localparam int L2_INDEX_BITS = $clog2(L2_SETS); // L2 = 8 bits for index
localparam int L2_TAG_BITS = ADDR_WIDTH - L2_INDEX_BITS - OFFSET_BITS; // tag 19 bits

localparam int L1_WAY_BITS = $clog2(L1_WAYS);
localparam int L2_WAY_BITS = $clog2(L2_WAYS);

// MSHR target constants
localparam int L1_MSHR_TARGETS = 4;
localparam int L1_TARGET_COUNT_BITS = $clog2(L1_MSHR_TARGETS + 1);

localparam int L2_MSHR_TARGETS = 4;
localparam int L2_TARGET_COUNT_BITS = $clog2(L2_MSHR_TARGETS + 1);

// Memory request ID width
localparam int REQ_ID_WIDTH = 8; //8-bit ID to identify each memory request 

//Memory access sizes 
typedef enum logic [1:0] {
    SIZE_BYTE = 2'b00, //1 byte 
    SIZE_HALF = 2'b01, // 2 bytes 
    SIZE_WORD = 2'b10 // 4 bytes 

} access_size_t;

//CPU memory request 
typedef struct packed {
    logic [REQ_ID_WIDTH-1:0] id; // unique request ID 
    logic [31:0] address; //Memory address requested by CPU
    logic write; // 1 = store, 0 = load
    access_size_t size; // Byte
    logic sign_extend; // Whether to sign-extend loaded data
    logic [31:0] write_data; // Data to store in memory
} cache_req_t;

//CPU memory response 
typedef struct packed {
    logic [REQ_ID_WIDTH-1:0] id; 
    logic [31:0] read_data; //Data returned to the CPU
    logic error; // 1 = memory access error, 0 =  successful 
} cache_resp_t;

typedef enum logic {
    SOURCE_ICACHE = 1'b0,
    SOURCE_DCACHE = 1'b1
} cache_source_t;

//L1 to L2 memory request 
typedef struct packed {
    logic [REQ_ID_WIDTH-1:0] id; 
    logic [ADDR_WIDTH-1:0] address; //start of the cache block
    logic write; // 1 = write-back, 0 = reqeust a block
    logic [LINE_BITS-1:0] write_data; //Entire 256 bit cache block
    cache_source_t source;
} line_req_t;

// L2 to L1 memory response
typedef struct packed {
    logic [REQ_ID_WIDTH-1:0] id;
    logic [LINE_BITS-1:0] read_data;
    logic error;
    cache_source_t source;
} line_resp_t;

typedef enum logic [2:0] {
    MSHR_IDLE, //When L1 detects the cache miss for B, it allocates this MSHR to handle it 
    MSHR_WRITEBACK, // We cannot simply replace A with B because A contains modified data. We send block A to L2 to save it first.
    MSHR_WAIT_WB, // L1 waits for L2 to confirm that the write-back of A has completed. Once confirmed, we can proceed with fetching B.
    MSHR_REFILL, // Now L1 sends a request to L2 asking for the new block B, which is what the CPU originally wanted.
    MSHR_WAIT_REFILL, //L1 has sent the request and is waiting for B to arrive. Once B arrives, L1 installs the new block into its cache.
    MSHR_COMPLETE // L1 completes the pending CPU requests for block B.
} mshr_state_t;

// L1 data cache MSHR entry
typedef struct packed {
    logic valid;
    mshr_state_t state;
    logic [ADDR_WIDTH-1:0] block_addr;
    cache_req_t [L1_MSHR_TARGETS-1:0] requests;
    logic [L1_TARGET_COUNT_BITS-1:0] request_count;
    logic [REQ_ID_WIDTH-1:0] line_id;
    logic [L1_WAY_BITS-1:0] victim_way;
    logic [ADDR_WIDTH-1:0] victim_addr;
    logic [LINE_BITS-1:0] victim_data;
    logic victim_dirty;
} l1_mshr_entry_t;

// L2 cache MSHR entry
typedef struct packed {
    logic valid;
    mshr_state_t state;
    logic [ADDR_WIDTH-1:0] block_addr;
    line_req_t [L2_MSHR_TARGETS-1:0] requests;
    logic [L2_TARGET_COUNT_BITS-1:0] request_count;
    logic [REQ_ID_WIDTH-1:0] mem_id;
    logic [L2_WAY_BITS-1:0] victim_way;
    logic [ADDR_WIDTH-1:0] victim_addr;
    logic [LINE_BITS-1:0] victim_data;
    logic victim_dirty;
} l2_mshr_entry_t;

endpackage 

