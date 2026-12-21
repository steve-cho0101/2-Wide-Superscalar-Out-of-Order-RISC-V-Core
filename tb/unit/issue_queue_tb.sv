// issue_queue_tb.sv
// Unit test for the issue queue. Run with: make unit UNIT=issue_queue
//
// issue_queue_tester runs at a given WIDTH (ALUs and CDBs); issue_queue_tb runs
// it at 1 and 2. Every cycle goes through step(), which drives the inputs and checks in_ready
// and, for each unit, whether a uop is issued and which one, against a model:
// a list of the uops in the queue with their sequence number (program order),
// unit, source registers and ready bits. Each uop's sequence number travels in
// its pc, so the testbench can tell exactly which uop came out.
//
//   1. After reset: empty, accepting, nothing issued
//   2. A uop that is ready on insert issues the next cycle
//   3. Wakeup: a waiting uop issues in the same cycle its source is broadcast,
//      and stays ready if its unit is busy; a packet with writes_rd = 0 wakes nothing
//   4. Oldest first, including across the ROB wrap-around, not lowest entry first
//   5. At most one uop per unit per cycle; different units issue together
//   6. Full: 16 uops, then inserts are refused
//   7. Misprediction: the uops younger than the branch go (by ROB index from
//      the head, across the wrap), older ones stay and still issue; one issuing
//      in that very cycle still goes to its unit; a correct branch drops nothing.
//      The next uop gets the ROB index after the branch, as in the core
//   8. 10000 random cycles, with branches; at WIDTH 2 also branch uops (ALU 0
//      only), a second bus, and two inserts in a cycle
//   9. WIDTH 2 only: consecutive ALU uops go to different ALUs and issue
//      together; branches and jumps all go to ALU 0; a wakeup on bus 1; two
//      sources woken by the two buses in one cycle; two inserts in one cycle,
//      and with one entry free, only the first goes in
//
// Sections 1-7 expect one ALU, so they run at WIDTH 1 only. The model gives
// each uop its unit with core_pkg::unit_of; that it issues there is checked
// against it, and that branches only ever reach ALU 0, directly.
//
// Inputs change on the falling edge; outputs are checked just after.

/* verilator lint_off DECLFILENAME */   // two modules in this file: the tester and the top
module issue_queue_tester
  import core_pkg::*;
#(
  parameter int WIDTH = 1
)(
  input  logic clk,
  output bit   finished,
  output int   errors,
  output int   checks
);

  localparam int NUM_UNITS = NUM_FUS + WIDTH - 1;
  localparam int ALU1      = NUM_FUS;           // ALU 1's unit, when WIDTH > 1

  logic                 rst;
  logic [WIDTH-1:0]     in_valid, in_ready;
  uop_t [WIDTH-1:0]     in;
  cdb_t [WIDTH-1:0]     cdb;
  br_resolve_t          br;
  rob_idx_t             rob_head;
  logic [NUM_UNITS-1:0] fu_ready, issue_valid;
  uop_t                 issue_uop [NUM_UNITS];

  issue_queue #(.WIDTH(WIDTH)) dut (
    .clk         (clk),
    .rst         (rst),
    .in_valid    (in_valid),
    .in_ready    (in_ready),
    .in          (in),
    .cdb         (cdb),
    .br          (br),
    .rob_head    (rob_head),
    .flush       (1'b0),
    .fu_ready    (fu_ready),
    .issue_valid (issue_valid),
    .issue_uop   (issue_uop)
  );

  task automatic fail(string msg);
    $display("FAIL [WIDTH=%0d] %s", WIDTH, msg);
    errors++;
  endtask

  // ---- Model ----------------------------------------------------------------
  int m_seq [$];                  // uops in the queue (any order)
  int m_fu  [$];                  // the unit (core_pkg::unit_of)
  int m_p1  [$];
  int m_p2  [$];
  bit m_r1  [$];
  bit m_r2  [$];
  int head_seq;                   // sequence number at the ROB head
  int next_seq;                   // sequence number the next uop gets

  function automatic void model_reset();
    m_seq.delete();  m_fu.delete();  m_p1.delete();  m_p2.delete();
    m_r1.delete();   m_r2.delete();
    head_seq = 0;
    next_seq = 0;
  endfunction

  // A uop with sequence number `seq` (its pc, and its ROB index mod 32)
  function automatic uop_t mk(int seq, int fu, int p1, bit r1, int p2, bit r2, bit is_br = 0);
    uop_t u = '0;
    if (p1 >= NUM_PREGS || p2 >= NUM_PREGS) $fatal(1, "testbench bug: p%0d/p%0d does not exist", p1, p2);
    u.d.pc       = word_t'(seq);
    u.d.fu       = fu_t'(fu);
    u.rob_idx    = rob_idx_t'(seq % ROB_DEPTH);
    u.prs1       = preg_t'(p1);
    u.prs2       = preg_t'(p2);
    u.prs1_ready = r1;
    u.prs2_ready = r2;
    u.prd        = preg_t'($urandom);
    u.d.is_branch = is_br && fu == int'(FU_ALU);
    return u;
  endfunction

  // ---- One cycle ------------------------------------------------------------------
  // iv/u:   uop offered by dispatch in slot 0; iv2/u2: in slot 1 (WIDTH > 1)
  // fr:     fu_ready
  // cdb_p:  register broadcast on the CDB (-1: none); cdb_wr = 0 for a branch/store packet
  // cdb_p2: register broadcast on bus 1 (WIDTH > 1; -1: none)
  int got_seq [NUM_UNITS];        // uop issued to each unit in the last step (-1: none)
  bit got_taken [NUM_UNITS];      // ... and the unit took it

  // brk:    a branch resolves, with sequence number brk (-1: none); bad: mispredicted
  int n_killed;
  int n_ins;                      // uops the last step() inserted

  task automatic step(bit iv, uop_t u, logic [NUM_UNITS-1:0] fr = '1,
                      int cdb_p = -1, bit cdb_wr = 1, int brk = -1, bit bad = 1, int cdb_p2 = -1,
                      bit iv2 = 0, uop_t u2 = '0);
    bit cw, cw2, room, room2;
    int best [NUM_UNITS];

    @(negedge clk);
    if (iv2 && (WIDTH < 2 || !iv)) fail("testbench bug: slot 1 without slot 0, or at WIDTH 1");
    in_valid    = '0;
    in          = '0;
    in_valid[0] = iv;
    in[0]       = u;
    if (WIDTH > 1) begin
      in_valid[1 % WIDTH] = iv2;
      in[1 % WIDTH]       = u2;
    end
    fu_ready = fr;
    rob_head = rob_idx_t'(head_seq % ROB_DEPTH);
    cdb      = '0;
    cw       = (cdb_p >= 0) && cdb_wr;
    if (cdb_p >= 0) begin
      cdb[0].valid     = 1'b1;
      cdb[0].writes_rd = cdb_wr;
      cdb[0].prd       = preg_t'(cdb_p);
    end
    cw2 = (cdb_p2 >= 0);
    if (cw2 && WIDTH < 2) fail("testbench bug: bus 1 at WIDTH 1");
    if (cw2) begin
      cdb[1 % WIDTH].valid     = 1'b1;
      cdb[1 % WIDTH].writes_rd = 1'b1;
      cdb[1 % WIDTH].prd       = preg_t'(cdb_p2);
    end
    br = '0;
    if (brk >= 0) begin
      br.valid      = 1'b1;
      br.mispredict = bad;
      br.rob_idx    = rob_idx_t'(brk % ROB_DEPTH);
    end
    #1;

    // ---- Check
    room  = (m_seq.size() < IQ_DEPTH);
    room2 = (m_seq.size() + 1 < IQ_DEPTH);
    checks++;
    if (in_ready[0] !== room) fail($sformatf("in_ready[0]=%0d with %0d entries", in_ready[0], m_seq.size()));
    if (WIDTH > 1) begin
      checks++;
      if (in_ready[1 % WIDTH] !== room2)
        fail($sformatf("in_ready[1]=%0d with %0d entries", in_ready[1 % WIDTH], m_seq.size()));
    end

    for (int f = 0; f < NUM_UNITS; f++) begin
      best[f] = -1;                                       // index into the model
      for (int i = 0; i < m_seq.size(); i++)
        if (m_fu[i] == f
            && (m_r1[i] || (cw && cdb_p == m_p1[i]) || (cw2 && cdb_p2 == m_p1[i]))
            && (m_r2[i] || (cw && cdb_p == m_p2[i]) || (cw2 && cdb_p2 == m_p2[i]))
            && (best[f] < 0 || m_seq[i] < m_seq[best[f]]))
          best[f] = i;
      checks++;
      if (issue_valid[f] !== (best[f] >= 0))
        fail($sformatf("unit %0d: issue_valid=%0d, expected %0d (issued uop %0d, p%0d/p%0d)",
                       f, issue_valid[f], best[f] >= 0, issue_uop[f].d.pc, issue_uop[f].prs1, issue_uop[f].prs2));
      else if (best[f] >= 0) begin
        if (int'(issue_uop[f].d.pc) != m_seq[best[f]])
          fail($sformatf("unit %0d: issued uop %0d, expected the oldest ready, uop %0d",
                         f, issue_uop[f].d.pc, m_seq[best[f]]));
        if (unit_of(issue_uop[f], WIDTH) != f)
          fail($sformatf("unit %0d: issued a uop for unit %0d", f, unit_of(issue_uop[f], WIDTH)));
        if (issue_uop[f].d.is_branch && f != int'(FU_ALU))
          fail($sformatf("unit %0d: a branch issued outside ALU 0", f));
        if (!issue_uop[f].prs1_ready || !issue_uop[f].prs2_ready)
          fail($sformatf("unit %0d: issued uop with ready bits not set", f));
      end
      got_seq[f]   = (best[f] >= 0) ? m_seq[best[f]] : -1;
      got_taken[f] = (best[f] >= 0) && fr[f];
    end

    // ---- What the edge does
    for (int i = 0; i < m_seq.size(); i++) begin           // wakeup
      if ((cw && cdb_p == m_p1[i]) || (cw2 && cdb_p2 == m_p1[i])) m_r1[i] = 1'b1;
      if ((cw && cdb_p == m_p2[i]) || (cw2 && cdb_p2 == m_p2[i])) m_r2[i] = 1'b1;
    end
    for (int f = 0; f < NUM_UNITS; f++)                     // issue
      if (got_taken[f]) begin
        int k = -1;
        for (int i = 0; i < m_seq.size(); i++) if (m_seq[i] == got_seq[f]) k = i;
        m_seq.delete(k);  m_fu.delete(k);  m_p1.delete(k);  m_p2.delete(k);
        m_r1.delete(k);   m_r2.delete(k);
      end
    if (brk >= 0 && bad) begin                              // misprediction: younger ones go
      for (int i = m_seq.size() - 1; i >= 0; i--)
        if (m_seq[i] > brk) begin
          m_seq.delete(i);  m_fu.delete(i);  m_p1.delete(i);  m_p2.delete(i);
          m_r1.delete(i);   m_r2.delete(i);
          n_killed++;
        end
      next_seq = brk + 1;                                   // the ROB tail moves back too
    end
    n_ins = 0;
    if (iv && room) begin                                   // insert
      m_push(u);
      n_ins = 1;
      if (iv2 && room2) begin m_push(u2); n_ins = 2; end
    end
  endtask

  function automatic void m_push(uop_t u);
    m_seq.push_back(int'(u.d.pc));
    m_fu.push_back(unit_of(u, WIDTH));
    m_p1.push_back(int'(u.prs1));
    m_p2.push_back(int'(u.prs2));
    m_r1.push_back(u.prs1_ready);
    m_r2.push_back(u.prs2_ready);
  endfunction

  // Offer the next uop in program order
  task automatic insert(int fu, int p1, bit r1, int p2, bit r2,
                        logic [NUM_UNITS-1:0] fr = '1, int cdb_p = -1, bit cdb_wr = 1, bit is_br = 0);
    step(1, mk(next_seq, fu, p1, r1, p2, r2, is_br), fr, cdb_p, cdb_wr);
    next_seq++;
  endtask

  task automatic idle(logic [NUM_UNITS-1:0] fr = '1, int cdb_p = -1, bit cdb_wr = 1, int cdb_p2 = -1);
    step(0, '0, fr, cdb_p, cdb_wr, -1, 1, cdb_p2);
  endtask

  task automatic expect_issue(int f, int seq, string what);
    checks++;
    if (got_seq[f] != seq) fail($sformatf("%s: unit %0d issued uop %0d, expected %0d", what, f, got_seq[f], seq));
  endtask

  task automatic do_reset();
    @(negedge clk);
    rst = 1'b1;
    in_valid = '0;  cdb = '0;
    @(negedge clk);
    rst = 1'b0;
    model_reset();
  endtask

  localparam logic [NUM_UNITS-1:0] NONE = '0;
  localparam logic [NUM_UNITS-1:0] ALL  = '1;
  localparam int ALU = int'(FU_ALU);
  localparam int MUL = int'(FU_MUL);

  int s0, s1, s2, rk;
  int n_issue, n_busy, n_full, n_wrap, n_both_alus, n_bus1, n_pair;

  initial begin
    finished = 0;  errors = 0;  checks = 0;
    rst = 1'b1;
    in_valid = '0;  in = '0;  cdb = '0;  br = '0;  rob_head = '0;  fu_ready = '1;
    model_reset();
    repeat (2) @(negedge clk);
    rst = 1'b0;

    if (WIDTH == 1) begin                             // sections 1-7 expect one ALU
    // ---- 1. After reset ----------------------------------------------------------
    idle();

    // ---- 2. Ready on insert: issues the next cycle, not the same one ---------------
    s0 = next_seq;
    insert(ALU, 1, 1, 2, 1);
    expect_issue(ALU, -1, "ready uop on its insert cycle");
    idle();
    expect_issue(ALU, s0, "ready uop the cycle after insert");

    // ---- 3. Wakeup ----------------------------------------------------------------------
    s0 = next_seq;
    insert(ALU, 40, 0, 2, 1);                         // waits for p40
    idle();
    expect_issue(ALU, -1, "waiting for p40");
    idle(ALL, 40, 0);                                 // branch packet naming p40: no wakeup
    expect_issue(ALU, -1, "writes_rd = 0 must not wake");
    idle(ALL, 40);                                    // p40 broadcast: issues this very cycle
    expect_issue(ALU, s0, "issue in the same cycle as the broadcast");

    s0 = next_seq;
    insert(ALU, 41, 0, 42, 0);
    idle(NONE, 41);                                   // one source arrives, unit busy anyway
    idle(NONE, 42);                                   // both ready now, unit still busy
    expect_issue(ALU, s0, "ready, offered while the unit is busy");
    idle(NONE);
    expect_issue(ALU, s0, "busy unit: the uop stays and is offered again");
    idle();
    expect_issue(ALU, s0, "unit free: taken");
    idle();
    expect_issue(ALU, -1, "gone after it was taken");

    // ---- 4. Oldest first, not lowest entry first ---------------------------------------
    // Fill entries 0..2, free entry 0, then put a younger uop into entry 0.
    s0 = next_seq;
    insert(MUL, 1, 1, 1, 1, NONE);                    // entry 0, ready, MUL kept busy
    s1 = next_seq;
    insert(ALU, 50, 0, 1, 1, NONE);                   // entry 1, waits for p50
    insert(ALU, 51, 0, 1, 1, NONE);                   // entry 2, waits for p51
    idle(NUM_UNITS'(4'b0010));                                    // MUL takes entry 0
    s2 = next_seq;
    insert(ALU, 50, 0, 1, 1, NONE);                   // younger, also waits for p50: goes into entry 0
    idle(NONE, 50);                                   // both s1 (entry 1) and s2 (entry 0) ready
    expect_issue(ALU, s1, "older uop in a higher entry wins");
    idle();                                           // ALU free: takes s1
    expect_issue(ALU, s1, "older uop taken once the ALU is free");
    idle();
    expect_issue(ALU, s2, "then the younger one");
    idle(ALL, 51);
    repeat (2) idle();

    // Across the wrap: head at 28, uops with ROB index 30 and 1
    do_reset();
    head_seq = 28;  next_seq = 30;
    s0 = next_seq;  insert(ALU, 60, 0, 1, 1);         // ROB 30
    next_seq = 33;
    s1 = next_seq;  insert(ALU, 60, 0, 1, 1);         // ROB 1 (seq 33): younger
    idle(ALL, 60);
    expect_issue(ALU, s0, "wrap: ROB index 30 is older than 1 when the head is 28");
    idle();
    expect_issue(ALU, s1, "wrap: then ROB index 1");
    idle();

    // ---- 5. One per unit per cycle; different units together ---------------------------
    s0 = next_seq;  insert(ALU, 1, 1, 1, 1, NONE);
    s1 = next_seq;  insert(ALU, 1, 1, 1, 1, NONE);
    s2 = next_seq;  insert(MUL, 1, 1, 1, 1, NONE);
    idle();
    expect_issue(ALU, s0, "two ready ALU uops: the older goes first");
    expect_issue(MUL, s2, "and the MUL uop goes in the same cycle");
    idle();
    expect_issue(ALU, s1, "the second ALU uop goes the next cycle");
    idle();

    // ---- 6. Full -------------------------------------------------------------------------
    for (int i = 0; i < IQ_DEPTH; i++) insert(ALU, 62, 0, 1, 1);
    s0 = next_seq;
    insert(ALU, 1, 1, 1, 1);                          // refused (step checks in_ready)
    idle(ALL, 62);                                    // all 16 wake; one issues per cycle
    for (int i = 0; i < IQ_DEPTH; i++) idle();
    checks++;
    if (m_seq.size() != 0) fail("full queue did not drain");

    // ---- 7. Misprediction ---------------------------------------------------------------
    //    head at 26: six waiting uops with ROB indices 28..33 (33 wraps to 1)
    do_reset();
    head_seq = 26;  next_seq = 28;
    for (int i = 0; i < 6; i++) insert(i % 2 == 0 ? ALU : MUL, 63, 0, 1, 1);
    step(0, '0, ALL, -1, 1, 30);                          // the branch at 30 mispredicts
    checks++;
    if (m_seq.size() != 3) fail($sformatf("misprediction: %0d left, expected 3", m_seq.size()));
    idle(ALL, 63);                                        // the three left wake and issue
    for (int i = 0; i < 4; i++) idle();
    checks++;
    if (m_seq.size() != 0) fail("misprediction: the older uops did not all issue");
    //    a younger uop issuing in the mispredict cycle still goes; the rest are dropped
    s0 = next_seq;  insert(ALU, 1, 1, 1, 1, NONE);         // ready, ALU kept busy
    s1 = next_seq;  insert(ALU, 1, 1, 1, 1, NONE);
    step(0, '0, ALL, -1, 1, s0 - 1);                      // both younger; s0 issues as it resolves
    expect_issue(ALU, s0, "younger uop issuing in the mispredict cycle");
    idle();
    expect_issue(ALU, -1, "the other younger uop was not dropped");
    //    a correct prediction drops nothing
    s0 = next_seq;  insert(ALU, 61, 0, 1, 1);
    s1 = next_seq;  insert(ALU, 61, 0, 1, 1);
    step(0, '0, ALL, -1, 1, s0 - 1, 0);
    checks++;
    if (m_seq.size() != 2) fail("correct prediction: something was dropped");
    idle(ALL, 61);
    repeat (3) idle();
    end

    // ---- 9. Two ALUs, two buses ---------------------------------------------------------
    if (WIDTH > 1) begin
      do_reset();
      //    consecutive ALU uops: even ROB index to ALU 0, odd to ALU 1, together
      s0 = next_seq;  insert(ALU, 1, 1, 1, 1, NONE);    // ROB 0
      s1 = next_seq;  insert(ALU, 1, 1, 1, 1, NONE);    // ROB 1
      idle();
      expect_issue(ALU, s0, "even ROB index: ALU 0");
      expect_issue(ALU1, s1, "odd ROB index: ALU 1, in the same cycle");
      //    branches go to ALU 0 whatever their ROB index
      s0 = next_seq;  insert(ALU, 1, 1, 1, 1, NONE, -1, 1, 1);   // ROB 2, branch
      s1 = next_seq;  insert(ALU, 1, 1, 1, 1, NONE, -1, 1, 1);   // ROB 3, branch
      idle();
      expect_issue(ALU, s0, "branch at an even index: ALU 0");
      expect_issue(ALU1, -1, "a branch never goes to ALU 1");
      idle();
      expect_issue(ALU, s1, "branch at an odd index: ALU 0 too, the next cycle");
      idle();
      //    wakeup from bus 1 alone, and from both buses in one cycle
      s0 = next_seq;  insert(ALU, 40, 0, 2, 1);
      idle(ALL, -1, 1, 40);
      expect_issue(ALU, s0, "woken by bus 1: issues that cycle");
      s0 = next_seq;  insert(MUL, 41, 0, 42, 0);
      idle(ALL, 41, 1, 42);
      expect_issue(MUL, s0, "two sources woken by the two buses in one cycle");
      idle();

      // Two inserts in one cycle: both go in, and issue the next cycle on the two ALUs
      s0 = next_seq;
      step(1, mk(s0, ALU, 1, 1, 1, 1), NONE, -1, 1, -1, 1, -1, 1, mk(s0 + 1, ALU, 1, 1, 1, 1));
      next_seq += 2;
      checks++;
      if (n_ins != 2) fail("two inserts in one cycle: both should go in");
      idle();
      expect_issue(unit_of(mk(s0, ALU, 1, 1, 1, 1), WIDTH), s0, "pair inserted together: older one");
      expect_issue(unit_of(mk(s0 + 1, ALU, 1, 1, 1, 1), WIDTH), s0 + 1, "pair inserted together: younger one, on the other ALU");
      idle();

      // With one entry free, only slot 0 goes in (step checks in_ready per slot)
      for (int i = 0; i < IQ_DEPTH - 1; i++) insert(MUL, 62, 0, 1, 1, NONE);
      s0 = next_seq;
      step(1, mk(s0, ALU, 1, 1, 1, 1), NONE, -1, 1, -1, 1, -1, 1, mk(s0 + 1, ALU, 1, 1, 1, 1));
      next_seq += 1;                               // the second goes again next time
      checks++;
      if (n_ins != 1) fail("one entry free: only slot 0 should go in");
      idle(ALL);
      expect_issue(unit_of(mk(s0, ALU, 1, 1, 1, 1), WIDTH), s0, "one entry free: slot 0's uop issues");
    end

    // ---- 8. Random -------------------------------------------------------------------------
    do_reset();
    for (int cyc = 0; cyc < 10000 && errors < 10; cyc++) begin
      logic [NUM_UNITS-1:0] fr;
      int cp, cp2, oldest, brk;
      bit cwr, iv, iv2, bad;

      // The ROB head advances now and then, never past the oldest uop still queued
      oldest = next_seq;
      for (int i = 0; i < m_seq.size(); i++) if (m_seq[i] < oldest) oldest = m_seq[i];
      if (head_seq < oldest && $urandom_range(0, 1) == 1)
        head_seq += $urandom_range(1, oldest - head_seq);
      if (head_seq % ROB_DEPTH > (next_seq - 1) % ROB_DEPTH && m_seq.size() > 1) n_wrap++;

      // Broadcast a register some entry waits for, sometimes a random one or a branch packet
      cp = -1;
      if ($urandom_range(0, 1) == 1) begin
        if (m_seq.size() > 0 && $urandom_range(0, 3) != 0) begin
          rk = $urandom_range(0, m_seq.size() - 1);
          cp = ($urandom_range(0, 1) == 1) ? m_p1[rk] : m_p2[rk];
        end else cp = $urandom_range(1, 15);
      end
      cwr = ($urandom_range(0, 5) != 0);
      cp2 = -1;                                         // bus 1
      if (WIDTH > 1 && $urandom_range(0, 1) == 1) begin
        if (m_seq.size() > 0 && $urandom_range(0, 3) != 0) begin
          rk = $urandom_range(0, m_seq.size() - 1);
          cp2 = ($urandom_range(0, 1) == 1) ? m_p1[rk] : m_p2[rk];
        end else cp2 = $urandom_range(1, 15);
        if (cp2 == cp) cp2 = -1;
        n_bus1 += int'(cp2 >= 0);
      end

      fr = NUM_UNITS'($urandom);
      // Like the ROB, never more than ROB_DEPTH uops in flight from the head
      iv  = ($urandom_range(0, 2) != 0) && (next_seq - head_seq < ROB_DEPTH);
      iv2 = WIDTH > 1 && iv && $urandom_range(0, 1) == 1 && (next_seq + 1 - head_seq < ROB_DEPTH);

      // Now and then a branch between the head and the newest uop resolves.
      // Nothing is dispatched in a mispredict cycle (core_top holds it back).
      brk = -1;
      if (next_seq > head_seq && $urandom_range(0, 15) == 0) begin
        brk = $urandom_range(head_seq, next_seq - 1);
        bad = ($urandom_range(0, 3) != 0);
        if (bad) begin iv = 1'b0; iv2 = 1'b0; end
      end

      if (iv && m_seq.size() == IQ_DEPTH) n_full++;
      step(iv, mk(next_seq, ($urandom_range(0, 1) == 1) ? ALU : $urandom_range(0, NUM_FUS - 1),
                  $urandom_range(1, 15), 1'($urandom_range(0, 2) == 0),
                  $urandom_range(1, 15), 1'($urandom_range(0, 2) == 0),
                  1'($urandom_range(0, 3) == 0)),
           fr, cp, cwr, brk, bad, cp2, iv2,
           mk(next_seq + 1, ($urandom_range(0, 1) == 1) ? ALU : $urandom_range(0, NUM_FUS - 1),
              $urandom_range(1, 15), 1'($urandom_range(0, 2) == 0),
              $urandom_range(1, 15), 1'($urandom_range(0, 2) == 0),
              1'($urandom_range(0, 3) == 0)));
      if (WIDTH > 1 && got_taken[int'(FU_ALU)] && got_taken[ALU1]) n_both_alus++;
      next_seq += n_ins;
      n_pair   += int'(n_ins == 2);
      for (int f = 0; f < NUM_UNITS; f++) begin
        n_issue += int'(got_taken[f]);
        n_busy  += int'(got_seq[f] >= 0 && !got_taken[f]);
      end
    end

    $display("WIDTH=%0d random: %0d issued, %0d offered to a busy unit, %0d inserts refused (full), %0d cycles with the ROB wrapped, %0d dropped by mispredictions, %0d cycles both ALUs issued, %0d results on bus 1, %0d double inserts",
             WIDTH, n_issue, n_busy, n_full, n_wrap, n_killed, n_both_alus, n_bus1, n_pair);
    if (WIDTH > 1) begin
      checks++;
      if (n_both_alus < 100 || n_bus1 < 1000 || n_pair < 500)
        fail("random: too few cycles with both ALUs, bus 1 results or double inserts");
    end
    finished = 1;
  end

endmodule
/* verilator lint_on DECLFILENAME */

module issue_queue_tb;
  logic clk;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  bit done1, done2;
  int err1, err2, chk1, chk2;

  issue_queue_tester #(.WIDTH(1)) w1 (.clk(clk), .finished(done1), .errors(err1), .checks(chk1));
  issue_queue_tester #(.WIDTH(2)) w2 (.clk(clk), .finished(done2), .errors(err2), .checks(chk2));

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
