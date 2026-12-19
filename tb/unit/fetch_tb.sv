// fetch_tb.sv
// Unit test for fetch (predicts not taken: always fetches pc + 4). Run with:
// make unit UNIT=fetch
//
// The testbench plays the three things around fetch:
//   - memory: answers each accepted request after a random latency, and is not
//     always ready to accept one
//   - the program: the instruction at each address is a function of the address,
//     and some addresses hold a branch, jal or jalr
//   - the branch unit: resolves the delivered control instructions in order,
//     each some cycles after it reaches decode. One that does not go to
//     pc + 4 was mispredicted: redirect_valid with the correct PC, and every
//     control instruction delivered after it is dropped (wrong path), as the
//     core does
// Every cycle goes through cycle(), which checks against a model:
//   - each request is for the next sequential address (pc + 4), or the
//     redirect PC after a redirect; none goes out in a redirect cycle
//   - at most one request is in flight
//   - each packet to decode has the next PC, the instruction at that address,
//     and no prediction (pred_taken = 0, bp_* ignored)
//   - a packet that decode does not take stays the same next cycle
//   - fetch never goes 100 cycles without delivering anything (no deadlock)
//
//   1. Straight-line code: one instruction per cycle at latency 1, one per
//      LATENCY cycles above that
//   2. Decode stalled: exactly two requests go out (queue full), nothing is lost
//   3. Taken branch, not-taken branch, jal, jalr, and a branch whose target is
//      another branch. Fetch runs on past an unresolved branch
//   4. Not-taken branches cost nothing: one instruction per cycle at latency 1
//   5. A redirect at every point of a request: before, while it is in flight,
//      the cycle its answer arrives, with a full queue. The old answer is dropped
//   6. 5000 random cycles, with a reset in the middle
//
// Inputs change on the falling edge; outputs are checked just after, before
// the rising edge.

module fetch_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic       redirect_valid, imem_req_ready, bp_taken, out_valid, out_ready;
  word_t      redirect_pc, bp_pc, bp_target;
  mem_req_t   imem_req;
  mem_resp_t  imem_resp;
  fetch_pkt_t out;

  fetch dut (
    .clk            (clk),
    .rst            (rst),
    .redirect_valid (redirect_valid),
    .redirect_pc    (redirect_pc),
    .imem_req       (imem_req),
    .imem_req_ready (imem_req_ready),
    .imem_resp      (imem_resp),
    .bp_pc          (bp_pc),
    .bp_taken       (bp_taken),
    .bp_target      (bp_target),
    .out_valid      (out_valid),
    .out_ready      (out_ready),
    .out            (out)
  );

  int errors = 0;
  int checks = 0;

  task automatic fail(string msg);
    $display("FAIL %s", msg);
    errors++;
  endtask

  task automatic check(bit ok, string msg);
    checks++;
    if (!ok) fail(msg);
  endtask

  // ---- The program ------------------------------------------------------------------
  localparam logic [6:0] OP_ALU = 7'h33, OP_BR = 7'h63, OP_JAL = 7'h6F, OP_JALR = 7'h67;

  int          ctrl_pct;              // % of addresses holding a control instruction
  word_t       seed;                  // changes the program; only changed at reset
  logic [6:0]  force_op [word_t];     // directed tests place control instructions here

  function automatic logic [6:0] op_at(word_t a);
    word_t h;
    if (force_op.exists(a)) return force_op[a];
    h = (a ^ seed) * 32'h9E37_79B1;
    if ((h >> 16) % 100 >= ctrl_pct) return OP_ALU;
    case (h[9:8])
      2'd0:    return OP_JAL;
      2'd1:    return OP_JALR;
      default: return OP_BR;
    endcase
  endfunction

  function automatic word_t insn_at(word_t a);
    return {a[26:2], op_at(a)};       // different at every address
  endfunction

  function automatic bit is_ctrl(word_t a);
    logic [6:0] op;
    op = op_at(a);
    return (op == OP_BR) || (op == OP_JAL) || (op == OP_JALR);
  endfunction

  function automatic word_t rand_pc();
    return {16'd0, 14'($urandom), 2'b00};
  endfunction

  // ---- Knobs (set by each test) -----------------------------------------------------
  int    lat_min, lat_max;            // memory latency range
  int    p_req_ready, p_out_ready;    // % of cycles memory / decode are ready
  int    p_redirect;                  // per mille of cycles with a redirect out of the blue (a flush)
  int    taken_mode;                  // 0: random, 1: taken to force_target, 2: not taken
  word_t force_target;
  int    fix_wait;                    // cycles to resolve (-1: random 0..8)
  bit    force_redirect;              // redirect next cycle, to redirect_to
  word_t redirect_to;

  // ---- Model --------------------------------------------------------------------------
  int    cyc;
  word_t mq_addr [$];                 // memory: requests waiting for their answer
  int    mq_due  [$];
  word_t req_exp;                     // next address fetch should request
  word_t del_exp;                     // next PC fetch should deliver
  word_t pend_pc   [$];               // delivered control instructions, not resolved yet
  word_t pend_next [$];               // ... the PC each really goes to
  int    pend_wait;                   // cycles until the oldest resolves
  bit    prev_hold;                   // last cycle: out_valid, not taken, no resume
  fetch_pkt_t prev_out;
  int    idle;                        // cycles since the last delivery or resume
  int    n_req, n_del, n_ctrl;        // requests accepted, packets delivered, control among them
  word_t delivered [$];               // PCs delivered, for directed checks

  function automatic void model_reset();
    mq_addr.delete();  mq_due.delete();  delivered.delete();
    req_exp   = RESET_PC;
    del_exp   = RESET_PC;
    pend_pc.delete();
    pend_next.delete();
    prev_hold = 1'b0;
    idle      = 0;
    n_req     = 0;
    n_del     = 0;
    n_ctrl    = 0;
  endfunction

  task automatic do_reset();
    @(negedge clk);
    rst            = 1'b1;
    redirect_valid = 1'b0;
    redirect_pc    = '0;
    imem_req_ready = 1'b0;
    imem_resp      = '0;
    out_ready      = 1'b0;
    bp_taken       = 1'b0;
    bp_target      = '0;
    force_redirect = 1'b0;
    model_reset();
    @(negedge clk);
    @(negedge clk);
    rst = 1'b0;
  endtask

  // ---- One cycle ------------------------------------------------------------------------
  task automatic cycle();
    bit    did_resume, delivered_now;
    word_t resume_to, a;
    int    due;

    @(negedge clk);
    cyc++;

    // Memory: answer the oldest request if its time has come (garbage data otherwise)
    imem_resp.valid = 1'b0;
    imem_resp.rdata = $urandom;
    if (mq_addr.size() > 0 && mq_due[0] <= cyc) begin
      imem_resp.valid = 1'b1;
      imem_resp.rdata = insn_at(mq_addr.pop_front());
      void'(mq_due.pop_front());
    end

    // Branch unit: resolve the oldest pending control instruction, or redirect
    // out of the blue (like a flush)
    redirect_valid = 1'b0;
    redirect_pc    = $urandom;
    did_resume     = 1'b0;
    resume_to      = '0;
    if (force_redirect || ($urandom_range(0, 999) < p_redirect)) begin
      redirect_valid = 1'b1;
      redirect_pc    = force_redirect ? redirect_to : rand_pc();
      force_redirect = 1'b0;
    end else if (pend_pc.size() > 0) begin
      if (pend_wait == 0) begin
        // Mispredicted if it does not go to pc + 4 (fetch always predicts that)
        redirect_valid = (pend_next[0] != pend_pc[0] + 32'd4);
        redirect_pc    = pend_next[0];
        void'(pend_pc.pop_front());
        void'(pend_next.pop_front());
        pend_wait = new_wait();
      end else begin
        pend_wait--;
      end
    end
    if (redirect_valid) begin
      did_resume = 1'b1;
      resume_to  = redirect_pc;
      pend_pc.delete();                           // everything younger was the wrong path
      pend_next.delete();
    end

    // Decode takes nothing in a redirect cycle (in the core, the redirect kills it)
    out_ready      = !did_resume && ($urandom_range(0, 99) < p_out_ready);
    imem_req_ready = ($urandom_range(0, 99) < p_req_ready);
    bp_taken       = 1'($urandom);          // ignored until step 6
    bp_target      = $urandom;
    #1;

    // ---- Request
    if (imem_req.valid && imem_req_ready) begin
      a = imem_req.addr;
      check(!did_resume, $sformatf("request for %08x in a resume cycle", a));
      check(a == req_exp, $sformatf("request for %08x, expected %08x", a, req_exp));
      due = cyc + $urandom_range(lat_min, lat_max);
      if (mq_due.size() > 0 && due <= mq_due[$]) due = mq_due[$] + 1;
      mq_addr.push_back(a);
      mq_due.push_back(due);
      check(mq_addr.size() <= 1, "more than one request in flight");
      req_exp = a + 32'd4;
      n_req++;
    end

    // ---- To decode
    if (prev_hold && !did_resume) begin
      check(out_valid && out == prev_out, "a packet decode did not take changed or went away");
    end

    delivered_now = out_valid && out_ready;
    if (delivered_now) begin
      check(out.pc == del_exp, $sformatf("delivered pc %08x, expected %08x", out.pc, del_exp));
      check(out.insn == insn_at(out.pc), $sformatf("pc %08x: insn %08x, expected %08x",
                                                  out.pc, out.insn, insn_at(out.pc)));
      check(!out.pred_taken, "pred_taken set (fetch predicts not taken)");
      delivered.push_back(out.pc);
      n_del++;
      del_exp = out.pc + 32'd4;
      if (is_ctrl(out.pc)) begin
        n_ctrl++;
        if (pend_pc.size() == 0) pend_wait = new_wait();
        pend_pc.push_back(out.pc);
        case (taken_mode)
          1:       pend_next.push_back(force_target);
          2:       pend_next.push_back(out.pc + 32'd4);
          default: pend_next.push_back((op_at(out.pc) == OP_BR && $urandom_range(0, 1) == 1)
                                       ? out.pc + 32'd4 : rand_pc());
        endcase
      end
    end

    prev_hold = out_valid && !out_ready && !did_resume;
    prev_out  = out;

    // ---- Resume: everything before this point is discarded
    if (did_resume) begin
      req_exp   = resume_to;
      del_exp   = resume_to;
      prev_hold = 1'b0;
    end

    if (delivered_now || did_resume || pend_pc.size() > 0) idle = 0;
    else idle++;
    check(idle < 100, "nothing delivered for 100 cycles");
  endtask

  function automatic int new_wait();
    return (fix_wait >= 0) ? fix_wait : $urandom_range(0, 8);
  endfunction

  task automatic run(int n);
    repeat (n) cycle();
  endtask

  task automatic defaults();
    lat_min      = 1;
    lat_max      = 1;
    p_req_ready  = 100;
    p_out_ready  = 100;
    p_redirect   = 0;
    taken_mode   = 1;
    force_target = 32'h400;
    fix_wait     = 3;
    ctrl_pct     = 0;
    seed         = $urandom;
    force_op.delete();
  endtask

  function automatic bit saw(word_t pc);
    foreach (delivered[i]) if (delivered[i] == pc) return 1'b1;
    return 1'b0;
  endfunction

  // ---- Tests ------------------------------------------------------------------------------
  initial begin
    rst = 1'b1;
    cyc = 0;

    // 1. Straight-line code
    defaults();
    do_reset();
    run(50);
    check(n_del >= 47, $sformatf("latency 1: %0d delivered in 50 cycles, expected one per cycle", n_del));
    for (int lat = 2; lat <= 5; lat++) begin
      defaults();
      lat_min = lat;
      lat_max = lat;
      do_reset();
      run(60);
      check(n_del >= 60 / lat - 2 && n_del <= 60 / lat,
            $sformatf("latency %0d: %0d delivered in 60 cycles, expected about %0d", lat, n_del, 60 / lat));
    end

    // 2. Decode stalled: the queue holds two, and no third request goes out
    for (int lat = 1; lat <= 3; lat++) begin
      defaults();
      lat_min     = lat;
      lat_max     = lat;
      p_out_ready = 0;
      do_reset();
      run(20);
      check(n_req == 2, $sformatf("latency %0d, decode stalled: %0d requests, expected 2", lat, n_req));
      check(out_valid && out.pc == RESET_PC, "decode stalled: the first instruction is not waiting");
      p_out_ready = 100;
      run(20);
      check(n_del >= 20 / lat - 1, $sformatf("latency %0d, decode released: only %0d delivered", lat, n_del));
    end

    // 3. Control instructions
    //    taken branch at 0x8 -> 0x400
    defaults();
    force_op[32'h8] = OP_BR;
    do_reset();
    run(30);
    check(saw(32'h8) && saw(32'h400), "taken branch: never got to the target");
    check(saw(32'hc), "taken branch: fetch did not run on past it while it was unresolved");

    //    not-taken branch: continues at 0xc, with redirect_valid = 0
    defaults();
    taken_mode      = 2;
    force_op[32'h8] = OP_BR;
    do_reset();
    run(30);
    check(saw(32'h8) && saw(32'hc), "not-taken branch: did not continue at pc + 4");

    //    jal, jalr, at latency 3 and with a long wait
    for (int i = 0; i < 2; i++) begin
      defaults();
      lat_min          = 3;
      lat_max          = 3;
      fix_wait         = 8;
      force_op[32'h10] = (i == 0) ? OP_JAL : OP_JALR;
      do_reset();
      run(60);
      check(saw(32'h10) && saw(32'h400), "jal/jalr: never got to the target");
    end

    //    the target is another branch, which goes back to 0x400 (a loop)
    defaults();
    force_op[32'h4]   = OP_JAL;
    force_op[32'h400] = OP_BR;
    fix_wait          = 0;
    do_reset();
    run(40);
    check(saw(32'h400), "branch to a branch: never got to 0x400");
    check(n_del >= 8, $sformatf("branch to a branch: only %0d delivered", n_del));

    // 4. Not-taken branches cost nothing
    defaults();
    ctrl_pct   = 30;
    taken_mode = 2;
    fix_wait   = -1;
    do_reset();
    run(50);
    check(n_ctrl > 5 && n_del >= 47,
          $sformatf("not-taken branches: %0d delivered (%0d control) in 50 cycles, expected one per cycle",
                    n_del, n_ctrl));

    // 5. A redirect at every point of a request (latency 3, decode slow)
    for (int lat = 1; lat <= 3; lat++) begin
      for (int at = 0; at < 8; at++) begin
        defaults();
        lat_min     = lat;
        lat_max     = lat;
        p_out_ready = (at % 2 == 1) ? 0 : 100;    // odd: the queue fills up first
        do_reset();
        run(at);
        force_redirect = 1'b1;
        redirect_to    = 32'h800;
        p_out_ready    = 100;
        run(25);
        check(saw(32'h800), $sformatf("latency %0d, redirect after %0d cycles: never got to 0x800", lat, at));
      end
    end

    // 6. Random: control instructions, latency 1..6, slow memory and decode, redirects
    defaults();
    ctrl_pct    = 20;
    lat_max     = 6;
    p_req_ready = 70;
    p_out_ready = 70;
    p_redirect  = 10;
    taken_mode  = 0;
    fix_wait    = -1;
    do_reset();
    run(2500);
    seed = $urandom;
    do_reset();
    run(2500);
    check(n_del > 200, $sformatf("random: only %0d delivered after the reset", n_del));

    if (errors == 0) begin
      $display("random (after the reset): %0d requests, %0d delivered, %0d control instructions",
               n_req, n_del, n_ctrl);
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
