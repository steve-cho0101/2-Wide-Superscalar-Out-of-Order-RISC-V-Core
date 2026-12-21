// rob.sv
// Reorder buffer. Allocates an entry per uop in program order, marks it done
// when its result appears on the CDB, and retires done entries in order, up to
// WIDTH per cycle.
//
// Commit group: slot k (the k-th oldest entry) commits if slot k-1 does, it is
// done, and none of these stops it:
//   - a store or a load after a store in the same group: one store per cycle
//     goes into the store queue's completed part, and a store's violation
//     check (in the LSQ) runs as it commits, so a younger load must wait a
//     cycle to see its violated bit
//   - a branch or jalr after another: the predictor trains one per cycle
//   - a violated load (load_violation): at the head it raises flush; further
//     back it stops the group, and flushes next cycle from the head
// With WIDTH = 1 none of the group rules can apply.
//
// TODO
//   [x] ROB_DEPTH-entry circular buffer with head (commit) and tail (allocate)
//   [ ] store only the fields commit needs (rd, prd, prd_old, is_store, pc/insn for the trace)
//       -> stores the whole uop_t. At WIDTH = 1 its arrays count as SRAM; at 2
//       (two writes, two reads per cycle) they are flip-flops, 41K cells, most
//       of what the second lane costs (docs/spec.md, Synthesis)
//   [ ] bank the arrays by ROB index (even / odd), one port of each per bank
//   [x] complete: set done for cdb.rob_idx (stores and branches also send a CDB packet)
//   [x] commit the head when done; for a store, only when store_commit_ready
//   [x] misprediction: move the tail back to just after the branch (br.rob_idx)
//   [x] decide how many uops may commit per cycle -> WIDTH, with the group rules above
//   [x] flush: drop every entry; the head does not commit (raised here when the
//       head is a done load the LSQ marked violated)
//   [x] record each branch's outcome (taken, target, mispredicted), for training
//       the predictor at commit and for counting

module rob
  import core_pkg::*;
#(
  parameter int WIDTH = 1                    // commits per cycle
)(
  input  logic        clk,
  input  logic        rst,

  // Allocate (dispatch), up to WIDTH per cycle: slot k gets tail_idx + k.
  // alloc_valid must be a prefix; alloc_ready[k]: room for k + 1 entries.
  input  logic [WIDTH-1:0] alloc_valid,
  output logic [WIDTH-1:0] alloc_ready,
  input  uop_t [WIDTH-1:0] alloc_uop,
  output rob_idx_t    tail_idx,      // index the next allocation will get
  output rob_idx_t    head_idx,      // oldest uop, for age comparisons

  // Completion
  input  cdb_t [WIDTH-1:0] cdb,                   // one bus per ALU
  input  br_resolve_t br,

  // Commit: slot k is the k-th oldest entry. commit_valid is a prefix: slot k
  // commits only if slot k-1 does.
  output logic  [WIDTH-1:0] commit_valid,
  output uop_t  [WIDTH-1:0] commit_uop,
  output logic  [WIDTH-1:0] commit_br_taken,      // branches and jumps: how it resolved
  output word_t [WIDTH-1:0] commit_br_target,
  output logic  [WIDTH-1:0] commit_br_mispredict,
  input  logic              store_commit_ready,   // store queue can accept a committing store
  input  logic  [WIDTH-1:0] load_violation,       // bit j: the j-th oldest load read a stale value
  output logic              flush,                // the head is a violated load: drop everything

  // Why each slot did not commit (performance counters)
  output logic  [WIDTH-1:0] slot_avail,           // the slot holds an entry
  output logic  [WIDTH-1:0] slot_viol,            // ... a done load marked violated
  output logic  [WIDTH-1:0] slot_group            // ... stopped by a group rule
);

  uop_t           entries [ROB_DEPTH];
  logic           done    [ROB_DEPTH];
  logic           br_taken  [ROB_DEPTH];
  word_t          br_target [ROB_DEPTH];
  logic           br_mispr  [ROB_DEPTH];
  logic [ROB_W:0] head;                         // oldest entry (commits next)
  logic [ROB_W:0] tail;                         // next free entry; both carry a lap bit

  logic           empty, full;
  logic [ROB_W:0] n_alloc;                      // entries allocated this cycle
  logic           recover;                      // a branch mispredicted this cycle
  logic [ROB_W:0] br_ptr;                       // that branch's position, with lap bit
  logic [ROB_W:0] count;                        // entries, 0..ROB_DEPTH
  logic [$clog2(WIDTH+1)-1:0] n_commit;

  assign head_idx = head[ROB_W-1:0];
  assign tail_idx = tail[ROB_W-1:0];            // the rob_idx the next instruction gets

  // Same lap and slot: empty. Same slot, tail one lap ahead: full.
  assign empty = (head == tail);
  assign full  = (head[ROB_W-1:0] == tail[ROB_W-1:0]) && (head[ROB_W] != tail[ROB_W]);

  // ---- Allocate ---------------------------------------------------------------
  always_comb begin
    n_alloc = '0;
    for (int k = 0; k < WIDTH; k++) begin
      alloc_ready[k] = (ROB_W+1)'(ROB_DEPTH) - count > (ROB_W+1)'(k);
      if (alloc_valid[k] && alloc_ready[k]) n_alloc = n_alloc + 1'b1;
    end
  end

  // ---- Commit: oldest first, each slot once done and no group rule stops it ------
  assign count = tail - head;

  always_comb begin
    logic [ROB_W:0] p;
    logic [ROB_W-1:0] i;
    uop_t e;
    logic prev, st_before, tr_before, ok;
    int   ld_before;
    prev = 1'b1;  st_before = 1'b0;  tr_before = 1'b0;  ld_before = 0;
    n_commit = '0;
    for (int k = 0; k < WIDTH; k++) begin
      p = head + (ROB_W+1)'(k);
      i = p[ROB_W-1:0];
      e = entries[i];
      commit_uop[k]           = e;
      commit_br_taken[k]      = br_taken[i];
      commit_br_target[k]     = br_target[i];
      commit_br_mispredict[k] = br_mispr[i];

      slot_avail[k] = (ROB_W+1)'(k) < count;
      // The loads before this one in the group are the older uncommitted ones
      slot_viol[k]  = slot_avail[k] && done[i] && e.d.is_load && load_violation[ld_before];
      slot_group[k] = (st_before && (e.d.is_store || e.d.is_load)) ||
                      (tr_before && (e.d.is_branch || e.d.is_jalr));
      ok = slot_avail[k] && done[i] && !slot_viol[k] && !slot_group[k] &&
           (!e.d.is_store || store_commit_ready);
      commit_valid[k] = prev && ok;
      prev = commit_valid[k];
      if (commit_valid[k]) n_commit = n_commit + 1'b1;

      if (e.d.is_load)                  ld_before = ld_before + 1;
      if (e.d.is_store)                 st_before = 1'b1;
      if (e.d.is_branch || e.d.is_jalr) tr_before = 1'b1;
    end
  end

  assign flush = slot_viol[0];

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
      for (int b = 0; b < WIDTH; b++)
        if (cdb[b].valid) done[cdb[b].rob_idx] <= 1'b1;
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
      end else begin
        for (int k = 0; k < WIDTH; k++)
          if ((ROB_W+1)'(k) < n_alloc) begin
            entries[tail_idx + rob_idx_t'(k)] <= alloc_uop[k];
            done[tail_idx + rob_idx_t'(k)]    <= 1'b0;   // a reused slot must not look done
          end
        tail <= tail + n_alloc;
      end

      head <= head + (ROB_W+1)'(n_commit);        // nothing commits in a flush
    end
  end

endmodule
