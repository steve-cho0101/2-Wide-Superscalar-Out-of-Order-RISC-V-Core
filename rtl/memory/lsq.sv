// lsq.sv
// Load queue and store queue. Loads execute speculatively and may pass older
// stores whose addresses are known not to match. Stores write memory only
// after they commit.
//
// TODO
//   Dispatch
//   [ ] allocate a load-queue or store-queue entry in program order; give out lq/sq indices
//   Execute
//   [ ] address = rs1 + imm; stores also capture rs2 (data)
//   [ ] a store sends a CDB packet (writes_rd = 0) when its address and data are known,
//       so the ROB can mark it done
//   [ ] a load checks every older store:
//         older store with unknown address        -> wait (or speculate, see below)
//         youngest older store with same address  -> forward its data
//         otherwise                               -> read memory
//   [ ] lb/lbu/lh/lhu/lw: byte select and sign extension
//   Memory (variable latency: see mem_req_t in core_pkg)
//   [ ] a load sends a request and waits for its response; it may take many cycles
//   [ ] responses come back in request order: keep a FIFO of which load each one is for
//   [ ] a response for a load that was flushed in the meantime must be dropped
//   [ ] decide whether loads and committed stores share the port, and who has priority
//   Commit
//   [ ] a committed store goes to memory from the head of the store queue
//   [ ] store_commit_ready = there is room to accept it
//   Recovery
//   [ ] drop entries under a mispredicted branch; move the tails back
//   Optional, later
//   [ ] speculate past unknown store addresses and replay on a violation

module lsq
  import core_pkg::*;
(
  input  logic            clk,
  input  logic            rst,

  // Dispatch
  input  logic            alloc_valid,
  output logic            alloc_ready,
  input  uop_t            alloc_uop,
  output logic [LQ_W-1:0] lq_tail,
  output logic [SQ_W-1:0] sq_tail,

  // Execute (from the issue queue)
  input  logic            in_valid,
  output logic            in_ready,
  input  uop_t            uop,
  input  word_t           rs1_val,
  input  word_t           rs2_val,

  // Result (loads write a register; stores just mark completion)
  output logic            out_valid,
  input  logic            out_ready,
  output cdb_t            out,

  // Commit
  input  logic            commit_store,
  output logic            store_commit_ready,
  output logic            commit_store_valid,   // for the commit trace
  output word_t           commit_store_addr,
  output word_t           commit_store_data,

  input  br_resolve_t     br,

  // Data memory (or D-cache): request / response
  output mem_req_t        dmem_req,
  input  logic            dmem_req_ready,
  input  mem_resp_t       dmem_resp
);

  // TODO: replace these placeholders.
  assign alloc_ready        = 1'b0;
  assign lq_tail            = '0;
  assign sq_tail            = '0;
  assign in_ready           = 1'b0;
  assign out_valid          = 1'b0;
  assign out                = '0;
  assign store_commit_ready = 1'b0;
  assign commit_store_valid = 1'b0;
  assign commit_store_addr  = '0;
  assign commit_store_data  = '0;
  assign dmem_req           = '0;

endmodule
