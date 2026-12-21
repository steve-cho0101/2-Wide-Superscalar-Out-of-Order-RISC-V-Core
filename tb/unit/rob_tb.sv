// rob_tb.sv
// Unit test for the reorder buffer. Run with: make unit UNIT=rob
//
// rob_tester runs every test below on a ROB of a given commit width; rob_tb
// runs it at WIDTH 1 and 2. Every cycle goes through step(), which drives the
// inputs and checks alloc_ready, tail_idx, head_idx, commit_valid, commit_uop,
// flush and the slot_* outputs against a model: a queue of entries, each with
// its tag (carried in pc), ROB slot, kind (ALU, store, load, branch, jal,
// jalr), whether it is done, and (loads) whether the LSQ marked it violated.
// The model's commit group follows the rules in rob.sv; separately, each
// committed group is checked against them directly (one store, no load after a
// store, one branch or jalr, all done, in order). An entry resolved as a
// branch must commit with the outcome it was resolved with (commit_br_*).
//
//   1. After reset: empty, nothing commits, the first slot is 0
//   2. Fill all 32 entries; the 33rd allocation is refused
//   3. Completion out of order, commit strictly in order
//   4. A store at the head waits for store_commit_ready
//   5. Misprediction: the tail moves to just after the branch, including a
//      branch whose slot has wrapped below the head's; a correct branch changes nothing
//   6. Group rules (they only bite at WIDTH > 1): two stores, a store then a
//      load, two of branch / jalr, each split over two cycles; ALU pairs, a
//      load then a store, two loads, two jals, a branch then a jal, a store
//      then an ALU op or a branch go together
//   7. Violated load: at the head it flushes (everything goes, nothing
//      commits, allocation refused); behind the head it stops the group and
//      flushes the next cycle
//   8. 20000 random cycles with every kind, violations and mispredictions;
//      up to WIDTH completions a cycle, one per CDB, and up to WIDTH
//      allocations
//   9. WIDTH > 1: two allocations in one cycle take consecutive slots; with
//      one entry free, only the first
//
// Inputs change on the falling edge. commit_valid depends on
// store_commit_ready and load_violation in the same cycle, so outputs are
// checked after driving.

/* verilator lint_off DECLFILENAME */   // two modules in this file: the tester and the top
module rob_tester
  import core_pkg::*;
#(
  parameter int WIDTH = 1
)(
  input  logic clk,
  output bit   finished,
  output int   errors,
  output int   checks
);

  localparam int K_ALU = 0, K_STORE = 1, K_LOAD = 2, K_BR = 3, K_JAL = 4, K_JALR = 5;

  logic                     rst;
  logic                     store_commit_ready, flush;
  logic  [WIDTH-1:0]        alloc_valid, alloc_ready;
  uop_t  [WIDTH-1:0]        alloc_uop;
  logic  [WIDTH-1:0]        commit_valid, commit_br_taken, commit_br_mispredict;
  uop_t  [WIDTH-1:0]        commit_uop;
  word_t [WIDTH-1:0]        commit_br_target;
  logic  [WIDTH-1:0]        load_violation, slot_avail, slot_viol, slot_group;
  rob_idx_t                 tail_idx, head_idx;
  cdb_t  [WIDTH-1:0]        cdb;
  br_resolve_t              br;

  rob #(.WIDTH(WIDTH)) dut (
    .clk                  (clk),
    .rst                  (rst),
    .alloc_valid          (alloc_valid),
    .alloc_ready          (alloc_ready),
    .alloc_uop            (alloc_uop),
    .tail_idx             (tail_idx),
    .head_idx             (head_idx),
    .cdb                  (cdb),
    .br                   (br),
    .commit_valid         (commit_valid),
    .commit_uop           (commit_uop),
    .commit_br_taken      (commit_br_taken),
    .commit_br_target     (commit_br_target),
    .commit_br_mispredict (commit_br_mispredict),
    .store_commit_ready   (store_commit_ready),
    .load_violation       (load_violation),
    .flush                (flush),
    .slot_avail           (slot_avail),
    .slot_viol            (slot_viol),
    .slot_group           (slot_group)
  );

  task automatic fail(string msg);
    $display("FAIL [WIDTH=%0d] %s", WIDTH, msg);
    errors++;
  endtask

  // ---- Model ----------------------------------------------------------------
  int q_tag [$];                  // entries, oldest first
  int q_slot [$];
  int q_kind [$];
  bit q_done [$];
  bit q_viol [$];                 // loads: the LSQ marked it violated
  int tail_slot;                  // slot the next allocation gets
  int next_tag;
  int commits;
  bit    br_res   [int];          // by tag: resolved as a branch, with this outcome
  bit    br_tk    [int];
  word_t br_tg    [int];
  bit    br_mp    [int];

  // Coverage of what WIDTH > 1 adds
  int n_full_groups;              // cycles in which every slot committed
  int n_group_stop;               // a group rule stopped a slot
  int n_viol_stop;                // a violated load behind the head stopped the group
  int n_flush;
  int n_cdb2;                     // completions on bus 1
  int n_alloc2;                   // cycles with two allocations

  function automatic int find(int tag);
    for (int i = 0; i < q_tag.size(); i++) if (q_tag[i] == tag) return i;
    return -1;
  endfunction

  function automatic int head_slot();
    return q_tag.size() > 0 ? q_slot[0] : tail_slot;
  endfunction

  function automatic bit trains(int kind);
    return kind == K_BR || kind == K_JALR;
  endfunction

  function automatic bit memop(int kind);
    return kind == K_STORE || kind == K_LOAD;
  endfunction

  // ---- One cycle ----------------------------------------------------------------
  // alloc:     allocate a new entry of this kind; its tag is next_tag
  // cdb_tag:   complete this entry (-1: no CDB packet)
  // st_ready:  store_commit_ready
  // br_tag:    resolve this entry as a branch (-1: none); br_bad = mispredicted
  // viol_tag:  the LSQ marks this load violated, from this cycle on (-1: none)
  // cdb_tag2:  complete this entry on bus 1 (WIDTH > 1; -1: none)
  // alloc2/kind2: allocate a second entry in slot 1 (WIDTH > 1, with alloc);
  //            its tag is next_tag + 1
  int last_tag;                   // tag given to the last allocation (slot 0)
  int last_tag2;                  // ... and to slot 1's
  int last_n;                     // entries committed by the last step
  bit last_flush;

  task automatic step(bit alloc, int kind = K_ALU, int cdb_tag = -1,
                      bit st_ready = 1, int br_tag = -1, bit br_bad = 1, int viol_tag = -1,
                      int cdb_tag2 = -1, bit alloc2 = 0, int kind2 = K_ALU);
    bit exp_cv [WIDTH];
    bit exp_viol [WIDTH], exp_group [WIDTH];
    bit prev, st_before, tr_before, ok, exp_flush, did_alloc, did_alloc2, recover;
    int ci, ci2, bi, vi, n, nld, size0;

    @(negedge clk);
    if (alloc2 && (WIDTH < 2 || !alloc)) fail("testbench bug: slot 1 without slot 0, or at WIDTH 1");
    alloc_valid    = '0;
    alloc_uop      = '0;
    alloc_valid[0] = alloc;
    alloc_uop[0]   = mk_uop(next_tag, kind);
    if (WIDTH > 1) begin
      alloc_valid[1 % WIDTH] = alloc2;
      alloc_uop[1 % WIDTH]   = mk_uop(next_tag + 1, kind2);
    end
    store_commit_ready    = st_ready;

    vi = (viol_tag >= 0) ? find(viol_tag) : -1;
    if (viol_tag >= 0 && (vi < 0 || q_kind[vi] != K_LOAD))
      fail($sformatf("testbench bug: tag %0d is not a load in the ROB", viol_tag));
    if (vi >= 0) q_viol[vi] = 1'b1;

    // load_violation: bit j is the j-th oldest load's violated bit
    load_violation = '0;
    nld = 0;
    for (int i = 0; i < q_tag.size() && nld < WIDTH; i++)
      if (q_kind[i] == K_LOAD) begin
        load_violation[nld] = q_viol[i];
        nld++;
      end

    cdb = '0;
    ci  = (cdb_tag >= 0) ? find(cdb_tag) : -1;
    if (cdb_tag >= 0 && ci < 0) fail($sformatf("testbench bug: tag %0d not in the ROB", cdb_tag));
    if (ci >= 0) begin
      cdb[0].valid     = 1'b1;
      cdb[0].rob_idx   = rob_idx_t'(q_slot[ci]);
      cdb[0].writes_rd = 1'($urandom_range(0, 1));
    end
    ci2 = (cdb_tag2 >= 0) ? find(cdb_tag2) : -1;
    if (cdb_tag2 >= 0 && (ci2 < 0 || WIDTH < 2 || cdb_tag2 == cdb_tag))
      fail($sformatf("testbench bug: bus 1 cannot complete tag %0d", cdb_tag2));
    else if (ci2 >= 0) begin
      cdb[1 % WIDTH].valid     = 1'b1;
      cdb[1 % WIDTH].rob_idx   = rob_idx_t'(q_slot[ci2]);
      cdb[1 % WIDTH].writes_rd = 1'($urandom_range(0, 1));
    end

    br = '0;
    bi = (br_tag >= 0) ? find(br_tag) : -1;
    if (bi >= 0) begin
      br.valid      = 1'b1;
      br.mispredict = br_bad;
      br.rob_idx    = rob_idx_t'(q_slot[bi]);
      br.taken      = 1'($urandom);
      br.target     = $urandom;
    end
    #1;

    // ---- The expected group, for the state before this cycle's edge
    prev = 1'b1;  st_before = 1'b0;  tr_before = 1'b0;  n = 0;
    for (int k = 0; k < WIDTH; k++) begin
      bit avail;
      avail        = k < q_tag.size();
      exp_viol[k]  = avail && q_done[k] && q_kind[k] == K_LOAD && q_viol[k];
      exp_group[k] = avail && ((st_before && memop(q_kind[k])) || (tr_before && trains(q_kind[k])));
      ok           = avail && q_done[k] && !exp_viol[k] && !exp_group[k] &&
                     (q_kind[k] != K_STORE || st_ready);
      exp_cv[k]    = prev && ok;
      prev         = exp_cv[k];
      if (exp_cv[k]) n++;
      if (avail && q_kind[k] == K_STORE) st_before = 1'b1;
      if (avail && trains(q_kind[k]))    tr_before = 1'b1;
    end
    exp_flush = exp_viol[0];

    // ---- Outputs
    for (int k = 0; k < WIDTH; k++) begin
      checks++;
      if (alloc_ready[k] !== (q_tag.size() + k < ROB_DEPTH))
        fail($sformatf("alloc_ready[%0d]=%0d with %0d entries", k, alloc_ready[k], q_tag.size()));
    end
    if (tail_idx !== rob_idx_t'(tail_slot))
      fail($sformatf("tail_idx=%0d, expected %0d", tail_idx, tail_slot));
    if (head_idx !== rob_idx_t'(head_slot()))
      fail($sformatf("head_idx=%0d, expected %0d", head_idx, head_slot()));
    if (flush !== exp_flush)
      fail($sformatf("flush=%0d, expected %0d (head tag %0d)", flush, exp_flush,
                     q_tag.size() > 0 ? q_tag[0] : -1));
    for (int k = 0; k < WIDTH; k++) begin
      checks++;
      if (slot_avail[k] !== (k < q_tag.size()))
        fail($sformatf("slot %0d: slot_avail=%0d with %0d entries", k, slot_avail[k], q_tag.size()));
      if (k < q_tag.size() && (slot_viol[k] !== exp_viol[k] || slot_group[k] !== exp_group[k]))
        fail($sformatf("slot %0d (tag %0d): slot_viol=%0d slot_group=%0d, expected %0d %0d", k, q_tag[k],
                       slot_viol[k], slot_group[k], exp_viol[k], exp_group[k]));
      if (commit_valid[k] !== exp_cv[k])
        fail($sformatf("slot %0d: commit_valid=%0d, expected %0d (tag %0d)", k, commit_valid[k], exp_cv[k],
                       k < q_tag.size() ? q_tag[k] : -1));
      else if (exp_cv[k] && commit_uop[k].d.pc !== word_t'(q_tag[k] * 4))
        fail($sformatf("slot %0d committed tag %0d, expected tag %0d", k, commit_uop[k].d.pc / 4, q_tag[k]));
      else if (exp_cv[k] && br_res.exists(q_tag[k])) begin
        checks++;
        if (commit_br_taken[k] !== br_tk[q_tag[k]] || commit_br_target[k] !== br_tg[q_tag[k]] ||
            commit_br_mispredict[k] !== br_mp[q_tag[k]])
          fail($sformatf("tag %0d committed with branch outcome %0d/%08x/%0d, expected %0d/%08x/%0d",
                         q_tag[k], commit_br_taken[k], commit_br_target[k], commit_br_mispredict[k],
                         br_tk[q_tag[k]], br_tg[q_tag[k]], br_mp[q_tag[k]]));
      end
    end

    // ---- The committed group against the rules, directly
    begin
      int n_st, n_tr;
      bit seen_st, gap;
      n_st = 0;  n_tr = 0;  seen_st = 0;  gap = 0;
      for (int k = 0; k < WIDTH; k++) begin
        if (!commit_valid[k]) begin gap = 1; continue; end
        checks++;
        if (gap) fail($sformatf("slot %0d commits after a slot that does not", k));
        if (k >= q_tag.size()) begin fail($sformatf("slot %0d commits with no entry", k)); continue; end
        if (!q_done[k]) fail($sformatf("slot %0d (tag %0d) commits before it is done", k, q_tag[k]));
        if (q_kind[k] == K_STORE) n_st++;
        if (trains(q_kind[k]))    n_tr++;
        if (memop(q_kind[k]) && seen_st) fail($sformatf("slot %0d: a load or store after a store", k));
        if (q_kind[k] == K_STORE) seen_st = 1;
        if (q_kind[k] == K_LOAD && q_viol[k]) fail($sformatf("slot %0d: a violated load commits", k));
      end
      if (n_st > 1 || n_tr > 1) fail($sformatf("%0d stores and %0d branches in one group", n_st, n_tr));
    end

    // Coverage
    if (n == WIDTH) n_full_groups++;
    for (int k = 1; k < WIDTH; k++)
      if (exp_cv[k-1] && !exp_cv[k] && exp_group[k]) n_group_stop++;
    for (int k = 1; k < WIDTH; k++)
      if (exp_cv[k-1] && exp_viol[k]) n_viol_stop++;
    if (exp_flush) n_flush++;

    // ---- What the next rising edge does
    size0 = q_tag.size();
    if (ci >= 0) q_done[ci] = 1'b1;
    if (ci2 >= 0) begin q_done[ci2] = 1'b1; n_cdb2++; end
    if (bi >= 0) begin
      br_res[br_tag] = 1'b1;
      br_tk[br_tag]  = br.taken;
      br_tg[br_tag]  = br.target;
      br_mp[br_tag]  = br.mispredict;
    end
    for (int k = 0; k < n; k++) begin
      void'(q_tag.pop_front());
      void'(q_slot.pop_front());
      void'(q_kind.pop_front());
      void'(q_done.pop_front());
      void'(q_viol.pop_front());
      commits++;
    end
    recover   = (bi >= 0) && br_bad;
    did_alloc  = alloc && !recover && !exp_flush && size0 < ROB_DEPTH;
    did_alloc2 = did_alloc && alloc2 && size0 + 1 < ROB_DEPTH;
    if (exp_flush) begin
      tail_slot = q_slot[0];
      q_tag.delete();  q_slot.delete();  q_kind.delete();  q_done.delete();  q_viol.delete();
    end else if (recover) begin
      bi = find(br_tag);                              // positions shifted if the head committed
      while (q_tag.size() > bi + 1) begin
        void'(q_tag.pop_back());
        void'(q_slot.pop_back());
        void'(q_kind.pop_back());
        void'(q_done.pop_back());
        void'(q_viol.pop_back());
      end
      tail_slot = (q_slot[bi] + 1) % ROB_DEPTH;
    end else if (did_alloc) begin
      m_alloc(next_tag, kind);
      if (did_alloc2) m_alloc(next_tag + 1, kind2);
    end
    last_tag   = did_alloc ? next_tag : -1;
    last_tag2  = did_alloc2 ? next_tag + 1 : -1;
    last_n     = n;
    last_flush = exp_flush;
    next_tag  += alloc2 ? 2 : 1;
  endtask

  function automatic uop_t mk_uop(int tag, int kind);
    uop_t u       = '0;
    u.d.pc        = word_t'(tag * 4);
    u.d.is_store  = (kind == K_STORE);
    u.d.is_load   = (kind == K_LOAD);
    u.d.is_branch = (kind == K_BR);
    u.d.is_jal    = (kind == K_JAL);
    u.d.is_jalr   = (kind == K_JALR);
    u.prd         = preg_t'(tag);
    return u;
  endfunction

  function automatic void m_alloc(int tag, int kind);
    q_tag.push_back(tag);
    q_slot.push_back(tail_slot);
    q_kind.push_back(kind);
    q_done.push_back(1'b0);
    q_viol.push_back(1'b0);
    tail_slot = (tail_slot + 1) % ROB_DEPTH;
  endfunction

  task automatic do_reset();
    rst = 1'b1;
    alloc_valid = '0;  cdb = '0;  br = '0;  store_commit_ready = 1'b1;  load_violation = '0;
    @(negedge clk);
    @(negedge clk);
    rst = 1'b0;
    q_tag.delete();  q_slot.delete();  q_kind.delete();  q_done.delete();  q_viol.delete();
    tail_slot = 0;
  endtask

  // Allocate two entries of these kinds, complete both, then let them commit:
  // returns how many cycles the commits took
  task automatic pair_case(int k0, int k1, output int cycles);
    int a, b;
    step(1, k0);  a = last_tag;
    step(1, k1);  b = last_tag;
    step(0, K_ALU, b);                                // younger first, so both are done together
    step(0, K_ALU, a);
    cycles = 0;
    while (q_tag.size() > 0 && cycles < 20) begin step(0); cycles++; end
    checks++;
    if (q_tag.size() != 0) fail("pair case: did not drain");
  endtask

  int t [64];
  int n_recover, n_wrapped, n_commit_start, cands [$], loads [$];
  int pick, cyc_n;
  int split_kinds [6][2] = '{'{K_STORE, K_STORE}, '{K_STORE, K_LOAD}, '{K_BR, K_BR},
                             '{K_BR, K_JALR}, '{K_JALR, K_BR}, '{K_JALR, K_JALR}};
  int pair_kinds  [7][2] = '{'{K_ALU, K_ALU}, '{K_LOAD, K_STORE}, '{K_LOAD, K_LOAD},
                             '{K_JAL, K_JAL}, '{K_BR, K_JAL}, '{K_STORE, K_ALU}, '{K_STORE, K_BR}};

  initial begin
    finished = 0;  errors = 0;  checks = 0;
    alloc_uop = '0;
    next_tag  = 0;
    commits   = 0;
    do_reset();

    // ---- 1. After reset -----------------------------------------------------
    step(0);
    checks++;
    if (commit_valid != '0) fail("commit after reset");

    // ---- 2. Fill all 32 ---------------------------------------------------------
    for (int i = 0; i < ROB_DEPTH; i++) begin step(1); t[i] = last_tag; end
    step(1);                                            // full: refused
    checks++;
    if (last_tag != -1) fail("33rd allocation was accepted");

    // ---- 3. Out-of-order completion, in-order commit -------------------------------
    step(0, K_ALU, t[5]);
    step(0, K_ALU, t[2]);
    step(0, K_ALU, t[0]);                               // head done
    step(0);                                            // t[0] commits here
    step(0);                                            // t[1] not done: nothing
    step(0, K_ALU, t[1]);
    step(0);  step(0);  step(0);                        // t[1], t[2] commit, then stop at t[3]
    checks++;
    if (q_tag[0] != t[3]) fail("in-order commit: should be waiting at entry 3");
    for (int i = 3; i < ROB_DEPTH; i++) if (i != 5) step(0, K_ALU, t[i]);
    repeat (35) step(0);                                // drain
    checks++;
    if (q_tag.size() != 0) fail("did not drain");

    // ---- 4. A store at the head waits --------------------------------------------------
    step(1, K_STORE);  t[0] = last_tag;
    step(1);           t[1] = last_tag;
    step(0, K_ALU, t[0], 0);
    step(0, K_ALU, t[1], 0);
    repeat (3) step(0, K_ALU, -1, 0);                   // store queue busy: no commit
    checks++;
    if (q_tag.size() != 2) fail("store committed without store_commit_ready");
    step(0, K_ALU, -1, 1);                              // now it goes
    step(0);
    checks++;
    if (q_tag.size() != 0) fail("store and the entry after it should have committed");

    // ---- 5. Misprediction -----------------------------------------------------------------
    for (int i = 0; i < 6; i++) begin step(1); t[i] = last_tag; end
    step(0, K_ALU, -1, 1, t[2], 0);                     // correct prediction: nothing changes
    checks++;
    if (q_tag.size() != 6) fail("a correct branch removed entries");
    step(0, K_ALU, -1, 1, t[2], 1);                     // mispredicted: t[3..5] gone
    checks++;
    if (q_tag.size() != 3) fail("mispredict should leave 3 entries");
    step(1);  t[3] = last_tag;                          // reuses the slot after the branch
    step(1, K_ALU, -1, 1, t[1], 1);                     // recover and allocate together: recover wins
    checks++;
    if (last_tag != -1 || q_tag.size() != 2) fail("recovery should win over allocate");
    for (int i = 0; i < 2; i++) step(0, K_ALU, q_tag[0]);
    repeat (4) step(0);

    // Branch slot wrapped below the head's
    do_reset();
    for (int i = 0; i < 30; i++) begin step(1); t[i] = last_tag; end
    for (int i = 0; i < 28; i++) step(0, K_ALU, t[i]);
    repeat (3) step(0);                                 // head moves to slot 28
    for (int i = 30; i < 36; i++) begin step(1); t[i] = last_tag; end   // slots 30, 31, 0..3
    step(0, K_ALU, -1, 1, t[33], 1);                    // branch in slot 1, head in slot 28
    checks++;
    if (tail_slot != 2) fail("testbench bug: model tail should be slot 2");
    step(1);                                            // checks the ROB's tail_idx is 2 before this edge
    checks++;
    if (q_slot[q_slot.size() - 1] != 2) fail("wrapped branch: next allocation should get slot 2");
    while (q_tag.size() > 0) step(0, K_ALU, q_done[0] ? -1 : q_tag[0]);

    // ---- 6. Group rules ---------------------------------------------------------------------
    // Cycles to commit two done entries: 1 if they go together, 2 if a rule splits them
    for (int c = 0; c < 6; c++) begin
      pair_case(split_kinds[c][0], split_kinds[c][1], cyc_n);
      checks++;
      if (cyc_n != 2) fail($sformatf("kinds %0d then %0d: committed in %0d cycles, expected 2",
                                     split_kinds[c][0], split_kinds[c][1], cyc_n));
    end
    for (int c = 0; c < 7; c++) begin
      pair_case(pair_kinds[c][0], pair_kinds[c][1], cyc_n);
      checks++;
      if (cyc_n != (WIDTH > 1 ? 1 : 2))
        fail($sformatf("kinds %0d then %0d: committed in %0d cycles, expected %0d",
                       pair_kinds[c][0], pair_kinds[c][1], cyc_n, WIDTH > 1 ? 1 : 2));
    end

    // ---- 7. Violated load --------------------------------------------------------------------
    // At the head: flush, nothing commits, the allocation in that cycle is refused
    step(1, K_LOAD);  t[0] = last_tag;
    step(1);          t[1] = last_tag;
    step(0, K_ALU, t[1]);
    step(0, K_ALU, t[0], 1, -1, 1, t[0]);               // done, and violated
    step(1);                                            // the model expects flush here
    checks++;
    if (!last_flush || last_n != 0 || last_tag != -1 || q_tag.size() != 0)
      fail("violated load at the head: should flush, commit nothing, refuse the allocation");
    step(1);  t[0] = last_tag;                          // the ROB works on after a flush
    step(0, K_ALU, t[0]);
    step(0);
    checks++;
    if (q_tag.size() != 0) fail("after a flush: next entry did not commit");

    // Behind the head (WIDTH > 1): the group stops at the load, which flushes next cycle
    step(1);          t[0] = last_tag;
    step(1, K_LOAD);  t[1] = last_tag;
    step(1, K_LOAD);  t[2] = last_tag;
    step(0, K_ALU, t[2], 1, -1, 1, t[2]);               // t[2], the second load, is violated
    step(0, K_ALU, t[1]);
    step(0, K_ALU, t[0]);
    while (q_tag.size() > 0 && !last_flush) step(0);
    checks++;
    if (!last_flush || last_n != 0) fail("violated second load: should end in a flush");

    // ---- 8. Random ------------------------------------------------------------------------
    do_reset();
    n_commit_start = commits;
    for (int cyc = 0; cyc < 20000 && errors < 10; cyc++) begin
      bit a, a2, sr, bad;
      int kind, kind2, ctag, ctag2, btag, vtag, r;
      a    = ($urandom_range(0, 3) != 0);
      a2   = WIDTH > 1 && a && $urandom_range(0, 1) == 1;
      r    = $urandom_range(0, 15);
      kind = r < 7 ? K_ALU : r < 9 ? K_STORE : r < 12 ? K_LOAD : r < 14 ? K_BR : r < 15 ? K_JAL : K_JALR;
      r    = $urandom_range(0, 15);
      kind2 = r < 7 ? K_ALU : r < 9 ? K_STORE : r < 12 ? K_LOAD : r < 14 ? K_BR : r < 15 ? K_JAL : K_JALR;
      sr   = ($urandom_range(0, 7) != 0);
      ctag = -1;  ctag2 = -1;  btag = -1;  vtag = -1;  bad = 0;

      // One completion per cycle (one CDB); often the oldest, so groups form
      cands.delete();                                   // entries not done yet
      for (int i = 0; i < q_tag.size(); i++) if (!q_done[i]) cands.push_back(q_tag[i]);
      if (cands.size() > 0 && $urandom_range(0, 4) != 0)
        ctag = ($urandom_range(0, 1) == 0) ? cands[0] : cands[$urandom_range(0, cands.size() - 1)];
      // A second completion on bus 1
      if (WIDTH > 1 && cands.size() > 1 && $urandom_range(0, 2) != 0) begin
        pick = $urandom_range(0, cands.size() - 1);
        if (cands[pick] != ctag) ctag2 = cands[pick];
      end

      // A branch resolves before it is done, so pick a not-done entry other
      // than the one completing this cycle.
      if (cands.size() > 1 && $urandom_range(0, 11) == 0) begin
        pick = $urandom_range(0, cands.size() - 1);
        if (cands[pick] != ctag && cands[pick] != ctag2) begin
          btag = cands[pick];
          bad  = ($urandom_range(0, 1) == 1);
          if (bad) begin
            n_recover++;
            if (q_slot[find(btag)] < head_slot()) n_wrapped++;
          end
        end
      end

      // Now and then the LSQ marks a load violated
      loads.delete();
      for (int i = 0; i < q_tag.size(); i++) if (q_kind[i] == K_LOAD && !q_viol[i]) loads.push_back(q_tag[i]);
      if (loads.size() > 0 && $urandom_range(0, 39) == 0)
        vtag = loads[$urandom_range(0, loads.size() - 1)];

      step(a, kind, ctag, sr, btag, bad, vtag, ctag2, a2, kind2);
      n_alloc2 += int'(last_tag2 >= 0);
    end
    repeat (80) begin                                   // finish everything left
      cands.delete();
      for (int i = 0; i < q_tag.size(); i++) if (!q_done[i]) cands.push_back(q_tag[i]);
      step(0, K_ALU, cands.size() > 0 ? cands[0] : -1, 1);
    end
    checks++;
    if (q_tag.size() != 0) fail("random: did not drain at the end");

    $display("WIDTH=%0d random: %0d commits, %0d mispredicts (%0d with the branch slot below the head's), %0d flushes",
             WIDTH, commits - n_commit_start, n_recover, n_wrapped, n_flush);
    $display("WIDTH=%0d overall: %0d cycles with every slot committing, %0d group-rule stops, %0d stops at a violated load behind the head, %0d completions on bus 1, %0d double allocations",
             WIDTH, n_full_groups, n_group_stop, n_viol_stop, n_cdb2, n_alloc2);
    if (WIDTH > 1) begin
      checks++;
      if (n_full_groups < 1000 || n_group_stop < 100 || n_viol_stop < 5 || n_cdb2 < 1000 || n_alloc2 < 1000)
        fail("random: too few full groups, group-rule stops, violated loads behind the head, or double allocations");
    end

    // ---- 9. Two allocations in one cycle ----------------------------------------------
    if (WIDTH > 1) begin
      int s0;
      do_reset();
      for (int i = 0; i < 3; i++) step(1);              // tail at 3
      s0 = tail_slot;
      step(1, K_ALU, -1, 1, -1, 1, -1, -1, 1, K_LOAD);   // both go in (step checks tail_idx after)
      checks++;
      if (last_tag < 0 || last_tag2 < 0 || q_slot[q_slot.size() - 2] != s0 || q_slot[q_slot.size() - 1] != s0 + 1)
        fail("two allocations: should take two consecutive slots");
      while (q_tag.size() < ROB_DEPTH - 1) step(1);
      step(1, K_ALU, -1, 1, -1, 1, -1, -1, 1, K_ALU);   // one entry free: slot 0 only
      checks++;
      if (last_tag < 0 || last_tag2 >= 0) fail("one entry free: only slot 0 should go in");
      step(0);                                          // tail_idx checked against the model
    end
    finished = 1;
  end

endmodule
/* verilator lint_on DECLFILENAME */

module rob_tb;
  logic clk;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  bit done1, done2;
  int err1, err2, chk1, chk2;

  rob_tester #(.WIDTH(1)) w1 (.clk(clk), .finished(done1), .errors(err1), .checks(chk1));
  rob_tester #(.WIDTH(2)) w2 (.clk(clk), .finished(done2), .errors(err2), .checks(chk2));

  initial begin
    wait (done1 && done2);
    if (err1 + err2 == 0) begin
      $display("PASS (%0d checks)", chk1 + chk2);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", err1 + err2, chk1 + chk2);
    end
  end

endmodule
