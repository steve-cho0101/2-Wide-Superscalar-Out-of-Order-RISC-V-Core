// rename_tb.sv
// Unit test for rename (the step-3 half: no checkpoints yet). Run with:
// make unit UNIT=rename
//
// Every cycle goes through step(), which drives the inputs and checks the
// handshake and every renamed field against a model: a RAT, busy bits, a queue
// for the free list, and the in-flight instructions in program order (commit
// frees their prd_old). The model also fails if a register is handed out while
// still in use.
//
//   1. A dependency chain: the consumer reads the producer's new register
//   2. Reading and writing the same register reads the old mapping
//   3. Busy bypass: a source on the CDB this cycle comes out ready; a CDB packet
//      with writes_rd = 0 (branch, store) wakes nothing
//   4. x0 is never renamed and is always ready
//   5. Dispatch stalled: nothing changes, the same register is offered again
//   6. Free list empty: writers stall, non-writers pass, a commit unblocks it
//   7. 5000 random cycles
//
// Inputs change on the falling edge; outputs are checked just after, before
// the rising edge.

module rename_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic        in_valid, in_ready, out_valid, out_ready, commit_free_valid;
  decoded_t    in;
  uop_t        out;
  cdb_t        cdb;
  br_resolve_t br;
  preg_t       commit_free_preg;

  rename dut (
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
    .commit_free_valid (commit_free_valid),
    .commit_free_preg  (commit_free_preg),
    .commit_rd         ('0),
    .commit_prd        ('0),
    .flush             (1'b0)
  );

  int errors = 0;
  int checks = 0;

  task automatic fail(string msg);
    $display("FAIL %s", msg);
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

  function automatic void model_reset();
    fl.delete();  fl_prd.delete();  fl_old.delete();  fl_wr.delete();
    for (int i = 0; i < NUM_AREGS; i++) rat_m[i] = i;
    for (int p = 0; p < NUM_PREGS; p++) begin
      busy_m[p] = 1'b0;
      in_use[p] = (p < NUM_AREGS);
      if (p >= NUM_AREGS) fl.push_back(p);
    end
  endfunction

  function automatic decoded_t mk(int rs1, int rs2, int rd, bit u1, bit u2, bit wr);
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
    return d;
  endfunction

  // ---- One cycle ------------------------------------------------------------------
  // iv/d:    instruction offered by decode
  // ordy:    dispatch ready (out_ready)
  // cdb_p:   register broadcast on the CDB (-1: none)
  // cdb_wr:  0 = a branch or store result: writes_rd = 0, its prd field is junk
  // commit:  the oldest in-flight instruction commits (frees its prd_old)
  uop_t got;                      // out as seen in the last step()
  bit   got_fire;                 // the last step() renamed its instruction

  task automatic step(bit iv, decoded_t d, bit ordy = 1, int cdb_p = -1, bit commit = 0,
                      bit cdb_wr = 1);
    bit had_free, go, cw;
    int p1, p2, p;

    @(negedge clk);
    in_valid  = iv;
    in        = d;
    out_ready = ordy;
    cdb       = '0;
    cw        = (cdb_p >= 0) && cdb_wr;              // a branch or store (cdb_wr = 0) frees nothing
    if (cdb_p >= 0) begin
      cdb.valid     = 1'b1;
      cdb.writes_rd = cdb_wr;
      cdb.prd       = preg_t'(cdb_p);
      cdb.value     = $urandom;
    end
    commit_free_valid = 1'b0;
    commit_free_preg  = '0;
    if (commit) begin
      if (fl_prd.size() == 0) fail("testbench bug: commit with nothing in flight");
      else if (fl_wr[0]) begin
        commit_free_valid = 1'b1;
        commit_free_preg  = preg_t'(fl_old[0]);
      end
    end
    #1;

    // ---- Check, against the state before this edge
    had_free = (fl.size() > 0);
    go       = !d.writes_rd || had_free;
    checks++;
    if (out_valid !== (iv && go))  fail($sformatf("out_valid=%0d, expected %0d", out_valid, iv && go));
    if (in_ready  !== (ordy && go)) fail($sformatf("in_ready=%0d, expected %0d", in_ready, ordy && go));
    if (iv && go) begin
      p1 = rat_m[d.rs1];
      p2 = rat_m[d.rs2];
      if (out.d !== d)                          fail("decoded fields not passed through");
      if (out.prs1 !== preg_t'(p1))             fail($sformatf("x%0d: prs1=p%0d, expected p%0d", d.rs1, out.prs1, p1));
      if (out.prs2 !== preg_t'(p2))             fail($sformatf("x%0d: prs2=p%0d, expected p%0d", d.rs2, out.prs2, p2));
      if (out.prd_old !== preg_t'(rat_m[d.rd])) fail($sformatf("x%0d: prd_old=p%0d, expected p%0d", d.rd, out.prd_old, rat_m[d.rd]));
      if (out.prd !== preg_t'(d.writes_rd ? fl[0] : 0))
        fail($sformatf("prd=p%0d, expected p%0d", out.prd, d.writes_rd ? fl[0] : 0));
      if (out.prs1_ready !== (!d.uses_rs1 || !busy_m[p1] || (cw && cdb_p == p1)))
        fail($sformatf("prs1_ready=%0d for p%0d (busy %0d, cdb p%0d)", out.prs1_ready, p1, busy_m[p1], cdb_p));
      if (out.prs2_ready !== (!d.uses_rs2 || !busy_m[p2] || (cw && cdb_p == p2)))
        fail($sformatf("prs2_ready=%0d for p%0d (busy %0d, cdb p%0d)", out.prs2_ready, p2, busy_m[p2], cdb_p));
      if (out.br_mask !== '0 || out.has_ckpt !== 1'b0) fail("no checkpoints before step 6");
    end
    got      = out;
    got_fire = iv && ordy && go;

    // ---- What the edge does
    if (cw) busy_m[cdb_p] = 1'b0;
    if (commit && fl_prd.size() > 0) begin
      if (fl_wr[0]) begin
        in_use[fl_old[0]] = 1'b0;
        fl.push_back(fl_old[0]);
      end
      void'(fl_prd.pop_front());  void'(fl_old.pop_front());  void'(fl_wr.pop_front());
    end
    if (got_fire) begin
      if (d.writes_rd) begin
        p = fl.pop_front();                  // had_free: the head from before this cycle's free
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
    end
  endtask

  task automatic expect_true(bit cond, string what);
    checks++;
    if (!cond) fail(what);
  endtask

  int n_fire, n_stall_reg, n_stall_disp, n_bypass, n_nowrite, n_commit;
  int head;
  int writers [$];

  initial begin
    rst = 1'b1;
    in_valid = 1'b0;  in = '0;  out_ready = 1'b1;  cdb = '0;  br = '0;
    commit_free_valid = 1'b0;  commit_free_preg = '0;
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

    // ---- 7. Random --------------------------------------------------------------------------
    @(negedge clk);
    rst = 1'b1;
    in_valid = 1'b0;  cdb = '0;  commit_free_valid = 1'b0;   // or the edge after reset renames a leftover
    @(negedge clk);
    rst = 1'b0;
    model_reset();
    for (int cyc = 0; cyc < 5000 && errors < 10; cyc++) begin
      bit iv, ordy, wr, cm, cwr;
      int rd, cp;
      iv   = ($urandom_range(0, 3) != 0);
      ordy = ($urandom_range(0, 3) != 0);
      rd   = $urandom_range(0, NUM_AREGS - 1);
      wr   = (rd != 0) && ($urandom_range(0, 4) != 0);

      // Broadcast a random result that is still outstanding (completion out of order)
      cp = -1;
      writers.delete();
      for (int i = 0; i < fl_prd.size(); i++) if (fl_wr[i] && busy_m[fl_prd[i]]) writers.push_back(fl_prd[i]);
      if (writers.size() > 0 && $urandom_range(0, 1) == 1)
        cp = writers[$urandom_range(0, writers.size() - 1)];
      cwr = ($urandom_range(0, 3) != 0);              // 1 in 4: a branch/store packet naming a busy register

      // Commit the oldest once it has completed (in order, like the ROB)
      cm = fl_prd.size() > 0 && (!fl_wr[0] || !busy_m[fl_prd[0]]) && ($urandom_range(0, 2) != 0);

      if (iv && wr && fl.size() == 0) n_stall_reg++;
      if (iv && !ordy)                 n_stall_disp++;
      if (cp >= 0 && cwr)              n_bypass++;
      if (cp >= 0 && !cwr)             n_nowrite++;
      if (cm)                          n_commit++;

      step(iv, mk($urandom_range(0, NUM_AREGS - 1), $urandom_range(0, NUM_AREGS - 1), rd,
                  1'($urandom_range(0, 1)), 1'($urandom_range(0, 1)), wr),
           ordy, cp, cm, cwr);
      n_fire += int'(got_fire);
    end

    if (errors == 0) begin
      $display("random: %0d renamed, %0d commits, %0d CDB results (+%0d with writes_rd = 0), %0d stalls for a register, %0d for dispatch",
               n_fire, n_commit, n_bypass, n_nowrite, n_stall_reg, n_stall_disp);
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
