// ras.sv
// Return address stack. A call (jal/jalr with rd = x1 or x5) pushes pc + 4;
// a return (jalr x0, 0(x1) or x5) pops.
//
// TODO
//   [ ] RAS_DEPTH-entry circular stack with a top pointer
//   [ ] push and pop in the same cycle (a jalr that is both)
//   [ ] recovery: save the top pointer with each branch checkpoint and restore it
//       on a misprediction (or choose a simpler scheme and note it in docs/design-log.md)

module ras
  import core_pkg::*;
(
  input  logic                         clk,
  input  logic                         rst,

  input  logic                         push,
  input  word_t                        push_addr,
  input  logic                         pop,
  output word_t                        top,

  // Recovery
  output logic [$clog2(RAS_DEPTH)-1:0] ptr,
  input  logic                         restore,
  input  logic [$clog2(RAS_DEPTH)-1:0] restore_ptr
);

  // TODO: replace these placeholders.
  assign top = '0;
  assign ptr = '0;

endmodule
