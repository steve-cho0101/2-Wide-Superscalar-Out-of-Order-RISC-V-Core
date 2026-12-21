// fetch_tb.sv
// Unit test for fetch: requests, the queue to decode, and prediction. Run with:
// make unit UNIT=fetch
//
// fetch_tester runs every test below on a fetch that fetches up to a given
// number of instructions per request and offers as many to decode per cycle;
// fetch_tb runs it at WIDTH 1 and 2. Memory answers with the word asked for
// and the next one (garbage when that is in the next 16-byte line). At WIDTH 2
// the model builds packets the way fetch should: two instructions unless the
// first is a branch or jump or the second is in the next line, predicted (and
// looked up) at the packet's last instruction.
//
// The testbench plays everything around fetch:
//   - memory: answers each accepted request after a random latency, and is not
//     always ready to accept one
//   - the program: the instruction at each address is made from the address
//     (a hash), and some addresses hold a branch, jal or jalr, some of them
//     calls (rd = x1/x5) and returns (rs1 = x1/x5); directed tests place
//     exact instructions
//   - the predictor: answers fetch's lookup (bp_pc, bp_ghr) with a direction
//     and a BTB entry made from a hash of the PC and history (or forced)
//   - the branch unit: resolves the delivered control instructions in order,
//     each some cycles after decode takes it. One whose real next PC differs
//     from the predicted one redirects fetch, with the history (its own, with
//     its real direction shifted in) and return-stack pointer it carried, as
//     core_top does; the younger ones are dropped
//
// The model follows fetch in fetch order: when an instruction arrives, it
// predicts the next PC the way fetch should (predecode, predictor answer,
// its own copy of the return stack and history) and queues the packet fetch
// should deliver. Every cycle it checks:
//   - each request is for the predicted next PC (or the redirect PC); none
//     goes out in a redirect cycle; at most one is in flight
//   - the lookup is for the arriving instruction, with the right history
//   - each packet to decode is the next expected one: PC, instruction,
//     prediction (taken, and the target if taken), history and stack pointer;
//     slot 1's is the one after it; out_valid[k] is set exactly when k + 1
//     instructions are queued
//   - a packet that decode does not take stays the same next cycle
//   - fetch never goes 100 cycles without delivering anything (no deadlock)
//
//   1. Straight-line code: one instruction per cycle at latency 1, one per
//      LATENCY cycles above that
//   2. Decode stalled: exactly two requests go out (queue full), nothing is lost
//   3. Predictions: jal goes straight to its target; a branch predicted taken
//      and taken; predicted not taken but taken (wrong path, then redirect);
//      a call and its return (the return's target from the return stack); a
//      jalr with a BTB entry
//   4. Correctly predicted control instructions, taken or not, cost nothing:
//      one instruction per cycle at latency 1
//   5. A redirect at every point of a request: before, while it is in flight,
//      the cycle its answer arrives, with a full queue. The old answer is dropped
//   6. 5000 random cycles, with a reset in the middle
//   7. 3000 random cycles with decode often stalled, then taking every slot
//      it is offered: the queue fills, and at WIDTH 2 pairs go out
//   8. WIDTH 2 packets: a jump second in a packet, a jump first (alone), a
//      line's last word alone; two per cycle on straight-line code
//
// Inputs change on the falling edge; outputs are checked just after, before
// the rising edge.

/* verilator lint_off DECLFILENAME */   // two modules in this file: the tester and the top
module fetch_tester
  import core_pkg::*;
#(
  parameter int WIDTH = 1
)(
  input  logic clk,
  output bit   finished,
  output int   errors,
  output int   checks
);

  logic rst;

  logic       redirect_valid, imem_req_ready;
  logic       [WIDTH-1:0] out_valid, out_ready;
  logic       bp_taken, bp_btb_hit;
  word_t      redirect_pc, bp_pc, bp_btb_target;
  ghr_t       redirect_ghr, bp_ghr;
  ras_ptr_t   redirect_ras_ptr;
  mem_req_t   imem_req;
  imem_resp_t imem_resp;
  fetch_pkt_t [WIDTH-1:0] out;

  fetch #(.PRED(PRED_TAGE), .WIDTH(WIDTH)) dut (
    .clk              (clk),
    .rst              (rst),
    .redirect_valid   (redirect_valid),
    .redirect_pc      (redirect_pc),
    .redirect_ghr     (redirect_ghr),
    .redirect_ras_ptr (redirect_ras_ptr),
    .imem_req         (imem_req),
    .imem_req_ready   (imem_req_ready),
    .imem_resp        (imem_resp),
    .bp_pc            (bp_pc),
    .bp_ghr           (bp_ghr),
    .bp_taken         (bp_taken),
    .bp_btb_hit       (bp_btb_hit),
    .bp_btb_target    (bp_btb_target),
    .out_valid        (out_valid),
    .out_ready        (out_ready),
    .out              (out)
  );

  task automatic fail(string msg);
    $display("FAIL [WIDTH=%0d] %s", WIDTH, msg);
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
  word_t       force_insn [word_t];   // directed tests place instructions here

  function automatic word_t hash(word_t a);
    return (a ^ seed) * 32'h9E37_79B1 ^ ((a ^ seed) >> 15);
  endfunction

  // A register for rd or rs1 of a jump: x0, x1, x5 or another, so that calls
  // and returns come up often
  function automatic logic [4:0] pick_reg(logic [1:0] k, logic [4:0] other);
    case (k)
      2'd0: return 5'd0;
      2'd1: return 5'd1;
      2'd2: return 5'd5;
      default: return (other == 5'd1 || other == 5'd5 || other == 5'd0) ? 5'd6 : other;
    endcase
  endfunction

  function automatic word_t insn_at(word_t a);
    word_t h, i;
    if (force_insn.exists(a)) return force_insn[a];
    h = hash(a);
    i = h;
    if ((h >> 16) % 100 >= ctrl_pct) begin
      i[6:0] = OP_ALU;
    end else begin
      case (h[9:8])
        2'd0:    i[6:0] = OP_JAL;
        2'd1:    i[6:0] = OP_JALR;
        default: i[6:0] = OP_BR;
      endcase
      if (i[6:0] != OP_BR) i[11:7]  = pick_reg(h[11:10], h[24:20]);
      if (i[6:0] == OP_JALR) i[19:15] = pick_reg(h[13:12], h[29:25]);
    end
    return i;
  endfunction

  // Encoders for directed tests
  function automatic word_t enc_jal(logic [4:0] rd, int off);
    word_t o;
    o = word_t'(off);
    return {o[20], o[10:1], o[11], o[19:12], rd, OP_JAL};
  endfunction

  function automatic word_t enc_br(int off);                // beq x0, x0, off
    word_t o;
    o = word_t'(off);
    return {o[12], o[10:5], 5'd0, 5'd0, 3'b000, o[4:1], o[11], OP_BR};
  endfunction

  function automatic word_t enc_jalr(logic [4:0] rd, logic [4:0] rs1);   // offset 0
    return {12'd0, rs1, 3'b000, rd, OP_JALR};
  endfunction

  function automatic word_t rand_pc();
    return {16'd0, 14'($urandom), 2'b00};
  endfunction

  // Predecode, as fetch should do it
  function automatic word_t imm_b(word_t i);
    return {{19{i[31]}}, i[31], i[7], i[30:25], i[11:8], 1'b0};
  endfunction
  function automatic word_t imm_j(word_t i);
    return {{11{i[31]}}, i[31], i[19:12], i[20], i[30:21], 1'b0};
  endfunction
  function automatic bit is_link(logic [4:0] r);
    return r == 5'd1 || r == 5'd5;
  endfunction
  function automatic bit is_ctrl_insn(word_t i);
    return i[6:0] == OP_BR || i[6:0] == OP_JAL || i[6:0] == OP_JALR;
  endfunction

  // ---- Knobs (set by each test) -----------------------------------------------------
  int    lat_min, lat_max;            // memory latency range
  int    p_req_ready, p_out_ready;    // % of cycles memory / decode are ready
  int    p_two;                       // % of those cycles decode takes slot 1 too (WIDTH > 1)
  int    p_redirect;                  // per mille of cycles with a redirect out of the blue (a flush)
  int    bp_mode;                     // direction: 0 hash, 1 always taken, 2 never
  int    btb_mode;                    // jalr target: 0 hash, 1 always force_target, 2 never
  int    act_mode;                    // real outcome: 0 random, 1 as predicted, 2 not taken, 3 taken
  word_t force_target;                // act_mode 3 for jalr, btb_mode 1
  int    fix_wait;                    // cycles to resolve (-1: random 0..8)
  bit    force_redirect;              // redirect next cycle, to redirect_to
  word_t redirect_to;

  // ---- Model --------------------------------------------------------------------------
  typedef struct {
    word_t    pc;
    word_t    insn;
    bit       taken;
    word_t    target;
    ghr_t     ghr;
    ras_ptr_t ras_ptr;
  } pkt_m_t;

  int       cyc;
  word_t    mq_addr  [$];             // memory: requests waiting for their answer
  int       mq_due   [$];
  bit       mq_stale [$];             // sent before a redirect: fetch must ignore the answer
  word_t    req_exp;                  // next address fetch should request
  pkt_m_t   exp_q [$];                // packets fetch should deliver, in order
  ghr_t     m_ghr;                    // fetch's history and return stack, in fetch order
  word_t    m_stack [RAS_DEPTH];
  ras_ptr_t m_ptr;
  pkt_m_t   pend [$];                 // delivered control instructions, not resolved yet
  int       pend_wait;                // cycles until the oldest resolves
  bit       prev_hold;                // last cycle: out_valid, not taken, no redirect
  fetch_pkt_t prev_out;
  int       idle;                     // cycles since the last delivery or redirect
  int       n_req, n_del, n_ctrl, n_redirect;
  int       n_two;                    // cycles decode took two
  int       n_pkt2;                   // packets of two that arrived
  word_t    delivered [$];            // PCs delivered, for directed checks

  function automatic void model_reset();
    mq_addr.delete();  mq_due.delete();  mq_stale.delete();
    exp_q.delete();  pend.delete();  delivered.delete();
    req_exp    = RESET_PC;
    m_ghr      = '0;
    m_ptr      = '0;
    foreach (m_stack[i]) m_stack[i] = '0;
    prev_hold  = 1'b0;
    idle       = 0;
    n_req      = 0;
    n_del      = 0;
    n_ctrl     = 0;
    n_redirect = 0;
    n_two      = 0;
    n_pkt2     = 0;
  endfunction

  task automatic do_reset();
    @(negedge clk);
    rst              = 1'b1;
    redirect_valid   = 1'b0;
    redirect_pc      = '0;
    redirect_ghr     = '0;
    redirect_ras_ptr = '0;
    imem_req_ready   = 1'b0;
    imem_resp        = '0;
    out_ready        = '0;
    bp_taken         = 1'b0;
    bp_btb_hit       = 1'b0;
    bp_btb_target    = '0;
    force_redirect   = 1'b0;
    model_reset();
    @(negedge clk);
    @(negedge clk);
    rst = 1'b0;
  endtask

  // The predictor's answers, from what fetch looks up
  function automatic bit bp_dir(word_t pc, ghr_t h);
    case (bp_mode)
      1:       return 1'b1;
      2:       return 1'b0;
      default: return hash(pc ^ (h * 32'd31))[3];
    endcase
  endfunction
  function automatic bit btb_hit_of(word_t pc);
    case (btb_mode)
      1:       return 1'b1;
      2:       return 1'b0;
      default: return hash(pc ^ 32'h5A5A)[5];
    endcase
  endfunction
  function automatic word_t btb_tgt_of(word_t pc);
    return (btb_mode == 1) ? force_target : {16'd0, hash(pc ^ 32'h1234)[15:2], 2'b00};
  endfunction

  // What fetch should predict for the instruction i at pc, from the model state
  function automatic pkt_m_t predict(word_t pc, word_t i);
    pkt_m_t p;
    bit     call, ret;
    p.pc     = pc;
    p.insn   = i;
    p.ghr    = m_ghr;
    p.taken  = 1'b0;
    p.target = pc + 32'd4;
    call = (i[6:0] == OP_JAL || i[6:0] == OP_JALR) && is_link(i[11:7]);
    ret  = (i[6:0] == OP_JALR) && is_link(i[19:15]) && !is_link(i[11:7]);
    case (i[6:0])
      OP_BR:  begin p.taken = bp_dir(pc, m_ghr); p.target = pc + imm_b(i); end
      OP_JAL: begin p.taken = 1'b1;              p.target = pc + imm_j(i); end
      OP_JALR:
        if (ret) begin p.taken = 1'b1; p.target = m_stack[m_ptr - 1'b1]; end
        else     begin p.taken = btb_hit_of(pc); p.target = btb_tgt_of(pc); end
      default: ;
    endcase
    p.ras_ptr = m_ptr + ras_ptr_t'(call) - ras_ptr_t'(ret);
    return p;
  endfunction

  // Fetch has taken the instruction: move the model's history and return stack on
  function automatic void model_fetch(pkt_m_t p);
    bit call, ret;
    call = (p.insn[6:0] == OP_JAL || p.insn[6:0] == OP_JALR) && is_link(p.insn[11:7]);
    ret  = (p.insn[6:0] == OP_JALR) && is_link(p.insn[19:15]) && !is_link(p.insn[11:7]);
    if (p.insn[6:0] == OP_BR) m_ghr = {m_ghr[GHR_LEN-2:0], p.taken};
    if (call) begin
      m_stack[m_ptr] = p.pc + 32'd4;
      m_ptr++;
    end else if (ret) begin
      m_ptr--;
    end
  endfunction

  function automatic word_t pred_next(pkt_m_t p);
    return p.taken ? p.target : p.pc + 32'd4;
  endfunction

  // Where the control instruction really goes
  function automatic word_t actual_next(pkt_m_t p);
    word_t tk;
    tk = (p.insn[6:0] == OP_BR)  ? p.pc + imm_b(p.insn) :
         (p.insn[6:0] == OP_JAL) ? p.pc + imm_j(p.insn) : force_target;
    case (act_mode)
      1: return pred_next(p);
      2: return p.pc + 32'd4;
      3: return tk;
      default:
        case (p.insn[6:0])
          OP_BR:   return ($urandom_range(0, 1) == 1) ? tk : p.pc + 32'd4;
          OP_JAL:  return tk;
          default: return ($urandom_range(0, 1) == 1) ? pred_next(p) : rand_pc();
        endcase
    endcase
  endfunction

  function automatic int new_wait();
    return (fix_wait >= 0) ? fix_wait : $urandom_range(0, 8);
  endfunction

  // A packet to decode against the one the model expects
  task automatic check_pkt(fetch_pkt_t o, pkt_m_t e, int slot);
    check(o.pc == e.pc, $sformatf("slot %0d: delivered pc %08x, expected %08x", slot, o.pc, e.pc));
    check(o.insn == e.insn, $sformatf("pc %08x: insn %08x, expected %08x", o.pc, o.insn, e.insn));
    check(o.pred_taken == e.taken && (!e.taken || o.pred_target == e.target),
          $sformatf("pc %08x (insn %08x): predicted %0d/%08x, expected %0d/%08x", o.pc, o.insn,
                    o.pred_taken, o.pred_target, e.taken, e.target));
    check(o.ghr == e.ghr, $sformatf("pc %08x: history %08x, expected %08x", o.pc, o.ghr, e.ghr));
    check(o.ras_ptr == e.ras_ptr, $sformatf("pc %08x: return-stack pointer %0d, expected %0d",
                                            o.pc, o.ras_ptr, e.ras_ptr));
  endtask

  task automatic take(pkt_m_t e);
    delivered.push_back(e.pc);
    n_del++;
    if (is_ctrl_insn(e.insn)) begin
      n_ctrl++;
      if (pend.size() == 0) pend_wait = new_wait();
      pend.push_back(e);
    end
  endtask

  // ---- One cycle ------------------------------------------------------------------------
  task automatic cycle();
    bit     resp_kept, delivered_now;
    int     queued, n_arr;
    word_t  a, resp_addr, act;
    int     due;
    pkt_m_t p, e;

    @(negedge clk);
    cyc++;

    // Branch unit: resolve the oldest pending control instruction, or redirect
    // out of the blue (like a flush)
    redirect_valid   = 1'b0;
    redirect_pc      = $urandom;
    redirect_ghr     = ghr_t'({$urandom, $urandom});
    redirect_ras_ptr = ras_ptr_t'($urandom);
    if (force_redirect || ($urandom_range(0, 999) < p_redirect)) begin
      redirect_valid = 1'b1;
      redirect_pc    = force_redirect ? redirect_to : rand_pc();
      force_redirect = 1'b0;
    end else if (pend.size() > 0) begin
      if (pend_wait == 0) begin
        p   = pend.pop_front();
        act = actual_next(p);
        if (act != pred_next(p)) begin
          redirect_valid   = 1'b1;
          redirect_pc      = act;
          redirect_ghr     = (p.insn[6:0] == OP_BR) ? {p.ghr[GHR_LEN-2:0], act != p.pc + 32'd4} : p.ghr;
          redirect_ras_ptr = p.ras_ptr;
        end
        pend_wait = new_wait();
      end else begin
        pend_wait--;
      end
    end

    // Memory: answer the oldest request if its time has come (garbage data otherwise)
    imem_resp.valid = 1'b0;
    imem_resp.rdata = {$urandom, $urandom};
    resp_kept = 1'b0;
    resp_addr = '0;
    if (mq_addr.size() > 0 && mq_due[0] <= cyc) begin
      resp_addr       = mq_addr.pop_front();
      void'(mq_due.pop_front());
      resp_kept       = !mq_stale.pop_front() && !redirect_valid;
      imem_resp.valid = 1'b1;
      imem_resp.rdata[0] = insn_at(resp_addr);
      // The next word; past the line's end, garbage that fetch must not use
      imem_resp.rdata[1] = (resp_addr[3:2] == 2'd3) ? word_t'($urandom) : insn_at(resp_addr + 32'd4);
    end

    // Predictor: answer fetch's lookup (it is for the arriving packet's last
    // instruction, so bp_pc depends on the words just driven: let them settle)
    #1;
    bp_taken      = bp_dir(bp_pc, bp_ghr);
    bp_btb_hit    = btb_hit_of(bp_pc);
    bp_btb_target = btb_tgt_of(bp_pc);

    // Decode takes nothing in a redirect cycle (in the core, the redirect kills it)
    out_ready      = '0;
    out_ready[0]   = !redirect_valid && ($urandom_range(0, 99) < p_out_ready);
    if (WIDTH > 1) out_ready[1 % WIDTH] = out_ready[0] && ($urandom_range(0, 99) < p_two);
    imem_req_ready = ($urandom_range(0, 99) < p_req_ready);
    #1;

    // ---- Arriving packet: what fetch should predict for it. Two instructions
    // (WIDTH 2) unless the first is a branch or jump or the second is in the
    // next line; the last one is looked up and chooses the next PC.
    n_arr = 0;
    if (resp_kept) begin
      a = resp_addr;
      if (WIDTH > 1 && a[3:2] != 2'd3 && !is_ctrl_insn(insn_at(a))) begin
        p = predict(a, insn_at(a));                 // not a branch: not taken, no change
        exp_q.push_back(p);
        n_arr++;
        a = a + 32'd4;
        n_pkt2++;
      end
      check(bp_pc == a, $sformatf("lookup for %08x, but the packet at %08x ends at %08x", bp_pc, resp_addr, a));
      check(bp_ghr == m_ghr, $sformatf("lookup at %08x with history %08x, expected %08x",
                                       a, bp_ghr, m_ghr));
      p = predict(a, insn_at(a));
      model_fetch(p);
      exp_q.push_back(p);
      n_arr++;
      req_exp = pred_next(p);
    end

    // ---- Request
    if (imem_req.valid && imem_req_ready) begin
      a = imem_req.addr;
      check(!redirect_valid, $sformatf("request for %08x in a redirect cycle", a));
      check(a == req_exp, $sformatf("request for %08x, expected %08x", a, req_exp));
      due = cyc + $urandom_range(lat_min, lat_max);
      if (mq_due.size() > 0 && due <= mq_due[$]) due = mq_due[$] + 1;
      mq_addr.push_back(a);
      mq_due.push_back(due);
      mq_stale.push_back(1'b0);
      check(mq_addr.size() <= 1, "more than one request in flight");
      n_req++;
    end

    // ---- To decode
    if (prev_hold && !redirect_valid)
      check(out_valid[0] && out[0] == prev_out, "a packet decode did not take changed or went away");

    // Queued in fetch: what the model expects, less the one arriving now
    queued = exp_q.size() - n_arr;
    for (int k = 0; k < WIDTH; k++) begin
      check(out_valid[k] == (queued > k),
            $sformatf("out_valid[%0d]=%0d with %0d queued", k, out_valid[k], queued));
      if (out_valid[k] && queued > k) check_pkt(out[k], exp_q[k], k);
    end

    delivered_now = out_valid[0] && out_ready[0];
    if (delivered_now) begin
      if (exp_q.size() == 0) begin
        fail($sformatf("delivered %08x, but nothing was expected", out[0].pc));
      end else begin
        e = exp_q.pop_front();
        take(e);
        if (WIDTH > 1 && out_valid[1 % WIDTH] && out_ready[1 % WIDTH] && exp_q.size() > 0) begin
          e = exp_q.pop_front();
          take(e);
          n_two++;
        end
      end
    end

    prev_hold = out_valid[0] && !out_ready[0] && !redirect_valid;
    prev_out  = out[0];

    // ---- Redirect: everything before this point is discarded
    if (redirect_valid) begin
      n_redirect++;
      req_exp   = redirect_pc;
      m_ghr     = redirect_ghr;
      m_ptr     = redirect_ras_ptr;
      prev_hold = 1'b0;
      exp_q.delete();
      pend.delete();                        // everything younger was the wrong path
      foreach (mq_stale[i]) mq_stale[i] = 1'b1;
    end

    if (delivered_now || redirect_valid || pend.size() > 0) idle = 0;
    else idle++;
    check(idle < 100, "nothing delivered for 100 cycles");
  endtask

  task automatic run(int n);
    repeat (n) cycle();
  endtask

  task automatic defaults();
    lat_min      = 1;
    lat_max      = 1;
    p_req_ready  = 100;
    p_out_ready  = 100;
    p_two        = 100;
    p_redirect   = 0;
    bp_mode      = 2;
    btb_mode     = 2;
    act_mode     = 1;
    force_target = 32'h800;
    fix_wait     = 3;
    ctrl_pct     = 0;
    seed         = $urandom;
    force_insn.delete();
  endtask

  function automatic int pos(word_t pc);    // first delivery of pc, or -1
    foreach (delivered[i]) if (delivered[i] == pc) return i;
    return -1;
  endfunction

  function automatic bit saw(word_t pc);
    return pos(pc) >= 0;
  endfunction

  // ---- Tests ------------------------------------------------------------------------------
  initial begin
    finished = 0;  errors = 0;  checks = 0;
    rst = 1'b1;
    cyc = 0;

    // 1. Straight-line code
    defaults();
    do_reset();
    run(50);
    check(n_del >= 47 * WIDTH, $sformatf("latency 1: %0d delivered in 50 cycles, expected %0d per cycle", n_del, WIDTH));
    for (int lat = 2; lat <= 5; lat++) begin
      defaults();
      lat_min = lat;
      lat_max = lat;
      do_reset();
      run(60);
      check(n_del >= WIDTH * (60 / lat - 2) && n_del <= WIDTH * (60 / lat),
            $sformatf("latency %0d: %0d delivered in 60 cycles, expected about %0d", lat, n_del, WIDTH * 60 / lat));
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
      check(out_valid[0] && out[0].pc == RESET_PC, "decode stalled: the first instruction is not waiting");
      p_out_ready = 100;
      run(20);
      check(n_del >= 20 / lat - 1, $sformatf("latency %0d, decode released: only %0d delivered", lat, n_del));
    end

    // 3. Predictions
    //    jal at 0x8 -> 0x400: straight there, nothing to undo
    defaults();
    force_insn[32'h8] = enc_jal(5'd0, 32'h3F8);
    do_reset();
    run(30);
    check(saw(32'h400) && !saw(32'hc) && n_redirect == 0, "jal: did not go straight to its target");

    //    branch predicted taken, and taken
    defaults();
    bp_mode = 1;
    force_insn[32'h8] = enc_br(32'h3F8);
    do_reset();
    run(30);
    check(saw(32'h400) && !saw(32'hc) && n_redirect == 0, "branch predicted taken: did not go to its target");

    //    predicted not taken, but taken: the wrong path, then the target
    defaults();
    act_mode = 3;
    force_insn[32'h8] = enc_br(32'h3F8);
    do_reset();
    run(30);
    check(saw(32'hc) && saw(32'h400) && n_redirect == 1, "branch mispredicted: no wrong path, or no redirect");

    //    a call and its return: 0x8 calls 0x400, which returns to 0xc
    for (int lat = 1; lat <= 3; lat++) begin
      defaults();
      lat_min = lat;
      lat_max = lat;
      force_insn[32'h8]   = enc_jal(5'd1, 32'h3F8);       // jal ra, 0x400
      force_insn[32'h400] = enc_jalr(5'd0, 5'd1);         // ret
      do_reset();
      run(40);
      check(pos(32'h8) >= 0 && pos(32'h400) == pos(32'h8) + 1 && pos(32'hc) == pos(32'h400) + 1 &&
            n_redirect == 0, $sformatf("latency %0d: call and return not followed", lat));
    end

    //    jalr through a register with a BTB entry
    defaults();
    btb_mode = 1;
    force_insn[32'h8] = enc_jalr(5'd0, 5'd6);              // jalr x0, 0(t1)
    do_reset();
    run(30);
    check(saw(32'h800) && !saw(32'hc) && n_redirect == 0, "jalr: did not go to the BTB target");

    // 4. Correctly predicted control instructions, taken or not, cost nothing
    defaults();
    ctrl_pct = 30;
    bp_mode  = 0;
    btb_mode = 0;
    fix_wait = -1;
    do_reset();
    run(50);
    check(n_ctrl > 5 && n_del >= 47 && n_redirect == 0,
          $sformatf("predicted right: %0d delivered (%0d control) in 50 cycles, expected one per cycle",
                    n_del, n_ctrl));

    // 5. A redirect at every point of a request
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
    ctrl_pct    = 25;
    lat_max     = 6;
    p_req_ready = 70;
    p_out_ready = 70;
    p_redirect  = 10;
    p_two       = 50;
    bp_mode     = 0;
    btb_mode    = 0;
    act_mode    = 0;
    fix_wait    = -1;
    do_reset();
    run(2500);
    seed = $urandom;
    do_reset();
    run(2500);
    check(n_del > 200, $sformatf("random: only %0d delivered after the reset", n_del));

    $display("WIDTH=%0d random (after the reset): %0d requests, %0d delivered (%0d cycles two), %0d control instructions, %0d redirects",
             WIDTH, n_req, n_del, n_two, n_ctrl, n_redirect);

    // 7. Decode often stalled, then taking all it is offered
    p_out_ready = 40;
    p_two       = 100;
    lat_max     = 2;
    p_req_ready = 100;
    do_reset();
    run(3000);
    $display("WIDTH=%0d decode stalling: %0d delivered (%0d cycles two), %0d control instructions, %0d redirects",
             WIDTH, n_del, n_two, n_ctrl, n_redirect);
    if (WIDTH > 1) check(n_two > 300, "decode stalling: decode took two too rarely");

    // 8. Packets (WIDTH 2). Straight from 0: 0 4 | 8 c | 10 14 (jal) -> 40 44 | ...
    if (WIDTH > 1) begin
      defaults();
      force_insn[32'h14] = enc_jal(5'd0, 32'h40 - 32'h14);   // jump second in its packet
      force_insn[32'h48] = enc_jal(5'd0, 32'h8c - 32'h48);   // jump first: alone; 0x4c not fetched
      do_reset();                                             // 0x8c is a line's last word: alone
      run(30);
      check(pos(32'h14) == 5 && pos(32'h40) == 6 && !saw(32'h18), "a jump second in a packet: wrong path fetched");
      check(saw(32'h48) && pos(32'h8c) == pos(32'h48) + 1 && !saw(32'h4c), "a jump first in a packet: 0x4c fetched");
      check(pos(32'h90) == pos(32'h8c) + 1, "after a line's last word: not 0x90 next");
      check(n_del >= 45 && n_redirect == 0,
            $sformatf("packets: %0d delivered in 30 cycles, expected nearly two a cycle", n_del));
    end
    finished = 1;
  end

endmodule
/* verilator lint_on DECLFILENAME */

module fetch_tb;
  logic clk;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  bit done1, done2;
  int err1, err2, chk1, chk2;

  fetch_tester #(.WIDTH(1)) w1 (.clk(clk), .finished(done1), .errors(err1), .checks(chk1));
  fetch_tester #(.WIDTH(2)) w2 (.clk(clk), .finished(done2), .errors(err2), .checks(chk2));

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
