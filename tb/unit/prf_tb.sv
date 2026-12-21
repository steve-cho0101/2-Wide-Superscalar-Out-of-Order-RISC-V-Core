// prf_tb.sv
// Unit test for the physical register file. Run with: make unit UNIT=prf
//
//   1. Reset clears every register
//   2. A CDB write lands; nothing is written unless valid && writes_rd
//   3. p0 stays 0, and the bypass never returns a value for p0
//   4. Every read port works on its own address
//   5. Bypass: a register written this cycle reads as the new value
//   6. 3000 random cycles against a shadow copy of the registers
//   7. Two write ports (the 2-wide core: two CDBs, 12 read ports): 5000
//      random cycles with two writes to different registers, reads often of
//      either one (bypassed from its bus), p0 never written
//
// Inputs change on the falling edge; reads are checked just after, before the
// next rising edge writes anything.

module prf_tb;
  import core_pkg::*;

  localparam int NUM_RD = 2 * NUM_FUS + 1;

  logic  clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  preg_t rd_addr [NUM_RD];
  word_t rd_data [NUM_RD];
  cdb_t  cdb;

  prf #(.NUM_RD(NUM_RD)) dut (
    .clk     (clk),
    .rst     (rst),
    .rd_addr (rd_addr),
    .rd_data (rd_data),
    .cdb     (cdb)
  );

  // Two write ports
  localparam int NUM_RD2 = 2 * (NUM_FUS + 1) + 2;
  preg_t      rd_addr2 [NUM_RD2];
  word_t      rd_data2 [NUM_RD2];
  cdb_t [1:0] cdb2;

  prf #(.NUM_RD(NUM_RD2), .NUM_CDB(2)) dut2 (
    .clk     (clk),
    .rst     (rst),
    .rd_addr (rd_addr2),
    .rd_data (rd_data2),
    .cdb     (cdb2)
  );
  word_t shadow2 [NUM_PREGS];
  int    n_both;                  // cycles with both buses writing

  int    errors = 0;
  int    checks = 0;
  word_t shadow [NUM_PREGS];      // what the registers should hold
  word_t want;                    // random test: expected read value

  task automatic fail(string msg);
    $display("FAIL %s", msg);
    errors++;
  endtask

  // Put a write on the CDB for the next rising edge (or nothing, if !valid).
  task automatic drive_cdb(bit valid, bit writes_rd, preg_t prd, word_t value);
    cdb           = '0;
    cdb.valid     = valid;
    cdb.writes_rd = writes_rd;
    cdb.prd       = prd;
    cdb.value     = value;
  endtask

  // Write one register and let the clock edge happen.
  task automatic write(preg_t prd, word_t value);
    @(negedge clk);
    drive_cdb(1'b1, 1'b1, prd, value);
    @(negedge clk);
    drive_cdb(1'b0, 1'b0, '0, '0);
  endtask

  // Read register `p` on port `port` (no CDB write this cycle).
  task automatic expect_reg(int port, preg_t p, word_t expected, string what);
    checks++;
    rd_addr[port] = p;
    #1;
    if (rd_data[port] !== expected)
      fail($sformatf("%s: port %0d p%0d = %08x, expected %08x", what, port, p, rd_data[port], expected));
  endtask

  // Every register, read through every port, must match the shadow copy.
  task automatic check_all(string what);
    for (int p = 0; p < NUM_PREGS; p++)
      expect_reg(p % NUM_RD, preg_t'(p), shadow[p], what);
  endtask

  initial begin
    cdb2 = '0;
    for (int i = 0; i < NUM_RD2; i++) rd_addr2[i] = '0;
    rst = 1'b1;
    drive_cdb(1'b0, 1'b0, '0, '0);
    for (int i = 0; i < NUM_RD; i++) rd_addr[i] = '0;
    for (int p = 0; p < NUM_PREGS; p++) shadow[p] = '0;
    repeat (2) @(negedge clk);
    rst = 1'b0;

    // ---- 1. Reset ---------------------------------------------------------
    check_all("after reset");

    // ---- 2. Writes ----------------------------------------------------------
    write(6'd5, 32'hDEAD_BEEF);
    shadow[5] = 32'hDEAD_BEEF;
    expect_reg(0, 6'd5, 32'hDEAD_BEEF, "write p5");

    @(negedge clk);
    drive_cdb(1'b1, 1'b0, 6'd6, 32'h1111_1111);         // a branch: valid, but no register
    @(negedge clk);
    drive_cdb(1'b0, 1'b1, 6'd7, 32'h2222_2222);         // not valid
    @(negedge clk);
    drive_cdb(1'b0, 1'b0, '0, '0);
    expect_reg(0, 6'd6, 32'h0, "writes_rd=0 must not write");
    expect_reg(0, 6'd7, 32'h0, "valid=0 must not write");

    write(6'd5, 32'h0000_0042);                          // overwrite
    shadow[5] = 32'h0000_0042;
    expect_reg(3, 6'd5, 32'h0000_0042, "overwrite p5");

    // ---- 3. p0 ----------------------------------------------------------------
    @(negedge clk);
    drive_cdb(1'b1, 1'b1, 6'd0, 32'hFFFF_FFFF);
    rd_addr[0] = '0;
    #1;
    checks++;
    if (rd_data[0] !== '0) fail("p0 must not be bypassed");
    @(negedge clk);
    drive_cdb(1'b0, 1'b0, '0, '0);
    expect_reg(0, 6'd0, 32'h0, "p0 must not be written");

    // ---- 4. Every register, every port ----------------------------------------
    for (int p = 1; p < NUM_PREGS; p++) begin
      write(preg_t'(p), 32'hA000_0000 | word_t'(p * 3));
      shadow[p] = 32'hA000_0000 | word_t'(p * 3);
    end
    check_all("all registers");

    // All ports at once, each on a different register
    checks++;
    for (int i = 0; i < NUM_RD; i++) rd_addr[i] = preg_t'(10 + 5 * i);
    #1;
    for (int i = 0; i < NUM_RD; i++)
      if (rd_data[i] !== shadow[10 + 5 * i])
        fail($sformatf("ports at once: port %0d wrong", i));

    // ---- 5. Bypass ----------------------------------------------------------------
    @(negedge clk);
    drive_cdb(1'b1, 1'b1, 6'd20, 32'hCAFE_0020);
    rd_addr[0] = 6'd20;                                   // reads the register being written
    rd_addr[1] = 6'd21;                                   // a different one
    #1;
    checks++;
    if (rd_data[0] !== 32'hCAFE_0020) fail($sformatf("bypass: got %08x", rd_data[0]));
    if (rd_data[1] !== shadow[21])    fail("bypass leaked into another port");
    @(negedge clk);
    drive_cdb(1'b0, 1'b0, '0, '0);
    shadow[20] = 32'hCAFE_0020;
    expect_reg(0, 6'd20, 32'hCAFE_0020, "bypassed value also written");

    @(negedge clk);
    drive_cdb(1'b1, 1'b0, 6'd22, 32'hBAD0_0022);          // writes_rd=0: no bypass
    rd_addr[0] = 6'd22;
    #1;
    checks++;
    if (rd_data[0] !== shadow[22]) fail("bypass with writes_rd=0");
    @(negedge clk);
    drive_cdb(1'b0, 1'b0, '0, '0);

    // ---- 6. Random ----------------------------------------------------------------
    for (int cyc = 0; cyc < 3000; cyc++) begin
      @(negedge clk);
      drive_cdb($urandom_range(0, 3) != 0, $urandom_range(0, 4) != 0,
                preg_t'($urandom_range(0, NUM_PREGS - 1)), $urandom);
      for (int i = 0; i < NUM_RD; i++)
        rd_addr[i] = ($urandom_range(0, 3) == 0) ? cdb.prd                       // often the one being written
                                                 : preg_t'($urandom_range(0, NUM_PREGS - 1));
      #1;
      checks++;
      for (int i = 0; i < NUM_RD; i++) begin
        want = (cdb.valid && cdb.writes_rd && cdb.prd != 0 && rd_addr[i] == cdb.prd)
                   ? cdb.value : shadow[rd_addr[i]];
        if (rd_data[i] !== want) begin
          fail($sformatf("random cycle %0d port %0d p%0d: got %08x, expected %08x",
                         cyc, i, rd_addr[i], rd_data[i], want));
          break;
        end
      end
      if (cdb.valid && cdb.writes_rd && cdb.prd != 0) shadow[cdb.prd] = cdb.value;
      if (errors > 10) break;
    end
    @(negedge clk);
    drive_cdb(1'b0, 1'b0, '0, '0);

    // ---- 7. Two write ports ---------------------------------------------------------
    // dut2 has been idle (cdb2 = 0) since reset, so it holds zeros
    for (int p = 0; p < NUM_PREGS; p++) shadow2[p] = '0;
    for (int cyc = 0; cyc < 5000 && errors <= 10; cyc++) begin
      @(negedge clk);
      cdb2 = '0;
      for (int b = 0; b < 2; b++) begin
        cdb2[b].valid     = ($urandom_range(0, 3) != 0);
        cdb2[b].writes_rd = ($urandom_range(0, 4) != 0);
        cdb2[b].prd       = preg_t'($urandom_range(0, NUM_PREGS - 1));
        cdb2[b].value     = $urandom;
      end
      if (cdb2[1].prd == cdb2[0].prd) cdb2[1].prd = cdb2[0].prd + 1'b1;   // two instructions, two registers
      for (int i = 0; i < NUM_RD2; i++) begin
        automatic int r = $urandom_range(0, 5);
        rd_addr2[i] = (r == 0) ? cdb2[0].prd : (r == 1) ? cdb2[1].prd : preg_t'($urandom_range(0, NUM_PREGS - 1));
      end
      #1;
      checks++;
      for (int i = 0; i < NUM_RD2; i++) begin
        want = shadow2[rd_addr2[i]];
        for (int b = 0; b < 2; b++)
          if (cdb2[b].valid && cdb2[b].writes_rd && cdb2[b].prd != 0 && rd_addr2[i] == cdb2[b].prd)
            want = cdb2[b].value;
        if (rd_data2[i] !== want) begin
          fail($sformatf("two ports, cycle %0d port %0d p%0d: got %08x, expected %08x",
                         cyc, i, rd_addr2[i], rd_data2[i], want));
          break;
        end
      end
      if (cdb2[0].valid && cdb2[0].writes_rd && cdb2[1].valid && cdb2[1].writes_rd) n_both++;
      for (int b = 0; b < 2; b++)
        if (cdb2[b].valid && cdb2[b].writes_rd && cdb2[b].prd != 0) shadow2[cdb2[b].prd] = cdb2[b].value;
    end
    @(negedge clk);
    cdb2 = '0;
    #1;
    for (int p = 0; p < NUM_PREGS; p++) begin       // everything both ports wrote landed
      rd_addr2[p % NUM_RD2] = preg_t'(p);
      #1;
      checks++;
      if (rd_data2[p % NUM_RD2] !== shadow2[p]) fail($sformatf("two ports: p%0d = %08x, expected %08x", p, rd_data2[p % NUM_RD2], shadow2[p]));
    end
    $display("two write ports: %0d cycles with both buses writing", n_both);
    @(negedge clk);                                 // the reads above stepped off the clock

    // ---- Reset again ----------------------------------------------------------
    rst = 1'b1;
    @(negedge clk);
    rst = 1'b0;
    for (int p = 0; p < NUM_PREGS; p++) shadow[p] = '0;
    check_all("after second reset");

    if (errors == 0) begin
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
