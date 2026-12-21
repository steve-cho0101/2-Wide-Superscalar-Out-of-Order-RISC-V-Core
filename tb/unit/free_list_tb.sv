// free_list_tb.sv
// Unit test for the free list. Run with: make unit UNIT=free_list
//
// free_list_tester runs every test below on a free list that takes a given
// number of allocations and frees per cycle; free_list_tb runs it at WIDTH 1
// and 2. Every cycle goes through step(), which drives the inputs, updates a
// model of the free list, and checks every can_alloc / alloc_preg slot
// against it. The model is a
// plain queue plus a log of allocations, not a circular buffer, so it does not
// share the DUT's pointer arithmetic. It also flags any register handed out
// while still in use.
//
//   1. After reset: p32..p63 in order, then empty
//   2. Freed registers come back in the order they were freed
//   3. Allocate and free in the same cycle (with entries, and when empty)
//   4. Checkpoint restore returns the wrong-path registers, in order
//   5. A jalr that saves and allocates in one cycle keeps its own register
//   6. Nested checkpoints; restore wins over an allocate; restore with a free
//   7. 5000 random cycles of allocates (up to WIDTH), frees, saves, releases
//      and restores
//   8. WIDTH > 1: two frees in one cycle come back in slot order; slot 1 alone;
//      two allocations in one cycle, and two asked with only one free
//   9. From reset, 5000 random cycles as the core drives it: each commit
//      frees a register and pops the commit head (up to WIDTH a cycle), plus
//      allocates, saves, restores and flushes. A flush returns every
//      allocation not yet committed, oldest first.
//
// Frees follow the rule the real core obeys: only instructions older than
// every unresolved branch commit, so only registers allocated before the
// oldest live checkpoint (or at reset) are freed, and never more of them than
// were allocated before that checkpoint. Sections 1-8 free without popping
// the commit head (as no real commit would), so they never flush; section 9
// starts from reset and always pairs them.

/* verilator lint_off DECLFILENAME */   // two modules in this file: the tester and the top
module free_list_tester
  import core_pkg::*;
#(
  parameter int WIDTH = 1
)(
  input  logic clk,
  output bit   finished,
  output int   errors,
  output int   checks
);

  logic              rst;
  localparam int AN_W = $clog2(WIDTH + 1);
  logic              ckpt_save, ckpt_restore, flush;
  logic  [AN_W-1:0]  alloc_n;
  logic  [WIDTH-1:0] can_alloc;
  logic  [WIDTH-1:0] free_valid, commit_pop;
  preg_t [WIDTH-1:0] alloc_preg;
  preg_t [WIDTH-1:0] free_preg;
  ckpt_id_t          ckpt_save_id, ckpt_restore_id;

  free_list #(.WIDTH(WIDTH)) dut (
    .clk             (clk),
    .rst             (rst),
    .alloc_n         (alloc_n),
    .alloc_preg      (alloc_preg),
    .can_alloc       (can_alloc),
    .free_valid      (free_valid),
    .free_preg       (free_preg),
    .commit_pop      (commit_pop),
    .flush           (flush),
    .ckpt_save       (ckpt_save),
    .ckpt_save_id    (ckpt_save_id),
    .ckpt_restore    (ckpt_restore),
    .ckpt_restore_id (ckpt_restore_id)
  );

  task automatic fail(string msg);
    $display("FAIL [WIDTH=%0d] %s", WIDTH, msg);
    errors++;
  endtask

  // ---- Model ----------------------------------------------------------------
  int q [$];                      // free registers, next to hand out first
  int alloc_log [$];              // allocations still standing, oldest first
  int frees;                      // registers freed since reset
  bit in_use [NUM_PREGS];
  int reg_seq [NUM_PREGS];        // position in alloc_log when allocated (-1: at reset)
  bit live [NUM_CKPTS];           // checkpoint slot holds an unresolved branch
  int ck_seq [NUM_CKPTS];         // alloc_log size when it was saved
  int ck_order [NUM_CKPTS];       // save order, to find younger checkpoints
  int save_count;
  int n_cmt;                      // allocations committed (a prefix of alloc_log), section 9

  function automatic void model_reset();
    q.delete();
    alloc_log.delete();
    frees      = 0;
    save_count = 0;
    n_cmt      = 0;
    for (int p = 0; p < NUM_PREGS; p++) begin
      in_use[p]  = (p < NUM_AREGS);
      reg_seq[p] = -1;
      if (p >= NUM_AREGS) q.push_back(p);
    end
    for (int k = 0; k < NUM_CKPTS; k++) live[k] = 1'b0;
  endfunction

  // Allocations older than the oldest unresolved branch
  function automatic int oldest_live_seq();
    int s = alloc_log.size();
    for (int k = 0; k < NUM_CKPTS; k++)
      if (live[k] && ck_seq[k] < s) s = ck_seq[k];
    return s;
  endfunction

  // A register a committing instruction could free right now
  function automatic bit can_free(int p);
    return p != 0 && in_use[p] && reg_seq[p] < oldest_live_seq()
           && frees < oldest_live_seq();
  endfunction

  // Section 9: a register a committing instruction may free (its prd_old):
  // in use, and mapped by a committed instruction or at reset
  function automatic bit can_free_cmt(int p);
    return p != 0 && in_use[p] && reg_seq[p] < n_cmt;
  endfunction

  // ---- One cycle --------------------------------------------------------------
  int got_preg;                   // alloc_preg[0] seen in the last step()
  int got [$];                    // every register the last step() allocated
  bit had_free;
  bit got_valid;                  // the last step() actually allocated

  // a: allocations asked for (0..WIDTH).
  // f / fr: slot 0 frees fr; fr2 >= 0: slot 1 frees fr2 (WIDTH > 1).
  // commit: every slot that frees also pops the commit head (section 9).
  // fl: flush.
  task automatic step(int a, bit f = 0, int fr = 0,
                      bit s = 0, int sid = 0, bit r = 0, int rid = 0,
                      int fr2 = -1, bit commit = 0, bit fl = 0);
    int frs [$];
    @(negedge clk);

    // Outputs show the state before this cycle's edge
    for (int j = 0; j < WIDTH; j++) begin
      checks++;
      if (can_alloc[j] !== (q.size() > j))
        fail($sformatf("can_alloc[%0d]=%0d, model has %0d free", j, can_alloc[j], q.size()));
      else if (q.size() > j && alloc_preg[j] !== preg_t'(q[j]))
        fail($sformatf("alloc_preg[%0d]=p%0d, expected p%0d", j, alloc_preg[j], q[j]));
    end
    got_preg = int'(alloc_preg[0]);

    if (fr2 >= 0 && WIDTH < 2) fail("testbench bug: a second free at WIDTH 1");
    if (a > WIDTH) fail("testbench bug: more allocations than WIDTH");
    alloc_n         = AN_W'(a);
    free_valid      = '0;
    free_preg       = '0;
    if (f) begin free_valid[0] = 1'b1; free_preg[0] = preg_t'(fr); frs.push_back(fr); end
    if (fr2 >= 0) begin free_valid[1 % WIDTH] = 1'b1; free_preg[1 % WIDTH] = preg_t'(fr2); frs.push_back(fr2); end
    commit_pop      = commit ? free_valid : '0;
    flush           = fl;
    ckpt_save       = s;
    ckpt_save_id    = ckpt_id_t'(sid);
    ckpt_restore    = r;
    ckpt_restore_id = ckpt_id_t'(rid);

    // What the next rising edge does. An allocate sees the list as it was
    // before this edge: a register freed in the same cycle is not yet available.
    had_free = (q.size() > 0);
    got.delete();
    foreach (frs[i]) begin
      if (commit ? !can_free_cmt(frs[i]) : !can_free(frs[i]))
        fail($sformatf("testbench bug: p%0d cannot be freed now", frs[i]));
      in_use[frs[i]] = 1'b0;
      frees++;
      q.push_back(frs[i]);
    end
    if (commit) n_cmt += frs.size();
    got_valid = (a > 0) && had_free && !r && !fl;
    if (fl) begin                                   // flush wins over everything
      if (commit && frs.size() > 0) fail("testbench bug: a commit in a flush cycle");
      for (int i = alloc_log.size() - 1; i >= n_cmt; i--) begin
        in_use[alloc_log[i]] = 1'b0;
        q.push_front(alloc_log[i]);
      end
      while (alloc_log.size() > n_cmt) void'(alloc_log.pop_back());
      for (int k = 0; k < NUM_CKPTS; k++) live[k] = 1'b0;
    end else if (r) begin                           // restore wins over an allocate
      for (int i = alloc_log.size() - 1; i >= ck_seq[rid]; i--) begin
        in_use[alloc_log[i]] = 1'b0;
        q.push_front(alloc_log[i]);
      end
      while (alloc_log.size() > ck_seq[rid]) void'(alloc_log.pop_back());
      for (int k = 0; k < NUM_CKPTS; k++)            // it and every younger one are gone
        if (k != rid && live[k] && ck_order[k] > ck_order[rid]) live[k] = 1'b0;
      live[rid] = 1'b0;
    end else begin
      // Only what was free before this edge: the frees above went to the back
      int n = (a < q.size() - frs.size()) ? a : q.size() - frs.size();
      for (int i = 0; i < n; i++) begin
        int p = q.pop_front();
        if (in_use[p]) fail($sformatf("p%0d handed out while still in use", p));
        in_use[p]  = 1'b1;
        reg_seq[p] = alloc_log.size();
        alloc_log.push_back(p);
        got.push_back(p);
      end
    end
    if (s && !fl) begin                             // after this cycle's allocation
      live[sid]     = 1'b1;
      ck_seq[sid]   = alloc_log.size();
      ck_order[sid] = save_count++;
    end
  endtask

  task automatic expect_got(int expected, string what);
    checks++;
    if (!got_valid) fail($sformatf("%s: nothing was allocated (testbench ran the list empty)", what));
    else if (got_preg != expected) fail($sformatf("%s: got p%0d, expected p%0d", what, got_preg, expected));
  endtask

  int n_alloc, n_free, n_save, n_restore, n_empty;   // random section: what it exercised
  int n_flush, n_pairs;
  int jalr_reg;
  int wrong [4];
  int r_fr, r_k;
  int cands [$];

  task automatic do_reset();
    rst = 1'b1;
    {ckpt_save, ckpt_restore, flush} = '0;
    alloc_n = '0;
    free_valid = '0;  commit_pop = '0;
    free_preg = '0;  ckpt_save_id = '0;  ckpt_restore_id = '0;
    model_reset();
    repeat (2) @(negedge clk);
    rst = 1'b0;
  endtask

  initial begin
    finished = 0;  errors = 0;  checks = 0;
    do_reset();

    // ---- 1. After reset ---------------------------------------------------------
    for (int i = 0; i < NUM_PREGS - NUM_AREGS; i++) begin
      step(1);
      expect_got(NUM_AREGS + i, "after reset");
    end
    step(0);
    checks++;
    if (can_alloc[0]) fail("should be empty after handing out 32");
    step(1);                                        // allocate while empty: nothing happens

    // ---- 2. Free order ----------------------------------------------------------
    step(0, 1, 40);
    step(0, 1, 33);
    step(0, 1, 50);
    step(1);  expect_got(40, "free order 1");
    step(1);  expect_got(33, "free order 2");
    step(1);  expect_got(50, "free order 3");

    // ---- 3. Allocate and free in the same cycle -----------------------------------
    step(1, 1, 45);                                 // empty: the free lands, no allocate
    step(1);  expect_got(45, "free while empty");
    step(0, 1, 46);
    step(0, 1, 47);
    step(1, 1, 48);  expect_got(46, "alloc+free 1");
    step(1);         expect_got(47, "alloc+free 2");
    step(1);         expect_got(48, "alloc+free 3");
    for (int p = 1; p < 25; p++) step(0, 1, p);     // refill: enough for sections 4-6

    // ---- 4. Checkpoint restore -----------------------------------------------------
    step(0, 0, 0, 1, 0);                            // branch: save slot 0
    for (int i = 0; i < 3; i++) begin step(1); wrong[i] = got_preg; end
    step(0, 0, 0, 0, 0, 1, 0);                      // mispredict: restore slot 0
    for (int i = 0; i < 3; i++) begin step(1); expect_got(wrong[i], "restore returns wrong-path regs"); end

    // ---- 5. jalr: save and allocate together ------------------------------------------
    step(1, 0, 0, 1, 1);  jalr_reg = got_preg;      // jalr takes a register and a checkpoint
    step(1);              wrong[0] = got_preg;
    step(1);              wrong[1] = got_preg;
    step(0, 0, 0, 0, 0, 1, 1);
    step(1);
    checks++;
    if (got_preg == jalr_reg) fail("jalr's own register was handed out again");
    expect_got(wrong[0], "jalr restore");

    // ---- 6. Nested, restore vs allocate, restore with a free -------------------------
    step(0, 0, 0, 1, 2);                            // branch A
    step(1);  wrong[0] = got_preg;
    step(1);  wrong[1] = got_preg;
    step(0, 0, 0, 1, 3);                            // branch B, younger
    step(1);  wrong[2] = got_preg;
    step(1);  wrong[3] = got_preg;
    step(0, 0, 0, 0, 0, 1, 2);                      // A mispredicted: B goes too
    for (int i = 0; i < 4; i++) begin step(1); expect_got(wrong[i], "nested restore"); end

    step(0, 0, 0, 1, 0);
    step(1);  wrong[0] = got_preg;
    step(1, 0, 0, 0, 0, 1, 0);                      // allocate and restore together
    step(1);  expect_got(wrong[0], "restore wins over allocate");

    step(0, 0, 0, 1, 1);
    step(1);  wrong[0] = got_preg;
    cands.delete();
    for (int p = 1; p < NUM_PREGS; p++) if (can_free(p)) cands.push_back(p);
    r_fr = cands[0];
    step(0, 1, r_fr, 0, 0, 1, 1);                   // restore and free together
    step(1);  expect_got(wrong[0], "restore with free: restored reg first");

    // ---- 7. Random --------------------------------------------------------------------
    for (int cyc = 0; cyc < 5000 && errors < 10; cyc++) begin
      bit f, s, r;
      int a, sid, rid;
      a = $urandom_range(0, WIDTH);
      f = 0;  s = 0;  r = 0;  sid = 0;  rid = 0;  r_fr = 0;

      // Resolve a branch: mispredict (restore) or correct (just release the slot)
      r_k = $urandom_range(0, NUM_CKPTS - 1);
      if (live[r_k] && $urandom_range(0, 5) == 0) begin
        if ($urandom_range(0, 1) == 1) begin r = 1; rid = r_k; end
        else live[r_k] = 1'b0;
      end

      // Save a new checkpoint into a free slot
      if (!r && $urandom_range(0, 4) == 0) begin
        r_k = $urandom_range(0, NUM_CKPTS - 1);
        if (!live[r_k]) begin s = 1; sid = r_k; end
      end

      // Commit: free an old register
      if ($urandom_range(0, 1) == 1) begin
        cands.delete();
        for (int p = 1; p < NUM_PREGS; p++) if (can_free(p)) cands.push_back(p);
        if (cands.size() > 0) begin
          f = 1;
          r_fr = cands[$urandom_range(0, cands.size() - 1)];
        end
      end

      step(a, f, r_fr, s, sid, r, rid);
      n_alloc   += got.size();
      n_free    += int'(f);
      n_save    += int'(s);
      n_restore += int'(r);
      n_empty   += int'(!had_free);
    end
    step(0);
    $display("WIDTH=%0d random: %0d allocates, %0d frees, %0d saves, %0d restores, %0d cycles empty",
             WIDTH, n_alloc, n_free, n_save, n_restore, n_empty);

    // ---- 8. Two frees in one cycle ---------------------------------------------------
    if (WIDTH > 1) begin
      for (int k = 0; k < NUM_CKPTS; k++) live[k] = 1'b0;   // every branch resolved right
      while (q.size() > 0) step(1);                 // empty, so the order is easy to see
      cands.delete();
      for (int p = 1; p < NUM_PREGS; p++) if (can_free(p)) cands.push_back(p);
      if (cands.size() < 5 || frees + 5 > oldest_live_seq()) fail("testbench bug: section 8 has too few to free");
      step(0, 1, cands[0], 0, 0, 0, 0, cands[1]);   // slot 0 and slot 1
      step(0, 0, 0, 0, 0, 0, 0, cands[2]);          // slot 1 alone
      step(0, 1, cands[3], 0, 0, 0, 0, cands[4]);
      for (int i = 0; i < 5; i++) begin step(1); expect_got(cands[i], "two frees a cycle, in slot order"); end

      // Two allocations in one cycle take the two oldest; with one free, only it
      while (q.size() > 0) step(1);
      cands.delete();
      for (int p = 1; p < NUM_PREGS; p++) if (can_free(p)) cands.push_back(p);
      if (cands.size() < 3) fail("testbench bug: section 8 has too few to free");
      step(0, 1, cands[0]);
      step(0, 1, cands[1]);
      step(0, 1, cands[2]);
      step(2);
      checks++;
      if (got.size() != 2 || got[0] != cands[0] || got[1] != cands[1])
        fail($sformatf("two allocations: got %p, expected p%0d p%0d", got, cands[0], cands[1]));
      step(2);
      checks++;
      if (got.size() != 1 || got[0] != cands[2])
        fail($sformatf("two asked, one free: got %p, expected p%0d", got, cands[2]));
      step(0);
      checks++;
      if (can_alloc != '0) fail("two asked, one free: the list should now be empty");
    end

    // ---- 9. Commit and flush, from reset -----------------------------------------------
    do_reset();
    for (int cyc = 0; cyc < 5000 && errors < 10; cyc++) begin
      bit s, r, fl, f;
      int a, sid, rid, fr, fr2, nc, lim;
      a = ($urandom_range(0, 2) != 0) ? $urandom_range(1, WIDTH) : 0;
      s = 0;  r = 0;  fl = 0;  f = 0;  sid = 0;  rid = 0;  fr = 0;  fr2 = -1;

      if ($urandom_range(0, 49) == 0) fl = 1;
      r_k = $urandom_range(0, NUM_CKPTS - 1);
      if (!fl && live[r_k] && $urandom_range(0, 5) == 0) begin
        if ($urandom_range(0, 1) == 1) begin r = 1; rid = r_k; end
        else live[r_k] = 1'b0;
      end
      if (!fl && !r && $urandom_range(0, 4) == 0) begin
        r_k = $urandom_range(0, NUM_CKPTS - 1);
        if (!live[r_k]) begin s = 1; sid = r_k; end
      end

      // Commits: up to WIDTH of the allocations older than every unresolved branch
      lim = oldest_live_seq() - n_cmt;
      nc  = fl ? 0 : $urandom_range(0, WIDTH);
      if (nc > lim) nc = lim;
      cands.delete();
      for (int p = 1; p < NUM_PREGS; p++) if (can_free_cmt(p)) cands.push_back(p);
      cands.shuffle();
      if (nc > cands.size()) nc = cands.size();
      if (nc >= 1) begin f = 1; fr = cands[0]; end
      if (nc >= 2) fr2 = cands[1];
      if (nc == 1 && WIDTH > 1 && $urandom_range(0, 2) == 0) begin f = 0; fr2 = cands[0]; end   // slot 1 alone

      step(a, f, fr, s, sid, r, rid, fr2, 1, fl);
      n_flush += int'(fl);
      n_pairs += int'(nc == 2);
    end
    step(0);
    $display("WIDTH=%0d commit and flush: %0d flushes, %0d cycles with two commits, %0d committed allocations",
             WIDTH, n_flush, n_pairs, n_cmt);
    if (WIDTH > 1) begin
      checks++;
      if (n_pairs < 100 || n_flush < 50) fail("section 9: too few double commits or flushes");
    end
    finished = 1;
  end

endmodule
/* verilator lint_on DECLFILENAME */

module free_list_tb;
  logic clk;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  bit done1, done2;
  int err1, err2, chk1, chk2;

  free_list_tester #(.WIDTH(1)) w1 (.clk(clk), .finished(done1), .errors(err1), .checks(chk1));
  free_list_tester #(.WIDTH(2)) w2 (.clk(clk), .finished(done2), .errors(err2), .checks(chk2));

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
