// alu.sv
// Integer ALU. Also resolves branches and jumps.
//
// TODO
//   [x] operand a = pc if uop.d.op1_is_pc else rs1_val; b = imm if op2_is_imm else rs2_val
//   [x] all alu_op_t operations (shift amount is b[4:0])
//   [x] branches: evaluate the funct3 condition; result goes to br, not to a register
//   [x] jal/jalr: result = pc + 4; target = pc + imm, or (rs1 + imm) & ~1 for jalr
//   [x] mispredict = actual direction or target differs from uop.d.pred_taken / pred_target
//   [x] output register so the result waits for its CDB slot (out_ready)
//   [x] drop work younger than a mispredicted branch: the incoming uop, and the
//       result register. In ALU 0 the result register never needs it (in that
//       cycle it holds the branch itself, or something older); ALUs 1.. get no
//       branches, so theirs can hold a younger uop waiting for a bus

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
  input  br_resolve_t br_in,      // same signal fed back, to kill own speculative work
  input  rob_idx_t    rob_head,   // oldest uop in flight, for age comparisons
  input  logic        flush       // drop everything (load-ordering violation)
);

  // ---- 1. Arithmetic ------------------------------------------------------
  word_t a, b, result;
  word_t link;                    // pc + 4: return address of jal/jalr

  always_comb begin
    a    = uop.d.op1_is_pc  ? uop.d.pc  : rs1_val;
    b    = uop.d.op2_is_imm ? uop.d.imm : rs2_val;
    link = uop.d.pc + 32'd4;

    result = '0;
    unique case (alu_op_t'(uop.d.op))
      ALU_ADD:    result = a + b;
      ALU_SUB:    result = a - b;
      ALU_SLL:    result = a << b[4:0];
      ALU_SLT:    result = {31'b0, $signed(a) < $signed(b)};
      ALU_SLTU:   result = {31'b0, a < b};
      ALU_XOR:    result = a ^ b;
      ALU_SRL:    result = a >> b[4:0];
      ALU_SRA:    result = $signed(a) >>> b[4:0];
      ALU_OR:     result = a | b;
      ALU_AND:    result = a & b;
      ALU_PASS_B: result = b;
    endcase

    if (uop.d.is_jal || uop.d.is_jalr) result = link;   // rd gets the return address
  end

  // ---- 2. Branches and jumps ----------------------------------------------
  logic  is_ctrl;                 // any branch or jump
  logic  taken;
  word_t target, actual_next, predicted_next;
  logic  mispredict;

  always_comb begin
    is_ctrl = uop.d.is_branch || uop.d.is_jal || uop.d.is_jalr;

    target = uop.d.is_jalr ? ((rs1_val + uop.d.imm) & ~32'd1)   // JALR: register + offset
                           : (uop.d.pc + uop.d.imm);            // JAL and branches: PC-relative

    taken = 1'b0;
    if (uop.d.is_jal || uop.d.is_jalr)
      taken = 1'b1;                                             // jumps always go
    else if (uop.d.is_branch)
      unique case (uop.d.funct3)
        3'b000:  taken = (rs1_val == rs2_val);                    // BEQ
        3'b001:  taken = (rs1_val != rs2_val);                    // BNE
        3'b100:  taken = ($signed(rs1_val) <  $signed(rs2_val));  // BLT
        3'b101:  taken = ($signed(rs1_val) >= $signed(rs2_val));  // BGE
        3'b110:  taken = (rs1_val <  rs2_val);                    // BLTU
        3'b111:  taken = (rs1_val >= rs2_val);                    // BGEU
        default: taken = 1'b0;    // 010/011: the decoder already marks these illegal
      endcase

    actual_next    = taken ? target : link;
    predicted_next = uop.d.pred_taken ? uop.d.pred_target : link;
    mispredict     = (actual_next != predicted_next);
  end

  // ---- 3. Output register and handshake -----------------------------------
  logic accept;                   // a uop enters this cycle
  logic keep_in;                  // ... and is not on the wrong path of a branch resolving now
  cdb_t res_q;                    // the result waiting for its CDB slot
  logic res_valid_q;

  assign in_ready = !res_valid_q || out_ready;   // empty, or emptying this cycle
  assign accept   = in_valid && in_ready;
  // A uop arriving as a branch mispredicts is dropped if it is younger, and so
  // is a younger result waiting for a bus (only possible in ALUs 1..: in ALU 0
  // the result register then holds the branch that resolved, or something older).
  logic kill_q;
  assign keep_in  = accept && !br_kills(br_in, rob_head, uop.rob_idx);
  assign kill_q   = res_valid_q && br_kills(br_in, rob_head, res_q.rob_idx);

  always_ff @(posedge clk) begin
    if (rst || flush) begin                      // a flush drops the result and the branch outcome
      res_valid_q  <= 1'b0;
      br_out.valid <= 1'b0;
    end else begin
      // Result register
      if (keep_in) begin
        res_valid_q <= 1'b1;
        res_q       <= '{valid:     1'b1,      // unused: out.valid comes from res_valid_q
                         prd:       uop.prd,
                         writes_rd: uop.d.writes_rd,
                         rob_idx:   uop.rob_idx,
                         value:     result};
      end else if (out_ready || kill_q) begin    // the CDB took ours, or it is dropped
        res_valid_q <= 1'b0;
      end

      // Branch outcome: a one-cycle pulse, not held back by the CDB
      br_out.valid      <= keep_in && is_ctrl;
      br_out.mispredict <= mispredict;
      br_out.taken      <= taken;
      br_out.target     <= actual_next;          // the correct next PC (fetch redirects here)
      br_out.pc         <= uop.d.pc;
      br_out.rob_idx    <= uop.rob_idx;
      br_out.ckpt_id    <= uop.ckpt_id;
      br_out.is_cond    <= uop.d.is_branch;      // only conditional branches enter the history
      br_out.ghr        <= uop.d.ghr;
      br_out.ras_ptr    <= uop.d.ras_ptr;
    end
  end

  assign out_valid = res_valid_q;
  always_comb begin
    out       = res_q;
    out.valid = res_valid_q;
  end

endmodule
