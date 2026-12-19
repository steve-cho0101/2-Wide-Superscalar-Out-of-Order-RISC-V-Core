// fetch.sv
// Holds the PC, requests instructions from memory (or the I-cache, later) and
// follows the branch predictor.
//
// Memory answers a variable number of cycles after a request (see mem_req_t in
// core_pkg), so fetch must not assume the instruction arrives the next cycle.
//
// TODO
//   [ ] PC register, reset to RESET_PC
//   [ ] send a request for the PC when imem_req_ready; advance the PC when it is accepted
//   [ ] next PC = redirect_pc if redirect_valid, else bp_target if bp_taken, else pc + 4
//   [ ] remember the PC (and prediction) of each request in flight, in order, so each
//       response can be matched to its PC (a small FIFO)
//   [ ] limit requests in flight to what that FIFO can hold
//   [ ] redirect: responses for requests sent before the redirect are wrong-path and
//       must be dropped (e.g. count them, or tag requests with an epoch bit)
//   [ ] hold a response that arrives while out_ready is low (or stop requesting early
//       enough that this cannot happen)
//   [ ] start with one request in flight at a time; allow more once it works

module fetch
  import core_pkg::*;
(
  input  logic        clk,
  input  logic        rst,

  // Redirect after a mispredicted branch or jump (highest priority)
  input  logic        redirect_valid,
  input  word_t       redirect_pc,

  // Instruction memory (or I-cache): request / response
  output mem_req_t    imem_req,
  input  logic        imem_req_ready,
  input  mem_resp_t   imem_resp,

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
  assign imem_req  = '0;
  assign bp_pc     = RESET_PC;
  assign out_valid = 1'b0;
  assign out       = '0;

endmodule
