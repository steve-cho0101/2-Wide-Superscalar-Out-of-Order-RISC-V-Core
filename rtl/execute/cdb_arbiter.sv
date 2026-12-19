// cdb_arbiter.sv
// Picks one unit's result per cycle for the common data bus.
//
// TODO
//   [ ] grant one requester per cycle
//   [ ] choose a policy (fixed priority, oldest ROB index, round robin) and say why
//       in docs/design-log.md; make sure no unit can starve
//   [ ] cdb = granted unit's packet, or valid = 0 if none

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

  // TODO: replace these placeholders.
  assign grant = '0;
  assign cdb   = '0;

endmodule
