// cdb_arbiter_tb.sv
// Unit test for the CDB arbiter. Run with: make unit UNIT=cdb_arbiter
//
//   1. Nobody asks: no grant, cdb.valid = 0
//   2. One requester at a time: it wins, and the CDB carries its packet
//   3. Everyone asks every cycle: 0, 1, 2, 3, 0, ... (each wins once in NUM_FUS)
//   4. The rotation follows the last winner
//   5. 5000 random cycles against a model; units hold a request until granted,
//      as the real units do, and no request waits more than NUM_FUS - 1 cycles
//   6. Two buses, five units (the 2-wide core: four units and a second ALU):
//      every request pattern after every last winner, then 5000 random cycles.
//      The first two requesters after the last winner win, in that order on
//      buses 0 and 1; the second becomes the last winner; nobody waits more
//      than 2 cycles
//
// Inputs change on the falling edge; the grant is combinational, so it is
// checked right after, before the rising edge updates the arbiter.

module cdb_arbiter_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic [NUM_FUS-1:0] req, grant;
  cdb_t               in [NUM_FUS];
  cdb_t               cdb;

  cdb_arbiter dut (
    .clk   (clk),
    .rst   (rst),
    .req   (req),
    .in    (in),
    .grant (grant),
    .cdb   (cdb)
  );

  // Two buses, five units
  localparam int N2 = NUM_FUS + 1;
  logic [N2-1:0] req2, grant2;
  cdb_t          in2 [N2];
  cdb_t [1:0]    cdb2;

  cdb_arbiter #(.N(N2), .NUM_CDB(2)) dut2 (
    .clk   (clk),
    .rst   (rst),
    .req   (req2),
    .in    (in2),
    .grant (grant2),
    .cdb   (cdb2)
  );

  int errors = 0;
  int checks = 0;
  int last2;                      // dut2's last winner, in the model
  int wait2 [N2];
  int max_wait2;
  int last_model;                 // the model's last winner
  int wait_cycles [NUM_FUS];      // how long each unit's current request has waited
  int max_wait;

  task automatic fail(string msg);
    $display("FAIL %s", msg);
    errors++;
  endtask

  // Give every unit a packet that says which unit it came from. in[].valid is
  // left 0 on purpose: cdb.valid must come from the grant, not the packet.
  task automatic set_packets(int tag);
    for (int i = 0; i < NUM_FUS; i++) begin
      in[i]           = '0;
      in[i].prd       = preg_t'(i + 8 * (tag % 7));
      in[i].rob_idx   = rob_idx_t'(i + 4 * (tag % 8));
      in[i].writes_rd = 1'(i % 2);
      in[i].value     = 32'hC0DE_0000 + word_t'(i) + word_t'(tag << 4);
    end
  endtask

  // Model: of the requesters, the one fewest steps after the last winner wins.
  function automatic int model_winner(logic [NUM_FUS-1:0] r);
    int best = -1, best_steps = NUM_FUS + 1;
    for (int i = 0; i < NUM_FUS; i++) begin
      int steps = (i - last_model - 1 + 2 * NUM_FUS) % NUM_FUS;
      if (r[i] && steps < best_steps) begin best = i; best_steps = steps; end
    end
    return best;
  endfunction

  // Drive `r` for one cycle, check the grant and the bus, then clock it.
  task automatic cycle(logic [NUM_FUS-1:0] r, int tag, string what);
    int w;
    @(negedge clk);
    req = r;
    set_packets(tag);
    #1;
    checks++;
    w = model_winner(r);
    if (w < 0) begin
      if (grant != '0)  fail($sformatf("%s: grant %b with no requests", what, grant));
      if (cdb.valid)    fail($sformatf("%s: cdb.valid with no requests", what));
    end else begin
      if (grant != NUM_FUS'(1) << w)
        fail($sformatf("%s: req %b, last %0d: grant %b, expected unit %0d", what, r, last_model, grant, w));
      if (!cdb.valid)   fail($sformatf("%s: cdb.valid = 0 with a grant", what));
      if (cdb.prd != in[w].prd || cdb.rob_idx != in[w].rob_idx ||
          cdb.writes_rd != in[w].writes_rd || cdb.value != in[w].value)
        fail($sformatf("%s: CDB does not carry unit %0d's packet", what, w));
      last_model = w;
    end
  endtask

  // dut2: the first two requesters after last2 win, on buses 0 and 1
  task automatic cycle2(logic [N2-1:0] r, string what);
    int w [2];
    int n;
    @(negedge clk);
    req2 = r;
    for (int i = 0; i < N2; i++) begin
      in2[i]           = '0;
      in2[i].prd       = preg_t'($urandom);
      in2[i].rob_idx   = rob_idx_t'($urandom);
      in2[i].writes_rd = 1'($urandom);
      in2[i].value     = $urandom;
    end
    #1;
    n = 0;
    for (int k = 1; k <= N2; k++)
      if (n < 2 && r[(last2 + k) % N2]) begin w[n] = (last2 + k) % N2; n++; end
    checks++;
    for (int i = 0; i < N2; i++)
      if (grant2[i] !== ((n > 0 && w[0] == i) || (n > 1 && w[1] == i)))
        fail($sformatf("%s: req %b, last %0d: grant %b", what, r, last2, grant2));
    for (int b = 0; b < 2; b++) begin
      if (cdb2[b].valid !== (n > b))
        fail($sformatf("%s: bus %0d valid=%0d with %0d winners", what, b, cdb2[b].valid, n));
      else if (n > b && (cdb2[b].prd !== in2[w[b]].prd || cdb2[b].rob_idx !== in2[w[b]].rob_idx ||
                         cdb2[b].writes_rd !== in2[w[b]].writes_rd || cdb2[b].value !== in2[w[b]].value))
        fail($sformatf("%s: bus %0d does not carry unit %0d's packet", what, b, w[b]));
    end
    if (n > 0) last2 = w[n - 1];
  endtask

  logic [NUM_FUS-1:0] pending;
  logic [N2-1:0]      pending2;
  logic [NUM_FUS-1:0] seen;

  initial begin
    rst = 1'b1;
    req = '0;
    set_packets(0);
    last_model = NUM_FUS - 1;
    req2 = '0;
    last2 = N2 - 1;
    repeat (2) @(negedge clk);
    rst = 1'b0;

    // ---- 1. Nobody asks -----------------------------------------------------
    cycle('0, 1, "idle");

    // ---- 2. One requester at a time -------------------------------------------
    for (int i = 0; i < NUM_FUS; i++)
      for (int rep = 0; rep < 2; rep++)
        cycle(NUM_FUS'(1) << i, 10 + i, $sformatf("only unit %0d", i));

    // ---- 3. Everyone asks every cycle -------------------------------------------
    rst = 1'b1;
    req = '0;                                    // or a leftover request moves `last` right after reset
    @(negedge clk);
    rst = 1'b0;
    last_model = NUM_FUS - 1;
    for (int round = 0; round < 3; round++) begin
      seen = '0;
      for (int k = 0; k < NUM_FUS; k++) begin
        cycle('1, 20 + k, "all requesting");
        checks++;
        if (grant != NUM_FUS'(1) << k) fail($sformatf("all requesting: cycle %0d granted %b", k, grant));
        seen |= grant;
      end
      if (seen != '1) fail($sformatf("all requesting: round %0d missed a unit (%b)", round, seen));
    end

    // ---- 4. Rotation follows the last winner ---------------------------------------
    cycle(4'b0100, 30, "unit 2 wins");           // last = 2
    cycle(4'b0011, 31, "after 2: 0 before 1");   // order 3, 0, 1, 2 -> 0
    cycle(4'b0110, 32, "after 0: 1 before 2");   // order 1, 2, 3, 0 -> 1
    cycle(4'b1001, 33, "after 1: 3 before 0");   // order 2, 3, 0, 1 -> 3

    // ---- 5. Random, with requests held until granted ----------------------------------
    pending  = '0;
    max_wait = 0;
    for (int i = 0; i < NUM_FUS; i++) wait_cycles[i] = 0;
    for (int cyc = 0; cyc < 5000 && errors < 10; cyc++) begin
      for (int i = 0; i < NUM_FUS; i++)                // new results arrive
        if (!pending[i] && $urandom_range(0, 2) != 0) pending[i] = 1'b1;
      cycle(pending, 100 + cyc, $sformatf("random %0d", cyc));
      for (int i = 0; i < NUM_FUS; i++) begin
        if (grant[i]) begin
          pending[i]     = 1'b0;
          wait_cycles[i] = 0;
        end else if (pending[i]) begin
          wait_cycles[i]++;
          if (wait_cycles[i] > max_wait) max_wait = wait_cycles[i];
        end
      end
    end
    checks++;
    if (max_wait > NUM_FUS - 1)
      fail($sformatf("starvation: a request waited %0d cycles (limit %0d)", max_wait, NUM_FUS - 1));

    // ---- 6. Two buses, five units ----------------------------------------------------------
    req = '0;
    for (int l = 0; l < N2; l++)
      for (int pat = 0; pat < (1 << N2); pat++) begin
        cycle2(N2'(1) << l, "set last");                   // last winner = l
        cycle2(N2'(pat), $sformatf("pattern %b after %0d", pat, l));
      end
    pending2  = '0;
    max_wait2 = 0;
    for (int i = 0; i < N2; i++) wait2[i] = 0;
    for (int cyc = 0; cyc < 5000 && errors < 10; cyc++) begin
      for (int i = 0; i < N2; i++)
        if (!pending2[i] && $urandom_range(0, 2) != 0) pending2[i] = 1'b1;
      cycle2(pending2, $sformatf("two buses, random %0d", cyc));
      for (int i = 0; i < N2; i++) begin
        if (grant2[i]) begin
          pending2[i] = 1'b0;
          wait2[i]    = 0;
        end else if (pending2[i]) begin
          wait2[i]++;
          if (wait2[i] > max_wait2) max_wait2 = wait2[i];
        end
      end
    end
    checks++;
    if (max_wait2 > 2) fail($sformatf("two buses: a request waited %0d cycles (limit 2)", max_wait2));

    if (errors == 0) begin
      $display("longest wait for the CDB: %0d cycles; with two buses and five units: %0d", max_wait, max_wait2);
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
