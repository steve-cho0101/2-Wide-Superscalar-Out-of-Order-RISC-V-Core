// div.sv
// Iterative divider: div, divu, rem, remu. One operation at a time.
//
// TODO
//   [ ] radix-2 restoring or non-restoring divider, about 32 cycles
//   [ ] RISC-V corner cases: divide by zero (q = -1, r = dividend) and
//       overflow (-2^31 / -1: q = -2^31, r = 0); no exceptions
//   [ ] signed operations through absolute values and sign fix-up
//   [ ] in_ready only when idle
//   [ ] abort if the operation is under a mispredicted branch
//   [ ] flush: drop everything in flight

module div
  import core_pkg::*;
(
  input  logic        clk,
  input  logic        rst,

  input  logic        in_valid,
  output logic        in_ready,
  input  uop_t        uop,
  input  word_t       rs1_val,
  input  word_t       rs2_val,

  output logic        out_valid,
  input  logic        out_ready,
  output cdb_t        out,

  input  br_resolve_t br,
  input  logic        flush      // drop everything in flight (load-ordering violation)
);

  // TODO: replace these placeholders.
  assign in_ready  = 1'b0;
  assign out_valid = 1'b0;
  assign out       = '0;

endmodule
