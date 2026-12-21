// fetch.sv
// Holds the PC, requests instructions from memory (or the I-cache, later),
// predicts where each one goes next, and passes them to decode through a
// small queue.
//
// Memory answers a variable number of cycles after a request (see mem_req_t in
// core_pkg), so fetch keeps one request in flight and remembers its PC.
//
// Prediction. The next request goes out in the cycle an instruction arrives,
// so fetch looks at the instruction itself (predecode) to choose it:
//   conditional branch   taken or not from the predictor (bpred), target pc + imm
//   jal                  always taken, target pc + imm
//   return               (jalr, rs1 = x1/x5, rd not x1/x5) target from the return stack
//   other jalr           target from the BTB if it has one, else pc + 4
//   anything else        pc + 4
// Calls (jal/jalr with rd = x1/x5) push pc + 4 on the return stack.
// With PRED = PRED_NONE everything goes to pc + 4.
//
// This needs no BTB for branch and jal targets, and the global history holds
// exactly the conditional branches. It works because only one request is in
// flight: with more, the next PC must be chosen before the instruction
// arrives, from the PC alone (a BTB lookup).
//
// Global history (ghr): fetch shifts in each conditional branch's predicted
// direction. Every instruction carries the history before it and the
// return-stack pointer after it; a redirect restores both (core_top passes
// the branch's history with its real outcome shifted in).
//
// When a branch turns out otherwise, the rest of the core undoes the wrong
// path and redirect_valid restarts fetch at the correct PC.
//
// TODO
//   [x] PC register, reset to RESET_PC
//   [x] send a request for the PC when imem_req_ready; advance the PC when it is accepted
//   [x] next PC = redirect_pc if redirect_valid, else the prediction, else pc + 4
//   [x] remember the PC (and prediction) of each request in flight, in order, so each
//       response can be matched to its PC (a small FIFO) -> one in flight, so one register
//   [x] limit requests in flight to what that FIFO can hold
//   [x] redirect: responses for requests sent before the redirect are wrong-path and
//       must be dropped (e.g. count them, or tag requests with an epoch bit) -> drop flag
//   [x] hold a response that arrives while out_ready is low (or stop requesting early
//       enough that this cannot happen) -> 2-entry queue, request only with room
//   [ ] more than one request in flight (then: BTB lookup by PC at request time)

module fetch
  import core_pkg::*;
#(
  parameter int PRED  = PRED_TAGE,
  parameter int WIDTH = 1                       // instructions offered to decode per cycle
)(
  input  logic        clk,
  input  logic        rst,

  // Redirect after a mispredicted branch or a flush (highest priority)
  input  logic        redirect_valid,
  input  word_t       redirect_pc,
  input  ghr_t        redirect_ghr,
  input  ras_ptr_t    redirect_ras_ptr,

  // Instruction memory (or I-cache): request / response
  output mem_req_t    imem_req,
  input  logic        imem_req_ready,
  input  mem_resp_t   imem_resp,

  // Branch predictor lookup for the instruction arriving now
  output word_t       bp_pc,
  output ghr_t        bp_ghr,
  input  logic        bp_taken,        // direction, if it is a conditional branch
  input  logic        bp_btb_hit,      // target known, if it is a jalr
  input  word_t       bp_btb_target,

  // To decode: the oldest WIDTH queued instructions, slot 0 oldest. Decode
  // takes a prefix: out_ready[k] only if it also takes slots 0..k-1.
  output logic       [WIDTH-1:0] out_valid,
  input  logic       [WIDTH-1:0] out_ready,
  output fetch_pkt_t [WIDTH-1:0] out
);

  localparam int QD = 2;                        // instruction queue depth
  if (WIDTH > QD) begin : g_bad_width
    $error("fetch: WIDTH must be at most the queue depth (2)");
  end

  word_t      pc;                               // next PC to request
  logic       busy;                             // a request is in flight
  word_t      busy_pc;                          // its PC
  logic       drop;                             // the in-flight response is wrong-path
  ghr_t       ghr;                              // global history, as predicted

  fetch_pkt_t q [QD];                           // fetched instructions waiting for decode
  logic       q_rd;                             // oldest entry
  logic [1:0] q_cnt;                            // 0..2 entries

  logic       resp_now, keep, room, req_fire;
  logic [1:0] deq;                              // instructions decode takes this cycle
  word_t      req_addr;

  // ---- Response -----------------------------------------------------------------
  assign resp_now = busy && imem_resp.valid;    // our request's instruction arrives
  // ... and it is on the predicted path. (The !redirect_valid is not strictly
  // needed: in a redirect cycle the redirect overrides everything keep drives.)
  assign keep     = resp_now && !drop && !redirect_valid;

  // ---- Predecode and prediction -------------------------------------------------
  word_t    insn, imm_b, imm_j, link;
  logic     is_br, is_jal, is_jalr, link_rd, link_rs1, is_call, is_ret;
  logic     p_taken;
  word_t    p_target, p_next;
  word_t    ras_top;
  ras_ptr_t ras_ptr, ras_ptr_after;

  assign insn     = imem_resp.rdata;
  assign imm_b    = {{19{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};
  assign imm_j    = {{11{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};
  assign link     = busy_pc + 32'd4;
  assign is_br    = (insn[6:0] == 7'h63);
  assign is_jal   = (insn[6:0] == 7'h6F);
  assign is_jalr  = (insn[6:0] == 7'h67);
  assign link_rd  = (insn[11:7]  == 5'd1) || (insn[11:7]  == 5'd5);
  assign link_rs1 = (insn[19:15] == 5'd1) || (insn[19:15] == 5'd5);
  assign is_call  = (PRED != PRED_NONE) && (is_jal || is_jalr) && link_rd;
  assign is_ret   = (PRED != PRED_NONE) && is_jalr && link_rs1 && !link_rd;

  assign bp_pc  = busy_pc;
  assign bp_ghr = ghr;

  always_comb begin
    p_taken  = 1'b0;
    p_target = link;
    if (PRED != PRED_NONE) begin
      if (is_br) begin
        p_taken  = bp_taken;
        p_target = busy_pc + imm_b;
      end else if (is_jal) begin
        p_taken  = 1'b1;
        p_target = busy_pc + imm_j;
      end else if (is_ret) begin
        p_taken  = 1'b1;
        p_target = ras_top;
      end else if (is_jalr) begin
        p_taken  = bp_btb_hit;
        p_target = bp_btb_target;
      end
    end
    p_next = p_taken ? p_target : link;
  end

  assign ras_ptr_after = ras_ptr + ras_ptr_t'(is_call) - ras_ptr_t'(is_ret);

  ras u_ras (
    .clk         (clk),
    .rst         (rst),
    .push        (keep && is_call),
    .push_addr   (link),
    .pop         (keep && is_ret),
    .top         (ras_top),
    .ptr         (ras_ptr),
    .restore     (redirect_valid),
    .restore_ptr (redirect_ras_ptr)
  );

  // ---- Request ------------------------------------------------------------------
  // One request in flight; a new one may go in the cycle the previous answer
  // arrives, and then it is for that instruction's predicted next PC. Only
  // request if the queue will have room for the answer (the in-flight one and
  // everything queued count against it), and not while the PC is being changed.
  always_comb begin
    deq = '0;
    for (int k = 0; k < WIDTH; k++)
      if (out_valid[k] && out_ready[k]) deq = deq + 1'b1;
  end
  assign room     = (int'(q_cnt) + int'(busy) - int'(deq)) < QD;
  assign req_addr = keep ? p_next : pc;

  always_comb begin
    imem_req       = '0;
    imem_req.addr  = req_addr;
    imem_req.valid = (!busy || resp_now) && room && !redirect_valid;
  end

  assign req_fire = imem_req.valid && imem_req_ready;

  // ---- To decode ------------------------------------------------------------------
  for (genvar k = 0; k < WIDTH; k++) begin : g_out
    assign out_valid[k] = (q_cnt > 2'(k));
    assign out[k]       = q[q_rd + 1'(k)];
  end

  // ---- State ----------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      pc      <= RESET_PC;
      busy    <= 1'b0;
      drop    <= 1'b0;
      ghr     <= '0;
      q_rd    <= 1'b0;
      q_cnt   <= '0;
    end else begin
      busy <= (busy && !resp_now) || req_fire;

      if (redirect_valid) begin
        // Everything queued or in flight is from before the redirect: drop it
        pc      <= redirect_pc;
        ghr     <= redirect_ghr;
        q_cnt   <= '0;
        drop    <= busy && !resp_now;           // an answer still to come is wrong-path
      end else begin
        if (req_fire) begin
          pc      <= req_addr + 32'd4;
          busy_pc <= req_addr;
        end else if (keep) begin
          pc      <= p_next;                    // no room yet: request it later
        end
        if (resp_now) drop <= 1'b0;
        if (keep && is_br) ghr <= {ghr[GHR_LEN-2:0], p_taken};

        // Queue: enqueue the arriving instruction, dequeue what decode took
        if (keep) begin
          q[q_rd + 1'(q_cnt)] <= '{pc:          busy_pc,
                                   insn:        insn,
                                   pred_taken:  p_taken,
                                   pred_target: p_target,
                                   ghr:         ghr,
                                   ras_ptr:     ras_ptr_after};
        end
        q_rd  <= q_rd + deq[0];                 // QD = 2: the pointer wraps mod 2
        q_cnt <= q_cnt + 2'(keep) - deq;
      end
    end
  end

endmodule
