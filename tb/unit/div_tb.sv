// div_tb.sv
// Unit test for the iterative divider. Run with: make unit UNIT=div
//
// Every cycle goes through step(), which drives the inputs and checks the
// outputs against a model of the divider: idle, busy until a due cycle, or
// done with a result waiting for the CDB. Expected results come from the
// RISC-V rules computed with 64-bit arithmetic (not the magnitude-and-sign
// method the design uses).
//
// Checked every cycle:
//   - out_valid exactly 33 cycles after an operation is taken, and until the
//     CDB takes the result; the result does not change while it waits
//   - value, prd, writes_rd and rob_idx of each result
//   - in_ready = idle, or done with the result leaving this cycle
//   - a flush drops the operation, whether busy, done, or taken that cycle
//   - a misprediction drops the operation if it is younger than the branch (by
//     ROB index from rob_head), whether busy, done and waiting, or taken that
//     cycle; an older one finishes; a result leaving that cycle still leaves
//
//   1. div, divu, rem, remu on every pair of edge operands: 0, 1, 2, -1,
//      2^31 - 1, -2^31, -2^31 + 1, 7, -7 (divide by zero, overflow, signs)
//   2. Back to back: a new operation starts in the cycle the result leaves
//   3. CDB stall: the result waits, unchanged, and no new operation is taken
//   4. Flush while busy, while done, and in the cycle an operation is taken
//   5. Misprediction: a younger operation dropped while busy, while done, and
//      in the cycle it is taken; an older one finishes; a correct branch drops
//      nothing
//   6. 20000 random cycles: operands of every size, CDB stalls, flushes and
//      branches; then
//      3000 more random operations back to back, and a reset mid-operation
//
// Inputs change on the falling edge; outputs are checked just after, before
// the rising edge.

module div_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic  in_valid, in_ready, out_valid, out_ready, flush;
  br_resolve_t br;
  rob_idx_t    rob_head;
  uop_t  uop;
  word_t rs1_val, rs2_val;
  cdb_t  out;

  div dut (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (in_valid),
    .in_ready  (in_ready),
    .uop       (uop),
    .rs1_val   (rs1_val),
    .rs2_val   (rs2_val),
    .out_valid (out_valid),
    .out_ready (out_ready),
    .out       (out),
    .br        (br),
    .rob_head  (rob_head),
    .flush     (flush)
  );

  localparam int LATENCY = 33;    // taken in cycle c -> out_valid from cycle c + 33

  int errors = 0;
  int checks = 0;
  int cyc    = 0;

  task automatic fail(string msg);
    $display("FAIL [cycle %0d] %s", cyc, msg);
    errors++;
  endtask

  task automatic check(bit ok, string msg);
    checks++;
    if (!ok) fail(msg);
  endtask

  // ---- Reference ------------------------------------------------------------------
  function automatic word_t model(logic [2:0] f3, word_t a, word_t b);
    longint sa, sb;
    sa = longint'(signed'(a));
    sb = longint'(signed'(b));
    case (f3)
      3'b100:  if (b == 0) return '1;                                   // div
               else if (a == 32'h8000_0000 && b == '1) return a;        //   overflow
               else return word_t'(sa / sb);                            //   rounds toward zero
      3'b101:  return (b == 0) ? '1 : a / b;                            // divu
      3'b110:  if (b == 0) return a;                                    // rem
               else if (a == 32'h8000_0000 && b == '1) return '0;
               else return word_t'(sa % sb);                            //   sign of the dividend
      default: return (b == 0) ? a : a % b;                             // remu
    endcase
  endfunction

  // ---- Model of the divider ----------------------------------------------------------
  typedef enum {M_IDLE, M_BUSY, M_DONE} mstate_t;

  mstate_t  m_state;
  int       m_due;                // cycle the result appears
  word_t    m_value;
  logic     m_wr;
  preg_t    m_prd;
  rob_idx_t m_rob;
  int       m_t;                  // its tag (program order; rob_idx = tag mod 32)
  string    m_what;
  bit       held;                 // last cycle: out_valid and not taken
  cdb_t     held_out;
  int       tag, n_out, n_stall, n_flushed, n_killed;

  function automatic uop_t mk(logic [2:0] f3, bit wr);
    uop_t u;
    u             = '0;
    u.d.fu        = FU_DIV;
    u.d.funct3    = f3;
    u.d.writes_rd = wr;
    u.prd         = wr ? preg_t'(7 * tag + 3) : '0;     // differs from rob_idx, so a mix-up shows
    u.rob_idx     = rob_idx_t'(tag);
    return u;
  endfunction

  // ---- One cycle ----------------------------------------------------------------------
  // iv: offer an operation; ordy: the CDB takes a result; fl: flush;
  // brk: a branch resolves at program position (tag) brk (-1: none); bad: mispredicted.
  // Returns whether the divider took the operation (it may be dropped at once).
  task automatic step(output bit took, input bit iv = 0, logic [2:0] f3 = 3'b100,
                      word_t a = 0, word_t b = 0, bit ordy = 1, bit fl = 0, bit wr = 1,
                      int brk = -1, bit bad = 1);
    int    cur, new_t;
    bit    leaving;
    string names [4];
    names = '{"div", "divu", "rem", "remu"};

    @(negedge clk);
    cyc++;
    if (cyc > 400000) $fatal(1, "runaway: test stuck in a loop (model %s, errors %0d)", m_state.name(), errors);
    in_valid  = iv;
    uop       = mk(f3, wr);
    rs1_val   = a;
    rs2_val   = b;
    out_ready = ordy;
    flush     = fl;
    if (m_state == M_BUSY && cyc >= m_due) m_state = M_DONE;
    // The ROB head: the operation in the divider (or the next tag), or the
    // branch if that is older (the head is never younger than a branch)
    cur      = (m_state != M_IDLE) ? m_t : tag;
    rob_head = rob_idx_t'((brk >= 0 && brk < cur) ? brk : cur);
    br       = '0;
    if (brk >= 0) begin
      br.valid      = 1'b1;
      br.mispredict = bad;
      br.rob_idx    = rob_idx_t'(brk);
    end
    #1;

    // Outputs against the model
    check(out_valid == (m_state == M_DONE),
          $sformatf("out_valid %0d, model %s", out_valid, m_state.name()));
    check(in_ready == (m_state == M_IDLE || (m_state == M_DONE && ordy)),
          $sformatf("in_ready %0d, model %s, out_ready %0d", in_ready, m_state.name(), ordy));
    if (held) check(out_valid && out == held_out, "a result the CDB did not take changed or went away");
    if (out_valid && m_state == M_DONE) begin
      check(out.value == m_value, $sformatf("%s = %08x, expected %08x", m_what, out.value, m_value));
      check(out.writes_rd == m_wr && out.prd == m_prd && out.rob_idx == m_rob,
            $sformatf("%s: writes_rd %0d prd %0d rob %0d, expected %0d %0d %0d", m_what,
                      out.writes_rd, out.prd, out.rob_idx, m_wr, m_prd, m_rob));
    end
    if (out_valid && !ordy) n_stall++;

    // The clock edge
    took = iv && in_ready && !fl;
    held = out_valid && !ordy && !fl;
    held_out = out;
    new_t = tag;
    if (fl) begin
      if (m_state != M_IDLE || (iv && in_ready)) n_flushed++;
      m_state = M_IDLE;
    end else begin
      leaving = (m_state == M_DONE && ordy);
      if (leaving) begin
        m_state = M_IDLE;
        n_out++;
      end
      // Misprediction: an operation younger than the branch goes, unless it
      // is leaving this cycle
      if (brk >= 0 && bad && m_state != M_IDLE && m_t > brk) begin
        m_state = M_IDLE;
        held    = 1'b0;
        n_killed++;
      end
      if (took && brk >= 0 && bad && new_t > brk) begin
        n_killed++;
        tag++;
      end else if (took) begin
        m_state = M_BUSY;
        m_t     = new_t;
        m_due   = cyc + LATENCY;
        m_value = model(f3, a, b);
        m_wr    = wr;
        m_prd   = uop.prd;
        m_rob   = uop.rob_idx;
        m_what  = $sformatf("%s(%08x, %08x)", names[f3[1:0]], a, b);
        tag++;
      end
    end
  endtask

  // Offer one operation until it is taken, then wait for its result to leave
  task automatic one(logic [2:0] f3, word_t a, word_t b);
    bit t;
    t = 1'b0;
    while (!t) step(t, 1, f3, a, b);
    while (m_state != M_IDLE) step(t);
  endtask

  task automatic do_reset();
    @(negedge clk);
    rst       = 1'b1;
    in_valid  = 1'b0;
    out_ready = 1'b0;
    flush     = 1'b0;
    m_state   = M_IDLE;
    held      = 1'b0;
    br        = '0;
    rob_head  = '0;
    @(negedge clk);
    @(negedge clk);
    rst = 1'b0;
  endtask

  function automatic word_t rand_operand();
    case ($urandom_range(0, 3))
      0:       return edge_v[$urandom_range(0, 8)];
      1:       return $urandom >> $urandom_range(0, 31);     // any size
      2:       return -($urandom >> $urandom_range(0, 31));  // negative, any size
      default: return $urandom;
    endcase
  endfunction

  // ---- Tests --------------------------------------------------------------------------------
  word_t edge_v [9];
  bit    t;
  int    c0, n0;

  initial begin
    rst = 1'b1;
    tag = 0;  n_out = 0;  n_stall = 0;  n_flushed = 0;  n_killed = 0;
    edge_v = '{32'h0, 32'h1, 32'h2, 32'hffff_ffff, 32'h7fff_ffff, 32'h8000_0000,
               32'h8000_0001, 32'h7, 32'hffff_fff9};
    do_reset();

    // 1. Every operation on every pair of edge operands
    for (int f = 4; f < 8; f++)
      foreach (edge_v[i]) foreach (edge_v[j]) one(3'(f), edge_v[i], edge_v[j]);

    // 2. Back to back: always offering, the CDB always ready -> one result
    //    every 33 cycles, the next taken in the cycle the last one leaves
    n0 = n_out;
    c0 = cyc;
    while (n_out - n0 < 5) step(t, 1, 3'(4 + (n_out % 4)), $urandom, $urandom_range(1, 1000));
    check(cyc - c0 == 5 * LATENCY + 1, $sformatf("back to back: 5 results in %0d cycles, expected %0d",
                                                 cyc - c0, 5 * LATENCY + 1));
    while (m_state != M_IDLE) step(t);

    // 3. CDB stall: the result waits, and nothing new is taken meanwhile
    step(t, 1, 3'b100, -100, 7);
    while (m_state != M_DONE) step(t, 0, 3'b100, 0, 0, 0);   // CDB busy: the result waits
    for (int i = 0; i < 10; i++) begin
      step(t, 1, 3'b101, 5, 2, 0);
      check(!t, "stalled: took a new operation while the result waits");
    end
    while (m_state != M_IDLE) step(t);

    // 4. Flush while busy, while done, and in the cycle an operation is taken
    step(t, 1, 3'b110, 1000, 3);
    repeat (10) step(t);
    step(t, 0, 3'b100, 0, 0, 1, 1);                // busy -> dropped
    repeat (40) step(t);                           // nothing may come out
    step(t, 1, 3'b110, 1000, 3);
    while (m_state != M_DONE) step(t, 0, 3'b100, 0, 0, 0);   // CDB busy: the result waits
    step(t, 0, 3'b100, 0, 0, 0, 1);                // done, not taken -> dropped
    repeat (3) step(t);
    step(t, 1, 3'b111, 1000, 3, 1, 1);             // taken and flushed together
    repeat (40) step(t);
    one(3'b100, 32'h8000_0000, 32'hffff_ffff);     // and it still works
    begin                                           // writes_rd = 0 passes through
      bit tk;
      tk = 1'b0;
      while (!tk) step(tk, 1, 3'b100, 9, 3, 1, 0, 0);
      while (m_state != M_IDLE) step(tk);
    end

    // 5. Misprediction
    //    busy and younger: dropped, nothing comes out
    step(t, 1, 3'b100, 1000, 3);
    repeat (10) step(t);
    step(t, 0, 3'b100, 0, 0, 1, 0, 1, tag - 2);
    check(m_state == M_IDLE, "testbench: should be dropped");
    repeat (40) step(t);
    //    busy and older: finishes
    step(t, 1, 3'b101, 1000, 3);
    repeat (10) step(t);
    step(t, 0, 3'b100, 0, 0, 1, 0, 1, tag);
    while (m_state != M_IDLE) step(t);
    //    done, waiting for the CDB, younger: dropped
    step(t, 1, 3'b110, 1000, 3);
    while (m_state != M_DONE) step(t, 0, 3'b100, 0, 0, 0);
    step(t, 0, 3'b100, 0, 0, 0, 0, 1, tag - 2);
    repeat (5) step(t);
    //    done and leaving as the branch resolves: still leaves
    step(t, 1, 3'b110, 1000, 3);
    while (m_state != M_DONE) step(t, 0, 3'b100, 0, 0, 0);
    n0 = n_out;
    step(t, 0, 3'b100, 0, 0, 1, 0, 1, tag - 2);
    check(n_out == n0 + 1, "testbench: the leaving result should count");
    //    taken in the mispredict cycle, younger: dropped
    step(t, 1, 3'b111, 1000, 3, 1, 0, 1, tag - 1);
    check(t && m_state == M_IDLE, "testbench: should be taken and dropped");
    repeat (40) step(t);
    //    a correct prediction drops nothing
    step(t, 1, 3'b100, 1000, 3);
    step(t, 0, 3'b100, 0, 0, 1, 0, 1, tag - 2, 0);
    while (m_state != M_IDLE) step(t);

    // 6. Random: operands of every size, CDB stalls, flushes and branches
    for (int i = 0; i < 20000; i++) begin
      int brk;
      brk = ($urandom_range(0, 29) == 0) ? $urandom_range((m_state != M_IDLE) ? m_t - 1 : tag - 1, tag) : -1;
      step(t, $urandom_range(0, 3) != 0, 3'($urandom_range(4, 7)), rand_operand(), rand_operand(),
           $urandom_range(0, 3) != 0, $urandom_range(0, 299) == 0, $urandom_range(0, 7) != 0,
           brk, $urandom_range(0, 3) != 0);
    end
    while (m_state != M_IDLE) step(t);

    // More values: 3000 random operations, one after another
    for (int i = 0; i < 3000; i++) one(3'($urandom_range(4, 7)), rand_operand(), rand_operand());

    // Reset in the middle of an operation: nothing comes out afterwards
    step(t, 1, 3'b100, 100, 3);
    repeat (5) step(t);
    do_reset();
    repeat (40) step(t);

    if (errors == 0) begin
      $display("%0d results, %0d stall cycles, %0d dropped by flushes, %0d by mispredictions",
               n_out, n_stall, n_flushed, n_killed);
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
