// rob.sv
// Reorder buffer. Allocates an entry per uop in program order, marks it done
// when its result appears on the CDB, and retires done entries in order.
//
// TODO
//   [x] ROB_DEPTH-entry circular buffer with head (commit) and tail (allocate)
//   [ ] store only the fields commit needs (rd, prd, prd_old, is_store, pc/insn for the trace)
//       -> stores the whole uop_t for now; trim at step 11 once Yosys shows the size
//   [x] complete: set done for cdb.rob_idx (stores and branches also send a CDB packet)
//   [x] commit the head when done; for a store, only when store_commit_ready
//   [x] misprediction: move the tail back to just after the branch (br.rob_idx)
//   [x] decide how many uops may commit per cycle (start with 1) -> 1
//   [x] flush: drop every entry; the head does not commit (core_top raises it when
//       the head is a violated load, and then ignores commit_valid)
//   [x] record each branch's outcome (taken, target, mispredicted), for training
//       the predictor at commit and for counting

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
  output logic        commit_br_taken,     // branches and jumps: how it resolved
  output word_t       commit_br_target,
  output logic        commit_br_mispredict,
  input  logic        store_commit_ready,  // store queue can accept a committing store
  input  logic        flush                // drop everything; the head does not commit
);

  uop_t           entries [ROB_DEPTH];
  logic           done    [ROB_DEPTH];
  logic           br_taken  [ROB_DEPTH];
  word_t          br_target [ROB_DEPTH];
  logic           br_mispr  [ROB_DEPTH];
  logic [ROB_W:0] head;                         // oldest entry (commits next)
  logic [ROB_W:0] tail;                         // next free entry; both carry a lap bit

  logic           empty, full;
  logic           do_alloc;
  logic           recover;                      // a branch mispredicted this cycle
  logic [ROB_W:0] br_ptr;                       // that branch's position, with lap bit
  uop_t           head_uop;

  assign head_idx = head[ROB_W-1:0];
  assign tail_idx = tail[ROB_W-1:0];            // the rob_idx the next instruction gets

  // Same lap and slot: empty. Same slot, tail one lap ahead: full.
  assign empty = (head == tail);
  assign full  = (head[ROB_W-1:0] == tail[ROB_W-1:0]) && (head[ROB_W] != tail[ROB_W]);

  // ---- Allocate ---------------------------------------------------------------
  assign alloc_ready = !full;
  assign do_alloc    = alloc_valid && alloc_ready;

  // ---- Commit: the head retires once done (a store also needs the store queue) ---
  assign head_uop     = entries[head_idx];
  assign commit_valid = !empty && done[head_idx]
                        && (!head_uop.d.is_store || store_commit_ready);
  assign commit_uop   = head_uop;
  assign commit_br_taken      = br_taken[head_idx];
  assign commit_br_target     = br_target[head_idx];
  assign commit_br_mispredict = br_mispr[head_idx];

  // ---- Misprediction ------------------------------------------------------------
  // br.rob_idx has no lap bit. The branch sits between head and tail, so a slot
  // number below the head's must be on the next lap.
  assign recover = br.valid && br.mispredict;
  assign br_ptr  = {head[ROB_W] ^ (br.rob_idx < head_idx), br.rob_idx};

  always_ff @(posedge clk) begin
    if (rst) begin
      head <= '0;
      tail <= '0;
      for (int i = 0; i < ROB_DEPTH; i++) done[i] <= 1'b0;
    end else begin
      // Complete. Comes before allocate so that, if a stale result names the
      // slot being reused this cycle, the allocate's clear wins.
      if (cdb.valid) done[cdb.rob_idx] <= 1'b1;
      if (br.valid) begin
        br_taken [br.rob_idx] <= br.taken;
        br_target[br.rob_idx] <= br.target;
        br_mispr [br.rob_idx] <= br.mispredict;
      end

      // Allocate, or drop everything after a mispredicted branch. Recovery wins:
      // whatever is being dispatched this cycle is on the wrong path too.
      // Wrong-path entries need no clearing: done is cleared when a slot is reused.
      if (flush) begin
        tail <= head;
      end else if (recover) begin
        tail <= br_ptr + 1'b1;
      end else if (do_alloc) begin
        entries[tail_idx] <= alloc_uop;
        done[tail_idx]    <= 1'b0;              // a reused slot must not look done
        tail              <= tail + 1'b1;
      end

      if (commit_valid && !flush) head <= head + 1'b1;
    end
  end

endmodule
