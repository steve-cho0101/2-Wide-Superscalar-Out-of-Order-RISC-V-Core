// icache_tb.sv
// Unit test for the instruction cache. Run with: make unit UNIT=icache
//
// The cache under test is small (8 lines of 16 bytes) and the addresses span
// 1 KiB, so lines conflict all the time. The testbench plays fetch (one
// request at a time, sometimes changing it while the cache is busy) and main
// memory (a line at a time, random latency, not always ready). Every cycle is
// checked against a model of the tags, valid bits and state:
//   - req_ready exactly when the model takes requests
//   - a hit answers the next cycle, a miss the cycle after its line arrives,
//     always with the word from memory and the next one in its line (0 past
//     the line's end); nothing else answers
//   - a miss reads the right line, once; nothing goes to memory on a hit, and
//     the I-cache never writes
//   - addresses outside the RAM answer 0
//   - the counters: accesses and misses
//
//   1. A miss, then hits on every word of the line, back to back
//   2. A conflicting line replaces it; the first misses again
//   3. A request changed while the cache is busy: only the one accepted counts
//   4. Outside the RAM
//   5. 30000 random cycles: memory latency 1 to 8, not always ready

module icache_tb;
  import core_pkg::*;

  localparam int BYTES = 128;                   // 8 lines
  localparam int LINES = BYTES / LINE_BYTES;
  localparam int SPAN  = 1024;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  mem_req_t     req;
  logic         req_ready, m_req_ready;
  imem_resp_t   resp;
  line_req_t    m_req;
  line_resp_t   m_resp;
  cache_stats_t stats;

  icache #(.BYTES(BYTES)) dut (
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
  word_t back [SPAN/4];                         // main memory (never written)
  bit    m_valid [LINES];
  int    m_line  [LINES];

  typedef enum {S_IDLE, S_FILL, S_WAIT} st_e;
  st_e   st;
  word_t pend;

  bit    exp_resp;
  word_t exp_data, exp_data2;
  bit    mem_due_v;
  int    mem_due_cyc;
  line_t mem_due_data;
  int    acc_m, miss_m;
  int    lat_min, lat_max, p_mready;

  function automatic int lidx(word_t a);  return int'(a[31:4]) % LINES;  endfunction
  function automatic int lnum(word_t a);  return int'(a[31:4]);  endfunction
  function automatic int wi(word_t a);    return int'(a[31:2]);  endfunction

  // The word after a's in its line, or 0 if a is the line's last word
  function automatic word_t next_in_line(word_t a);
    return (a[3:2] == 2'd3) ? 32'd0 : back[wi(a) + 1];
  endfunction

  function automatic line_t back_line(int ln);
    line_t l;
    for (int k = 0; k < LINE_WORDS; k++) l[32*k +: 32] = back[ln * LINE_WORDS + k];
    return l;
  endfunction

  function automatic void model_reset();
    for (int i = 0; i < SPAN / 4; i++) back[i] = $urandom;
    for (int i = 0; i < LINES; i++) begin
      m_valid[i] = 1'b0;
      m_line[i]  = 0;
    end
    st        = S_IDLE;
    exp_resp  = 1'b0;
    mem_due_v = 1'b0;
    acc_m = 0;  miss_m = 0;
  endfunction

  bit took, was_hit;

  task automatic step(bit v, word_t a = 0);
    bit hit;
    int i;

    @(negedge clk);
    cyc++;
    req       = '0;
    req.valid = v;
    req.addr  = a;
    m_req_ready = ($urandom_range(0, 99) < p_mready);
    m_resp      = '0;
    if (mem_due_v && cyc >= mem_due_cyc) begin
      m_resp.valid = 1'b1;
      m_resp.rdata = mem_due_data;
    end
    #1;

    check(req_ready === (st == S_IDLE), $sformatf("req_ready=%0d in state %s", req_ready, st.name()));
    check(resp.valid === exp_resp, $sformatf("resp.valid=%0d, expected %0d", resp.valid, exp_resp));
    if (exp_resp && resp.valid)
      check(resp.rdata[0] === exp_data && resp.rdata[1] === exp_data2,
            $sformatf("instructions %08x %08x, expected %08x %08x", resp.rdata[0], resp.rdata[1], exp_data, exp_data2));
    if (st == S_FILL)
      check(m_req.valid && !m_req.we && m_req.addr == {pend[31:4], 4'b0},
            $sformatf("fill: valid %0d we %0d addr %08x, expected %08x", m_req.valid, m_req.we,
                      m_req.addr, {pend[31:4], 4'b0}));
    else
      check(!m_req.valid, $sformatf("memory request %08x in state %s", m_req.addr, st.name()));

    exp_resp = 1'b0;
    took     = v && st == S_IDLE;
    was_hit  = 1'b0;
    if (m_resp.valid) mem_due_v = 1'b0;
    case (st)
      S_IDLE: if (took) begin
        if (a >= RAM_BYTES) begin
          exp_resp = 1'b1;
          exp_data  = '0;
          exp_data2 = '0;
        end else begin
          acc_m++;
          i   = lidx(a);
          hit = m_valid[i] && m_line[i] == lnum(a);
          was_hit = hit;
          if (hit) begin
            exp_resp = 1'b1;
            exp_data  = back[wi(a)];
            exp_data2 = next_in_line(a);
          end else begin
            miss_m++;
            pend = a;
            st   = S_FILL;
          end
        end
      end
      S_FILL: if (m_req_ready) begin
        mem_due_v    = 1'b1;
        mem_due_cyc  = cyc + $urandom_range(lat_min, lat_max);
        mem_due_data = back_line(lnum(pend));
        st = S_WAIT;
      end
      S_WAIT: if (m_resp.valid) begin
        i = lidx(pend);
        m_valid[i] = 1'b1;
        m_line[i]  = lnum(pend);
        exp_resp   = 1'b1;
        exp_data   = back[wi(pend)];
        exp_data2  = next_in_line(pend);
        st = S_IDLE;
      end
    endcase
  endtask

  task automatic access(word_t a);
    bit h;
    do step(1, a); while (!took);
    h = was_hit;
    while (st != S_IDLE || exp_resp) step(0);
    was_hit = h;
  endtask

  task automatic do_reset();
    rst = 1'b1;
    req = '0;  m_req_ready = 1'b1;  m_resp = '0;
    repeat (2) @(negedge clk);
    rst = 1'b0;
    model_reset();
  endtask

  function automatic word_t at(int i, int k, int w = 0);
    return word_t'((k * LINES + i) * LINE_BYTES + 4 * w);
  endfunction

  int busy;

  initial begin
    lat_min  = 4;
    lat_max  = 4;
    p_mready = 100;
    do_reset();

    // 1. A miss, then hits on every word of the line, back to back
    access(at(1, 0, 2));
    check(!was_hit && stats.misses == 1, "1: the first fetch misses");
    for (int w = 0; w < LINE_WORDS; w++) begin
      step(1, at(1, 0, w));
      check(took && was_hit, $sformatf("1: word %0d hits, taken at once", w));
    end
    step(0);

    // 2. A conflicting line replaces it
    access(at(1, 5, 0));
    check(!was_hit, "2: another line at the same index misses");
    access(at(1, 0, 0));
    check(!was_hit, "2: the first line was replaced");
    access(at(1, 0, 3));
    check(was_hit, "2: and is back");

    // 3. A request changed while the cache is busy
    step(1, at(4, 2, 0));
    busy = 0;
    while (st != S_IDLE) begin
      step(1, at($urandom_range(0, 7), $urandom_range(0, 7), $urandom_range(0, 3)));
      busy++;
    end
    check(busy > 3, "3: the miss kept the cache busy");
    while (exp_resp) step(0);

    // 4. Outside the RAM
    access(word_t'(RAM_BYTES));
    check(stats.accesses == acc_m, "4: not counted as an access");

    // 5. Random
    do_reset();
    lat_min  = 1;
    lat_max  = 8;
    p_mready = 70;
    for (int n = 0; n < 30000 && errors < 10; n++) begin
      word_t a;
      int    r;
      r = $urandom_range(0, 99);
      if (r < 2)       a = word_t'(RAM_BYTES) + 4 * $urandom_range(0, 15);
      else if (r < 70) a = word_t'($urandom_range(0, 2 * BYTES / 4 - 1) * 4);
      else             a = word_t'($urandom_range(0, SPAN / 4 - 1) * 4);
      step($urandom_range(0, 3) != 0, a);
    end
    while (st != S_IDLE || exp_resp) step(0);
    $display("random: %0d accesses, %0d hits, %0d misses", acc_m, acc_m - miss_m, miss_m);
    check(stats.accesses == acc_m && stats.misses == miss_m && stats.writebacks == 0,
          $sformatf("counters: %0d/%0d/%0d, expected %0d/%0d/0", stats.accesses, stats.misses,
                    stats.writebacks, acc_m, miss_m));
    check(miss_m > 1500 && acc_m - miss_m > 1500, "random: too few hits or misses to mean anything");

    if (errors == 0) begin
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
