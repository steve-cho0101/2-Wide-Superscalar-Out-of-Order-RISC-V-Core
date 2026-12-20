// rob_tb.sv
// Unit test for the reorder buffer. Run with: make unit UNIT=rob
//
// Every cycle goes through step(), which drives the inputs and checks
// alloc_ready, tail_idx, head_idx, commit_valid and commit_uop against a model:
// a queue of entries, each remembering its tag (carried in pc), its ROB slot,
// whether it is a store, and whether it is done. An entry resolved as a branch
// must commit with the outcome it was resolved with (commit_br_*).
//
//   1. After reset: empty, nothing commits, the first slot is 0
//   2. Fill all 32 entries; the 33rd allocation is refused
//   3. Completion out of order, commit strictly in order
//   4. A store at the head waits for store_commit_ready
//   5. Misprediction: the tail moves to just after the branch, including a
//      branch whose slot has wrapped below the head's; a correct branch changes nothing
//   6. 5000 random cycles
//
// Inputs change on the falling edge. commit_valid depends on
// store_commit_ready in the same cycle, so outputs are checked after driving.

module rob_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic        alloc_valid, alloc_ready, commit_valid, store_commit_ready;
  uop_t        alloc_uop, commit_uop;
  logic        commit_br_taken, commit_br_mispredict;
  word_t       commit_br_target;
  rob_idx_t    tail_idx, head_idx;
  cdb_t        cdb;
  br_resolve_t br;

  rob dut (
    .clk                (clk),
    .rst                (rst),
    .alloc_valid        (alloc_valid),
    .alloc_ready        (alloc_ready),
    .alloc_uop          (alloc_uop),
    .tail_idx           (tail_idx),
    .head_idx           (head_idx),
    .cdb                (cdb),
    .br                 (br),
    .commit_valid       (commit_valid),
    .commit_uop         (commit_uop),
    .commit_br_taken    (commit_br_taken),
    .commit_br_target   (commit_br_target),
    .commit_br_mispredict (commit_br_mispredict),
    .store_commit_ready (store_commit_ready),
    .flush              (1'b0)
  );

  int errors = 0;
  int checks = 0;

  task automatic fail(string msg);
    $display("FAIL %s", msg);
    errors++;
  endtask

  // ---- Model ----------------------------------------------------------------
  int q_tag [$];                  // entries, oldest first
  int q_slot [$];
  bit q_store [$];
  bit q_done [$];
  int tail_slot;                  // slot the next allocation gets
  int next_tag;
  int commits;
  bit    br_res   [int];          // by tag: resolved as a branch, with this outcome
  bit    br_tk    [int];
  word_t br_tg    [int];
  bit    br_mp    [int];

  function automatic int find(int tag);
    for (int i = 0; i < q_tag.size(); i++) if (q_tag[i] == tag) return i;
    return -1;
  endfunction

  function automatic int head_slot();
    return q_tag.size() > 0 ? q_slot[0] : tail_slot;
  endfunction

  // ---- One cycle ----------------------------------------------------------------
  // alloc:     allocate a new entry (a store if is_store); its tag is next_tag
  // cdb_tag:   complete this entry (-1: no CDB packet)
  // st_ready:  store_commit_ready
  // br_tag:    resolve this entry as a branch (-1: none); br_bad = mispredicted
  int last_tag;                   // tag given to the last allocation

  task automatic step(bit alloc, bit is_store = 0, int cdb_tag = -1,
                      bit st_ready = 1, int br_tag = -1, bit br_bad = 1);
    bit exp_commit, did_alloc, recover;
    int ci, bi;

    @(negedge clk);
    alloc_valid        = alloc;
    alloc_uop          = '0;
    alloc_uop.d.pc     = word_t'(next_tag * 4);
    alloc_uop.d.is_store = is_store;
    alloc_uop.prd      = preg_t'(next_tag);
    store_commit_ready = st_ready;

    cdb = '0;
    ci  = (cdb_tag >= 0) ? find(cdb_tag) : -1;
    if (cdb_tag >= 0 && ci < 0) fail($sformatf("testbench bug: tag %0d not in the ROB", cdb_tag));
    if (ci >= 0) begin
      cdb.valid     = 1'b1;
      cdb.rob_idx   = rob_idx_t'(q_slot[ci]);
      cdb.writes_rd = 1'($urandom_range(0, 1));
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

    // Outputs for the state before this cycle's edge
    checks++;
    if (alloc_ready !== (q_tag.size() < ROB_DEPTH))
      fail($sformatf("alloc_ready=%0d with %0d entries", alloc_ready, q_tag.size()));
    if (tail_idx !== rob_idx_t'(tail_slot))
      fail($sformatf("tail_idx=%0d, expected %0d", tail_idx, tail_slot));
    if (head_idx !== rob_idx_t'(head_slot()))
      fail($sformatf("head_idx=%0d, expected %0d", head_idx, head_slot()));
    exp_commit = q_tag.size() > 0 && q_done[0] && (!q_store[0] || st_ready);
    if (commit_valid !== exp_commit)
      fail($sformatf("commit_valid=%0d, expected %0d (head tag %0d)", commit_valid, exp_commit,
                     q_tag.size() > 0 ? q_tag[0] : -1));
    else if (exp_commit && commit_uop.d.pc !== word_t'(q_tag[0] * 4))
      fail($sformatf("committed tag %0d, expected tag %0d", commit_uop.d.pc / 4, q_tag[0]));
    else if (exp_commit && br_res.exists(q_tag[0])) begin
      checks++;
      if (commit_br_taken !== br_tk[q_tag[0]] || commit_br_target !== br_tg[q_tag[0]] ||
          commit_br_mispredict !== br_mp[q_tag[0]])
        fail($sformatf("tag %0d committed with branch outcome %0d/%08x/%0d, expected %0d/%08x/%0d",
                       q_tag[0], commit_br_taken, commit_br_target, commit_br_mispredict,
                       br_tk[q_tag[0]], br_tg[q_tag[0]], br_mp[q_tag[0]]));
    end

    // What the next rising edge does
    if (ci >= 0) q_done[ci] = 1'b1;
    if (bi >= 0) begin
      br_res[br_tag] = 1'b1;
      br_tk[br_tag]  = br.taken;
      br_tg[br_tag]  = br.target;
      br_mp[br_tag]  = br.mispredict;
    end
    if (exp_commit) begin
      void'(q_tag.pop_front());
      void'(q_slot.pop_front());
      void'(q_store.pop_front());
      void'(q_done.pop_front());
      commits++;
    end
    recover   = (bi >= 0) && br_bad;
    did_alloc = alloc && !recover && q_tag.size() + (exp_commit ? 1 : 0) < ROB_DEPTH;
    if (recover) begin
      bi = find(br_tag);                              // positions shifted if the head committed
      while (q_tag.size() > bi + 1) begin
        void'(q_tag.pop_back());
        void'(q_slot.pop_back());
        void'(q_store.pop_back());
        void'(q_done.pop_back());
      end
      tail_slot = (q_slot[bi] + 1) % ROB_DEPTH;
    end else if (did_alloc) begin
      q_tag.push_back(next_tag);
      q_slot.push_back(tail_slot);
      q_store.push_back(is_store);
      q_done.push_back(1'b0);
      tail_slot = (tail_slot + 1) % ROB_DEPTH;
    end
    last_tag = did_alloc ? next_tag : -1;
    next_tag++;
  endtask

  task automatic do_reset();
    rst = 1'b1;
    alloc_valid = 1'b0;  cdb = '0;  br = '0;  store_commit_ready = 1'b1;
    @(negedge clk);
    @(negedge clk);
    rst = 1'b0;
    q_tag.delete();  q_slot.delete();  q_store.delete();  q_done.delete();
    tail_slot = 0;
  endtask

  int t [64];
  int n_recover, n_wrapped, n_commit_start, cands [$];
  int pick, br_t;

  initial begin
    alloc_uop = '0;
    next_tag  = 0;
    commits   = 0;
    do_reset();

    // ---- 1. After reset -----------------------------------------------------
    step(0);
    checks++;
    if (commit_valid) fail("commit after reset");

    // ---- 2. Fill all 32 ---------------------------------------------------------
    for (int i = 0; i < ROB_DEPTH; i++) begin step(1); t[i] = last_tag; end
    step(1);                                            // full: refused
    checks++;
    if (last_tag != -1) fail("33rd allocation was accepted");

    // ---- 3. Out-of-order completion, in-order commit -------------------------------
    step(0, 0, t[5]);
    step(0, 0, t[2]);
    step(0, 0, t[0]);                                   // head done
    step(0);                                            // t[0] commits here
    step(0);                                            // t[1] not done: nothing
    step(0, 0, t[1]);
    step(0);  step(0);  step(0);                        // t[1], t[2] commit, then stop at t[3]
    checks++;
    if (q_tag[0] != t[3]) fail("in-order commit: should be waiting at entry 3");
    for (int i = 3; i < ROB_DEPTH; i++) if (i != 5) step(0, 0, t[i]);
    repeat (35) step(0);                                // drain
    checks++;
    if (q_tag.size() != 0) fail("did not drain");

    // ---- 4. A store at the head waits --------------------------------------------------
    step(1, 1);  t[0] = last_tag;                       // store
    step(1);     t[1] = last_tag;
    step(0, 0, t[0], 0);
    step(0, 0, t[1], 0);
    repeat (3) step(0, 0, -1, 0);                       // store queue busy: no commit
    checks++;
    if (q_tag.size() != 2) fail("store committed without store_commit_ready");
    step(0, 0, -1, 1);                                  // now it goes
    step(0);
    checks++;
    if (q_tag.size() != 0) fail("store and the entry after it should have committed");

    // ---- 5. Misprediction -----------------------------------------------------------------
    for (int i = 0; i < 6; i++) begin step(1); t[i] = last_tag; end
    step(0, 0, -1, 1, t[2], 0);                         // correct prediction: nothing changes
    checks++;
    if (q_tag.size() != 6) fail("a correct branch removed entries");
    step(0, 0, -1, 1, t[2], 1);                         // mispredicted: t[3..5] gone
    checks++;
    if (q_tag.size() != 3) fail("mispredict should leave 3 entries");
    step(1);  t[3] = last_tag;                          // reuses the slot after the branch
    step(1, 0, -1, 1, t[1], 1);                         // recover and allocate together: recover wins
    checks++;
    if (last_tag != -1 || q_tag.size() != 2) fail("recovery should win over allocate");
    for (int i = 0; i < 2; i++) step(0, 0, q_tag[0]);
    repeat (4) step(0);

    // Branch slot wrapped below the head's
    do_reset();
    for (int i = 0; i < 30; i++) begin step(1); t[i] = last_tag; end
    for (int i = 0; i < 28; i++) step(0, 0, t[i]);
    repeat (3) step(0);                                 // head moves to slot 28
    for (int i = 30; i < 36; i++) begin step(1); t[i] = last_tag; end   // slots 30, 31, 0..3
    step(0, 0, -1, 1, t[33], 1);                        // branch in slot 1, head in slot 28
    checks++;
    if (tail_slot != 2) fail("testbench bug: model tail should be slot 2");
    step(1);                                            // checks the ROB's tail_idx is 2 before this edge
    checks++;
    if (q_slot[q_slot.size() - 1] != 2) fail("wrapped branch: next allocation should get slot 2");

    // ---- 6. Random ------------------------------------------------------------------------
    do_reset();
    n_commit_start = commits;
    for (int cyc = 0; cyc < 5000 && errors < 10; cyc++) begin
      bit a, st, sr, bad;
      int ctag, btag;
      a  = ($urandom_range(0, 2) != 0);
      st = ($urandom_range(0, 3) == 0);
      sr = ($urandom_range(0, 3) != 0);
      ctag = -1;  btag = -1;  bad = 0;

      cands.delete();                                   // entries not done yet
      for (int i = 0; i < q_tag.size(); i++) if (!q_done[i]) cands.push_back(q_tag[i]);
      if (cands.size() > 0 && $urandom_range(0, 3) != 0)
        ctag = cands[$urandom_range(0, cands.size() - 1)];

      // A branch resolves before it is done, so pick a not-done entry other
      // than the one completing this cycle.
      if (cands.size() > 1 && $urandom_range(0, 9) == 0) begin
        pick = $urandom_range(0, cands.size() - 1);
        if (cands[pick] != ctag) begin
          btag = cands[pick];
          bad  = ($urandom_range(0, 1) == 1);
          if (bad) begin
            n_recover++;
            if (q_slot[find(btag)] < head_slot()) n_wrapped++;
          end
        end
      end

      step(a, st, ctag, sr, btag, bad);
    end
    repeat (40) begin                                   // finish everything left
      cands.delete();
      for (int i = 0; i < q_tag.size(); i++) if (!q_done[i]) cands.push_back(q_tag[i]);
      step(0, 0, cands.size() > 0 ? cands[0] : -1, 1);
    end
    checks++;
    if (q_tag.size() != 0) fail("random: did not drain at the end");

    if (errors == 0) begin
      $display("random: %0d commits, %0d mispredicts (%0d with the branch slot below the head's)",
               commits - n_commit_start, n_recover, n_wrapped);
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
