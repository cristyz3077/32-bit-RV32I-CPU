# Non-blocking cache subsystem (phase 1)

The goal is split L1 caches (4 KiB, 2-way each), a unified L2
(32 KiB, 4-way), and a 64-bit AXI4 memory master, with 32-byte lines.
L1D targets 4 MSHRs and L2 targets 8. These are design targets,
not completed features.

## Implemented in this phase

- `cache_pkg.sv`: shared memory request/response formats and default geometry.
- `mshr_table.sv`: a parameterized miss tracking table with separate FIFOs of
  waiting requests, aligned line addresses, reserved target ways,
  round-robin issue/replay arbitration, and stable ready/valid outputs.

The MSHR states are FREE -> QUEUED -> IN_FLIGHT -> REPLAY -> FREE.
Requests to a matching QUEUED or IN_FLIGHT entry merge if its waiter
queue has space. Matching a full or REPLAY entry stalls; it cannot
create a duplicate entry. Requests to unrelated lines can allocate
other entries. The table sends exactly one line request per allocated
entry, accepts out-of-order completion by entry ID, and replays each
line's requests in arrival order. A line is released after the last
replay handshake, not on refill.

## Contracts for the future L1D controller

- Capture CPU requests only on valid && ready. Addresses are byte
  addresses; stores carry right-justified data. Supported sizes are
  byte, halfword, word. CPU request IDs must remain unique until
  their responses are consumed.
- `miss_way` is the victim way reserved by the L1D for a new miss;
  merged requests ignore this input. Before issuing a refill,
  the controller must preserve dirty victim data and reserve its way
  against replacement or conflicting accesses.
- Check `pending_match` even for apparent cache hits so requests
  cannot bypass earlier operations to the same line. A matching
  entry remains live until the final replay is accepted.
- Issue is ready/valid; refill is a separate completion handshake.
  Refill responses may arrive out of order, but no earlier than
  the cycle after issue. Refill IDs are MSHR indices, not CPU IDs.
  The table does not assemble AXI beats or store line data.
- Assert fill_valid only once the complete refill is installed or
  staged for replay. Preserve the line and its contents until all
  replays finish. A replay handshake means the controller has
  performed or durably accepted the operation in order. Stores
  must update the line before subsequent same-line loads observe it.
- Reset requires the connected memory interface to cancel/drain
  old requests before IDs are reused. This version has no epochs,
  error propagation, speculative cancellation, or flush handling.
- NUM_MSHRS and WAITERS must be positive; LINE_BYTES must be a
  power of two greater than one. Default WAITERS is four requests
  per entry, separate from the number of MSHRs.

This table does not implement cache hit handling, victim selection,
write-back buffering, data/tag arrays, CPU retirement, FENCE.I, L2,
prefetching, or AXI4. Hit-under-miss and ordering across lines must
be handled by the cache and CPU controllers. A one-entry MSHR
configuration alone is not a fully blocking cache.

## Verification

Run from the repository root with Icarus Verilog and Python on PATH:

```powershell
python sim/run_cache_tests.py
```

The self-checking directed test covers allocation, merging, full-table
and full-queue backpressure, issue payload stability, out-of-order fills,
replay payload stability, per-line ordering, duplicate refill rejection,
entry lifetime/reuse and reset. The default configuration is covered;
other parameter combinations, randomized concurrency, and synthesis
remain to be verified.

The initial source review was done without a simulator available in the
editing environment. Run the test before treating the RTL as verified.
