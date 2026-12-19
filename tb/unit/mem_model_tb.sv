// mem_model_tb.sv
// Unit test for the memory model. Run with: make unit UNIT=mem_model
//
// Checks, at latency 1 and latency 5: read data arrives exactly LATENCY cycles
// after the request, back-to-back reads come back in order, byte-enable writes
// change only the selected bytes, and a read after a write sees the new data.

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
  mem_resp_t resp_a, resp_b, iresp_a, iresp_b;
  logic      rdy_a, rdy_b, irdy_a, irdy_b;

  mem_model #(.BYTES(1024), .LATENCY(LAT_A)) mem_a (
    .clk(clk), .rst(rst),
    .i_req('0), .i_req_ready(irdy_a), .i_resp(iresp_a),
    .d_req(req_a), .d_req_ready(rdy_a), .d_resp(resp_a));

  mem_model #(.BYTES(1024), .LATENCY(LAT_B)) mem_b (
    .clk(clk), .rst(rst),
    .i_req('0), .i_req_ready(irdy_b), .i_resp(iresp_b),
    .d_req(req_b), .d_req_ready(rdy_b), .d_resp(resp_b));

  // Drive one request on both memories for one cycle.
  task automatic send(logic we, word_t addr, logic [3:0] be, word_t wdata);
    req_a = '{valid: 1'b1, addr: addr, we: we, be: be, wdata: wdata};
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
          r = '{valid: 1'b1, addr: addrs[sent], we: 1'b0, be: 4'b0, wdata: '0};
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

  initial begin
    rst   = 1'b1;
    req_a = '0;
    req_b = '0;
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

    if (errors == 0) begin
      $display("PASS");
      $finish;
    end else begin
      $fatal(1, "%0d failure(s)", errors);
    end
  end

endmodule
