// lsq_tb.sv
// Unit test for the LSQ (speculative load bypassing, completed store buffer).
// Run with: make unit UNIT=lsq
//
// The testbench plays everything around the LSQ:
//   - dispatch: a program of loads and stores, in order, when alloc_ready;
//     up to two a cycle (slots 0 and 1, slot 1 only if slot 0 goes), and
//     sometimes slot 0 holds a uop that is neither (not for the LSQ) and the
//     memory op is in slot 1. Each slot's lq_idx / sq_idx is computed as
//     core_top does, from lq_tail / sq_tail and the slots before it
//   - issue: each op executes some cycles after dispatch (its delay), in any
//     order, so loads often go before older stores know their address
//   - the ROB: commits the oldest op once its CDB packet has been seen; when
//     the oldest is a load and load_violation is set, it raises flush instead,
//     and the program is dispatched again from that load
//   - branches: now and then a branch between two ops in flight mispredicts
//     (br, with rob_head). Every op after it is dropped and the program is
//     dispatched again from there, sometimes with those ops replaced by others
//     (the wrong path differs from the right one). Ops get every other ROB
//     index, so a branch always has an index between two ops. Nothing is
//     dispatched in a mispredict cycle (core_top holds it back), and nothing
//     after the branch commits
//   - memory: random latency, not always ready, several reads outstanding,
//     answered in any order (each with its read's id)
//
// The LSQ is built with WIDTH=2 (dispatches and commits per cycle), though this ROB commits
// one op per cycle. That checks load_violation[1], the second-oldest load's
// bit, which a 2-wide ROB uses: when the oldest load commits (and nothing is
// dropped that cycle), the next cycle's load_violation[0] must equal this
// cycle's load_violation[1]. Only a committing store marks loads violated,
// and none commits in that cycle.
//
// Checked against a golden memory (bytes, updated as stores commit, in order):
//   - every committed load has the value the golden memory gives at that point
//     (so a stale load that is not flushed is caught)
//   - a flushed load had an older store to the same bytes that executed no
//     earlier than it (no flush without a reason)
//   - memory writes come in commit order, with the right word, byte enables
//     and bytes; memory equals the golden memory once they have drained
//   - each CDB packet belongs to a live op, comes once, after it executed, with
//     its prd / writes_rd; stores send writes_rd = 0
//   - commit_store_addr / data, lq_tail / sq_tail
//   - each read's id is the slot of an executed load reading that address,
//     with no read of its own outstanding; a load is not dispatched into a
//     slot whose read has not answered, and dispatch is refused only for a full
//     queue or that reason
//   - a flush ignores a dispatch or execute in the same cycle (driven on purpose)
//   - after a misprediction: lq_tail / sq_tail are back at the first dropped
//     load / store, no CDB packet comes for a dropped op, and a dropped load's
//     read still in flight does not fill anything
//   - nothing commits for 300 cycles while ops are waiting: deadlock
//
//   1. Forwarding: a load after a known store to its word reads no memory
//   2. Partial match: a load under a byte store waits until it is in memory
//   3. Bypass with a violation: flush, replay, right value; and a flush while a
//      younger load's read is in flight: its slot waits for the answer
//   4. Bypass of a store to another word, and to other bytes: no flush
//   5. An unknown older store hidden by a younger store that covers the load
//   6. lb / lbu / lh / lhu / lw at every offset, with sign bits set
//   7. Full store queue: stores stall, loads still go in
//   8. Misprediction while a load's read is in flight, with slow memory: the
//      replacement load waits for the slot until the old answer comes back
//  8b. Independent loads with slow memory: 6 or more reads in flight at once
//   9. Random programs, 6000 ops, with flushes and mispredictions, memory
//      answering out of order, two dispatches a cycle, and a reset in the middle
//  10. Two in one cycle: a slow store and a load of the same word (the load
//      must count the store as older: a violation, not a stale value); two
//      loads with one load-queue slot left; a store in slot 1 behind a
//      uop not for the LSQ
//
// Inputs change on the falling edge; outputs are checked just after.

module lsq_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic [1:0]      alloc_valid, alloc_ready;
  logic            in_valid, in_ready, out_valid, out_ready;
  logic            commit_store, commit_load, store_commit_ready, commit_store_valid;
  logic [1:0]      load_violation;
  logic            flush, dmem_req_ready;
  uop_t [1:0]      alloc_uop;
  uop_t            uop;
  word_t           rs1_val, rs2_val, commit_store_addr, commit_store_data;
  cdb_t            out;
  logic [LQ_W-1:0] lq_tail;
  logic [SQ_W-1:0] sq_tail;
  mem_req_t        dmem_req, umem_req;
  logic            mem_idle;
  mem_resp_t       dmem_resp;
  br_resolve_t     br;
  rob_idx_t        rob_head;

  lsq #(.WIDTH(2)) dut (
    .clk                (clk),
    .rst                (rst),
    .alloc_valid        (alloc_valid),
    .alloc_ready        (alloc_ready),
    .alloc_uop          (alloc_uop),
    .lq_tail            (lq_tail),
    .sq_tail            (sq_tail),
    .in_valid           (in_valid),
    .in_ready           (in_ready),
    .uop                (uop),
    .rs1_val            (rs1_val),
    .rs2_val            (rs2_val),
    .out_valid          (out_valid),
    .out_ready          (out_ready),
    .out                (out),
    .commit_store       (commit_store),
    .commit_loads       ({1'b0, commit_load}),
    .store_commit_ready (store_commit_ready),
    .commit_store_valid (commit_store_valid),
    .commit_store_addr  (commit_store_addr),
    .commit_store_data  (commit_store_data),
    .load_violation     (load_violation),
    .flush              (flush),
    .br                 (br),
    .rob_head           (rob_head),
    .dmem_req           (dmem_req),
    .dmem_req_ready     (dmem_req_ready),
    .dmem_resp          (dmem_resp),
    .umem_req           (umem_req),         // every address here is cached: never used
    .umem_req_ready     (1'b1),
    .umem_resp          ('0),
    .umem_wack          (1'b0),
    .mem_idle           (mem_idle)
  );

  int errors = 0;
  int checks = 0;

  task automatic fail(string msg);
    $display("FAIL [cycle %0d] %s", cyc, msg);
    errors++;
  endtask

  task automatic check(bit ok, string msg);
    checks++;
    if (!ok) fail(msg);
  endtask

  // ---- Memory: 8 words at BASE -------------------------------------------------------
  localparam word_t BASE  = 32'h100;
  localparam int    WORDS = 8;

  logic [7:0] mem  [WORDS*4];     // what the LSQ wrote (through dmem_req)
  logic [7:0] gold [WORDS*4];     // what it should hold: stores applied at commit

  function automatic int size_of(logic [2:0] f3);
    return 1 << f3[1:0];
  endfunction

  // Golden load: assemble bytes, then sign-extend unless lbu / lhu
  function automatic word_t gold_load(word_t a, logic [2:0] f3);
    word_t v;
    int    n, i;
    n = size_of(f3);
    v = '0;
    for (i = 0; i < n; i++) v[8*i +: 8] = gold[a - BASE + i];
    if (!f3[2] && n == 1) v = {{24{v[7]}}, v[7:0]};
    if (!f3[2] && n == 2) v = {{16{v[15]}}, v[15:0]};
    return v;
  endfunction

  function automatic void gold_store(word_t a, logic [2:0] f3, word_t d);
    for (int i = 0; i < size_of(f3); i++) gold[a - BASE + i] = d[8*i +: 8];
  endfunction

  function automatic bit overlaps(word_t a1, logic [2:0] f1, word_t a2, logic [2:0] f2);
    return (a1 < a2 + size_of(f2)) && (a2 < a1 + size_of(f1));
  endfunction

  // ---- Program --------------------------------------------------------------------------
  typedef struct {
    bit         ld;
    logic [2:0] f3;
    word_t      addr;
    word_t      data;       // stores
    int         delay;      // cycles from dispatch until it may execute
  } op_t;

  op_t prog [$];

  function automatic op_t mk(bit ld, logic [2:0] f3, word_t addr, int delay, word_t data = 0);
    op_t o;
    o.ld = ld;  o.f3 = f3;  o.addr = addr;  o.delay = delay;  o.data = data;
    return o;
  endfunction

  function automatic op_t rand_op();
    op_t o;
    int  n;
    o.ld = ($urandom_range(0, 1) == 1);
    case ($urandom_range(0, 4))
      0:       o.f3 = o.ld ? 3'b000 : 3'b000;     // lb / sb
      1:       o.f3 = o.ld ? 3'b100 : 3'b001;     // lbu / sh
      2:       o.f3 = o.ld ? 3'b001 : 3'b010;     // lh / sw
      3:       o.f3 = o.ld ? 3'b101 : 3'b010;     // lhu / sw
      default: o.f3 = 3'b010;                     // lw / sw
    endcase
    n      = size_of(o.f3);
    o.addr = BASE + 4 * $urandom_range(0, WORDS - 1) + n * $urandom_range(0, 4 / n - 1);
    o.data = $urandom;
    // Stores sometimes take long to get their address; loads are quick
    o.delay = o.ld ? $urandom_range(0, 3)
                   : (($urandom_range(0, 3) == 0) ? $urandom_range(6, 20) : $urandom_range(0, 3));
    return o;
  endfunction

  // ---- Ops in flight, in program order ----------------------------------------------------
  typedef struct {
    int              pi;          // index into prog
    int              seq;         // unique per dispatch (a replay gets a new one)
    op_t             o;
    uop_t            u;
    int              ready_at;
    bit              executed;
    int              exec_cyc;
    bit              got;         // its CDB packet has been seen
    int              got_cyc;
    word_t           val;
  } fl_t;

  typedef struct {
    int         seq;
    word_t      addr;
    logic [2:0] f3;
    word_t      data;
    int         exec_cyc;
  } st_t;

  fl_t   fl   [$];                // in flight
  st_t   wq   [$];                // committed stores, not yet written to memory
  st_t   hist [$];                // committed stores, for the flush check
  int    write_cyc [int];         // seq -> cycle its write reached memory

  word_t   mq_addr [$];           // memory reads waiting for their answer
  int      mq_due  [$];
  mem_id_t mq_id   [$];

  int    cyc, seq_next, pi_next, lq_t, sq_t, idle;
  int    n_ld, n_st, n_flush, n_flush_busy, n_reads, n_br, n_br_busy, n_killed;
  bit    shift_chk, shift_v1;     // check load_violation[1] next cycle (see the top)
  int    n_shift, n_shift_viol;
  int    n_slot_wait, max_reads, n_ooo;
  int    n_pair, n_gap;           // cycles two ops dispatched; ops dispatched in slot 1 behind a non-LSQ uop

  // ---- Knobs -------------------------------------------------------------------------------
  int p_disp, p_commit, p_out, p_dready, lat_min, lat_max;
  int p_br;          // per mille of cycles with a mispredicted branch
  int p_alter;       // % of dropped ops replaced by another op when dispatched again
  int br_busy;       // mispredict (drop everything) this many times when a read is in flight
  int p_two;         // % of dispatch cycles that offer a second op in slot 1
  int p_gap;         // % of dispatch cycles with a non-LSQ uop in slot 0, the op in slot 1

  task automatic defaults();
    p_disp   = 100;
    p_commit = 100;
    p_out    = 100;
    p_dready = 100;
    lat_min  = 2;
    lat_max  = 2;
    p_br     = 0;
    p_alter  = 0;
    br_busy  = 0;
    p_two    = 0;
    p_gap    = 0;
  endtask

  task automatic do_reset();
    @(negedge clk);
    rst            = 1'b1;
    shift_chk      = 1'b0;
    alloc_valid    = '0;
    in_valid       = 1'b0;
    commit_store   = 1'b0;
    commit_load    = 1'b0;
    flush          = 1'b0;
    br             = '0;
    rob_head       = '0;
    out_ready      = 1'b0;
    dmem_req_ready = 1'b0;
    dmem_resp      = '0;
    fl.delete();  wq.delete();  hist.delete();  write_cyc.delete();
    mq_addr.delete();  mq_due.delete();  mq_id.delete();
    pi_next = 0;  lq_t = 0;  sq_t = 0;  idle = 0;
    n_ld = 0;  n_st = 0;  n_flush = 0;  n_flush_busy = 0;  n_reads = 0;
    n_br = 0;  n_br_busy = 0;  n_killed = 0;
    n_slot_wait = 0;  max_reads = 0;  n_ooo = 0;  n_pair = 0;  n_gap = 0;
    foreach (gold[i]) gold[i] = mem[i];   // stores not yet in memory are lost on reset
    @(negedge clk);
    @(negedge clk);
    rst = 1'b0;
  endtask

  function automatic uop_t mk_uop(op_t o, int seq);
    uop_t u;
    u             = '0;
    u.d.is_load   = o.ld;
    u.d.is_store  = !o.ld;
    u.d.funct3    = o.f3;
    u.d.imm       = word_t'(int'($urandom_range(0, 63)) - 32);
    u.d.writes_rd = o.ld && ($urandom_range(0, 7) != 0);   // some loads target x0
    u.prd         = u.d.writes_rd ? preg_t'(seq) : '0;
    u.rob_idx     = rob_idx_t'(seq);
    return u;
  endfunction

  function automatic int find_rob(rob_idx_t r);
    foreach (fl[i]) if (fl[i].u.rob_idx == r) return i;
    return -1;
  endfunction

  // ---- One cycle -----------------------------------------------------------------------------
  task automatic cycle();
    bit    do_flush, do_commit, disp, exec_now, bad, two, gap, go;
    int    nd;
    op_t   o2, od;
    uop_t  ud;
    int    e, k, exec_seq, cand [$], cut, bseq, kc;
    op_t   o;
    fl_t   f, h;
    st_t   s;
    word_t a;
    bit    reason;
    int    off;
    word_t exp_data;

    @(negedge clk);
    cyc++;

    // Memory: answer one read whose time has come, any of them (garbage otherwise)
    dmem_resp.valid = 1'b0;
    dmem_resp.rdata = $urandom;
    dmem_resp.id    = mem_id_t'($urandom);
    cand.delete();
    foreach (mq_due[i]) if (mq_due[i] <= cyc) cand.push_back(i);
    if (cand.size() > 0) begin
      k = cand[$urandom_range(0, cand.size() - 1)];
      if (k != 0) n_ooo++;                        // passes an older read
      a = mq_addr[k];
      dmem_resp.valid = 1'b1;
      dmem_resp.id    = mq_id[k];
      for (int i = 0; i < 4; i++) dmem_resp.rdata[8*i +: 8] = mem[{a[31:2], 2'b00} - BASE + i];
      mq_addr.delete(k);  mq_due.delete(k);  mq_id.delete(k);
    end

    // The second-oldest load's violation bit, one cycle on (see the top)
    if (shift_chk) begin
      check(load_violation[0] === shift_v1,
            $sformatf("load_violation[1] was %0d, but the load behind the one that committed now shows %0d",
                      shift_v1, load_violation[0]));
      n_shift++;
      n_shift_viol += int'(shift_v1);
    end

    // ROB: flush on a violated load at the head, else commit the head if done
    do_flush  = (fl.size() > 0) && fl[0].o.ld && fl[0].got && load_violation[0];

    // A branch: mispredicted after the first `cut` ops in flight (never with a flush)
    cut = -1;
    if (!do_flush && fl.size() > 0) begin
      if (br_busy > 0 && mq_addr.size() > 0) begin
        cut = 0;                                  // drop everything, the load in flight too
        br_busy--;
        n_br_busy++;
      end else if ($urandom_range(0, 999) < p_br) begin
        cut = $urandom_range(0, fl.size());
      end
    end
    bad  = (cut >= 0);
    bseq = !bad ? 0 : (cut < fl.size()) ? fl[cut].seq - 1 : seq_next - 1;
    br   = '0;
    if (bad) begin
      br.valid      = 1'b1;
      br.mispredict = 1'b1;
      br.rob_idx    = rob_idx_t'(bseq);
    end else if (fl.size() > 1 && $urandom_range(0, 49) == 0) begin
      br.valid      = 1'b1;                       // a correct branch: changes nothing
      br.rob_idx    = rob_idx_t'(fl[0].seq + 1);
    end
    // The ROB head: the oldest op, or the branch if that is older
    rob_head = rob_idx_t'((bad && cut == 0) ? bseq : (fl.size() > 0) ? fl[0].seq : seq_next);

    // Commit the head if done (not if it is after a mispredicted branch)
    do_commit = !do_flush && !(bad && cut == 0) && (fl.size() > 0) && fl[0].got &&
                ($urandom_range(0, 99) < p_commit);
    flush        = do_flush;
    commit_store = do_commit && !fl[0].o.ld;
    commit_load  = do_commit && fl[0].o.ld;
    shift_chk    = commit_load && !bad;
    shift_v1     = load_violation[1];

    // Dispatch the next op, maybe the one after it too, or the next op behind a
    // non-LSQ uop (in a flush cycle: junk ones, which must be ignored). Slot 1
    // gets lq_idx / sq_idx past slot 0's load or store, as in core_top.
    disp = (pi_next < prog.size()) && ($urandom_range(0, 99) < p_disp) && !bad;
    gap  = disp && ($urandom_range(0, 99) < p_gap);
    two  = disp && !gap && (pi_next + 1 < prog.size()) && ($urandom_range(0, 99) < p_two);
    o    = (pi_next < prog.size()) ? prog[pi_next] : rand_op();
    o2   = (pi_next + 1 < prog.size()) ? prog[pi_next + 1] : rand_op();
    alloc_valid = '0;
    if (gap) begin
      alloc_uop[0]           = '0;              // say, an add: no load, no store
      alloc_uop[0].rob_idx   = rob_idx_t'(seq_next - 1);
      alloc_uop[1]           = mk_uop(o, seq_next);
      alloc_uop[1].lq_idx    = lq_tail;
      alloc_uop[1].sq_idx    = sq_tail;
      alloc_valid[1]         = 1'b1;
    end else begin
      alloc_uop[0]           = mk_uop(o, seq_next);
      alloc_uop[0].lq_idx    = lq_tail;
      alloc_uop[0].sq_idx    = sq_tail;
      alloc_uop[1]           = mk_uop(o2, seq_next + 2);   // offered or not, it must not matter to slot 0
      alloc_uop[1].lq_idx    = lq_tail + LQ_W'(o.ld);
      alloc_uop[1].sq_idx    = sq_tail + SQ_W'(!o.ld);
      alloc_valid[0]         = disp || (do_flush && $urandom_range(0, 1) == 1);
      alloc_valid[1]         = two || (do_flush && alloc_valid[0] && $urandom_range(0, 1) == 1);
    end

    // Execute one op whose delay has passed, any of them (in a flush cycle: still
    // driven, and must be ignored)
    cand.delete();
    foreach (fl[i]) if (!fl[i].executed && cyc >= fl[i].ready_at) cand.push_back(i);
    exec_now = (cand.size() > 0);
    in_valid = exec_now;
    if (exec_now) begin
      e        = cand[$urandom_range(0, cand.size() - 1)];
      exec_seq = fl[e].seq;                       // fl may shift (commit) before it is marked
      uop      = fl[e].u;
      rs1_val  = fl[e].o.addr - fl[e].u.d.imm;
      rs2_val  = fl[e].o.data;
    end

    out_ready      = ($urandom_range(0, 99) < p_out);
    dmem_req_ready = ($urandom_range(0, 99) < p_dready);
    #1;

    // ---- Checks: always-true outputs
    check(in_ready && store_commit_ready, "in_ready and store_commit_ready are always 1");
    check(!umem_req.valid, "a cached address went to the uncached port");

    // ---- Memory port
    if (dmem_req.valid && dmem_req_ready) begin
      a = dmem_req.addr;
      if (dmem_req.we) begin
        if (wq.size() == 0) fail($sformatf("memory write to %08x with no committed store waiting", a));
        else begin
          s   = wq.pop_front();
          off = int'(s.addr[1:0]);
          check(a[31:2] == s.addr[31:2], $sformatf("write to %08x, expected the store to %08x", a, s.addr));
          for (int i = 0; i < 4; i++) begin
            check(dmem_req.be[i] == (i >= off && i < off + size_of(s.f3)),
                  $sformatf("store to %08x (size %0d): be = %04b", s.addr, size_of(s.f3), dmem_req.be));
            if (dmem_req.be[i]) begin
              check(dmem_req.wdata[8*i +: 8] == s.data[8*(i - off) +: 8],
                    $sformatf("store to %08x: byte %0d is %02x", s.addr, i, dmem_req.wdata[8*i +: 8]));
              mem[{a[31:2], 2'b00} - BASE + i] = dmem_req.wdata[8*i +: 8];
            end
          end
          write_cyc[s.seq] = cyc;
        end
      end else begin
        k = -1;
        foreach (fl[i]) if (fl[i].o.ld && fl[i].u.lq_idx == dmem_req.id) k = i;
        check(k >= 0 && fl[k].executed && fl[k].o.addr[31:2] == a[31:2],
              $sformatf("read of %08x with id %0d: not the slot of an executed load reading it", a, dmem_req.id));
        foreach (mq_id[i])
          check(mq_id[i] != dmem_req.id, $sformatf("a second read for slot %0d before the first answered", dmem_req.id));
        mq_addr.push_back(a);
        mq_due.push_back(cyc + $urandom_range(lat_min, lat_max));
        mq_id.push_back(dmem_req.id);
        if (mq_addr.size() > max_reads) max_reads = mq_addr.size();
        n_reads++;
      end
    end

    // ---- CDB packet
    if (out_valid && out_ready && !do_flush) begin
      k = find_rob(out.rob_idx);
      if (k < 0) fail($sformatf("CDB packet for rob %0d, which is not in flight", out.rob_idx));
      else begin
        f = fl[k];
        check(!f.got, $sformatf("rob %0d sent twice", out.rob_idx));
        check(f.executed && cyc > f.exec_cyc, $sformatf("rob %0d sent before it executed", out.rob_idx));
        if (f.o.ld) begin
          check(out.writes_rd == f.u.d.writes_rd && (!f.u.d.writes_rd || out.prd == f.u.prd),
                $sformatf("load rob %0d: writes_rd %0d prd %0d", out.rob_idx, out.writes_rd, out.prd));
        end else begin
          check(!out.writes_rd, $sformatf("store rob %0d sent writes_rd = 1", out.rob_idx));
        end
        fl[k].got     = 1'b1;
        fl[k].got_cyc = cyc;
        fl[k].val     = out.value;
      end
    end

    // ---- Commit
    if (do_commit) begin
      h = fl.pop_front();
      if (h.o.ld) begin
        check(h.val == gold_load(h.o.addr, h.o.f3),
              $sformatf("load (f3 %0d) from %08x committed %08x, expected %08x",
                        h.o.f3, h.o.addr, h.val, gold_load(h.o.addr, h.o.f3)));
        n_ld++;
      end else begin
        // The trace shows the bytes stored: the low 1, 2 or 4 bytes of the data
        exp_data = (size_of(h.o.f3) == 4) ? h.o.data : h.o.data & ((32'd1 << (8 * size_of(h.o.f3))) - 1);
        check(commit_store_valid && commit_store_addr == h.o.addr && commit_store_data == exp_data,
              $sformatf("commit_store: %0d %08x %08x, expected %08x %08x", commit_store_valid,
                        commit_store_addr, commit_store_data, h.o.addr, exp_data));
        gold_store(h.o.addr, h.o.f3, h.o.data);
        s = '{seq: h.seq, addr: h.o.addr, f3: h.o.f3, data: h.o.data, exec_cyc: h.exec_cyc};
        wq.push_back(s);
        hist.push_back(s);
        if (hist.size() > 64) void'(hist.pop_front());
        n_st++;
      end
      idle = 0;
    end else begin
      check(!commit_store_valid, "commit_store_valid without a commit");
    end

    // ---- Flush: there must be a reason, then replay from the load
    if (do_flush) begin
      h      = fl[0];
      reason = 1'b0;
      foreach (hist[i])
        if (hist[i].seq < h.seq && overlaps(hist[i].addr, hist[i].f3, h.o.addr, h.o.f3) &&
            hist[i].exec_cyc >= h.exec_cyc)
          reason = 1'b1;
      check(reason, $sformatf("load from %08x flushed, but no older store to its bytes executed after it",
                              h.o.addr));
      n_flush++;
      if (mq_addr.size() > 0) n_flush_busy++;
      lq_t = int'(h.u.lq_idx);
      foreach (fl[i]) if (!fl[i].o.ld) begin
        sq_t = int'(fl[i].u.sq_idx);              // the oldest flushed store's slot
        break;
      end
      pi_next = h.pi;
      fl.delete();
      idle = 0;
    end

    // ---- Misprediction: drop every op after the branch, dispatch again from there
    if (bad) begin
      kc = -1;
      foreach (fl[i]) if (kc < 0 && fl[i].seq > bseq) kc = i;
      if (kc >= 0) begin
        for (int i = kc; i < fl.size(); i++) if (fl[i].o.ld) begin
          lq_t = int'(fl[i].u.lq_idx);            // the first dropped load's slot
          break;
        end
        for (int i = kc; i < fl.size(); i++) if (!fl[i].o.ld) begin
          sq_t = int'(fl[i].u.sq_idx);
          break;
        end
        pi_next = fl[kc].pi;
        // The right path is not the wrong one: replace some dropped ops
        for (int i = kc; i < fl.size(); i++)
          if ($urandom_range(0, 99) < p_alter) begin
            op_t r;
            do r = rand_op(); while (r.ld != fl[i].o.ld);
            if (r.ld) r.delay = 0;
            prog[fl[i].pi] = r;
          end
        n_killed += fl.size() - kc;
        while (fl.size() > kc) void'(fl.pop_back());
      end
      seq_next = bseq + 1;                        // the ROB tail moves back: indices are reused
      n_br++;
      idle = 0;
    end

    // ---- Dispatch, slot by slot (slot 1 only if slot 0 went)
    // alloc_ready is cumulative: slot 1 has room only if slots 0 and 1 both fit.
    if (!gap) check(alloc_ready[0] || !alloc_ready[1], "alloc_ready[1] without alloc_ready[0]");
    nd = gap ? 1 : two ? 2 : 1;
    go = disp && !do_flush;
    for (int j = 0; j < nd && go; j++) begin
      int sl = gap ? 1 : j;
      od = (j == 0) ? o : o2;
      ud = alloc_uop[sl];
      if (alloc_ready[sl]) begin
        if (od.ld) check(int'(ud.lq_idx) == lq_t, $sformatf("slot %0d: load queue slot %0d, expected %0d", sl, ud.lq_idx, lq_t));
        if (od.ld) foreach (mq_id[i])
          check(int'(mq_id[i]) != lq_t, $sformatf("a load given slot %0d while its old read is outstanding", lq_t));
        if (od.ld) check(!(dmem_resp.valid && int'(dmem_resp.id) == lq_t),
                         $sformatf("a load given slot %0d in the cycle its old read answers", lq_t));
        else       check(int'(ud.sq_idx) == sq_t, $sformatf("slot %0d: store queue slot %0d, expected %0d", sl, ud.sq_idx, sq_t));
        if (od.ld) lq_t = (lq_t + 1) % LQ_DEPTH;
        else       sq_t = (sq_t + 1) % SQ_DEPTH;
        f.executed = 1'b0;
        f.exec_cyc = 0;
        f.got      = 1'b0;
        f.got_cyc  = 0;
        f.val      = '0;
        f.pi       = pi_next;
        f.seq      = seq_next;
        f.o        = od;
        f.u        = ud;
        f.ready_at = cyc + 1 + od.delay;
        fl.push_back(f);
        pi_next++;
        seq_next += 2;                            // every other ROB index: room for branches
        if (j == 1) n_pair++;
        if (gap)    n_gap++;
      end else begin
        // Only a full queue of its own kind may refuse it, or for a load, a read
        // still due to the slot it would get. (Slot 0's op, if it went, is in fl.)
        bit slot_busy = 1'b0;
        if (od.ld) foreach (mq_id[i]) if (int'(mq_id[i]) == lq_t) slot_busy = 1'b1;
        if (od.ld && dmem_resp.valid && int'(dmem_resp.id) == lq_t) slot_busy = 1'b1;   // answered now: free next cycle
        k = 0;
        foreach (fl[i]) if (fl[i].o.ld == od.ld) k++;
        if (!od.ld) foreach (wq[i]) k++;          // completed stores still hold their slot
        if (slot_busy) n_slot_wait++;
        check(slot_busy || k >= (od.ld ? LQ_DEPTH : SQ_DEPTH) - 1,
              $sformatf("slot %0d: alloc refused a %s with only %0d in its queue", sl, od.ld ? "load" : "store", k));
        go = 1'b0;                                // and nothing after it
      end
    end

    // ---- Execute
    if (exec_now && !do_flush) begin
      foreach (fl[i]) if (fl[i].seq == exec_seq) begin
        fl[i].executed = 1'b1;
        fl[i].exec_cyc = cyc;
      end
    end

    if (fl.size() > 0) idle++;
    check(idle < 300, "nothing committed for 300 cycles");
  endtask

  // Run the program to the end: all of it committed, every store in memory
  task automatic run_prog(int max_cycles = 20000);
    int n;
    n = 0;
    while ((pi_next < prog.size() || fl.size() > 0 || wq.size() > 0) && n < max_cycles && errors < 10) begin
      cycle();
      n++;
    end
    check(n < max_cycles, "program did not finish");
    foreach (mem[i]) check(mem[i] == gold[i], $sformatf("memory byte %08x = %02x, expected %02x",
                                                        BASE + i, mem[i], gold[i]));
  endtask

  task automatic fresh_mem();
    foreach (mem[i]) begin
      mem[i]  = 8'($urandom);
      gold[i] = mem[i];
    end
  endtask

  // ---- Tests --------------------------------------------------------------------------------
  int t_ld, t_st, flush0, reads0;

  initial begin
    rst = 1'b1;
    cyc = 0;
    seq_next = 0;
    fresh_mem();

    // 1. Forwarding: the store knows its address before the load goes
    defaults();
    do_reset();
    prog = '{mk(0, 3'b010, BASE + 8, 0, 32'hdeadbeef), mk(1, 3'b010, BASE + 8, 3),
             mk(0, 3'b001, BASE + 16, 0, 32'h1234), mk(1, 3'b101, BASE + 16, 3)};
    p_commit = 0;                                 // keep the stores in the store queue
    repeat (15) cycle();
    p_commit = 100;
    run_prog();
    check(n_reads == 0, $sformatf("forwarding: %0d memory reads, expected 0", n_reads));
    check(n_flush == 0, "forwarding: flushed");

    // 2. Partial match: lw under an sb waits for the sb to reach memory
    defaults();
    do_reset();
    prog = '{mk(0, 3'b000, BASE + 1, 0, 32'h5a), mk(1, 3'b010, BASE, 3)};
    begin
      int ld_got, st_seq;
      ld_got = -1;
      st_seq = seq_next;                          // the sb is dispatched first
      while (pi_next < prog.size() || fl.size() > 0 || wq.size() > 0) begin
        cycle();
        if (fl.size() > 0 && fl[$].o.ld && fl[$].got && ld_got < 0) ld_got = fl[$].got_cyc;
      end
      check(write_cyc.exists(st_seq) && ld_got > write_cyc[st_seq],
            "partial match: the load got its value before the sb was in memory");
    end

    // 3. Bypass with a violation: the store's address comes late
    defaults();
    do_reset();
    prog = '{mk(0, 3'b010, BASE + 4, 15, 32'hcafef00d), mk(1, 3'b010, BASE + 4, 0),
             mk(1, 3'b000, BASE + 5, 0)};
    run_prog();
    check(n_flush >= 1, $sformatf("violation: %0d flushes, expected at least 1", n_flush));

    // 3b. A flush while a younger load's read is in flight, with slow memory:
    //     the replay reuses that load's slot before the old answer arrives, so
    //     the answer must be dropped. The young load's delay is swept to hit it.
    t_ld = 0;
    for (int d = 6; d <= 18; d++) begin
      defaults();
      lat_min = 7;
      lat_max = 7;
      do_reset();
      prog = '{mk(0, 3'b010, BASE + 4, 12, 32'hcafef00d), mk(1, 3'b010, BASE + 4, 0),
               mk(1, 3'b010, BASE + 24, d)};
      run_prog();
      t_ld += n_flush_busy;
    end
    check(t_ld > 0, "flush during a read: never had a read in flight at a flush");

    // 4. Bypass a late store to another word, and to other bytes of the same word
    defaults();
    do_reset();
    prog = '{mk(0, 3'b010, BASE + 12, 15, 32'h11111111), mk(1, 3'b010, BASE + 4, 0),
             mk(0, 3'b000, BASE + 20, 15, 32'h22), mk(1, 3'b001, BASE + 22, 0)};
    run_prog();
    check(n_flush == 0, $sformatf("no overlap: %0d flushes, expected 0", n_flush));
    check(n_reads == 2, $sformatf("no overlap: %0d reads, expected 2 (both loads went ahead)", n_reads));

    // 5. An unknown older sw, hidden by a younger known sw: forward, no flush
    defaults();
    do_reset();
    prog = '{mk(0, 3'b010, BASE + 8, 20, 32'haaaaaaaa), mk(0, 3'b010, BASE + 8, 0, 32'hbbbbbbbb),
             mk(1, 3'b010, BASE + 8, 3)};
    run_prog();
    check(n_flush == 0, $sformatf("hidden store: %0d flushes, expected 0", n_flush));

    // 6. Every load size at every offset, on bytes with the top bit set
    defaults();
    do_reset();
    for (int i = 0; i < 4; i++) begin
      mem[i]  = 8'h80 | 8'(i);
      gold[i] = mem[i];
    end
    prog.delete();
    for (int j = 0; j < 2; j++) for (int off = 0; off < 4; off++)
      prog.push_back(mk(1, j == 0 ? 3'b000 : 3'b100, BASE + off, 0));
    for (int off = 0; off < 4; off += 2) begin
      prog.push_back(mk(1, 3'b001, BASE + off, 0));
      prog.push_back(mk(1, 3'b101, BASE + off, 0));
    end
    prog.push_back(mk(1, 3'b010, BASE, 0));
    run_prog();
    check(n_ld == 13, $sformatf("load sizes: %0d loads committed", n_ld));

    // 7. Full store queue: nine slow stores, then a load
    defaults();
    do_reset();
    prog.delete();
    for (int i = 0; i < 9; i++) prog.push_back(mk(0, 3'b010, BASE + 4 * (i % WORDS), 40, i));
    prog.push_back(mk(1, 3'b010, BASE + 28, 0));
    repeat (15) cycle();
    t_st = 0;
    foreach (fl[i]) if (!fl[i].o.ld) t_st++;
    check(t_st == SQ_DEPTH && !alloc_ready[0], $sformatf("full: %0d stores in, alloc_ready %0d", t_st, alloc_ready[0]));
    // Probe for one cycle with everything else held off
    @(negedge clk);
    alloc_valid    = '0;
    in_valid       = 1'b0;
    commit_store   = 1'b0;
    commit_load    = 1'b0;
    out_ready      = 1'b0;
    dmem_req_ready = 1'b0;
    dmem_resp      = '0;
    alloc_uop      = '0;
    alloc_uop[0]   = mk_uop(mk(0, 3'b010, BASE, 0), 0);
    #1 check(!alloc_ready[0], "full store queue: a store must be refused");
    alloc_uop[0]   = mk_uop(mk(1, 3'b010, BASE, 0), 0);
    #1 check(alloc_ready[0], "full store queue: a load must still be accepted");
    alloc_uop[1]   = mk_uop(mk(0, 3'b010, BASE, 0), 0);
    #1 check(alloc_ready[0] && !alloc_ready[1], "full store queue: a load, then a store behind it: only the load");
    alloc_uop[1]   = mk_uop(mk(1, 3'b010, BASE, 0), 0);
    #1 check(alloc_ready[1], "full store queue: two loads both fit");
    run_prog();

    // 8. Misprediction with a load's read in flight (memory latency 7): every op
    //    is dropped, and dispatched again as loads from other addresses, which
    //    must wait for the dropped load's slot until its answer comes back
    defaults();
    lat_min = 7;
    lat_max = 7;
    p_alter = 100;
    br_busy = 3;
    do_reset();
    prog.delete();
    for (int i = 0; i < 12; i++) prog.push_back(mk(1, 3'b010, BASE + 4 * (i % WORDS), 0));
    run_prog();
    check(n_br_busy == 3, $sformatf("misprediction during a read: happened %0d times, expected 3", n_br_busy));
    check(n_slot_wait > 0, "misprediction during a read: no load waited for its slot");

    // 8b. Independent loads with slow memory (latency 10): their reads overlap
    defaults();
    lat_min = 10;
    lat_max = 10;
    do_reset();
    prog.delete();
    for (int i = 0; i < 8; i++) prog.push_back(mk(1, 3'b010, BASE + 4 * i, 0));
    run_prog();
    check(max_reads >= 6, $sformatf("independent loads: at most %0d reads in flight, expected 6 or more", max_reads));

    // 9. Random programs: all the checks above, every cycle
    defaults();
    p_disp   = 70;
    p_commit = 70;
    p_out    = 70;
    p_dready = 70;
    lat_min  = 1;
    lat_max  = 8;
    p_br     = 15;
    p_alter  = 50;
    p_two    = 50;
    p_gap    = 15;
    for (int r = 0; r < 2; r++) begin
      do_reset();
      prog.delete();
      for (int i = 0; i < 3000; i++) prog.push_back(rand_op());
      run_prog(200000);
      $display("random %0d: %0d loads, %0d stores committed, %0d memory reads (up to %0d at once, %0d answered out of order), %0d flushes (%0d with a read in flight), %0d mispredictions (%0d ops dropped), %0d loads waited for their slot, %0d cycles dispatched two, %0d ops behind a non-LSQ uop",
               r, n_ld, n_st, n_reads, max_reads, n_ooo, n_flush, n_flush_busy, n_br, n_killed, n_slot_wait,
               n_pair, n_gap);
      check(max_reads >= 3 && n_ooo > 50, "random: too few reads overlapping to mean anything");
      check(n_flush > 20 && n_flush_busy > 0, "random: too few flushes to mean anything");
      check(n_br > 20 && n_killed > 50, "random: too few mispredictions to mean anything");
      check(n_pair > 300 && n_gap > 200, "random: too few double dispatches");
    end

    // 10. Two in one cycle. A slow store and a load of the same word: the load
    //     must count the store (dispatched with it) as older, so it is flushed,
    //     not left with a stale value.
    defaults();
    p_two = 100;
    do_reset();
    prog = '{mk(0, 3'b010, BASE + 4, 15, 32'hcafef00d), mk(1, 3'b010, BASE + 4, 0)};
    run_prog();
    check(n_pair == 1, $sformatf("store and load together: %0d pairs dispatched, expected 1", n_pair));
    check(n_flush >= 1, $sformatf("store and load together: %0d flushes, expected at least 1", n_flush));

    //     Loads into a load queue that does not drain (no commits): one alone,
    //     then two at a time, so the last pair finds one slot and only its
    //     first load goes.
    defaults();
    p_commit = 0;
    do_reset();
    prog.delete();
    for (int i = 0; i < LQ_DEPTH + 1; i++) prog.push_back(mk(1, 3'b010, BASE + 4 * (i % WORDS), 0));
    cycle();
    p_two = 100;
    for (int i = 0; i < 8; i++) cycle();
    t_ld = 0;
    foreach (fl[i]) if (fl[i].o.ld) t_ld++;
    check(t_ld == LQ_DEPTH && n_pair == LQ_DEPTH / 2 - 1 && pi_next == LQ_DEPTH,
          $sformatf("loads in pairs: %0d in the load queue after %0d pairs (next op %0d), expected %0d",
                    t_ld, n_pair, pi_next, LQ_DEPTH));
    p_commit = 100;
    run_prog();

    //     A store in slot 1 behind a uop not for the LSQ, then loads that read it
    defaults();
    p_gap = 100;
    do_reset();
    prog = '{mk(0, 3'b010, BASE + 12, 0, 32'h0badf00d), mk(1, 3'b010, BASE + 12, 2),
             mk(0, 3'b000, BASE + 13, 0, 32'h77), mk(1, 3'b100, BASE + 13, 2)};
    run_prog();
    check(n_gap == 4, $sformatf("behind a non-LSQ uop: %0d ops went in slot 1, expected 4", n_gap));

    $display("load_violation[1]: checked %0d times, %0d of them set", n_shift, n_shift_viol);
    check(n_shift_viol >= 5, "load_violation[1]: too few violated loads behind a committing one");

    if (errors == 0) begin
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
