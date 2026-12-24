package cache_pkg;

    // Shared RV32I memory interface and default cache geometry
    localparam int ADDR_WIDTH = 32;
    localparam int LINE_BYTES = 32;
    localparam int LINE_BITS = LINE_BYTES * 8;

    localparam int L1_BYTES = 4096;
    localparam int L1_WAYS = 2;
    localparam int L1_SETS = L1_BYTES / (LINE_BYTES * L1_WAYS);
    localparam int L1_D_MSHRS = 4;

    localparam int L2_BYTES = 32768;
    localparam int L2_WAYS = 4;
    localparam int L2_SETS = L2_BYTES / (LINE_BYTES * L2_WAYS);
    localparam int L2_MSHRS = 8;

    // The CPU assigns a unique ID to each outstanding request.
    // It must not reuse an ID before the corresponding response is accepted.
    localparam int REQ_ID_WIDTH = 8;

    typedef enum logic [1:0] {
        SIZE_BYTE = 2'b00,
        SIZE_HALF = 2'b01,
        SIZE_WORD = 2'b10
    } access_size_t;

    typedef struct packed {
        logic [REQ_ID_WIDTH-1:0] id;
        logic [ADDR_WIDTH-1:0] address;
        logic write;
        access_size_t size;
        logic sign_extend;
        logic [31:0] write_data;
    } cache_req_t;

    typedef struct packed {
        logic [REQ_ID_WIDTH-1:0] id;
        logic [31:0] read_data;
        logic error;
    } cache_rsp_t;

    localparam int CACHE_REQ_BITS = REQ_ID_WIDTH + ADDR_WIDTH + 1 + 2 + 1 + 32;
    localparam int CACHE_RSP_BITS = REQ_ID_WIDTH + 32 + 1;

endpackage
