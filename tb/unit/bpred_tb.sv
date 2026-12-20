// bpred_tb.sv
// Unit test for the branch predictor. Run with: make unit UNIT=bpred
//
// Two predictors get the same inputs: one built as bimodal (PRED_BIMODAL), one
// as TAGE (PRED_TAGE). Each has a model (class Model below), written
// separately from the RTL: the folding, indexing and update rules are coded
// again from the description in bpred.sv. Every cycle:
//   - pred_taken, btb_hit and btb_target must match the model's lookup
//   - then the model applies the same training as the clock edge
// and every 64 cycles (and at the end of each test) every table entry inside
// each predictor (counters, tags, useful counts, BTB) is compared with the
// model's, so a wrong update shows up even before it changes a prediction.
//
// Besides matching the model, the predictors must learn what they should.
// These "branch streams" look up a branch and train it in the same cycle, with
// the prediction just made, and the history kept like fetch keeps it:
//
//   1. After reset: no BTB hits, everything predicted not taken
//   2. Bimodal counter: one taken moves it to taken; three taken need two not
//      taken to flip back (saturation at 3)
//   3. BTB: a jalr's target is found for its PC; a PC with the same index
//      but another tag misses; a new target replaces the old one
//   4. A period-3 pattern (taken, taken, not taken): TAGE learns it (>= 98%
//      of the last 300), bimodal cannot (<= 70%)
//   5. A loop of 4: its exit is predicted by TAGE, missed every time by bimodal
//   6. Correlated branches: a random branch, then one that goes the same way.
//      TAGE predicts the second (>= 95%); bimodal guesses (<= 65%)
//   7. The useful counts are halved every 2048 conditional branches
//   8. 12000 random cycles: lookups and training on separate PCs and
//      histories, a few PCs so the tagged tables get hits, outcomes partly
//      biased and partly random, fetch-time predictions sometimes wrong; a
//      reset in the middle
//   9. 6000 random cycles on only 8 contexts (4 PCs x 2 fixed histories). The
//      PCs differ by multiples of 0x404, which gives them the same index in
//      every table but different tags, so they fight over the same entries:
//      entries gain useful counts, and a misprediction finds no free entry
//      and ages them
// At the end, every TAGE update rule must have run many times.
//
// Inputs change on the falling edge; outputs are checked just after.

module bpred_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // Shared inputs; train_pred_taken is per predictor (each trains on its own prediction)
  word_t lookup_pc, train_pc, train_target;
  ghr_t  lookup_ghr, train_ghr;
  logic  train_valid, train_cond, train_taken, train_jalr;
  logic  tp_b, tp_t;

  logic  pt_b, hit_b, pt_t, hit_t;
  word_t tg_b, tg_t;

  bpred #(.PRED(PRED_BIMODAL)) dut_b (
    .clk (clk), .rst (rst),
    .lookup_pc (lookup_pc), .lookup_ghr (lookup_ghr),
    .pred_taken (pt_b), .btb_hit (hit_b), .btb_target (tg_b),
    .train_valid (train_valid), .train_pc (train_pc), .train_ghr (train_ghr),
    .train_cond (train_cond), .train_taken (train_taken), .train_pred_taken (tp_b),
    .train_jalr (train_jalr), .train_target (train_target)
  );

  bpred #(.PRED(PRED_TAGE)) dut_t (
    .clk (clk), .rst (rst),
    .lookup_pc (lookup_pc), .lookup_ghr (lookup_ghr),
    .pred_taken (pt_t), .btb_hit (hit_t), .btb_target (tg_t),
    .train_valid (train_valid), .train_pc (train_pc), .train_ghr (train_ghr),
    .train_cond (train_cond), .train_taken (train_taken), .train_pred_taken (tp_t),
    .train_jalr (train_jalr), .train_target (train_target)
  );

  int errors = 0;
  int checks = 0;

  task automatic fail(string msg);
    if (errors < 20) $display("FAIL %s", msg);
    errors++;
  endtask

  task automatic check(bit ok, string msg);
    checks++;
    if (!ok) fail(msg);
  endtask

  // ---- Model ----------------------------------------------------------------------------
  localparam int NT = TAGE_TABLES;
  localparam int IW = $clog2(TAGE_ENTRIES);    // 8
  localparam int TW = TAGE_TAG_W;               // 9

  class Model;
    bit       tage;                             // 1: TAGE, 0: bimodal
    bit [1:0] bim  [BHT_ENTRIES];
    bit       bv   [BTB_ENTRIES];
    word_t    bpc  [BTB_ENTRIES];               // the whole PC; only the tag bits are compared
    word_t    btgt [BTB_ENTRIES];
    bit [2:0] ctr  [NT][TAGE_ENTRIES];
    bit [TW-1:0] tg [NT][TAGE_ENTRIES];
    bit [1:0] u    [NT][TAGE_ENTRIES];
    int       age;                              // conditional trainings since the last halving
    int       n_prov, n_alloc, n_aged, n_halve; // how often each update rule ran (coverage)

    function new(bit is_tage);
      tage = is_tage;
      reset();
    endfunction

    function void reset();
      foreach (bim[i]) bim[i] = 2'd1;
      foreach (bv[i])  bv[i]  = 1'b0;
      for (int t = 0; t < NT; t++)
        for (int i = 0; i < TAGE_ENTRIES; i++) begin
          ctr[t][i] = 3'd3;
          tg[t][i]  = '0;
          u[t][i]   = '0;
        end
      age = 0;
    endfunction

    // History length of table t, and the history folded to w bits: XOR of
    // consecutive w-bit chunks of its newest len bits
    function int hlen(int t);
      case (t)
        0: return 4;
        1: return 8;
        2: return 16;
        default: return 32;
      endcase
    endfunction

    function int unsigned fold(ghr_t h, int len, int w);
      longint unsigned m, r;
      m = (len >= 64) ? 64'(h) : (64'(h) & ((64'd1 << len) - 1));
      r = 0;
      for (int c = 0; c < 64; c += w) r ^= (m >> c);
      return int'(r & ((64'd1 << w) - 1));
    endfunction

    function int unsigned idx(int t, word_t pc, ghr_t h);
      return ((pc >> 2) ^ (pc >> 10) ^ fold(h, hlen(t), IW)) & (TAGE_ENTRIES - 1);
    endfunction

    function int unsigned tag(int t, word_t pc, ghr_t h);
      return ((pc >> 2) ^ fold(h, hlen(t), TW) ^ (fold(h, hlen(t), TW - 1) << 1)) & ((1 << TW) - 1);
    endfunction

    function int unsigned bidx(word_t pc);
      return (pc >> 2) & (BHT_ENTRIES - 1);
    endfunction

    // TAGE lookup: provider (longest matching table, -1 if none), its
    // prediction, and the alternate's
    function void look(word_t pc, ghr_t h, output int prov, output bit pred, output bit alt);
      int alt_t;
      prov  = -1;
      alt_t = -1;
      for (int t = NT - 1; t >= 0; t--)
        if (tg[t][idx(t, pc, h)] == TW'(tag(t, pc, h))) begin
          if (prov < 0)       prov  = t;
          else if (alt_t < 0) alt_t = t;
        end
      pred = (prov  >= 0) ? ctr[prov][idx(prov, pc, h)][2]   : bim[bidx(pc)][1];
      alt  = (alt_t >= 0) ? ctr[alt_t][idx(alt_t, pc, h)][2] : bim[bidx(pc)][1];
    endfunction

    function bit predict(word_t pc, ghr_t h);
      int p; bit pr, al;
      if (!tage) return bim[bidx(pc)][1];
      look(pc, h, p, pr, al);
      return pr;
    endfunction

    function bit btb_hit(word_t pc);
      int i = (pc >> 2) % BTB_ENTRIES;
      return bv[i] && (bpc[i] >> (2 + $clog2(BTB_ENTRIES))) == (pc >> (2 + $clog2(BTB_ENTRIES)));
    endfunction

    function word_t btb_target(word_t pc);
      return btgt[(pc >> 2) % BTB_ENTRIES];
    endfunction

    // The clock edge, with training
    function void train(bit valid, word_t pc, ghr_t h, bit cond, bit taken, bit pred_taken,
                        bit jalr, word_t target);
      int p, start, i;
      bit pr, al, done;
      bit [1:0] u_old [NT][TAGE_ENTRIES];
      if (!valid) return;
      if (jalr) begin
        i = (pc >> 2) % BTB_ENTRIES;
        bv[i]   = 1'b1;
        bpc[i]  = pc;
        btgt[i] = target;
      end
      if (!cond) return;

      if (!tage) begin
        bim[bidx(pc)] = sat2(bim[bidx(pc)], taken);
        return;
      end

      u_old = u;
      look(pc, h, p, pr, al);
      if (p < 0) begin
        bim[bidx(pc)] = sat2(bim[bidx(pc)], taken);
      end else begin
        n_prov++;
        i = idx(p, pc, h);
        ctr[p][i] = sat3(ctr[p][i], taken);
        if (pr != al) u[p][i] = sat2(u[p][i], pr == taken);
      end

      if (pred_taken != taken && p != NT - 1) begin
        start = p + 1;                         // p = -1: from table 0
        done  = 1'b0;
        for (int t = start; t < NT; t++)
          if (!done && u_old[t][idx(t, pc, h)] == 0) begin
            done = 1'b1;
            n_alloc++;
            tg[t][idx(t, pc, h)]  = TW'(tag(t, pc, h));
            ctr[t][idx(t, pc, h)] = taken ? 3'd4 : 3'd3;
          end
        if (!done) n_aged++;
        if (!done)
          for (int t = start; t < NT; t++)
            u[t][idx(t, pc, h)] = sat2(u_old[t][idx(t, pc, h)], 1'b0);
      end

      age++;
      if (age == 2048) begin                   // every useful count halves (from before this edge)
        age = 0;
        n_halve++;
        for (int t = 0; t < NT; t++)
          for (int j = 0; j < TAGE_ENTRIES; j++) u[t][j] = u_old[t][j] >> 1;
      end
    endfunction

    function bit [1:0] sat2(bit [1:0] c, bit up);
      if (up) return (c == 3) ? c : c + 1;
      return (c == 0) ? c : c - 1;
    endfunction

    function bit [2:0] sat3(bit [2:0] c, bit up);
      if (up) return (c == 7) ? c : c + 1;
      return (c == 0) ? c : c - 1;
    endfunction
  endclass

  Model mb, mt;

  // ---- One cycle ----------------------------------------------------------------------------
  int cyc;
  bit tp_from_model;                   // train_pred_taken = the model's prediction for the trained branch
  bit last_b, last_t;                  // predictions made this cycle for lookup_pc

  task automatic step(word_t lpc, ghr_t lghr,
                      bit tv = 0, word_t tpc = 0, ghr_t tghr = 0, bit tcond = 0, bit ttaken = 0,
                      bit tjalr = 0, word_t ttarget = 0, bit tpb = 0, bit tpt = 0);
    bit eb, et;
    @(negedge clk);
    cyc++;
    lookup_pc    = lpc;
    lookup_ghr   = lghr;
    train_valid  = tv;
    train_pc     = tpc;
    train_ghr    = tghr;
    train_cond   = tcond;
    train_taken  = ttaken;
    train_jalr   = tjalr;
    train_target = ttarget;
    tp_b         = tp_from_model ? mb.predict(tpc, tghr) : tpb;
    tp_t         = tp_from_model ? mt.predict(tpc, tghr) : tpt;
    #1;

    eb = mb.predict(lpc, lghr);
    et = mt.predict(lpc, lghr);
    last_b = pt_b;
    last_t = pt_t;
    check(pt_b === eb, $sformatf("cycle %0d bimodal: pc %08x predicted %0d, model %0d", cyc, lpc, pt_b, eb));
    check(pt_t === et, $sformatf("cycle %0d TAGE: pc %08x ghr %08x predicted %0d, model %0d",
                                 cyc, lpc, lghr, pt_t, et));
    check(hit_b === mb.btb_hit(lpc) && hit_t === mt.btb_hit(lpc),
          $sformatf("cycle %0d: pc %08x BTB hit %0d/%0d, model %0d", cyc, lpc, hit_b, hit_t, mb.btb_hit(lpc)));
    if (mb.btb_hit(lpc))
      check(tg_b === mb.btb_target(lpc) && tg_t === mt.btb_target(lpc),
            $sformatf("cycle %0d: pc %08x BTB target %08x/%08x, model %08x", cyc, lpc, tg_b, tg_t,
                      mb.btb_target(lpc)));

    mb.train(tv, tpc, tghr, tcond, ttaken, tp_b, tjalr, ttarget);
    mt.train(tv, tpc, tghr, tcond, ttaken, tp_t, tjalr, ttarget);
    if (cyc % 64 == 0) compare_tables();
  endtask

  // Every entry inside the predictors against the models (after the edge)
  task automatic compare_tables();
    int bad;
    @(posedge clk);
    #1;
    bad = 0;
    for (int i = 0; i < BHT_ENTRIES; i++)
      if (dut_b.bim[i] !== mb.bim[i] || dut_t.bim[i] !== mt.bim[i]) bad++;
    for (int i = 0; i < BTB_ENTRIES; i++)
      if (dut_b.btb_valid[i] !== mb.bv[i] || (mb.bv[i] && dut_b.btb_tgt[i] !== mb.btgt[i])) bad++;
    for (int t = 0; t < NT; t++)
      for (int i = 0; i < TAGE_ENTRIES; i++)
        if (dut_t.t_ctr[t][i] !== mt.ctr[t][i] || dut_t.t_tag[t][i] !== mt.tg[t][i] ||
            dut_t.t_u[t][i] !== mt.u[t][i]) begin
          if (bad < 3)
            $display("  table %0d entry %0d: ctr %0d tag %03x u %0d, model ctr %0d tag %03x u %0d", t, i,
                     dut_t.t_ctr[t][i], dut_t.t_tag[t][i], dut_t.t_u[t][i], mt.ctr[t][i], mt.tg[t][i], mt.u[t][i]);
          bad++;
        end
    check(bad == 0, $sformatf("cycle %0d: %0d table entries differ from the model", cyc, bad));
  endtask

  task automatic do_reset();
    @(negedge clk);
    rst         = 1'b1;
    train_valid = 1'b0;
    @(negedge clk);
    @(negedge clk);
    rst = 1'b0;
    mb.reset();
    mt.reset();
  endtask

  // ---- Branch streams: look up and train in the same cycle, like fetch then commit --------
  ghr_t s_ghr;                         // history, kept like fetch keeps it
  int   ok_b, ok_t, n_s;               // correct predictions, counted when counting is on
  bit   counting;

  task automatic branch(word_t pc, bit taken);
    step(pc, s_ghr, 1, pc, s_ghr, 1, taken, 0, 0);   // tp_from_model: trained with this very prediction
    if (counting) begin
      n_s++;
      if (last_b == taken) ok_b++;
      if (last_t == taken) ok_t++;
    end
    s_ghr = {s_ghr[GHR_LEN-2:0], taken};
  endtask

  task automatic stream_start();
    do_reset();
    s_ghr    = '0;
    ok_b     = 0;
    ok_t     = 0;
    n_s      = 0;
    counting = 1'b0;
  endtask

  // ---- Tests ----------------------------------------------------------------------------------
  initial begin
    word_t pcs [8];
    int    k;
    mb = new(0);
    mt = new(1);
    rst = 1'b1;
    cyc = 0;
    tp_from_model = 1'b1;
    lookup_pc = '0;  lookup_ghr = '0;  train_valid = 1'b0;  train_pc = '0;  train_ghr = '0;
    train_cond = 1'b0;  train_taken = 1'b0;  train_jalr = 1'b0;  train_target = '0;
    tp_b = 1'b0;  tp_t = 1'b0;

    // 1. After reset
    do_reset();
    for (int i = 0; i < 200; i++) begin
      step($urandom, ghr_t'({$urandom, $urandom}));
      check(!pt_b && !hit_b && !hit_t, "after reset: a hit or a taken prediction");
    end
    compare_tables();

    // 2. Bimodal counter
    stream_start();
    step(32'h100, '0);
    check(!pt_b, "bimodal: taken before any training");
    step(32'h100, '0, 1, 32'h100, '0, 1, 1);          // taken once: 1 -> 2
    step(32'h100, '0);
    check(pt_b, "bimodal: not taken after one taken");
    step(32'h100, '0, 1, 32'h100, '0, 1, 1);          // 3
    step(32'h100, '0, 1, 32'h100, '0, 1, 1);          // stays 3
    step(32'h100, '0, 1, 32'h100, '0, 1, 0);          // 2
    step(32'h100, '0);
    check(pt_b, "bimodal: flipped after one not taken from 3");
    step(32'h100, '0, 1, 32'h100, '0, 1, 0);          // 1
    step(32'h100, '0);
    check(!pt_b, "bimodal: still taken after two not taken");
    compare_tables();

    // 3. BTB
    stream_start();
    step(32'h1040, '0, 1, 32'h1040, '0, 0, 1, 1, 32'h5000);     // jalr at 0x1040 -> 0x5000
    step(32'h1040, '0);
    check(hit_b && tg_b == 32'h5000, "BTB: trained jalr not found");
    step(32'h1140, '0);                                         // same index, other tag
    check(!hit_b, "BTB: hit for another PC with the same index");
    step(32'h1040, '0, 1, 32'h1040, '0, 0, 1, 1, 32'h6000);     // new target
    step(32'h1040, '0);
    check(hit_b && tg_b == 32'h6000, "BTB: target not replaced");
    compare_tables();

    // 4. Period 3: taken, taken, not taken
    stream_start();
    for (int i = 0; i < 600; i++) begin
      counting = (i >= 300);
      branch(32'h2000, (i % 3) != 2);
    end
    $display("period 3: bimodal %0d%%, TAGE %0d%% of the last %0d", 100 * ok_b / n_s, 100 * ok_t / n_s, n_s);
    check(ok_t * 100 >= 98 * n_s, "TAGE did not learn a period-3 pattern");
    check(ok_b * 100 <= 70 * n_s, "bimodal did better than a 2-bit counter can on a period-3 pattern");
    compare_tables();

    // 5. A loop of 4 (taken 3 times, then the exit)
    stream_start();
    k = 0;
    for (int i = 0; i < 1600; i++) begin
      counting = (i >= 800);
      branch(32'h3000, (i % 4) != 3);
    end
    $display("loop of 4: bimodal %0d%%, TAGE %0d%%", 100 * ok_b / n_s, 100 * ok_t / n_s);
    check(ok_t * 100 >= 98 * n_s, "TAGE did not learn a loop of 4");
    check(ok_b * 100 <= 80 * n_s, "bimodal predicted loop exits");
    compare_tables();

    // 6. Correlated: a random branch, then one that goes the same way
    stream_start();
    for (int i = 0; i < 1500; i++) begin
      bit r;
      r = 1'($urandom);
      counting = 1'b0;
      branch(32'h4000, r);
      counting = (i >= 750);
      branch(32'h4010, r);
    end
    $display("correlated: bimodal %0d%%, TAGE %0d%% on the second branch", 100 * ok_b / n_s, 100 * ok_t / n_s);
    check(ok_t * 100 >= 95 * n_s, "TAGE did not learn a correlated branch");
    check(ok_b * 100 <= 65 * n_s, "bimodal predicted a correlated branch it cannot see");
    compare_tables();

    // 7. Useful counts halve every 2048 conditional branches: give some
    //    entries useful counts, then count to the next halving
    stream_start();
    for (int i = 0; i < 900; i++) branch(32'h2000, (i % 3) != 2);
    begin
      int sum_before, sum_after;
      sum_before = 0;
      for (int t = 0; t < NT; t++) for (int i = 0; i < TAGE_ENTRIES; i++) sum_before += int'(mt.u[t][i]);
      check(sum_before > 0, "halving test: no useful counts to halve");
      for (int i = mt.age; i < 2047; i++) step(32'h9990, '0, 1, 32'h7000, '0, 0, 0, 1, 32'h0);  // jalr: no count
      // the 2048th conditional branch halves everything
      while (mt.age != 0) step(32'h9990, '0, 1, 32'h7000, '0, 1, 0);
      sum_after = 0;
      for (int t = 0; t < NT; t++) for (int i = 0; i < TAGE_ENTRIES; i++) sum_after += int'(mt.u[t][i]);
      compare_tables();
      check(sum_after < sum_before, $sformatf("halving: useful counts %0d before, %0d after", sum_before, sum_after));
    end

    // 8. Random
    tp_from_model = 1'b0;
    for (int half = 0; half < 2; half++) begin
      stream_start();
      foreach (pcs[i]) pcs[i] = {16'h0, 14'($urandom), 2'b00};
      for (int i = 0; i < 6000; i++) begin
        word_t p;
        bit    cond, tk, wrong;
        p     = pcs[$urandom_range(0, 7)];
        cond  = ($urandom_range(0, 9) < 8);
        // biased per PC, with a third of the outcomes random
        tk    = ($urandom_range(0, 2) == 0) ? 1'($urandom) : p[4];
        wrong = ($urandom_range(0, 4) == 0);             // fetch-time prediction disagreeing with the model
        step(pcs[$urandom_range(0, 7)], ($urandom_range(0, 1) == 1) ? s_ghr : ghr_t'($urandom),
             ($urandom_range(0, 9) < 9), p, s_ghr, cond, tk, !cond, $urandom,
             mb.predict(p, s_ghr) ^ wrong, mt.predict(p, s_ghr) ^ wrong);
        if (cond) s_ghr = {s_ghr[GHR_LEN-2:0], tk};
      end
      compare_tables();
    end

    // 9. Few contexts: the same entries over and over
    stream_start();
    pcs[0] = {16'h0, 14'($urandom), 2'b00} & ~32'h0000_3FFC | 32'h0000_0100;
    for (int i = 1; i < 4; i++) pcs[i] = pcs[0] ^ (32'h404 * i);
    for (int i = 0; i < 6000; i++) begin
      word_t p;
      ghr_t  h;
      bit    tk, wrong;
      p     = pcs[$urandom_range(0, 3)];
      h     = ($urandom_range(0, 1) == 1) ? ghr_t'(32'h0000_00A5) : ghr_t'(32'h0F0F_1234);
      tk    = ($urandom_range(0, 4) == 0) ? !(p[10] ^ p[11] ^ h[0]) : (p[10] ^ p[11] ^ h[0]);  // 80% one way
      wrong = ($urandom_range(0, 3) == 0);
      step(p, h, 1, p, h, 1, tk, 0, 0, mb.predict(p, h) ^ wrong, mt.predict(p, h) ^ wrong);
    end
    compare_tables();
    tp_from_model = 1'b1;

    // Every TAGE update rule must have run, or matching the model proves little
    $display("TAGE rules run (whole test): provider %0d, new entry %0d, aged %0d, halved %0d",
             mt.n_prov, mt.n_alloc, mt.n_aged, mt.n_halve);
    check(mt.n_prov > 100 && mt.n_alloc > 100 && mt.n_aged > 10 && mt.n_halve >= 2,
          "some TAGE update rule hardly ran");

    if (errors == 0) begin
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
