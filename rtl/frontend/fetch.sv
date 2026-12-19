// fetch.sv
// Holds the PC, requests instructions from memory (or the I-cache, later) and
// passes them to decode through a small queue.
//
// Memory answers a variable number of cycles after a request (see mem_req_t in
// core_pkg), so fetch keeps one request in flight and remembers its PC.
//
// Step 3: no prediction. After fetching a branch or jump, fetch stops until
// that branch resolves (resolve_valid), then continues at the correct next PC
// (redirect_pc = br.target, which is the taken target or pc + 4). So nothing
// after an unresolved branch is ever fetched, and nothing needs undoing.
//
// TODO
//   [x] PC register, reset to RESET_PC
//   [x] send a request for the PC when imem_req_ready; advance the PC when it is accepted
//   [ ] next PC = redirect_pc if redirect_valid, else bp_target if bp_taken, else pc + 4
//       -> redirect or pc + 4 for now; the predictor comes in step 6
//   [x] remember the PC (and prediction) of each request in flight, in order, so each
//       response can be matched to its PC (a small FIFO) -> one in flight, so one register
//   [x] limit requests in flight to what that FIFO can hold
//   [x] redirect: responses for requests sent before the redirect are wrong-path and
//       must be dropped (e.g. count them, or tag requests with an epoch bit) -> drop flag
//   [x] hold a response that arrives while out_ready is low (or stop requesting early
//       enough that this cannot happen) -> 2-entry queue, request only with room
//   [ ] start with one request in flight at a time; allow more once it works

module fetch
  import core_pkg::*;
(
  input  logic        clk,
  input  logic        rst,

  // Redirect after a mispredicted branch or jump (highest priority)
  input  logic        redirect_valid,
  input  word_t       redirect_pc,
  input  logic        resolve_valid,   // any branch resolved (step 3: resume after a stall)

  // Instruction memory (or I-cache): request / response
  output mem_req_t    imem_req,
  input  logic        imem_req_ready,
  input  mem_resp_t   imem_resp,

  // Branch predictor lookup for the PC being fetched (unused until step 6)
  output word_t       bp_pc,
  input  logic        bp_taken,
  input  word_t       bp_target,

  // To decode
  output logic        out_valid,
  input  logic        out_ready,
  output fetch_pkt_t  out
);

  localparam int QD = 2;                        // instruction queue depth

  word_t      pc;                               // next PC to request
  logic       busy;                             // a request is in flight
  word_t      busy_pc;                          // its PC
  logic       drop;                             // the in-flight response is wrong-path
  logic       stalled;                          // waiting for a fetched branch to resolve

  fetch_pkt_t q [QD];                           // fetched instructions waiting for decode
  logic       q_rd;                             // oldest entry
  logic [1:0] q_cnt;                            // 0..2 entries

  logic       resp_now, keep, is_ctrl, deq, resume, room, req_fire;
  logic [6:0] opcode;

  // ---- Response -----------------------------------------------------------------
  assign resp_now = busy && imem_resp.valid;    // our request's instruction arrives
  assign keep     = resp_now && !drop;          // and it is on the right path
  assign opcode   = imem_resp.rdata[6:0];
  assign is_ctrl  = (opcode == 7'h63) || (opcode == 7'h6F) || (opcode == 7'h67);  // branch, jal, jalr

  // ---- Resume -------------------------------------------------------------------
  // A misprediction, or (step 3) the branch we stopped for has resolved.
  // Either way the correct next PC is redirect_pc.
  assign resume = redirect_valid || (stalled && resolve_valid);

  // ---- Request ------------------------------------------------------------------
  // One request in flight; a new one may go in the cycle the previous answer
  // arrives. Only request if the queue will have room for the answer (the
  // in-flight one and everything queued count against it), not after a branch,
  // and not while the PC is being changed.
  assign deq  = out_valid && out_ready;
  assign room = (int'(q_cnt) + int'(busy) - int'(deq)) < QD;

  always_comb begin
    imem_req       = '0;
    imem_req.addr  = pc;
    imem_req.valid = (!busy || resp_now) && room && !stalled && !(keep && is_ctrl) && !resume;
  end

  assign req_fire = imem_req.valid && imem_req_ready;
  assign bp_pc    = pc;

  // ---- To decode ------------------------------------------------------------------
  assign out_valid = (q_cnt != 0);
  assign out       = q[q_rd];

  // ---- State ----------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      pc      <= RESET_PC;
      busy    <= 1'b0;
      drop    <= 1'b0;
      stalled <= 1'b0;
      q_rd    <= 1'b0;
      q_cnt   <= '0;
    end else begin
      busy <= (busy && !resp_now) || req_fire;

      if (resume) begin
        // Everything queued or in flight is from before the redirect: drop it
        pc      <= redirect_pc;
        stalled <= 1'b0;
        q_cnt   <= '0;
        drop    <= busy && !resp_now;           // an answer still to come is wrong-path
      end else begin
        if (req_fire) begin
          pc      <= pc + 32'd4;
          busy_pc <= pc;
        end
        if (resp_now) drop <= 1'b0;
        if (keep && is_ctrl) stalled <= 1'b1;   // step 3: wait for this branch

        // Queue: enqueue the arriving instruction, dequeue what decode took
        if (keep) begin
          q[q_rd + 1'(q_cnt)] <= '{pc:          busy_pc,
                                             insn:        imem_resp.rdata,
                                             pred_taken:  1'b0,      // no prediction in step 3
                                             pred_target: '0};
        end
        if (deq) q_rd <= q_rd + 1'b1;
        q_cnt <= q_cnt + 2'(keep) - 2'(deq);
      end
    end
  end

endmodule
