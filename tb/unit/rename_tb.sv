// rename_tb.sv
// Unit test for rename. Run with:
// make unit UNIT=rename
//
// rename_tester runs every test below on a rename stage that renames and
// commits a given number of instructions per cycle; rename_tb runs it at WIDTH
// 1 and 2. Every cycle goes through step_g(), which offers a group (a prefix of
// slots) and lets dispatch take a prefix of it, and checks the handshake, the
// stall reasons and every renamed field of every slot against a model: a
// RAT, a retirement RAT, busy bits, a queue for the free list, the
// checkpoints, and the in-flight instructions in program order (commit frees
// their prd_old). The model also fails if a register is handed out while
// still in use. Within a group the model renames slot by slot: a source or
// rd written by an older slot reads that slot's new register (and is not
// ready), the k-th writer gets the k-th free register, and a branch or jump
// ends the group (the slots after it wait, stall_group). step() is a group
// of one.
//
// It plays the ROB too: each instruction gets the next ROB index (rob_tail),
// rob_head is the oldest in flight, and at most ROB_DEPTH are in flight.
// Branches and jumps resolve in any order. A misprediction drops every
// younger instruction: the model puts their registers back at the front of
// the free list (they are handed out again, in the same order), restores the
// RAT saved after the branch, and frees the branch's checkpoint and every
// younger one. Like core_top, nothing is renamed in a mispredict or flush
// cycle.
//
//   1. A dependency chain: the consumer reads the producer's new register
//   2. Reading and writing the same register reads the old mapping
//   3. Busy bypass: a source on the CDB this cycle comes out ready; a CDB packet
//      with writes_rd = 0 (branch, store) wakes nothing
//   4. x0 is never renamed and is always ready
//   5. Dispatch stalled: nothing changes, the same register is offered again
//   6. Free list empty: writers stall, non-writers pass, a commit unblocks it
//   7. Misprediction: the RAT comes back as it was after the branch, the
//      wrong path's registers are handed out again; a jal's own rd is kept
//   8. Checkpoints (ROB indices wrapping): four in use, a fifth branch stalls
//      (also in the cycle one is released); a misprediction frees the
//      branch's checkpoint and the younger ones, not the older one
//   9. Flush: the RAT comes from the retirement RAT, the free list from the
//      last commit, every checkpoint is freed
//  10. 20000 random cycles with branches, jumps, mispredictions and flushes;
//      up to WIDTH commits a cycle, often two writing the same register (the
//      retirement RAT must keep the younger one, which every flush checks);
//      at WIDTH 2 a second result on bus 1, which must also bypass and clear
//      busy, and random groups of two with dispatch taking 0, 1 or 2
//  11. WIDTH 2 groups: a dependency and a same-register chain inside a group;
//      a branch in slot 0 holds slot 1; a writer then a jal in one group, and
//      the jal's checkpoint holds both mappings; one free register for two
//      writers; dispatch taking only slot 0
//
// Inputs change on the falling edge; outputs are checked just after, before
// the rising edge.

/* verilator lint_off DECLFILENAME */   // two modules in this file: the tester and the top
module rename_tester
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
  logic  [WIDTH-1:0] in_valid, in_ready, out_valid, out_ready;
  logic  [WIDTH-1:0] commit_free_valid;
  decoded_t [WIDTH-1:0] in;
  uop_t  [WIDTH-1:0] out;
  cdb_t  [WIDTH-1:0] cdb;
  br_resolve_t       br;
  preg_t [WIDTH-1:0] commit_free_preg, commit_prd;
  rob_idx_t          rob_tail, rob_head;
  areg_t [WIDTH-1:0] commit_rd;
  logic              flush;
  logic  [WIDTH-1:0] stall_preg, stall_ckpt, stall_group;

  rename #(.WIDTH(WIDTH)) dut (
    .clk               (clk),
    .rst               (rst),
    .in_valid          (in_valid),
    .in_ready          (in_ready),
    .in                (in),
    .out_valid         (out_valid),
    .out_ready         (out_ready),
    .out               (out),
    .cdb               (cdb),
    .br                (br),
    .rob_tail          (rob_tail),
    .rob_head          (rob_head),
    .commit_free_valid (commit_free_valid),
    .commit_free_preg  (commit_free_preg),
    .commit_rd         (commit_rd),
    .commit_prd        (commit_prd),
    .flush             (flush),
    .stall_preg        (stall_preg),
    .stall_ckpt        (stall_ckpt),
    .stall_group       (stall_group)
  );

  task automatic fail(string msg);
    $display("FAIL [WIDTH=%0d] %s", WIDTH, msg);
    errors++;
  endtask

  // ---- Model ----------------------------------------------------------------
  int rat_m  [NUM_AREGS];
  bit busy_m [NUM_PREGS];
  bit in_use [NUM_PREGS];
  int fl [$];                     // free registers, next to hand out first
  int fl_prd [$];                 // in flight, oldest first
  int fl_old [$];
  bit fl_wr [$];
  int fl_rd [$];
  int fl_seq [$];                 // ROB position (counts up; the ROB index is this mod ROB_DEPTH)
  bit fl_ctl [$];                 // a branch or jump: has a checkpoint
  int fl_ck [$];
  bit fl_res [$];                 // resolved (always for others)
  int rrat_m [NUM_AREGS];
  bit ck_v   [NUM_CKPTS];
  int ck_seq [NUM_CKPTS];
  int ck_rat [NUM_CKPTS][NUM_AREGS];
  int next_seq;
  int n_killed;

  function automatic void model_reset();
    fl.delete();  fl_prd.delete();  fl_old.delete();  fl_wr.delete();
    fl_rd.delete();  fl_seq.delete();  fl_ctl.delete();  fl_ck.delete();  fl_res.delete();
    next_seq = 0;
    for (int c = 0; c < NUM_CKPTS; c++) ck_v[c] = 1'b0;
    for (int i = 0; i < NUM_AREGS; i++) rat_m[i] = i;
    for (int i = 0; i < NUM_AREGS; i++) rrat_m[i] = i;
    for (int p = 0; p < NUM_PREGS; p++) begin
      busy_m[p] = 1'b0;
      in_use[p] = (p < NUM_AREGS);
      if (p >= NUM_AREGS) fl.push_back(p);
    end
  endfunction

  // ctl: 0 none, 1 conditional branch, 2 jal, 3 jalr
  function automatic decoded_t mk(int rs1, int rs2, int rd, bit u1, bit u2, bit wr, int ctl = 0);
    decoded_t d = '0;
    d.pc        = $urandom;
    d.insn      = $urandom;
    d.imm       = $urandom;
    d.fu        = FU_ALU;
    d.rs1       = areg_t'(rs1);
    d.rs2       = areg_t'(rs2);
    d.rd        = areg_t'(rd);
    d.uses_rs1  = u1;
    d.uses_rs2  = u2;
    d.writes_rd = wr;
    d.is_branch = (ctl == 1);
    d.is_jal    = (ctl == 2);
    d.is_jalr   = (ctl == 3);
    return d;
  endfunction

  function automatic int find_seq(int sq);
    foreach (fl_seq[i]) if (fl_seq[i] == sq) return i;
    return -1;
  endfunction

  function automatic int ck_lowest();               // lowest free checkpoint, -1 if none
    for (int c = 0; c < NUM_CKPTS; c++) if (!ck_v[c]) return c;
    return -1;
  endfunction

  // The in-flight instruction at position k may commit: its result is in and,
  // if a branch, it has resolved
  function automatic bit done_at(int k);
    return fl_prd.size() > k && fl_res[k] && (!fl_wr[k] || !busy_m[fl_prd[k]]);
  endfunction

  // How many of the oldest may commit together, up to WIDTH (in order, like the ROB)
  function automatic int can_commit();
    int n = 0;
    while (n < WIDTH && done_at(n)) n++;
    return n;
  endfunction

  // Put back the registers of the in-flight instructions from position k on
  // (youngest first, so they end up at the front in allocation order)
  function automatic void drop_from(int k);
    while (fl_prd.size() > k) begin
      if (fl_wr[$]) begin
        in_use[fl_prd[$]] = 1'b0;
        fl.push_front(fl_prd[$]);
      end
      void'(fl_prd.pop_back());  void'(fl_old.pop_back());  void'(fl_wr.pop_back());
      void'(fl_rd.pop_back());   void'(fl_seq.pop_back());  void'(fl_ctl.pop_back());
      void'(fl_ck.pop_back());   void'(fl_res.pop_back());
      n_killed++;
    end
  endfunction

  // ---- One cycle ------------------------------------------------------------------
  // n_in/ds: decode offers slots 0..n_in-1 (ds[k] in slot k)
  // n_rdy:   dispatch takes up to this many (out_ready is a prefix of that length)
  // cdb_p:   register broadcast on the CDB (-1: none)
  // cdb_wr:  0 = a branch or store result: writes_rd = 0, its prd field is junk
  // commit:  this many of the oldest in-flight instructions commit (each frees its prd_old)
  // res:     ROB position (fl_seq) of a branch or jump that resolves (-1: none)
  // bad:     ... mispredicted
  // fsh:     flush
  // cdb_p2:  register broadcast on bus 1 (WIDTH > 1; -1: none), writes_rd = 1
  uop_t got;                      // slot 0's out as seen in the last step
  bit   got_fire;                 // the last step renamed slot 0's instruction
  int   got_seq;                  // ... at this ROB position
  uop_t gots [WIDTH];             // every slot's out
  int   n_fired;                  // slots renamed in the last step (a prefix)

  task automatic step_g(int n_in, decoded_t ds [WIDTH], int n_rdy = WIDTH, int cdb_p = -1, int commit = 0,
                        bit cdb_wr = 1, int res = -1, bit bad = 0, bit fsh = 0, int cdb_p2 = -1);
    bit cw, cw2, bad_cm, hold, prev_v, prev_f, ctl_before, from1, from2;
    bit ctl [WIDTH], go [WIDTH], fire [WIDTH];
    int p1, p2, pold, p, k, ckf, cid, wb;
    int e_prd [WIDTH];
    int rat_g [NUM_AREGS];

    @(negedge clk);
    if (n_in > WIDTH || n_rdy > WIDTH) fail("testbench bug: more slots than WIDTH");
    hold      = (res >= 0 && bad) || fsh;            // core_top holds dispatch in these cycles
    in_valid  = '0;
    out_ready = '0;
    for (int j = 0; j < WIDTH; j++) begin
      in[j]        = ds[j];
      in_valid[j]  = (j < n_in);
      out_ready[j] = (j < n_rdy) && !hold;
    end
    rob_tail  = rob_idx_t'(next_seq);
    rob_head  = rob_idx_t'(fl_seq.size() > 0 ? fl_seq[0] : next_seq);
    flush     = fsh;
    br        = '0;
    if (res >= 0) begin
      k = find_seq(res);
      if (k < 0 || !fl_ctl[k] || fl_res[k]) fail($sformatf("testbench bug: nothing to resolve at %0d", res));
      else begin
        br.valid      = 1'b1;
        br.mispredict = bad;
        br.rob_idx    = rob_idx_t'(res);
        br.ckpt_id    = ckpt_id_t'(fl_ck[k]);
      end
    end
    cdb       = '0;
    cw        = (cdb_p >= 0) && cdb_wr;              // a branch or store (cdb_wr = 0) frees nothing
    if (cdb_p >= 0) begin
      cdb[0].valid     = 1'b1;
      cdb[0].writes_rd = cdb_wr;
      cdb[0].prd       = preg_t'(cdb_p);
      cdb[0].value     = $urandom;
    end
    cw2 = (cdb_p2 >= 0);
    if (cw2 && (WIDTH < 2 || cdb_p2 == cdb_p)) fail("testbench bug: bad bus 1 broadcast");
    if (cw2) begin
      cdb[1 % WIDTH].valid     = 1'b1;
      cdb[1 % WIDTH].writes_rd = 1'b1;
      cdb[1 % WIDTH].prd       = preg_t'(cdb_p2);
      cdb[1 % WIDTH].value     = $urandom;
    end
    commit_free_valid = '0;
    commit_free_preg  = '0;
    commit_rd         = '0;
    commit_prd        = '0;
    bad_cm = commit > WIDTH || (commit > 0 && fsh);
    for (int j = 0; j < commit; j++) if (fl_prd.size() <= j || !fl_res[j]) bad_cm = 1;
    if (bad_cm) fail("testbench bug: commit with nothing ready");
    else
      for (int j = 0; j < commit; j++)
        if (fl_wr[j]) begin
          commit_free_valid[j] = 1'b1;
          commit_free_preg[j]  = preg_t'(fl_old[j]);
          commit_rd[j]         = areg_t'(fl_rd[j]);
          commit_prd[j]        = preg_t'(fl_prd[j]);
        end
    #1;

    // ---- Check every slot, against the state before this edge. The group is
    // renamed in order on a copy of the RAT, as if every older slot goes.
    ckf        = ck_lowest();
    rat_g      = rat_m;
    wb         = 0;
    ctl_before = 1'b0;
    prev_v     = 1'b1;
    prev_f     = 1'b1;
    n_fired    = 0;
    for (int j = 0; j < WIDTH; j++) begin
      decoded_t d = ds[j];
      bit iv      = (j < n_in);
      ctl[j]  = d.is_branch || d.is_jal || d.is_jalr;
      go[j]   = (!d.writes_rd || fl.size() > wb) && (!ctl[j] || ckf >= 0) && !ctl_before;
      fire[j] = iv && out_ready[j] && go[j] && prev_f;
      checks++;
      if (out_valid[j] !== (iv && go[j] && prev_v))
        fail($sformatf("slot %0d: out_valid=%0d, expected %0d", j, out_valid[j], iv && go[j] && prev_v));
      if (in_ready[j] !== (out_ready[j] && go[j] && prev_f))
        fail($sformatf("slot %0d: in_ready=%0d, expected %0d", j, in_ready[j], out_ready[j] && go[j] && prev_f));
      if (stall_preg[j] !== (iv && d.writes_rd && fl.size() <= wb))
        fail($sformatf("slot %0d: stall_preg=%0d, expected %0d", j, stall_preg[j], iv && d.writes_rd && fl.size() <= wb));
      if (stall_ckpt[j] !== (iv && ctl[j] && ckf < 0))
        fail($sformatf("slot %0d: stall_ckpt=%0d, expected %0d", j, stall_ckpt[j], iv && ctl[j] && ckf < 0));
      if (stall_group[j] !== (iv && ctl_before))
        fail($sformatf("slot %0d: stall_group=%0d, expected %0d", j, stall_group[j], iv && ctl_before));
      if (iv && go[j] && prev_v) begin
        if (ctl[j] && out[j].ckpt_id !== ckpt_id_t'(ckf))
          fail($sformatf("slot %0d: checkpoint %0d, expected %0d (the lowest free)", j, out[j].ckpt_id, ckf));
        p1   = rat_g[d.rs1];
        p2   = rat_g[d.rs2];
        pold = rat_g[d.rd];
        from1 = (p1 != rat_m[d.rs1]);                // written by an older slot of the group
        from2 = (p2 != rat_m[d.rs2]);
        if (out[j].d !== d)                       fail($sformatf("slot %0d: decoded fields not passed through", j));
        if (out[j].prs1 !== preg_t'(p1))          fail($sformatf("slot %0d: x%0d: prs1=p%0d, expected p%0d", j, d.rs1, out[j].prs1, p1));
        if (out[j].prs2 !== preg_t'(p2))          fail($sformatf("slot %0d: x%0d: prs2=p%0d, expected p%0d", j, d.rs2, out[j].prs2, p2));
        if (out[j].prd_old !== preg_t'(pold))     fail($sformatf("slot %0d: x%0d: prd_old=p%0d, expected p%0d", j, d.rd, out[j].prd_old, pold));
        if (out[j].prd !== preg_t'(d.writes_rd ? fl[wb] : 0))
          fail($sformatf("slot %0d: prd=p%0d, expected p%0d", j, out[j].prd, d.writes_rd ? fl[wb] : 0));
        if (out[j].prs1_ready !== (!d.uses_rs1 || (!from1 && (!busy_m[p1] || (cw && cdb_p == p1) || (cw2 && cdb_p2 == p1)))))
          fail($sformatf("slot %0d: prs1_ready=%0d for p%0d (busy %0d, from the group %0d, cdb p%0d)",
                         j, out[j].prs1_ready, p1, busy_m[p1], from1, cdb_p));
        if (out[j].prs2_ready !== (!d.uses_rs2 || (!from2 && (!busy_m[p2] || (cw && cdb_p == p2) || (cw2 && cdb_p2 == p2)))))
          fail($sformatf("slot %0d: prs2_ready=%0d for p%0d (busy %0d, from the group %0d, cdb p%0d)",
                         j, out[j].prs2_ready, p2, busy_m[p2], from2, cdb_p));
      end
      e_prd[j] = (d.writes_rd && fl.size() > wb) ? fl[wb] : 0;
      if (d.writes_rd) begin
        if (fl.size() > wb) rat_g[d.rd] = fl[wb];
        wb++;
      end
      if (ctl[j]) ctl_before = 1'b1;
      prev_v  = iv && go[j] && prev_v;
      prev_f  = fire[j];
      if (fire[j]) n_fired++;
      gots[j] = out[j];
    end
    got      = out[0];
    got_fire = fire[0];
    got_seq  = next_seq;

    // ---- What the edge does
    if (cw && !fsh) busy_m[cdb_p] = 1'b0;
    if (cw2 && !fsh) busy_m[cdb_p2] = 1'b0;
    for (int j = 0; j < commit && fl_prd.size() > 0 && !fsh; j++) begin   // oldest first
      if (fl_wr[0]) begin
        in_use[fl_old[0]] = 1'b0;
        fl.push_back(fl_old[0]);
        rrat_m[fl_rd[0]] = fl_prd[0];
      end
      void'(fl_prd.pop_front());  void'(fl_old.pop_front());  void'(fl_wr.pop_front());
      void'(fl_rd.pop_front());   void'(fl_seq.pop_front());  void'(fl_ctl.pop_front());
      void'(fl_ck.pop_front());   void'(fl_res.pop_front());
    end
    if (res >= 0) begin
      k = find_seq(res);
      if (k >= 0) begin
        cid = fl_ck[k];
        fl_res[k] = 1'b1;
        if (bad) begin
          rat_m = ck_rat[cid];
          drop_from(k + 1);
          for (int c = 0; c < NUM_CKPTS; c++)
            if (ck_v[c] && (c == cid || ck_seq[c] > res)) ck_v[c] = 1'b0;
          next_seq = res + 1;                // the ROB tail moves back
        end else begin
          ck_v[cid] = 1'b0;
        end
      end
    end
    if (fsh) begin
      drop_from(0);
      rat_m = rrat_m;
      for (int i = 0; i < NUM_PREGS; i++) busy_m[i] = 1'b0;
      for (int c = 0; c < NUM_CKPTS; c++) ck_v[c] = 1'b0;
    end
    for (int j = 0; j < n_fired; j++) begin
      decoded_t d = ds[j];
      if (d.writes_rd) begin
        p = fl.pop_front();                  // the j-th writer's register, from before this cycle's frees
        if (p != e_prd[j]) fail($sformatf("testbench bug: slot %0d expected p%0d, popped p%0d", j, e_prd[j], p));
        if (in_use[p]) fail($sformatf("p%0d handed out while still in use", p));
        in_use[p] = 1'b1;
        busy_m[p] = 1'b1;
        fl_prd.push_back(p);
        fl_old.push_back(rat_m[d.rd]);
        fl_wr.push_back(1'b1);
        rat_m[d.rd] = p;
      end else begin
        fl_prd.push_back(0);
        fl_old.push_back(0);
        fl_wr.push_back(1'b0);
      end
      fl_rd.push_back(int'(d.rd));
      fl_seq.push_back(next_seq);
      fl_ctl.push_back(ctl[j]);
      fl_ck.push_back(ctl[j] ? ckf : 0);
      fl_res.push_back(!ctl[j]);
      if (ctl[j]) begin
        ck_v[ckf]   = 1'b1;
        ck_seq[ckf] = next_seq;
        ck_rat[ckf] = rat_m;                 // after the group (it ends here: a jump's rd included)
      end
      next_seq++;
    end
  endtask

  // A group of one: slot 0 only (dispatch would take every slot)
  task automatic step(bit iv, decoded_t d, bit ordy = 1, int cdb_p = -1, int commit = 0,
                      bit cdb_wr = 1, int res = -1, bit bad = 0, bit fsh = 0, int cdb_p2 = -1);
    decoded_t ds [WIDTH];
    ds[0] = d;
    for (int j = 1; j < WIDTH; j++) ds[j] = mk(0, 0, 0, 0, 0, 0);
    step_g(iv ? 1 : 0, ds, ordy ? WIDTH : 0, cdb_p, commit, cdb_wr, res, bad, fsh, cdb_p2);
  endtask

  // A group of two (WIDTH 2): both offered, dispatch takes n_rdy
  task automatic step2(decoded_t d0, decoded_t d1, int n_rdy = 2, int cdb_p = -1, int commit = 0);
    decoded_t ds [WIDTH];
    ds[0]         = d0;
    ds[1 % WIDTH] = d1;
    step_g(2, ds, n_rdy, cdb_p, commit);
  endtask

  task automatic do_reset();
    @(negedge clk);
    rst = 1'b1;
    in_valid = '0;  cdb = '0;  commit_free_valid = '0;  br = '0;  flush = 1'b0;
    @(negedge clk);
    rst = 1'b0;
    model_reset();
  endtask

  // Commit everything that can commit, with nothing new coming in
  task automatic drain();
    for (int i = 0; i < 200 && fl_prd.size() > 0; i++) begin
      int cp = -1;
      foreach (fl_prd[j]) if (fl_wr[j] && busy_m[fl_prd[j]]) begin cp = fl_prd[j]; break; end
      step(0, mk(0, 0, 0, 0, 0, 0), 1, cp, can_commit());
    end
    expect_true(fl_prd.size() == 0, "drain: still in flight");
  endtask

  task automatic expect_true(bit cond, string what);
    checks++;
    if (!cond) fail(what);
  endtask

  int n_fire, n_stall_reg, n_stall_disp, n_bypass, n_nowrite, n_commit;
  int n_mispr, n_right, n_flush, n_stall_ck, n_pairs, n_same_rd, n_bus1;
  int n_two, n_dep, n_grp;        // groups of two renamed, ... with a dependency inside; held by a branch
  int s0;

  function automatic bit stall_group_seen();
    return stall_group[1 % WIDTH];
  endfunction
  int head, b1;
  int bs [NUM_CKPTS];
  int writers [$];

  initial begin
    finished = 0;  errors = 0;  checks = 0;
    rst = 1'b1;
    in_valid = '0;  in = '0;  out_ready = '1;  cdb = '0;  br = '0;
    commit_free_valid = '0;  commit_free_preg = '0;  commit_rd = '0;  commit_prd = '0;
    rob_tail = '0;  rob_head = '0;  flush = 1'b0;
    model_reset();
    repeat (2) @(negedge clk);
    rst = 1'b0;

    // ---- 1, 2. Dependency chain, same register in and out ----------------------
    step(1, mk(1, 2, 3, 1, 1, 1));                    // add x3, x1, x2
    expect_true(got.prs1 == 1 && got.prs2 == 2 && got.prd == 32 && got.prd_old == 3,
                "add x3,x1,x2: expected p1, p2 -> p32 (old p3)");
    expect_true(got.prs1_ready && got.prs2_ready, "add: reset registers are ready");

    step(1, mk(3, 1, 4, 1, 1, 1));                    // sub x4, x3, x1
    expect_true(got.prs1 == 32 && got.prd == 33 && got.prd_old == 4, "sub: x3 should read p32");
    expect_true(!got.prs1_ready && got.prs2_ready, "sub: p32 not computed yet, p1 is");

    step(1, mk(3, 3, 3, 1, 1, 1));                    // add x3, x3, x3
    expect_true(got.prs1 == 32 && got.prs2 == 32 && got.prd == 34 && got.prd_old == 32,
                "add x3,x3,x3: sources read the old x3 (p32), rd gets p34");

    // ---- 3. Busy bypass -----------------------------------------------------------
    step(1, mk(3, 4, 5, 1, 1, 1), 1, 34);             // p34 on the CDB this very cycle
    expect_true(got.prs1 == 34 && got.prs1_ready, "bypass: p34 on the CDB must come out ready");
    expect_true(got.prs2 == 33 && !got.prs2_ready, "bypass: p33 is not on the CDB");
    step(1, mk(3, 0, 0, 1, 0, 0));
    expect_true(got.prs1_ready, "after the broadcast, p34 stays ready");

    step(1, mk(0, 0, 0, 0, 0, 0), 1, 33, 0, 0);       // CDB packet with writes_rd = 0 naming p33
    step(1, mk(4, 0, 0, 1, 0, 0));
    expect_true(got.prs1 == 33 && !got.prs1_ready, "a CDB packet with writes_rd = 0 must not wake p33");

    // ---- 4. x0 ----------------------------------------------------------------------
    step(1, mk(0, 0, 0, 1, 1, 0));                    // reads x0 twice, writes nothing
    expect_true(got.prs1 == 0 && got.prs2 == 0 && got.prs1_ready && got.prs2_ready && got.prd == 0,
                "x0: always p0, always ready, no register taken");
    step(1, mk(0, 0, 0, 1, 1, 0));
    expect_true(got.prs1 == 0, "x0 still maps to p0");

    // ---- 5. Dispatch stalled -----------------------------------------------------------
    head = fl[0];
    repeat (3) begin
      step(1, mk(6, 7, 8, 1, 1, 1), 0);
      expect_true(!got_fire && int'(got.prd) == head, "stalled: same register offered, nothing taken");
    end
    step(1, mk(6, 7, 8, 1, 1, 1), 1);
    expect_true(got_fire && int'(got.prd) == head, "unstalled: takes the register it was offering");

    // ---- 6. Free list empty -------------------------------------------------------------
    while (fl.size() > 0) step(1, mk(1, 2, 9, 1, 1, 1));
    step(1, mk(1, 2, 9, 1, 1, 1));
    expect_true(!got_fire, "free list empty: a writer must stall");
    step(1, mk(1, 2, 0, 1, 1, 0));
    expect_true(got_fire, "free list empty: a non-writer still passes");
    step(1, mk(1, 2, 9, 1, 1, 1), 1, -1, 1);          // commit add x3 (frees p3); same cycle: still stalls
    expect_true(!got_fire, "a register freed this cycle is usable next cycle");
    step(1, mk(1, 2, 9, 1, 1, 1));
    expect_true(got_fire && got.prd == 3, "after the commit: gets p3, x3's old register");

    // ---- 7. Misprediction ------------------------------------------------------------------
    do_reset();
    step(1, mk(1, 2, 3, 1, 1, 1));                    // add x3 -> p32
    step(1, mk(3, 0, 0, 1, 1, 0, 1));                 // beq x3, x0
    b1 = got_seq;
    expect_true(got_fire && got.ckpt_id == 0, "beq: takes checkpoint 0");
    step(1, mk(1, 2, 3, 1, 1, 1));                    // wrong path: x3 -> p33, x4 -> p34
    step(1, mk(1, 2, 4, 1, 1, 1));
    step(1, mk(3, 4, 5, 1, 1, 1), 1, -1, 0, 1, b1, 1);  // mispredicts; the rename waits
    expect_true(!got_fire, "nothing is renamed in a mispredict cycle");
    step(1, mk(3, 4, 5, 1, 1, 1));
    expect_true(got.prs1 == 32 && got.prs2 == 4 && got.prd == 33,
                "after the misprediction: x3 is p32 again, x4 is p4, p33 is handed out again");
    expect_true(int'(rob_tail) == b1 + 1, "testbench: the ROB tail moved back");

    step(1, mk(0, 0, 1, 0, 0, 1, 2));                 // jal x1 -> p34
    b1 = got_seq;
    expect_true(got.prd == 34 && got.ckpt_id == 0, "jal: p34, checkpoint 0 (freed by the misprediction)");
    step(1, mk(1, 0, 1, 1, 0, 1));                    // wrong path: x1 -> p35
    step(1, mk(0, 0, 0, 0, 0, 0), 1, -1, 0, 1, b1, 1);
    step(1, mk(1, 0, 6, 1, 0, 1));
    expect_true(got.prs1 == 34 && got.prd == 35, "after a jal mispredicts, x1 is the jal's own p34");

    step(1, mk(0, 0, 1, 0, 0, 1, 3));                 // jalr x1: checkpoint, then predicted right
    b1 = got_seq;
    step(1, mk(1, 0, 7, 1, 0, 1), 1, -1, 0, 1, b1, 0);
    expect_true(got_fire && got.prs1 == 36, "a correct prediction changes nothing, and renaming goes on");
    drain();

    // ---- 8. Checkpoints, with ROB indices wrapping ---------------------------------------------
    do_reset();
    next_seq = ROB_DEPTH - 2;
    for (int i = 0; i < NUM_CKPTS; i++) begin
      step(1, mk(i + 1, 0, 0, 1, 0, 0, 1));
      bs[i] = got_seq;
      expect_true(got_fire && got.ckpt_id == ckpt_id_t'(i), $sformatf("branch %0d: checkpoint %0d", i, i));
      step(1, mk(1, 2, i + 10, 1, 1, 1));               // a writer between branches
    end
    step(1, mk(1, 0, 0, 1, 0, 0, 1));
    expect_true(!got_fire, "all checkpoints in use: a fifth branch stalls");
    step(1, mk(0, 0, 0, 0, 0, 0));
    expect_true(got_fire, "a non-branch still goes");
    step(1, mk(1, 0, 0, 1, 0, 0, 1), 1, -1, 0, 1, bs[1], 0);
    expect_true(!got_fire, "a checkpoint released this cycle is free only next cycle");
    step(1, mk(1, 0, 0, 1, 0, 0, 1));
    expect_true(got_fire && got.ckpt_id == 1, "then the branch gets checkpoint 1");
    bs[1] = got_seq;
    // In ROB order the checkpoints are now 0, 2, 3, 1. Branch 2 mispredicts: 2, 3
    // and 1 are freed, 0 (older) is kept
    step(0, mk(0, 0, 0, 0, 0, 0), 1, -1, 0, 1, bs[2], 1);
    for (int i = 1; i < NUM_CKPTS; i++) begin
      step(1, mk(1, 0, 0, 1, 0, 0, 1));
      expect_true(got_fire && got.ckpt_id == ckpt_id_t'(i), $sformatf("after the misprediction: checkpoint %0d free", i));
    end
    step(1, mk(1, 0, 0, 1, 0, 0, 1));
    expect_true(!got_fire, "checkpoint 0 (older branch) is still in use");
    step(0, mk(0, 0, 0, 0, 0, 0), 1, -1, 0, 1, bs[0], 1);
    step(1, mk(1, 0, 0, 1, 0, 0, 1));
    expect_true(got_fire && got.ckpt_id == 0, "the oldest mispredicts: every checkpoint free");
    b1 = got_seq;
    step(0, mk(0, 0, 0, 0, 0, 0), 1, -1, 0, 1, b1, 0);
    drain();

    // ---- 9. Flush ----------------------------------------------------------------------------------
    do_reset();
    for (int i = 0; i < 6; i++) step(1, mk(1, 2, i + 1, 1, 1, 1));
    drain();                                          // x1..x6 committed to p32..p37
    for (int i = 0; i < NUM_CKPTS; i++) begin
      step(1, mk(1, 2, i + 1, 1, 1, 1));              // in flight: x1..x4 again, and branches
      step(1, mk(1, 0, 0, 1, 0, 0, 1));
    end
    step(1, mk(1, 2, 3, 1, 1, 1), 1, -1, 0, 1, -1, 0, 1);
    expect_true(!got_fire, "nothing is renamed in a flush cycle");
    step(1, mk(1, 2, 3, 1, 1, 1));
    expect_true(got.prs1 == 32 && got.prs2 == 33 && got.prd_old == 34 && got.prd == 38 && got.prs1_ready,
                "after the flush: committed mapping, the free list from the last commit, nothing busy");
    for (int i = 0; i < NUM_CKPTS; i++) begin
      step(1, mk(1, 0, 0, 1, 0, 0, 1));
      expect_true(got_fire && got.ckpt_id == ckpt_id_t'(i), "after the flush: every checkpoint free");
    end

    // ---- 10. Random --------------------------------------------------------------------------------
    do_reset();
    n_killed = 0;
    for (int cyc = 0; cyc < 20000 && errors < 10; cyc++) begin
      bit iv, ordy, wr, cwr, bad, fsh;
      int rd, cp, cp2, ctl, res, k, cm, n_in, n_rdy;
      int open_br [$];
      decoded_t ds [WIDTH];
      // Decode offers up to WIDTH; dispatch takes up to WIDTH, as the ROB has room
      n_in  = ($urandom_range(0, 3) != 0) ? $urandom_range(1, WIDTH) : 0;
      n_rdy = ($urandom_range(0, 3) != 0) ? $urandom_range(1, WIDTH) : 0;
      if (n_rdy > ROB_DEPTH - fl_prd.size()) n_rdy = ROB_DEPTH - fl_prd.size();
      iv   = (n_in > 0);
      ordy = (n_rdy > 0);
      for (int j = 0; j < WIDTH; j++) begin
        ctl = ($urandom_range(0, 2) == 0) ? $urandom_range(1, 3) : 0;
        rd  = (ctl >= 2 && $urandom_range(0, 1) == 1) ? 1 :
              ($urandom_range(0, 1) == 1) ? $urandom_range(1, 3) : $urandom_range(0, NUM_AREGS - 1);
        wr  = (rd != 0) && (ctl != 1) && ($urandom_range(0, 4) != 0);
        // Sources: often x1..x3, so slots of a group depend on each other
        ds[j] = mk(($urandom_range(0, 3) != 0) ? $urandom_range(1, 3) : $urandom_range(0, NUM_AREGS - 1),
                   ($urandom_range(0, 3) != 0) ? $urandom_range(1, 3) : $urandom_range(0, NUM_AREGS - 1),
                   rd, 1'($urandom_range(0, 1)), 1'($urandom_range(0, 1)), wr, ctl);
      end

      // Broadcast a random result that is still outstanding (completion out of order)
      cp = -1;
      writers.delete();
      for (int i = 0; i < fl_prd.size(); i++) if (fl_wr[i] && busy_m[fl_prd[i]]) writers.push_back(fl_prd[i]);
      if (writers.size() > 0 && $urandom_range(0, 1) == 1)
        cp = writers[$urandom_range(0, writers.size() - 1)];
      cp2 = -1;                                       // a second result, on bus 1
      if (WIDTH > 1 && writers.size() > 1 && $urandom_range(0, 1) == 1) begin
        cp2 = writers[$urandom_range(0, writers.size() - 1)];
        if (cp2 == cp) cp2 = -1;
      end
      cwr = ($urandom_range(0, 3) != 0);              // 1 in 4: a branch/store packet naming a busy register

      // Resolve a branch, any one (out of order); a third mispredict
      res = -1;
      bad = 1'b0;
      open_br.delete();
      foreach (fl_seq[i]) if (fl_ctl[i] && !fl_res[i]) open_br.push_back(fl_seq[i]);
      if (open_br.size() > 0 && $urandom_range(0, 5) == 0) begin
        res = open_br[$urandom_range(0, open_br.size() - 1)];
        bad = ($urandom_range(0, 2) == 0);
      end
      fsh = (res < 0) && ($urandom_range(0, 299) == 0);

      // Commit the oldest ones that have completed (in order, like the ROB)
      cm = fsh ? 0 : $urandom_range(0, can_commit());
      if (cm == 2) begin
        n_pairs++;
        if (fl_wr[0] && fl_wr[1] && fl_rd[0] == fl_rd[1]) n_same_rd++;
      end

      if (iv && ds[0].writes_rd && fl.size() == 0) n_stall_reg++;
      if (iv && !ordy)                 n_stall_disp++;
      if (cp >= 0 && cwr)              n_bypass++;
      if (cp >= 0 && !cwr)             n_nowrite++;
      n_commit += cm;
      if (iv && (ds[0].is_branch || ds[0].is_jal || ds[0].is_jalr) && ck_lowest() < 0) n_stall_ck++;
      if (res >= 0 && bad)             n_mispr++;
      if (res >= 0 && !bad)            n_right++;
      if (fsh)                         n_flush++;

      step_g(n_in, ds, n_rdy, cp, cm, cwr, res, bad, fsh, cp2);
      n_bus1 += int'(cp2 >= 0);
      n_fire += n_fired;
      n_two  += int'(n_fired == 2);
      if (n_fired == 2) begin
        automatic bit dep = 1'b0;
        if (ds[0].writes_rd && ((ds[1 % WIDTH].uses_rs1 && ds[1 % WIDTH].rs1 == ds[0].rd) ||
                                (ds[1 % WIDTH].uses_rs2 && ds[1 % WIDTH].rs2 == ds[0].rd))) dep = 1'b1;
        n_dep += int'(dep);
      end
      if (n_in == 2 && n_fired < 2 && stall_group_seen()) n_grp++;
    end

    expect_true(n_mispr > 300 && n_flush > 20 && n_stall_ck > 500, "random: too few recoveries to mean anything");
    if (WIDTH > 1) expect_true(n_pairs > 1000 && n_same_rd > 100 && n_bus1 > 1000, "random: too few double commits or bus 1 results");
    if (WIDTH > 1) expect_true(n_two > 1000 && n_dep > 100 && n_grp > 200,
                               "random: too few groups of two, dependencies inside them, or groups held by a branch");

    begin
      $display("WIDTH=%0d random: %0d renamed, %0d commits, %0d CDB results (+%0d with writes_rd = 0), %0d stalls for a register, %0d for dispatch",
               WIDTH, n_fire, n_commit, n_bypass, n_nowrite, n_stall_reg, n_stall_disp);
      $display("        %0d mispredictions (%0d dropped), %0d right, %0d flushes, %0d stalls for a checkpoint",
               n_mispr, n_killed, n_right, n_flush, n_stall_ck);
      $display("        %0d cycles with two commits (%0d of them both writing the same register), %0d results on bus 1",
               n_pairs, n_same_rd, n_bus1);
      $display("        %0d groups of two renamed (%0d with a dependency inside), %0d held by a branch in slot 0",
               n_two, n_dep, n_grp);
    end

    // ---- 11. Groups of two ----------------------------------------------------------------------
    if (WIDTH > 1) begin
      do_reset();
      step2(mk(1, 2, 3, 1, 1, 1), mk(3, 1, 4, 1, 1, 1));          // add x3,x1,x2 ; sub x4,x3,x1
      expect_true(n_fired == 2 && gots[0].prd == 32 && gots[1 % WIDTH].prd == 33,
                  "group: both renamed, p32 and p33 in slot order");
      expect_true(gots[1 % WIDTH].prs1 == 32 && !gots[1 % WIDTH].prs1_ready && gots[1 % WIDTH].prs2 == 1 && gots[1 % WIDTH].prs2_ready,
                  "group: slot 1 reads slot 0's new register, not ready yet");
      step2(mk(3, 3, 3, 1, 1, 1), mk(3, 3, 3, 1, 1, 1), 2, 32);   // add x3,x3,x3 twice; p32 on the CDB
      expect_true(gots[0].prs1 == 32 && gots[0].prs1_ready && gots[0].prd_old == 32,
                  "group: slot 0 reads x3's old register, ready from the CDB");
      expect_true(gots[1 % WIDTH].prs1 == 34 && gots[1 % WIDTH].prs2 == 34 && !gots[1 % WIDTH].prs1_ready && gots[1 % WIDTH].prd_old == 34 && gots[1 % WIDTH].prd == 35,
                  "group: slot 1 reads and replaces slot 0's x3 (p34), even with p32 on the CDB");

      step2(mk(1, 0, 0, 1, 0, 0, 1), mk(1, 2, 5, 1, 1, 1));       // beq ; add x5: held
      expect_true(n_fired == 1 && stall_group[1 % WIDTH] && !out_valid[1 % WIDTH], "a branch in slot 0 holds slot 1");
      s0 = got_seq;
      step(0, mk(0, 0, 0, 0, 0, 0), 1, -1, 0, 1, s0, 0);          // predicted right

      step2(mk(1, 2, 6, 1, 1, 1), mk(0, 0, 7, 0, 0, 1, 2));       // add x6 ; jal x7: one group
      expect_true(n_fired == 2, "a writer then a jal: one group");
      s0 = got_seq + 1;
      step2(mk(1, 2, 6, 1, 1, 1), mk(1, 2, 7, 1, 1, 1));          // wrong path: x6, x7 again
      step(0, mk(0, 0, 0, 0, 0, 0), 1, -1, 0, 1, s0, 1);          // the jal mispredicts
      step2(mk(6, 7, 8, 1, 1, 1), mk(0, 0, 0, 0, 0, 0));
      expect_true(int'(gots[0].prs1) == rat_m[6] && int'(gots[0].prs2) == rat_m[7] &&
                  gots[0].prs1 != 6 && gots[0].prs2 != 7,
                  "the jal's checkpoint holds both the add's x6 and the jal's x7");

      // One free register, two writers: only slot 0 goes
      while (fl.size() > 1) step(1, mk(1, 2, 9, 1, 1, 1));
      step2(mk(1, 2, 10, 1, 1, 1), mk(1, 2, 11, 1, 1, 1));
      expect_true(n_fired == 1 && stall_preg[1 % WIDTH] && !stall_preg[0], "one register for two writers: slot 0 only");
      drain();

      // Dispatch takes only slot 0: slot 1 comes again, now in slot 0, with the next register
      step2(mk(1, 2, 12, 1, 1, 1), mk(12, 2, 13, 1, 1, 1), 1);
      expect_true(n_fired == 1 && out_valid[1 % WIDTH] && !in_ready[1 % WIDTH], "dispatch takes one: slot 1 is offered, not taken");
      s0 = int'(gots[0].prd);
      step(1, mk(12, 2, 13, 1, 1, 1));
      expect_true(got_fire && int'(got.prs1) == s0 && got.prd == preg_t'(fl_prd[fl_prd.size() - 1]),
                  "the next cycle it reads slot 0's register from the RAT");
      drain();
    end
    finished = 1;
  end

endmodule
/* verilator lint_on DECLFILENAME */

module rename_tb;
  logic clk;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  bit done1, done2;
  int err1, err2, chk1, chk2;

  rename_tester #(.WIDTH(1)) w1 (.clk(clk), .finished(done1), .errors(err1), .checks(chk1));
  rename_tester #(.WIDTH(2)) w2 (.clk(clk), .finished(done2), .errors(err2), .checks(chk2));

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
