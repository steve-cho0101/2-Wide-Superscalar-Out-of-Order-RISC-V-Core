// fetch.sv
// Holds the PC, reads one instruction per cycle from instruction memory and
// follows the branch predictor.
//
// TODO
//   [ ] PC register, reset to RESET_PC
//   [ ] request imem_addr each cycle; data returns one cycle later
//   [ ] next PC = redirect_pc if redirect_valid, else bp_target if bp_taken, else pc + 4
//   [ ] hold the PC and the returned instruction when out_ready is low
//   [ ] drop the instruction in flight when a redirect arrives
//   [ ] attach the prediction (pred_taken, pred_target) to the packet

module fetch
  import core_pkg::*;
(
  input  logic        clk,
  input  logic        rst,

  // Redirect after a mispredicted branch or jump (highest priority)
  input  logic        redirect_valid,
  input  word_t       redirect_pc,

  // Instruction memory, synchronous read (1-cycle latency)
  output logic        imem_req,
  output word_t       imem_addr,
  input  word_t       imem_rdata,

  // Branch predictor lookup for the PC being fetched
  output word_t       bp_pc,
  input  logic        bp_taken,
  input  word_t       bp_target,

  // To decode
  output logic        out_valid,
  input  logic        out_ready,
  output fetch_pkt_t  out
);

  // TODO: replace these placeholders with the fetch logic.
  assign imem_req  = 1'b0;
  assign imem_addr = RESET_PC;
  assign bp_pc     = RESET_PC;
  assign out_valid = 1'b0;
  assign out       = '0;

endmodule
