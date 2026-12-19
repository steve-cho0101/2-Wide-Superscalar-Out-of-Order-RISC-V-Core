// mul.sv
// Pipelined multiplier: mul, mulh, mulhsu, mulhu (funct3 selects).
//
// TODO
//   [ ] choose the pipeline depth (start with 3) and note why in docs/design-log.md
//   [ ] signed / unsigned handling for the three mulh variants
//   [ ] carry prd, rob_idx and br_mask down the pipeline with the operands
//   [ ] stall the whole pipeline when the last stage is valid and out_ready is low
//   [ ] kill stages under a mispredicted branch; clear resolved bits from br_mask
//   [ ] flush: drop everything in flight

module mul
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
