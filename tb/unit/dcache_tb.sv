// dcache_tb.sv
// Unit test for the data cache. Run with: make unit UNIT=dcache
//
// The cache under test is small (8 lines of 16 bytes) and the addresses span
// 1 KiB, so lines conflict all the time. The testbench plays the LSQ (one
// request at a time, sometimes changing it while the cache is not ready, as
// the LSQ may) and main memory (a line at a time, random latency, not always
// ready). Every cycle is checked against a model: the tags, valid and dirty
// bits, the state (taking requests, writing back, filling, waiting), and two
// copies of memory: what the program has written (golden) and what main
// memory holds. It checks:
//   - req_ready exactly when the model takes requests
//   - a read hit answers the next cycle, a read miss the cycle after its line
//     arrives, always with the golden value; nothing else answers
//   - a miss whose victim is dirty writes it back first, with the golden bytes
//     of that line; a clean victim is not written; then the right line is read
//   - nothing goes to memory on a hit
//   - addresses outside the RAM: a read answers 0, a write changes nothing
//   - the counters: accesses, misses, writebacks
//
//   1. A read miss, then hits on every word of the line
//   2. Back-to-back hits: one answer per cycle
//   3. A write hit makes the line dirty; evicting it writes the merged line back
//   4. A clean line is evicted without a write
//   5. A write miss reads the line, merges its bytes, and is dirty
//   6. Byte enables: one byte, a halfword, the whole word
//   7. Uncached: TOHOST and beyond the RAM
//   8. A request changed while the cache is busy: only the one accepted counts
//   9. 30000 random cycles: memory latency 1 to 8, not always ready

module dcache_tb;
  import core_pkg::*;

  localparam int BYTES = 128;                   // 8 lines
  localparam int LINES = BYTES / LINE_BYTES;
  localparam int SPAN  = 1024;                  // addresses used: 64 lines

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  mem_req_t     req;
  logic         req_ready, m_req_ready;
  mem_resp_t    resp;
  line_req_t    m_req;
  line_resp_t   m_resp;
  cache_stats_t stats;

  dcache #(.BYTES(BYTES)) dut (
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

  // ---- Model ---------------------------------------------------------------------------
  word_t gold [SPAN/4];                         // what the program has written
  word_t back [SPAN/4];                         // what main memory holds
  bit    m_valid [LINES];
  bit    m_dirty [LINES];
  int    m_line  [LINES];                       // which line (address / LINE_BYTES) is held

  typedef enum {S_IDLE, S_WB, S_FILL, S_WAIT} st_e;
  st_e      st;
  mem_req_t pend;
  int       victim;                             // line being written back

  bit    exp_resp;                              // an answer is due this cycle
  word_t exp_data;
  bit    mem_due_v;                             // main memory's answer, when it is due
  int    mem_due_cyc;
  line_t mem_due_data;
  int    acc_m, miss_m, wb_m;
  int    lat_min, lat_max, p_mready;

  function automatic int lidx(word_t a);  return int'(a[31:4]) % LINES;  endfunction
  function automatic int lnum(word_t a);  return int'(a[31:4]);  endfunction
  function automatic bit cached(word_t a);  return a < RAM_BYTES;  endfunction
  function automatic int wi(word_t a);  return int'(a[31:2]);  endfunction   // word index

  function automatic line_t gold_line(int ln);
    line_t l;
    for (int k = 0; k < LINE_WORDS; k++) l[32*k +: 32] = gold[ln * LINE_WORDS + k];
    return l;
  endfunction

  function automatic line_t back_line(int ln);
    line_t l;
    for (int k = 0; k < LINE_WORDS; k++) l[32*k +: 32] = back[ln * LINE_WORDS + k];
    return l;
  endfunction

  function automatic word_t merge(word_t old, word_t wd, logic [3:0] be);
    for (int i = 0; i < 4; i++) if (be[i]) old[8*i +: 8] = wd[8*i +: 8];
    return old;
  endfunction

  function automatic void model_reset();
    for (int i = 0; i < SPAN / 4; i++) begin
      back[i] = $urandom;
      gold[i] = back[i];
    end
    for (int i = 0; i < LINES; i++) begin
      m_valid[i] = 1'b0;
      m_dirty[i] = 1'b0;
      m_line[i]  = 0;
    end
    st        = S_IDLE;
    exp_resp  = 1'b0;
    mem_due_v = 1'b0;
    acc_m = 0;  miss_m = 0;  wb_m = 0;
  endfunction

  // ---- One cycle -------------------------------------------------------------------------
  // v/a/we/be/wd: the request offered this cycle
  bit took;                                     // the last step's request was accepted
  bit was_hit;                                  // ... and hit

  task automatic step(bit v, word_t a = 0, bit we = 0, logic [3:0] be = 4'hf, word_t wd = 0);
    bit    hit, acc;
    int    i, ln;
    word_t w;
    line_t l;

    @(negedge clk);
    cyc++;
    req       = '0;
    req.valid = v;
    req.addr  = a;
    req.we    = we;
    req.be    = be;
    req.wdata = wd;
    m_req_ready = ($urandom_range(0, 99) < p_mready);
    m_resp      = '0;
    if (mem_due_v && cyc >= mem_due_cyc) begin
      m_resp.valid = 1'b1;
      m_resp.rdata = mem_due_data;
    end
    #1;

    // ---- Checks
    check(req_ready === (st == S_IDLE), $sformatf("req_ready=%0d in state %s", req_ready, st.name()));
    check(resp.valid === exp_resp, $sformatf("resp.valid=%0d, expected %0d", resp.valid, exp_resp));
    if (exp_resp && resp.valid)
      check(resp.rdata === exp_data, $sformatf("read data %08x, expected %08x", resp.rdata, exp_data));
    case (st)
      S_WB: begin
        check(m_req.valid && m_req.we && m_req.addr == word_t'(m_line[victim] * LINE_BYTES),
              $sformatf("writeback: valid %0d we %0d addr %08x, expected line %08x",
                        m_req.valid, m_req.we, m_req.addr, m_line[victim] * LINE_BYTES));
        check(m_req.wdata === gold_line(m_line[victim]),
              $sformatf("writeback of %08x: data differs from what was written", m_req.addr));
      end
      S_FILL:
        check(m_req.valid && !m_req.we && m_req.addr == {pend.addr[31:4], 4'b0},
              $sformatf("fill: valid %0d we %0d addr %08x, expected %08x",
                        m_req.valid, m_req.we, m_req.addr, {pend.addr[31:4], 4'b0}));
      default:
        check(!m_req.valid, $sformatf("memory request %08x (we %0d) in state %s", m_req.addr, m_req.we, st.name()));
    endcase

    // ---- The edge
    exp_resp = 1'b0;
    acc      = v && st == S_IDLE;
    took     = acc;
    was_hit  = 1'b0;
    if (m_resp.valid) mem_due_v = 1'b0;
    case (st)
      S_IDLE: if (acc) begin
        if (!cached(a)) begin
          if (!we) begin
            exp_resp = 1'b1;
            exp_data = '0;
          end
        end else begin
          acc_m++;
          i   = lidx(a);
          ln  = lnum(a);
          hit = m_valid[i] && m_line[i] == ln;
          was_hit = hit;
          if (hit) begin
            if (we) begin
              gold[wi(a)] = merge(gold[wi(a)], wd, be);
              m_dirty[i]    = 1'b1;
            end else begin
              exp_resp = 1'b1;
              exp_data = gold[wi(a)];
            end
          end else begin
            miss_m++;
            pend = req;
            if (m_valid[i] && m_dirty[i]) begin
              wb_m++;
              victim = i;
              st     = S_WB;
            end else begin
              st = S_FILL;
            end
          end
        end
      end
      S_WB: if (m_req_ready) begin
        ln = m_line[victim];
        for (int k = 0; k < LINE_WORDS; k++) back[ln * LINE_WORDS + k] = m_req.wdata[32*k +: 32];
        st = S_FILL;
      end
      S_FILL: if (m_req_ready) begin
        mem_due_v    = 1'b1;
        mem_due_cyc  = cyc + $urandom_range(lat_min, lat_max);
        mem_due_data = back_line(lnum(pend.addr));     // read when accepted
        st = S_WAIT;
      end
      S_WAIT: if (m_resp.valid) begin
        i = lidx(pend.addr);
        m_valid[i] = 1'b1;
        m_line[i]  = lnum(pend.addr);
        m_dirty[i] = pend.we;
        if (pend.we) gold[wi(pend.addr)] = merge(gold[wi(pend.addr)], pend.wdata, pend.be);
        else begin
          exp_resp = 1'b1;
          exp_data = gold[wi(pend.addr)];
        end
        st = S_IDLE;
      end
    endcase
  endtask

  // Offer a request until the cache takes it, then let any miss finish
  task automatic access(word_t a, bit we = 0, logic [3:0] be = 4'hf, word_t wd = 0);
    bit h;
    do step(1, a, we, be, wd); while (!took);
    h = was_hit;
    while (st != S_IDLE || exp_resp) step(0);
    was_hit = h;                                  // whether this access hit
  endtask

  task automatic do_reset();
    rst = 1'b1;
    req = '0;  m_req_ready = 1'b1;  m_resp = '0;
    repeat (2) @(negedge clk);
    rst = 1'b0;
    model_reset();
  endtask

  // Address of word w of the k-th line that maps to cache index i
  function automatic word_t at(int i, int k, int w = 0);
    return word_t'((k * LINES + i) * LINE_BYTES + 4 * w);
  endfunction

  int base_wb, base_miss, stall_seen;

  initial begin
    lat_min  = 3;
    lat_max  = 3;
    p_mready = 100;
    do_reset();

    // 1. A read miss, then hits on every word of the line
    access(at(2, 0, 1));
    check(miss_m == 1 && stats.misses == 1, "1: the first read misses");
    for (int w = 0; w < LINE_WORDS; w++) begin
      access(at(2, 0, w));
      check(was_hit, $sformatf("1: word %0d of a filled line hits", w));
    end

    // 2. Back-to-back hits: one answer per cycle (the model checks each the next cycle)
    for (int w = 0; w < 8; w++) begin
      step(1, at(2, 0, w % LINE_WORDS));
      check(took && was_hit, "2: back-to-back hits are taken every cycle");
    end
    step(0);

    // 3. A write hit makes the line dirty; evicting it writes the merged line back
    access(at(2, 0, 3), 1, 4'hf, 32'hdead_beef);
    base_wb = wb_m;
    access(at(2, 1, 0));                          // same index, other line
    check(wb_m == base_wb + 1 && stats.writebacks == 1, "3: evicting a dirty line writes it back");
    check(back[wi(at(2, 0, 3))] == 32'hdead_beef, "3: main memory has the written word");
    access(at(2, 0, 3));
    check(!was_hit, "3: the evicted line misses again");

    // 4. A clean line is evicted without a write (the model fails on any write)
    base_wb = wb_m;
    access(at(5, 0));
    access(at(5, 1));
    check(wb_m == base_wb, "4: a clean victim is not written back");

    // 5. A write miss reads the line, merges its bytes, and is dirty
    base_miss = miss_m;
    access(at(6, 3, 2), 1, 4'hf, 32'h1234_5678);
    check(miss_m == base_miss + 1, "5: a write to an absent line misses");
    access(at(6, 3, 2));
    check(was_hit, "5: then the line is there");
    base_wb = wb_m;
    access(at(6, 0));
    check(wb_m == base_wb + 1, "5: and dirty: evicting it writes it back");

    // 6. Byte enables
    access(at(7, 0, 1), 1, 4'b0001, 32'hffff_ffaa);
    access(at(7, 0, 1), 1, 4'b1100, 32'hbbcc_ffff);
    access(at(7, 0, 1), 1, 4'b0010, 32'hffff_11ff);
    access(at(7, 0, 1));                          // checked against the model's merge
    access(at(7, 1, 1));                          // and written back merged
    check(back[wi(at(7, 0, 1))] == 32'hbbcc_11aa, "6: bytes merged in main memory");

    // 7. Uncached
    base_miss = miss_m;
    access(TOHOST_ADDR, 1, 4'hf, 32'h1);
    access(TOHOST_ADDR);
    access(word_t'(RAM_BYTES) + 32'h40);
    check(miss_m == base_miss && stats.accesses == acc_m, "7: uncached accesses are not counted, nothing is filled");

    // 8. A request changed while the cache is busy: only the accepted one counts
    step(1, at(3, 4, 0));                         // misses: busy for a while
    stall_seen = 0;
    while (st != S_IDLE) begin
      step(1, at(1, $urandom_range(0, 7), $urandom_range(0, 3)), 1'($urandom_range(0, 1)),
           4'hf, $urandom);
      stall_seen++;
    end
    check(stall_seen > 3, "8: the miss kept the cache busy");
    while (exp_resp) step(0);

    // 9. Random
    do_reset();
    lat_min  = 1;
    lat_max  = 8;
    p_mready = 70;
    for (int n = 0; n < 30000 && errors < 10; n++) begin
      word_t a;
      int    r;
      r = $urandom_range(0, 99);
      if (r < 3)       a = (r == 0) ? TOHOST_ADDR : word_t'(RAM_BYTES) + 4 * $urandom_range(0, 15);
      else if (r < 60) a = word_t'($urandom_range(0, 2 * BYTES / 4 - 1) * 4);   // a hot spot: twice the cache
      else             a = word_t'($urandom_range(0, SPAN / 4 - 1) * 4);
      step($urandom_range(0, 3) != 0, a, $urandom_range(0, 2) == 0, 4'($urandom_range(1, 15)), $urandom);
    end
    while (st != S_IDLE || exp_resp) step(0);
    check(stats.accesses == acc_m && stats.misses == miss_m && stats.writebacks == wb_m,
          $sformatf("counters: %0d/%0d/%0d, expected %0d/%0d/%0d", stats.accesses, stats.misses,
                    stats.writebacks, acc_m, miss_m, wb_m));
    $display("random: %0d accesses, %0d hits, %0d misses, %0d writebacks", acc_m, acc_m - miss_m, miss_m, wb_m);
    check(miss_m > 1500 && wb_m > 500 && acc_m - miss_m > 1000, "random: too few hits, misses or writebacks to mean anything");

    if (errors == 0) begin
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
