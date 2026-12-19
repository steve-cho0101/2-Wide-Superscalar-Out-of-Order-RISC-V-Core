// cdb_arbiter.sv
// Picks one unit's result per cycle for the common data bus.
//
// Policy: round robin. The unit granted last goes to the back of the line, so a
// waiting result gets the CDB within NUM_FUS cycles. Why: docs/design-log.md.
//
// TODO
//   [x] grant one requester per cycle
//   [x] choose a policy (fixed priority, oldest ROB index, round robin) and say why
//       in docs/design-log.md; make sure no unit can starve
//   [x] cdb = granted unit's packet, or valid = 0 if none

module cdb_arbiter
  import core_pkg::*;
(
  input  logic               clk,
  input  logic               rst,

  input  logic [NUM_FUS-1:0] req,
  input  cdb_t               in [NUM_FUS],
  output logic [NUM_FUS-1:0] grant,

  output cdb_t               cdb
);

  localparam int IDX_W = $clog2(NUM_FUS);      // 2 bits for 4 units

  logic [IDX_W-1:0] last;                      // unit granted most recently
  logic [IDX_W-1:0] grant_idx;                 // unit granted this cycle
  logic [IDX_W-1:0] idx;

  // Search starting just after the last winner; the first requester found wins.
  // With last = 1 the order is 2, 3, 0, 1.
  always_comb begin
    grant     = '0;
    grant_idx = '0;
    for (int k = 1; k <= NUM_FUS; k++) begin
      idx = IDX_W'(last + k);                  // wraps 3 -> 0 by dropping the carry
      if (grant == '0 && req[idx]) begin       // (NUM_FUS must be a power of 2)
        grant[idx] = 1'b1;
        grant_idx  = idx;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst)         last <= IDX_W'(NUM_FUS - 1);   // so unit 0 is first after reset
    else if (|grant) last <= grant_idx;
  end

  // The winner's packet goes on the bus
  always_comb begin
    cdb = '0;
    for (int i = 0; i < NUM_FUS; i++)
      if (grant[i]) cdb = in[i];
    cdb.valid = |grant;
  end

endmodule
