// issue_queue_tb.sv
// Unit test for the issue queue. Run with: make unit UNIT=issue_queue
//
// Every cycle goes through step(), which drives the inputs and checks in_ready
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
//   8. 5000 random cycles, with branches
//
// Inputs change on the falling edge; outputs are checked just after.

module issue_queue_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic               in_valid, in_ready;
  uop_t               in;
  cdb_t               cdb;
  br_resolve_t        br;
  rob_idx_t           rob_head;
  logic [NUM_FUS-1:0] fu_ready, issue_valid;
  uop_t               issue_uop [NUM_FUS];

  issue_queue dut (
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

  int errors = 0;
  int checks = 0;

  task automatic fail(string msg);
    $display("FAIL %s", msg);
    errors++;
  endtask

  // ---- Model ----------------------------------------------------------------
  int m_seq [$];                  // uops in the queue (any order)
  int m_fu  [$];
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
  function automatic uop_t mk(int seq, int fu, int p1, bit r1, int p2, bit r2);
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
    return u;
  endfunction

  // ---- One cycle ------------------------------------------------------------------
  // iv/u:   uop offered by dispatch
  // fr:     fu_ready
  // cdb_p:  register broadcast on the CDB (-1: none); cdb_wr = 0 for a branch/store packet
  int got_seq [NUM_FUS];          // uop issued to each unit in the last step (-1: none)
  bit got_taken [NUM_FUS];        // ... and the unit took it

  // brk:    a branch resolves, with sequence number brk (-1: none); bad: mispredicted
  int n_killed;

  task automatic step(bit iv, uop_t u, logic [NUM_FUS-1:0] fr = '1,
                      int cdb_p = -1, bit cdb_wr = 1, int brk = -1, bit bad = 1);
    bit cw, room;
    int best [NUM_FUS];

    @(negedge clk);
    in_valid = iv;
    in       = u;
    fu_ready = fr;
    rob_head = rob_idx_t'(head_seq % ROB_DEPTH);
    cdb      = '0;
    cw       = (cdb_p >= 0) && cdb_wr;
    if (cdb_p >= 0) begin
      cdb.valid     = 1'b1;
      cdb.writes_rd = cdb_wr;
      cdb.prd       = preg_t'(cdb_p);
    end
    br = '0;
    if (brk >= 0) begin
      br.valid      = 1'b1;
      br.mispredict = bad;
      br.rob_idx    = rob_idx_t'(brk % ROB_DEPTH);
    end
    #1;

    // ---- Check
    room = (m_seq.size() < IQ_DEPTH);
    checks++;
    if (in_ready !== room) fail($sformatf("in_ready=%0d with %0d entries", in_ready, m_seq.size()));

    for (int f = 0; f < NUM_FUS; f++) begin
      best[f] = -1;                                       // index into the model
      for (int i = 0; i < m_seq.size(); i++)
        if (m_fu[i] == f
            && (m_r1[i] || (cw && cdb_p == m_p1[i]))
            && (m_r2[i] || (cw && cdb_p == m_p2[i]))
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
        if (issue_uop[f].d.fu != fu_t'(f))
          fail($sformatf("unit %0d: issued a uop for unit %0d", f, issue_uop[f].d.fu));
        if (!issue_uop[f].prs1_ready || !issue_uop[f].prs2_ready)
          fail($sformatf("unit %0d: issued uop with ready bits not set", f));
      end
      got_seq[f]   = (best[f] >= 0) ? m_seq[best[f]] : -1;
      got_taken[f] = (best[f] >= 0) && fr[f];
    end

    // ---- What the edge does
    for (int i = 0; i < m_seq.size(); i++) begin           // wakeup
      if (cw && cdb_p == m_p1[i]) m_r1[i] = 1'b1;
      if (cw && cdb_p == m_p2[i]) m_r2[i] = 1'b1;
    end
    for (int f = 0; f < NUM_FUS; f++)                       // issue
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
    if (iv && room) begin                                   // insert
      m_seq.push_back(int'(u.d.pc));
      m_fu.push_back(int'(u.d.fu));
      m_p1.push_back(int'(u.prs1));
      m_p2.push_back(int'(u.prs2));
      m_r1.push_back(u.prs1_ready);
      m_r2.push_back(u.prs2_ready);
    end
  endtask

  // Offer the next uop in program order
  task automatic insert(int fu, int p1, bit r1, int p2, bit r2,
                        logic [NUM_FUS-1:0] fr = '1, int cdb_p = -1, bit cdb_wr = 1);
    step(1, mk(next_seq, fu, p1, r1, p2, r2), fr, cdb_p, cdb_wr);
    next_seq++;
  endtask

  task automatic idle(logic [NUM_FUS-1:0] fr = '1, int cdb_p = -1, bit cdb_wr = 1);
    step(0, '0, fr, cdb_p, cdb_wr);
  endtask

  task automatic expect_issue(int f, int seq, string what);
    checks++;
    if (got_seq[f] != seq) fail($sformatf("%s: unit %0d issued uop %0d, expected %0d", what, f, got_seq[f], seq));
  endtask

  task automatic do_reset();
    @(negedge clk);
    rst = 1'b1;
    in_valid = 1'b0;  cdb = '0;
    @(negedge clk);
    rst = 1'b0;
    model_reset();
  endtask

  localparam logic [NUM_FUS-1:0] NONE = '0;
  localparam logic [NUM_FUS-1:0] ALL  = '1;
  localparam int ALU = int'(FU_ALU);
  localparam int MUL = int'(FU_MUL);

  int s0, s1, s2, rk;
  int n_issue, n_busy, n_full, n_wrap;

  initial begin
    rst = 1'b1;
    in_valid = 1'b0;  in = '0;  cdb = '0;  br = '0;  rob_head = '0;  fu_ready = '1;
    model_reset();
    repeat (2) @(negedge clk);
    rst = 1'b0;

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
    idle(4'b0010);                                    // MUL takes entry 0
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

    // ---- 8. Random -------------------------------------------------------------------------
    do_reset();
    for (int cyc = 0; cyc < 5000 && errors < 10; cyc++) begin
      logic [NUM_FUS-1:0] fr;
      int cp, oldest, brk;
      bit cwr, iv, bad;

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

      fr = 4'($urandom);
      // Like the ROB, never more than ROB_DEPTH uops in flight from the head
      iv = ($urandom_range(0, 2) != 0) && (next_seq - head_seq < ROB_DEPTH);

      // Now and then a branch between the head and the newest uop resolves.
      // Nothing is dispatched in a mispredict cycle (core_top holds it back).
      brk = -1;
      if (next_seq > head_seq && $urandom_range(0, 15) == 0) begin
        brk = $urandom_range(head_seq, next_seq - 1);
        bad = ($urandom_range(0, 3) != 0);
        if (bad) iv = 1'b0;
      end

      if (iv && m_seq.size() == IQ_DEPTH) n_full++;
      step(iv, mk(next_seq, $urandom_range(0, NUM_FUS - 1),
                  $urandom_range(1, 15), 1'($urandom_range(0, 2) == 0),
                  $urandom_range(1, 15), 1'($urandom_range(0, 2) == 0)),
           fr, cp, cwr, brk, bad);
      if (iv && m_seq.size() > 0 && m_seq[m_seq.size() - 1] == next_seq) next_seq++;
      for (int f = 0; f < NUM_FUS; f++) begin
        n_issue += int'(got_taken[f]);
        n_busy  += int'(got_seq[f] >= 0 && !got_taken[f]);
      end
    end

    if (errors == 0) begin
      $display("random: %0d issued, %0d offered to a busy unit, %0d inserts refused (full), %0d cycles with the ROB wrapped, %0d dropped by mispredictions",
               n_issue, n_busy, n_full, n_wrap, n_killed);
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
