// alu.sv
// Integer ALU. Also resolves branches and jumps.
//
// TODO
//   [ ] operand a = pc if uop.d.op1_is_pc else rs1_val; b = imm if op2_is_imm else rs2_val
//   [ ] all alu_op_t operations (shift amount is b[4:0])
//   [ ] branches: evaluate the funct3 condition; result goes to br, not to a register
//   [ ] jal/jalr: result = pc + 4; target = pc + imm, or (rs1 + imm) & ~1 for jalr
//   [ ] mispredict = actual direction or target differs from uop.d.pred_taken / pred_target
//   [ ] output register so the result waits for its CDB slot (out_ready)
//   [ ] drop a result that is under a mispredicted branch (uop.br_mask)

module alu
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

  output br_resolve_t br_out,     // to rename, ROB, issue queue, LSQ, units, fetch
  input  br_resolve_t br_in       // same signal fed back, to kill own speculative work
);

  // TODO: replace these placeholders.
  assign in_ready  = 1'b0;
  assign out_valid = 1'b0;
  assign out       = '0;
  assign br_out    = '0;

endmodule
