// rob.sv
// Reorder buffer. Allocates an entry per uop in program order, marks it done
// when its result appears on the CDB, and retires done entries in order.
//
// TODO
//   [ ] ROB_DEPTH-entry circular buffer with head (commit) and tail (allocate)
//   [ ] store only the fields commit needs (rd, prd, prd_old, is_store, pc/insn for the trace)
//   [ ] complete: set done for cdb.rob_idx (stores and branches also send a CDB packet)
//   [ ] commit the head when done; for a store, only when store_commit_ready
//   [ ] misprediction: move the tail back to just after the branch (br.rob_idx)
//   [ ] decide how many uops may commit per cycle (start with 1)

module rob
  import core_pkg::*;
(
  input  logic        clk,
  input  logic        rst,

  // Allocate (dispatch)
  input  logic        alloc_valid,
  output logic        alloc_ready,
  input  uop_t        alloc_uop,
  output rob_idx_t    tail_idx,      // index the next allocation will get
  output rob_idx_t    head_idx,      // oldest uop, for age comparisons

  // Completion
  input  cdb_t        cdb,
  input  br_resolve_t br,

  // Commit
  output logic        commit_valid,
  output uop_t        commit_uop,
  input  logic        store_commit_ready   // store queue can accept a committing store
);

  // TODO: replace these placeholders.
  assign alloc_ready  = 1'b0;
  assign tail_idx     = '0;
  assign head_idx     = '0;
  assign commit_valid = 1'b0;
  assign commit_uop   = '0;

endmodule
