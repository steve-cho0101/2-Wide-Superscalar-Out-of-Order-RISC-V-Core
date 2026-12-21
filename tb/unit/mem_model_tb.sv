// mem_model_tb.sv
// Unit test for the memory model. Run with: make unit UNIT=mem_model
//
// Checks, at latency 1 and latency 5: read data arrives exactly LATENCY cycles
// after the request, back-to-back reads come back in order, byte-enable writes
// change only the selected bytes, a read after a write sees the new data, and
// each answer carries its read's id. The instruction port answers with the
// word asked for and the next one (0 past the end of the RAM), after LATENCY
// cycles.
//
// Then line_mem (the memory behind the caches), at latency 3: word k of a line
// is the k-th word of the array the testbench loads, a written line reads back
// on both ports, reads on both ports come back after exactly 3 cycles and in
// order, and outside the RAM a line reads as 0.

module mem_model_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  int errors = 0;

  // One memory per latency under test
  localparam int LAT_A = 1;
  localparam int LAT_B = 5;

  mem_req_t  req_a, req_b;
  mem_resp_t  resp_a, resp_b;
  imem_resp_t iresp_a, iresp_b;
  mem_req_t   ireq_a, ireq_b;
  logic       rdy_a, rdy_b, irdy_a, irdy_b;

  mem_model #(.BYTES(1024), .LATENCY(LAT_A)) mem_a (
    .clk(clk), .rst(rst),
    .i_req(ireq_a), .i_req_ready(irdy_a), .i_resp(iresp_a),
    .d_req(req_a), .d_req_ready(rdy_a), .d_resp(resp_a));

  mem_model #(.BYTES(1024), .LATENCY(LAT_B)) mem_b (
    .clk(clk), .rst(rst),
    .i_req(ireq_b), .i_req_ready(irdy_b), .i_resp(iresp_b),
    .d_req(req_b), .d_req_ready(rdy_b), .d_resp(resp_b));

  // line_mem, latency 3
  localparam int LAT_L = 3;
  line_req_t  li_req, ld_req;
  line_resp_t li_resp, ld_resp;
  logic       li_rdy, ld_rdy;

  line_mem #(.BYTES(1024), .LATENCY(LAT_L)) mem_l (
    .clk(clk), .rst(rst),
    .i_req(li_req), .i_req_ready(li_rdy), .i_resp(li_resp),
    .d_req(ld_req), .d_req_ready(ld_rdy), .d_resp(ld_resp));

  function automatic line_t mk_line(word_t seed);
    line_t l;
    for (int k = 0; k < LINE_WORDS; k++) l[32*k +: 32] = seed + word_t'(k);
    return l;
  endfunction

  // Read `addrs` back to back on one port; each must answer LAT_L cycles later with `exp`
  task automatic line_reads(string name, bit iport, word_t addrs [], line_t exp []);
    int got = 0, cycle = 0;
    int sent_at [$];
    while (got < addrs.size() && cycle < 40) begin
      line_req_t r;
      line_resp_t rs;
      r = '0;
      if (cycle < addrs.size()) begin
        r.valid = 1'b1;
        r.addr  = addrs[cycle];
        sent_at.push_back(cycle);
      end
      if (iport) li_req = r; else ld_req = r;
      @(posedge clk);
      #1;
      cycle++;
      rs = iport ? li_resp : ld_resp;
      if (rs.valid) begin
        if (cycle - sent_at[got] != LAT_L)
          begin $display("FAIL line_mem %s: read %0d answered after %0d cycles", name, got, cycle - sent_at[got]); errors++; end
        if (rs.rdata !== exp[got])
          begin $display("FAIL line_mem %s: read %0d got %h, expected %h", name, got, rs.rdata, exp[got]); errors++; end
        got++;
      end
    end
    if (got != addrs.size()) begin
      $display("FAIL line_mem %s: %0d of %0d responses", name, got, addrs.size());
      errors++;
    end
    li_req = '0;
    ld_req = '0;
  endtask

  // Drive one request on both memories for one cycle.
  task automatic send(logic we, word_t addr, logic [3:0] be, word_t wdata);
    req_a = '{valid: 1'b1, addr: addr, we: we, be: be, wdata: wdata, id: '0};
    req_b = req_a;
    @(posedge clk);
    #1;
    req_a = '0;
    req_b = '0;
  endtask

  // Issue reads of `addrs` on back-to-back cycles and check every response
  // arrives exactly `lat` cycles after its request, in order, with `expected`.
  task automatic check_reads(string name, word_t addrs [], word_t expected []);
    int    sent, got, cycle;
    int    sent_at [$];
    req_a = '0;
    req_b = '0;
    for (int which = 0; which < 2; which++) begin
      int lat = (which == 0) ? LAT_A : LAT_B;
      sent = 0; got = 0; cycle = 0;
      sent_at.delete();
      while (got < addrs.size() && cycle < 50) begin
        mem_req_t r;
        r = '0;
        if (sent < addrs.size()) begin
          r = '{valid: 1'b1, addr: addrs[sent], we: 1'b0, be: 4'b0, wdata: '0, id: mem_id_t'(sent + 3)};
          sent_at.push_back(cycle);
          sent++;
        end
        if (which == 0) req_a = r; else req_b = r;
        @(posedge clk);
        #1;
        cycle++;
        begin
          mem_resp_t resp;
          resp = (which == 0) ? resp_a : resp_b;
          if (resp.valid) begin
            int waited = cycle - sent_at[got];
            if (waited != lat)
              begin $display("FAIL %s (latency %0d): read %0d answered after %0d cycles", name, lat, got, waited); errors++; end
            if (resp.id !== mem_id_t'(got + 3))
              begin $display("FAIL %s (latency %0d): read %0d came back with id %0d", name, lat, got, resp.id); errors++; end
            if (resp.rdata !== expected[got])
              begin $display("FAIL %s (latency %0d): read %0d got %08x, expected %08x", name, lat, got, resp.rdata, expected[got]); errors++; end
            got++;
          end
        end
      end
      if (got != addrs.size()) begin
        $display("FAIL %s (latency %0d): %0d of %0d responses", name, lat, got, addrs.size());
        errors++;
      end
      req_a = '0;
      req_b = '0;
      repeat (LAT_B + 1) @(posedge clk);   // drain
      #1;
    end
  endtask

  // Instruction port: read `addrs` back to back on both memories; each answer
  // must come `lat` cycles later with the word and the next one
  task automatic check_ifetch(string name, word_t addrs [], word_t w0 [], word_t w1 []);
    for (int which = 0; which < 2; which++) begin
      int lat = (which == 0) ? LAT_A : LAT_B;
      int got = 0, cycle = 0;
      int sent_at [$];
      while (got < addrs.size() && cycle < 50) begin
        mem_req_t   r;
        imem_resp_t rs;
        r = '0;
        if (cycle < addrs.size()) begin
          r.valid = 1'b1;
          r.addr  = addrs[cycle];
          sent_at.push_back(cycle);
        end
        if (which == 0) ireq_a = r; else ireq_b = r;
        @(posedge clk);
        #1;
        cycle++;
        rs = (which == 0) ? iresp_a : iresp_b;
        if (rs.valid) begin
          if (cycle - sent_at[got] != lat)
            begin $display("FAIL %s (latency %0d): fetch %0d answered after %0d cycles", name, lat, got, cycle - sent_at[got]); errors++; end
          if (rs.rdata[0] !== w0[got] || rs.rdata[1] !== w1[got])
            begin $display("FAIL %s (latency %0d): fetch %0d got %08x %08x, expected %08x %08x", name, lat, got,
                           rs.rdata[0], rs.rdata[1], w0[got], w1[got]); errors++; end
          got++;
        end
      end
      if (got != addrs.size()) begin
        $display("FAIL %s (latency %0d): %0d of %0d fetches answered", name, lat, got, addrs.size());
        errors++;
      end
      ireq_a = '0;
      ireq_b = '0;
      repeat (LAT_B + 1) @(posedge clk);
      #1;
    end
  endtask

  initial begin
    rst   = 1'b1;
    req_a = '0;
    req_b = '0;
    ireq_a = '0;
    ireq_b = '0;
    li_req = '0;
    ld_req = '0;
    repeat (2) @(posedge clk);
    #1;
    rst = 1'b0;

    // Writes, including partial ones
    send(1'b1, 32'h00, 4'b1111, 32'h1111_1111);
    send(1'b1, 32'h04, 4'b1111, 32'h2222_2222);
    send(1'b1, 32'h08, 4'b1111, 32'hAABB_CCDD);
    send(1'b1, 32'h08, 4'b0010, 32'h0000_EE00);   // byte 1 only
    send(1'b1, 32'h0C, 4'b1100, 32'h1234_0000);   // upper half only

    check_reads("back-to-back reads",
                '{32'h00, 32'h04, 32'h08, 32'h0C, 32'h02},
                '{32'h1111_1111, 32'h2222_2222, 32'hAABB_EEDD, 32'h1234_0000, 32'h1111_1111});

    // A read issued right after a write sees the new value
    send(1'b1, 32'h04, 4'b1111, 32'hDEAD_BEEF);
    check_reads("read after write", '{32'h04}, '{32'hDEAD_BEEF});

    // Outside the RAM: reads return 0
    check_reads("out of range", '{32'h1000_0000}, '{32'h0});

    // Instruction port: two words, the second also across a 16-byte line, and
    // 0 past the end of the RAM (the last word is 0x3fc)
    send(1'b1, 32'h3fc, 4'b1111, 32'h7777_7777);
    check_ifetch("instruction port", '{32'h00, 32'h04, 32'h0c, 32'h3f8, 32'h3fc, 32'h1000_0000},
                 '{32'h1111_1111, 32'hDEAD_BEEF, 32'h1234_0000, 32'h0, 32'h7777_7777, 32'h0},
                 '{32'hDEAD_BEEF, 32'hAABB_EEDD, 32'h0, 32'h7777_7777, 32'h0, 32'h0});

    // ---- line_mem
    for (int i = 0; i < 1024 / 4; i++) mem_l.mem[i] = 32'h100 + i;   // as $readmemh would
    line_reads("layout", 1, '{32'h20, 32'h30}, '{mk_line(32'h108), mk_line(32'h10c)});
    ld_req = '{valid: 1'b1, addr: 32'h40, we: 1'b1, wdata: mk_line(32'hcafe_0000)};
    @(posedge clk);
    #1;
    ld_req = '{valid: 1'b1, addr: 32'h3f0, we: 1'b1, wdata: mk_line(32'hbeef_0000)};
    @(posedge clk);
    #1;
    ld_req = '0;
    line_reads("written, data port", 0, '{32'h40, 32'h3f0, 32'h0},
               '{mk_line(32'hcafe_0000), mk_line(32'hbeef_0000), mk_line(32'h100)});
    line_reads("written, instruction port", 1, '{32'h3f0, 32'h40},
               '{mk_line(32'hbeef_0000), mk_line(32'hcafe_0000)});
    if (mem_l.mem[32'h44 >> 2] != 32'hcafe_0001) begin
      $display("FAIL line_mem: word 1 of the written line is %08x in the array", mem_l.mem[32'h44 >> 2]);
      errors++;
    end
    line_reads("out of range", 0, '{32'h1000_0000}, '{line_t'(0)});

    if (errors == 0) begin
      $display("PASS");
      $finish;
    end else begin
      $fatal(1, "%0d failure(s)", errors);
    end
  end

endmodule
