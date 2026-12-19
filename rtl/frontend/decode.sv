// decode.sv
// Turns a 32-bit RV32IM instruction into decoded_t.
//
// TODO
//   [ ] opcode / funct3 / funct7 decode for RV32I and the M extension
//   [ ] immediates: I, S, B, U, J formats
//   [ ] select the unit (fu_t) and operation (alu_op_t, mul/div variant)
//   [ ] uses_rs1 / uses_rs2 / writes_rd (writes_rd = 0 when rd is x0)
//   [ ] is_branch, is_jal, is_jalr, is_load, is_store, is_halt (ecall/ebreak)
//   [ ] mark anything else illegal
//   [ ] decide: combinational, or a pipeline register here (affects the longest path)

module decode
  import core_pkg::*;
(
  input  logic        clk,
  input  logic        rst,
  input  logic        flush,

  input  logic        in_valid,
  output logic        in_ready,
  input  fetch_pkt_t  in,

  output logic        out_valid,
  input  logic        out_ready,
  output decoded_t    out
);

  // TODO: replace these placeholders.
  assign in_ready  = 1'b0;
  assign out_valid = 1'b0;
  assign out       = '0;

endmodule
