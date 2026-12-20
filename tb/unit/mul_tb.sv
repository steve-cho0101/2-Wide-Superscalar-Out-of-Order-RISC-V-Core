// mul_tb.sv
// Unit test for the pipelined multiplier. Run with: make unit UNIT=mul
//
// Every cycle goes through step(), which drives the inputs and checks the
// outputs against a model: a queue of the multiplies in flight, in order, each
// with its expected result. The model computes results with 64-bit arithmetic
// per variant (not the 33-bit trick the design uses).
//
// Checked every cycle:
//   - each result comes out once, in order, with its value, prd, writes_rd and
//     rob_idx, exactly when it reaches stage 3 (3 cycles, plus any stall cycles)
//   - in_ready = !out_valid || out_ready; never more than 3 in flight
//   - a result the CDB does not take stays, unchanged, until it does
//   - a flush drops everything in flight, including what goes in that cycle
//   - a misprediction drops exactly the multiplies younger than the branch (by
//     ROB index from rob_head), in every stage, stalled or not, and the one
//     going in that cycle; older ones come out as usual. A correctly predicted
//     branch drops nothing
//
//   1. Every variant on edge operands: 0, 1, -1, 2^31 - 1, -2^31, and others
//   2. Latency and throughput: back to back, one result per cycle, each 3
//      cycles after it went in
//   3. CDB stall: the pipeline holds, refuses input, loses nothing
//   4. Flush with the pipeline full, and in the same cycle as an input
//   5. Misprediction with the pipeline full: the branch older than all, between
//      them (the older ones survive), younger than all (nothing dropped); with
//      the last stage stalled; with an input in the same cycle; a correct
//      branch; ROB indices wrapping from 31 to 0
//   6. 5000 random cycles: random input, CDB stalls, flushes, branches
//
// Inputs change on the falling edge; outputs are checked just after, before
// the rising edge.

module mul_tb;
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

  mul dut (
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

  // ---- Model ----------------------------------------------------------------------
  // The expected result, computed with 64-bit arithmetic for each variant
  function automatic word_t model(logic [2:0] f3, word_t a, word_t b);
    logic [63:0] p;
    case (f3[1:0])
      2'b00: p = {32'b0, a} * {32'b0, b};                               // mul: low half, any sign
      2'b01: p = 64'(longint'(signed'(a)) * longint'(signed'(b)));     // mulh
      2'b10: p = 64'(longint'(signed'(a)) * longint'({32'b0, b}));     // mulhsu
      default: p = {32'b0, a} * {32'b0, b};                             // mulhu
    endcase
    return (f3[1:0] == 2'b00) ? p[31:0] : p[63:32];
  endfunction

  typedef struct {
    word_t    value;
    logic     writes_rd;
    preg_t    prd;
    rob_idx_t rob_idx;
    int       st;                 // the stage it is in (1-3)
    int       t;                  // tag: program order (rob_idx = tag mod 32)
    string    what;
  } exp_t;

  exp_t  q [$];                   // in flight, oldest first
  bit    held;                    // last cycle: out_valid and not taken
  cdb_t  held_out;
  int    n_out, n_flushed, n_stall, n_killed, tag;

  function automatic uop_t mk(logic [2:0] f3, bit wr = 1);
    uop_t u;
    u             = '0;
    u.d.fu        = FU_MUL;
    u.d.funct3    = f3;
    u.d.writes_rd = wr;
    u.prd         = wr ? preg_t'(7 * tag + 3) : '0;     // differs from rob_idx, so a mix-up shows
    u.rob_idx     = rob_idx_t'(tag);
    return u;
  endfunction

  // ---- One cycle --------------------------------------------------------------------
  // iv: offer a multiply (f3, a, b); ordy: the CDB takes a result; fl: flush;
  // brk: a branch resolves, at program position (tag) brk (-1: none); bad: it mispredicted.
  task automatic step(bit iv = 0, logic [2:0] f3 = 0, word_t a = 0, word_t b = 0,
                      bit ordy = 1, bit fl = 0, bit wr = 1, int brk = -1, bit bad = 1);
    exp_t e, x;
    bit    kill_held;
    string names [4];
    names = '{"mul", "mulh", "mulhsu", "mulhu"};

    @(negedge clk);
    cyc++;
    in_valid  = iv;
    uop       = mk(f3, wr);
    rs1_val   = a;
    rs2_val   = b;
    out_ready = ordy;
    flush     = fl;
    // The ROB head: the oldest in flight here, or the branch if that is older
    // (in the core the head is never younger than an unresolved branch)
    rob_head  = rob_idx_t'((brk >= 0 && brk < ((q.size() > 0) ? q[0].t : tag)) ? brk
                           : ((q.size() > 0) ? q[0].t : tag));
    br        = '0;
    if (brk >= 0) begin
      br.valid      = 1'b1;
      br.mispredict = bad;
      br.rob_idx    = rob_idx_t'(brk);
    end
    #1;

    // Handshake rules
    check(in_ready == (!out_valid || out_ready),
          $sformatf("in_ready %0d with out_valid %0d out_ready %0d", in_ready, out_valid, out_ready));
    if (held) check(out_valid && out == held_out, "a result the CDB did not take changed or went away");
    check(out_valid == (q.size() > 0 && q[0].st == 3),
          $sformatf("out_valid %0d, but %0d in flight (oldest in stage %0d)",
                    out_valid, q.size(), q.size() > 0 ? q[0].st : 0));

    // A result taken by the CDB
    if (out_valid && out_ready && !fl) begin
      if (q.size() == 0) fail("a result with nothing in flight");
      else begin
        x = q.pop_front();
        check(out.value == x.value, $sformatf("%s = %08x, expected %08x", x.what, out.value, x.value));
        check(out.writes_rd == x.writes_rd && out.prd == x.prd && out.rob_idx == x.rob_idx,
              $sformatf("%s: writes_rd %0d prd %0d rob %0d, expected %0d %0d %0d", x.what,
                        out.writes_rd, out.prd, out.rob_idx, x.writes_rd, x.prd, x.rob_idx));
        n_out++;
      end
    end
    if (out_valid && !out_ready) n_stall++;

    // The clock edge: if the pipeline advances, everything left moves a stage
    if (in_ready) foreach (q[i]) q[i].st++;

    // A multiply goes in
    if (iv && in_ready && !fl) begin
      e.value     = model(f3, a, b);
      e.writes_rd = wr;
      e.prd       = uop.prd;
      e.rob_idx   = uop.rob_idx;
      e.st        = 1;                // in stage 1 from the next cycle
      e.t         = tag;
      e.what      = $sformatf("%s(%08x, %08x)", names[f3[1:0]], a, b);
      q.push_back(e);
      tag++;
      check(q.size() <= 3, "more than 3 multiplies in flight");
    end

    // Misprediction: everything younger than the branch is gone (what the CDB
    // took this cycle has already left)
    kill_held = 1'b0;
    if (brk >= 0 && bad && !fl) begin
      if (out_valid && !out_ready && q.size() > 0 && q[0].t > brk) kill_held = 1'b1;
      for (int i = q.size() - 1; i >= 0; i--)
        if (q[i].t > brk) begin
          q.delete(i);
          n_killed++;
        end
    end

    // Flush: everything in flight is gone, including this cycle's input
    if (fl) begin
      n_flushed += q.size();
      q.delete();
    end

    held     = out_valid && !out_ready && !fl && !kill_held;
    held_out = out;
  endtask

  task automatic drain();
    int n;
    n = 0;
    while (q.size() > 0 && n < 20) begin
      step();
      n++;
    end
    check(q.size() == 0, "results never came out");
  endtask

  task automatic do_reset();
    @(negedge clk);
    rst       = 1'b1;
    in_valid  = 1'b0;
    out_ready = 1'b0;
    flush     = 1'b0;
    br        = '0;
    rob_head  = '0;
    q.delete();
    held = 1'b0;
    @(negedge clk);
    @(negedge clk);
    rst = 1'b0;
  endtask

  // ---- Tests ----------------------------------------------------------------------------
  word_t edge_v [10];
  int    first, n0;

  initial begin
    rst = 1'b1;
    tag = 0;
    n_out = 0;  n_flushed = 0;  n_stall = 0;  n_killed = 0;
    do_reset();

    // 1. Every variant on edge operands, one at a time
    edge_v = '{32'h0, 32'h1, 32'hffff_ffff, 32'h7fff_ffff, 32'h8000_0000,
               32'h8000_0001, 32'h0000_ffff, 32'hffff_0000, 32'h1234_5678, 32'hfedc_ba98};
    for (int f = 0; f < 4; f++)
      foreach (edge_v[i]) foreach (edge_v[j]) begin
        step(1, 3'(f), edge_v[i], edge_v[j]);
        drain();
      end

    // 2. Back to back: one result per cycle, each exactly 3 cycles after it went in
    n0 = n_out;
    first = cyc + 1;
    for (int i = 0; i < 20; i++) begin
      step(1, 3'(i % 4), $urandom, $urandom);
      if (i >= 3) check(n_out - n0 == i - 2, $sformatf("back to back: %0d results after %0d inputs",
                                                       n_out - n0, i + 1));
    end
    drain();
    check(n_out - n0 == 20, "back to back: lost results");

    // 3. CDB stall with the pipeline full: holds, refuses input, loses nothing
    for (int i = 0; i < 3; i++) step(1, 3'b001, $urandom, $urandom);
    for (int i = 0; i < 6; i++) begin
      step(1, 3'b011, $urandom, $urandom, 0);     // offered, but the CDB is busy
      check(!in_ready, "stalled: in_ready must be 0");
    end
    drain();

    // 4. Flush with the pipeline full, and with an input in the same cycle
    for (int i = 0; i < 3; i++) step(1, 3'b000, $urandom, $urandom);
    step(1, 3'b000, $urandom, $urandom, 1, 1);    // flush (and this input is dropped too)
    check(q.size() == 0, "flush: the model should be empty");
    repeat (5) step();                             // nothing may come out
    step(1, 3'b010, 32'h8000_0000, 32'hffff_ffff);
    drain();

    // writes_rd = 0 (rd = x0) passes through
    step(1, 3'b000, 7, 6, 1, 0, 0);
    drain();

    // 5. Misprediction. Tags start just below 32 so the ROB indices wrap.
    while (tag % 32 != 30) tag++;
    for (int k = 0; k < 4; k++) begin              // branch before 1st, 2nd, 3rd, after all
      int t0;
      t0 = tag;
      for (int i = 0; i < 3; i++) step(1, 3'b000, $urandom, $urandom);
      n0 = n_out;
      step(0, 0, 0, 0, 0, 0, 1, t0 - 1 + k);       // last stage stalled as it resolves
      check(q.size() == k, $sformatf("branch after %0d of 3: %0d left, expected %0d", k, q.size(), k));
      drain();
      check(n_out - n0 == k, $sformatf("branch after %0d of 3: %0d came out", k, n_out - n0));
    end
    //    an input in the mispredict cycle, younger than the branch: dropped
    step(1, 3'b001, $urandom, $urandom);
    step(1, 3'b001, $urandom, $urandom, 1, 0, 1, tag - 1);
    check(q.size() == 1, "input in the mispredict cycle: not dropped");
    drain();
    //    a correct prediction drops nothing
    for (int i = 0; i < 3; i++) step(1, 3'b011, $urandom, $urandom);
    step(0, 0, 0, 0, 0, 0, 1, tag - 3, 0);
    check(q.size() == 3, "correct prediction: something was dropped");
    drain();

    // 6. Random: input, CDB stalls, flushes and branches
    for (int i = 0; i < 5000; i++) begin
      int oldest, brk;
      oldest = (q.size() > 0) ? q[0].t : tag;
      brk    = ($urandom_range(0, 19) == 0) ? $urandom_range(oldest - 1, tag) : -1;
      step($urandom_range(0, 3) != 0, 3'($urandom_range(0, 3)),
           ($urandom_range(0, 3) == 0) ? edge_v[$urandom_range(0, 9)] : $urandom,
           ($urandom_range(0, 3) == 0) ? edge_v[$urandom_range(0, 9)] : $urandom,
           $urandom_range(0, 3) != 0, $urandom_range(0, 99) == 0, $urandom_range(0, 7) != 0,
           brk, $urandom_range(0, 3) != 0);
    end
    drain();

    // Reset in the middle of work: nothing comes out afterwards
    for (int i = 0; i < 3; i++) step(1, 3'b000, $urandom, $urandom);
    do_reset();
    repeat (5) step();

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
