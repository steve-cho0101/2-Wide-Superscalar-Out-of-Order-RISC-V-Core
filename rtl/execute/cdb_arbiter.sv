// cdb_arbiter.sv
// Picks up to NUM_CDB units' results per cycle for the common data buses.
//
// Policy: round robin. The search starts just after the unit granted last;
// the first NUM_CDB requesters found win, the first on bus 0, the next on
// bus 1, and so on. The last of them goes to the back of the line, so a
// waiting result gets a bus within N cycles. Why: docs/design-log.md.
//
// TODO
//   [x] grant one requester per cycle
//   [x] choose a policy (fixed priority, oldest ROB index, round robin) and say why
//       in docs/design-log.md; make sure no unit can starve
//   [x] cdb = granted unit's packet, or valid = 0 if none
//   [x] NUM_CDB grants per cycle (superscalar step 13), any number of units

module cdb_arbiter
  import core_pkg::*;
#(
  parameter int N       = NUM_FUS,     // requesters (units)
  parameter int NUM_CDB = 1            // buses: grants per cycle
)(
  input  logic                 clk,
  input  logic                 rst,

  input  logic [N-1:0]         req,
  input  cdb_t                 in [N],
  output logic [N-1:0]         grant,

  output cdb_t [NUM_CDB-1:0]   cdb
);

  localparam int IDX_W = (N > 1) ? $clog2(N) : 1;

  logic [IDX_W-1:0]   last;                    // the unit granted last
  logic [IDX_W-1:0]   win [NUM_CDB];           // the unit on each bus
  logic [NUM_CDB-1:0] won;                     // the bus has a winner

  // Search starting just after the last winner. With N = 4 and last = 1 the
  // order is 2, 3, 0, 1.
  always_comb begin
    int n;
    logic [IDX_W-1:0] idx;
    grant = '0;
    won   = '0;
    for (int b = 0; b < NUM_CDB; b++) win[b] = '0;
    n = 0;
    for (int k = 1; k <= N; k++) begin
      idx = IDX_W'((int'(last) + k) % N);
      if (n < NUM_CDB && req[idx]) begin
        grant[idx] = 1'b1;
        win[n]     = idx;
        won[n]     = 1'b1;
        n++;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) last <= IDX_W'(N - 1);            // so unit 0 is first after reset
    else
      for (int b = 0; b < NUM_CDB; b++)
        if (won[b]) last <= win[b];            // the last one found
  end

  // Each winner's packet goes on its bus
  always_comb begin
    for (int b = 0; b < NUM_CDB; b++) begin
      cdb[b]       = won[b] ? in[win[b]] : '0;
      cdb[b].valid = won[b];
    end
  end

endmodule
