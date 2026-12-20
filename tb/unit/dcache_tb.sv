// dcache_tb.sv
// Unit test for the non-blocking data cache. Run with: make unit UNIT=dcache
//
// Two caches are tested side by side, with 4 MSHRs and with 1. Each has 8
// lines of 16 bytes and the addresses span 1 KiB, so lines conflict all the
// time. The testbench plays the LSQ (reads with ids, never more than one per
// id; writes, never to a word a read is still waiting for, as the LSQ
// guarantees) and main memory (lines, in order, random latency, not always
// ready). It keeps two copies of memory: what the program has written
// (golden) and what main memory holds.
//
// Checked every cycle:
//   - every read gets exactly one answer, with its id and the golden value
//     from when it was taken; outside the RAM, 0
//   - a write-back is line-aligned and holds exactly the golden bytes of its
//     line at that moment; a line read is line-aligned
// and at the end, after reading every word back, that every read answered and
// the counters agree with what memory saw: accesses, misses (one per line
// read), write-backs; joins (accesses to a line already on its way) are some.
//
//   1. A read miss, then a hit that answers the next cycle
//   2. Hit under miss: a hit answers while an older miss waits (out of order)
//   3. Miss under miss: two misses to other indices both go to memory at once
//      (with 1 MSHR: the second waits)
//   4. Reads joining a missing line: one line read, all answered
//   5. A write to a missing line: merged when it arrives, then written back dirty
//   6. Index conflict: a miss to another line at the index of a pending miss waits
//   7. MSHRs full (4 misses pending): a fifth miss waits, a hit does not
//   8. A missing line with MSHR_TARGETS reads waiting: one more read waits
//   9. A dirty line replaced, then missed again: memory has the written bytes
//  10. Uncached: TOHOST and beyond the RAM
//  11. 30000 random cycles: memory latency 1 to 12, not always ready; then
//      every word read back

/* verilator lint_off DECLFILENAME */   // two modules in this file: the tester and the top
module dcache_tester
  import core_pkg::*;
#(
  parameter int MSHRS = 4
)(
  input  logic clk,
  output bit   done,
  output int   errors,
  output int   checks
);

  localparam int BYTES = 128;
  localparam int LINES = BYTES / LINE_BYTES;
  localparam int SPAN  = 1024;
  localparam int NID   = 1 << MEM_ID_W;

  logic         rst;
  mem_req_t     req;
  logic         req_ready, m_req_ready;
  mem_resp_t    resp;
  line_req_t    m_req;
  line_resp_t   m_resp;
  cache_stats_t stats;

  dcache #(.BYTES(BYTES), .MSHRS(MSHRS)) dut (
    .clk         (clk),
    .rst         (rst),
    .req         (req),
    .req_ready   (req_ready),
    .resp        (resp),
    .m_req       (m_req),
    .m_req_ready (m_req_ready),
    .m_resp      (m_resp),
    .stats       (stats)
  );

  int cyc = 0;

  task automatic fail(string msg);
    $display("FAIL [%0d MSHRs, cycle %0d] %s", MSHRS, cyc, msg);
    errors++;
  endtask

  task automatic check(bit ok, string msg);
    checks++;
    if (!ok) fail(msg);
  endtask

  // ---- Model -------------------------------------------------------------------------
  word_t gold [SPAN/4];
  word_t back [SPAN/4];

  bit    p_v   [NID];                         // a read with this id waits for its answer
  word_t p_exp [NID];
  word_t p_addr[NID];
  int    p_acc [NID];                         // cycle it was taken
  int    p_lat [NID];                         // cycles it took to answer, once answered

  word_t f_addr [$];                          // line reads in memory, in order
  int    f_due  [$];
  line_t f_data [$];

  int n_acc, n_wb, n_fill, n_ans, max_fills;
  int lat_min, lat_max, p_mready;

  // What the requester offers this cycle
  bit         d_v, d_we;
  word_t      d_a, d_wd;
  logic [3:0] d_be;
  mem_id_t    d_id;
  bit         took;                           // ... and whether it was taken

  function automatic int wi(word_t a);  return int'(a[31:2]);  endfunction
  function automatic int lnum(word_t a);  return int'(a[31:4]);  endfunction
  function automatic bit cached(word_t a);  return a < RAM_BYTES;  endfunction

  function automatic line_t line_of(int ln, bit from_gold);
    line_t l;
    for (int k = 0; k < LINE_WORDS; k++)
      l[32*k +: 32] = from_gold ? gold[ln * LINE_WORDS + k] : back[ln * LINE_WORDS + k];
    return l;
  endfunction

  function automatic word_t merge(word_t old, word_t wd, logic [3:0] be);
    for (int i = 0; i < 4; i++) if (be[i]) old[8*i +: 8] = wd[8*i +: 8];
    return old;
  endfunction

  function automatic int n_pending();
    int n = 0;
    foreach (p_v[i]) n += int'(p_v[i]);
    return n;
  endfunction

  // ---- One cycle -----------------------------------------------------------------------
  task automatic step();
    int ln;
    @(negedge clk);
    cyc++;
    req       = '0;
    req.valid = d_v;
    req.addr  = d_a;
    req.we    = d_we;
    req.be    = d_be;
    req.wdata = d_wd;
    req.id    = d_id;
    m_req_ready = ($urandom_range(0, 99) < p_mready);
    m_resp      = '0;
    if (f_due.size() > 0 && f_due[0] <= cyc) begin
      m_resp.valid = 1'b1;
      m_resp.rdata = f_data.pop_front();
      void'(f_addr.pop_front());
      void'(f_due.pop_front());
    end
    #1;

    // Answer to the core
    if (resp.valid) begin
      if (!p_v[resp.id]) fail($sformatf("answer with id %0d, which has no read waiting", resp.id));
      else begin
        check(resp.rdata === p_exp[resp.id], $sformatf("read of %08x (id %0d) answered %08x, expected %08x",
                                                       p_addr[resp.id], resp.id, resp.rdata, p_exp[resp.id]));
        p_v[resp.id]   = 1'b0;
        p_lat[resp.id] = cyc - p_acc[resp.id];
        n_ans++;
      end
    end

    // Memory
    if (m_req.valid && m_req_ready) begin
      ln = lnum(m_req.addr);
      check(m_req.addr[3:0] == 0 && m_req.addr < SPAN, $sformatf("memory request to %08x", m_req.addr));
      if (m_req.we) begin
        check(m_req.wdata === line_of(ln, 1), $sformatf("write-back of %08x: not what was written", m_req.addr));
        for (int k = 0; k < LINE_WORDS; k++) back[ln * LINE_WORDS + k] = m_req.wdata[32*k +: 32];
        n_wb++;
      end else begin
        f_addr.push_back(m_req.addr);
        f_due.push_back(cyc + $urandom_range(lat_min, lat_max));
        f_data.push_back(line_of(ln, 0));       // read when taken
        if (f_addr.size() > max_fills) max_fills = f_addr.size();
        n_fill++;
      end
    end

    // The request
    took = d_v && req_ready;
    if (took) begin
      if (cached(d_a)) n_acc++;
      if (!d_we) begin
        if (p_v[d_id]) fail("testbench bug: a second read with one id");
        p_v[d_id]    = 1'b1;
        p_addr[d_id] = d_a;
        p_exp[d_id]  = cached(d_a) ? gold[wi(d_a)] : '0;
        p_acc[d_id]  = cyc;
      end else if (cached(d_a)) begin
        foreach (p_v[i]) if (p_v[i] && wi(p_addr[i]) == wi(d_a)) fail("testbench bug: a write to a word being read");
        gold[wi(d_a)] = merge(gold[wi(d_a)], d_wd, d_be);
      end
    end
  endtask

  // ---- Requester ---------------------------------------------------------------------------
  function automatic mem_id_t free_id();
    for (int i = 0; i < NID; i++) if (!p_v[i]) return mem_id_t'(i);
    return '0;
  endfunction

  // Offer a request for up to `tries` cycles; `took` says whether it went
  task automatic offer(bit we, word_t a, int tries = 1000, logic [3:0] be = 4'hf, word_t wd = 0);
    d_v  = 1'b1;  d_we = we;  d_a = a;  d_be = be;  d_wd = wd;  d_id = free_id();
    for (int i = 0; i < tries; i++) begin
      step();
      if (took) break;
    end
    d_v = 1'b0;
  endtask

  task automatic rd(word_t a);                    offer(0, a);  endtask
  task automatic wr(word_t a, word_t wd);         offer(1, a, 1000, 4'hf, wd);  endtask

  task automatic idle(int n);
    d_v = 1'b0;
    repeat (n) step();
  endtask

  // Until every read is answered and memory is quiet
  task automatic drain();
    int quiet = 0;
    d_v = 1'b0;
    for (int i = 0; i < 2000 && quiet < 20; i++) begin
      step();
      quiet = (n_pending() == 0 && f_due.size() == 0 && !m_req.valid) ? quiet + 1 : 0;
    end
    check(quiet >= 20, $sformatf("drain: %0d reads never answered", n_pending()));
  endtask

  task automatic do_reset();
    rst = 1'b1;
    d_v = 1'b0;
    m_resp = '0;
    m_req_ready = 1'b1;
    req = '0;
    repeat (2) @(negedge clk);
    rst = 1'b0;
    for (int i = 0; i < SPAN / 4; i++) begin
      back[i] = $urandom;
      gold[i] = back[i];
    end
    foreach (p_v[i]) p_v[i] = 1'b0;
    f_addr.delete();  f_due.delete();  f_data.delete();
    n_acc = 0;  n_wb = 0;  n_fill = 0;  n_ans = 0;  max_fills = 0;
  endtask

  // Address of word w of the k-th line that maps to cache index i
  function automatic word_t at(int i, int k, int w = 0);
    return word_t'((k * LINES + i) * LINE_BYTES + 4 * w);
  endfunction

  mem_id_t id_a, id_b;
  int      fills0, wb0;

  initial begin
    done = 1'b0;  errors = 0;  checks = 0;
    lat_min = 10;  lat_max = 10;  p_mready = 100;
    do_reset();

    // 1. A read miss, then a hit that answers the next cycle
    id_a = free_id();  rd(at(1, 0, 0));  drain();
    check(p_lat[id_a] > 10, $sformatf("1: a miss answered after %0d cycles", p_lat[id_a]));
    id_a = free_id();  rd(at(1, 0, 3));  drain();
    check(p_lat[id_a] == 1, $sformatf("1: a hit answered after %0d cycles, expected 1", p_lat[id_a]));

    // 2. Hit under miss
    id_a = free_id();  rd(at(2, 1, 0));            // misses
    id_b = free_id();  rd(at(1, 0, 1));            // hits, while the miss waits
    check(took, "2: a hit is taken while a miss waits");
    idle(1);
    check(!p_v[id_b] && p_v[id_a], "2: the hit is answered first, the miss still waits");
    drain();

    // 3. Miss under miss
    max_fills = 0;
    rd(at(3, 1));  rd(at(4, 1));
    idle(3);
    if (MSHRS > 1) check(max_fills == 2, $sformatf("3: %0d line reads at once, expected 2", max_fills));
    else           check(max_fills == 1, $sformatf("3: %0d line reads at once with 1 MSHR, expected 1", max_fills));
    drain();

    // 4. Reads joining a missing line
    fills0 = n_fill;
    for (int w = 0; w < LINE_WORDS; w++) rd(at(5, 2, w));
    drain();
    check(n_fill == fills0 + 1, $sformatf("4: %0d line reads for one line", n_fill - fills0));

    // 5. A write to a missing line
    rd(at(6, 1, 0));                               // misses
    wr(at(6, 1, 2), 32'h5eed_f00d);                // joins it
    rd(at(6, 1, 2));                               // gets the merged value (checked)
    drain();
    wb0 = n_wb;
    rd(at(6, 3, 0));                               // replaces it: dirty
    drain();
    check(n_wb == wb0 + 1 && back[wi(at(6, 1, 2))] == 32'h5eed_f00d, "5: the merged write is written back");

    // 6. Index conflict
    rd(at(7, 1));                                  // misses
    offer(0, at(7, 2), 3);                         // same index, other line
    check(!took, "6: a miss to the index of a pending miss waits");
    drain();
    rd(at(7, 2));
    check(took, "6: and goes once the first is in");
    drain();

    // 7. MSHRs full
    if (MSHRS > 1) begin
      rd(at(0, 0));  drain();                      // resident, for the hit below
      for (int i = 1; i <= MSHRS; i++) rd(at(i, 4));
      offer(0, at(5, 4), 3);
      check(!took, "7: a fifth miss waits while the MSHRs are full");
      offer(0, at(0, 0, 1), 1);
      check(took, "7: a hit is still taken");
      drain();
    end

    // 8. A missing line with MSHR_TARGETS reads waiting
    lat_min = 20;  lat_max = 20;
    for (int w = 0; w < MSHR_TARGETS; w++) rd(at(2, 5, w % LINE_WORDS));
    offer(0, at(2, 5, 1), 3);
    check(!took, "8: one read too many for the missing line waits");
    drain();
    lat_min = 10;  lat_max = 10;

    // 9. A dirty line replaced, then missed again
    rd(at(3, 6));  drain();
    wr(at(3, 6, 1), 32'hfeed_beef);
    rd(at(3, 7));  drain();                        // replaces it
    rd(at(3, 6, 1));  drain();                     // checked against golden
    check(back[wi(at(3, 6, 1))] == 32'hfeed_beef, "9: memory has the written word");

    // 10. Uncached
    fills0 = n_fill;
    wr(TOHOST_ADDR, 32'h1);
    rd(TOHOST_ADDR);
    rd(word_t'(RAM_BYTES) + 32'h40);
    drain();
    check(n_fill == fills0, "10: uncached accesses read no line");

    // 11. Random
    do_reset();
    lat_min = 1;  lat_max = 12;  p_mready = 70;
    for (int n = 0; n < 30000 && errors < 10; n++) begin
      int    r;
      word_t a;
      bit    w;
      // Keep the current request now and then while it waits (the LSQ may or may not)
      if (!(d_v && !took && $urandom_range(0, 1) == 1)) begin
        r = $urandom_range(0, 99);
        if (r < 2)       a = (r == 0) ? TOHOST_ADDR : word_t'(RAM_BYTES) + 4 * $urandom_range(0, 15);
        else if (r < 60) a = word_t'($urandom_range(0, 2 * BYTES / 4 - 1) * 4);
        else             a = word_t'($urandom_range(0, SPAN / 4 - 1) * 4);
        w = ($urandom_range(0, 2) == 0);
        foreach (p_v[i]) if (p_v[i] && wi(p_addr[i]) == wi(a)) w = 1'b0;   // never a word being read
        d_v  = ($urandom_range(0, 3) != 0) && (w || n_pending() < NID);
        d_we = w;
        d_a  = a;
        d_be = 4'($urandom_range(1, 15));
        d_wd = $urandom;
        d_id = free_id();
      end
      step();
    end
    drain();
    // Read everything back: the cache and memory together hold what was written
    for (int i = 0; i < SPAN / 4; i++) begin
      rd(word_t'(4 * i));
      if (n_pending() >= NID - 1) drain();
    end
    drain();
    // Every miss is one line read; joins are accesses that found their line on its way
    check(stats.accesses == n_acc && stats.writebacks == n_wb && stats.misses == n_fill &&
          stats.misses + stats.joins <= stats.accesses,
          $sformatf("counters: %0d accesses, %0d misses, %0d joins, %0d write-backs; memory saw %0d accesses, %0d line reads, %0d write-backs",
                    stats.accesses, stats.misses, stats.joins, stats.writebacks, n_acc, n_fill, n_wb));
    $display("random, %0d MSHRs: %0d accesses, %0d misses (up to %0d line reads at once), %0d joins, %0d write-backs, %0d answers",
             MSHRS, stats.accesses, stats.misses, max_fills, stats.joins, n_wb, n_ans);
    check(n_fill > 1500 && n_wb > 500 && stats.joins > 200 &&
          stats.accesses - stats.misses - stats.joins > 1000,
          "random: too few hits, misses, joins or write-backs to mean anything");
    if (MSHRS > 1) check(max_fills >= 3, "random: misses never overlapped");
    done = 1'b1;
  end

endmodule

/* verilator lint_on DECLFILENAME */
module dcache_tb;
  logic clk;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  bit done4, done1;
  int err4, err1, chk4, chk1;

  dcache_tester #(.MSHRS(4)) t4 (.clk(clk), .done(done4), .errors(err4), .checks(chk4));
  dcache_tester #(.MSHRS(1)) t1 (.clk(clk), .done(done1), .errors(err1), .checks(chk1));

  initial begin
    wait (done4 && done1);
    if (err4 + err1 == 0) begin
      $display("PASS (%0d checks)", chk4 + chk1);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", err4 + err1, chk4 + chk1);
    end
  end

endmodule
