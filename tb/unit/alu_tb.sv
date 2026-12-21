// alu_tb.sv
// Unit test for the ALU. Run with: make unit UNIT=alu
//
//   1. Every alu_op_t with hand-picked values (shifts by 0/31/33, signed vs unsigned)
//   2. lui, auipc, jal/jalr link values
//   3. Every branch condition, taken and not taken, and every mispredict case
//   4. 2000 random operations against a reference model
//   5. Handshake: back-to-back issue, and a result held while the CDB is busy
//   6. Misprediction (br_in): a uop arriving as a branch mispredicts is dropped
//      if younger than the branch (by ROB index from rob_head, across the wrap
//      from 31 to 0), and kept if older or if the branch was predicted right; a
//      younger branch does not resolve. Then with br_out fed back to br_in, as
//      in the core: a mispredicting branch followed at once by a younger uop
//      (dropped) or an older one (kept)
//   7. A result waiting for the CDB when a branch mispredicts: dropped if
//      younger (across the wrap), kept if older or if the branch was right.
//      ALUs 1.. of the 2-wide core get no branches, so theirs can be younger
//
// Inputs change on the falling edge and outputs are read on the falling edge,
// so nothing races the DUT's rising-edge registers.

/* verilator lint_off WIDTHEXPAND */
/* verilator lint_off WIDTHTRUNC */
module alu_tb;
  import core_pkg::*;

  logic clk, rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic        in_valid, in_ready, out_valid, out_ready;
  uop_t        uop;
  word_t       rs1_val, rs2_val;
  cdb_t        out;
  br_resolve_t br;
  br_resolve_t br_tb;        // br_in driven by the testbench ...
  logic        fb;           // ... or br_out fed back, as in the core
  rob_idx_t    head_tb;

  alu dut (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (in_valid),
    .in_ready  (in_ready),
    .uop       (uop),
    .rs1_val   (rs1_val),
    .rs2_val   (rs2_val),
    .out_valid (out_valid),
    .out_ready (out_ready),
    .out       (out),
    .br_out    (br),
    .br_in     (fb ? br : br_tb),
    .rob_head  (head_tb),
    .flush     (1'b0)
  );

  int errors = 0;
  int checks = 0;
  int tag    = 0;          // gives every uop its own prd / rob_idx, to check they come back

  localparam word_t PC = 32'h0000_1000;

  task automatic fail(string msg);
    $display("FAIL %s", msg);
    errors++;
  endtask

  // ---- Reference model --------------------------------------------------
  // Written differently from the ALU on purpose, so the two don't share a bug.
  function automatic word_t model(alu_op_t op, word_t a, word_t b);
    logic [4:0]  sh  = b[4:0];
    logic [63:0] ext = {{32{a[31]}}, a};
    case (op)
      ALU_ADD:    return a + b;
      ALU_SUB:    return a + ~b + 32'd1;
      ALU_SLL:    return a << sh;
      ALU_SLT:    return (a[31] != b[31]) ? word_t'(a[31]) : word_t'(a < b);
      ALU_SLTU:   return word_t'(a < b);
      ALU_XOR:    return (a | b) & ~(a & b);
      ALU_SRL:    return a >> sh;
      ALU_SRA:    return word_t'(ext >> sh);
      ALU_OR:     return a | b;
      ALU_AND:    return a & b;
      ALU_PASS_B: return b;
      default:    return 'x;
    endcase
  endfunction

  // ---- Building uops ----------------------------------------------------
  function automatic uop_t alu_uop(alu_op_t op, bit use_imm, word_t imm);
    uop_t u = '0;
    u.d.pc         = PC;
    u.d.fu         = FU_ALU;
    u.d.op         = 4'(op);
    u.d.writes_rd  = 1'b1;
    u.d.op2_is_imm = use_imm;
    u.d.imm        = imm;
    return u;
  endfunction

  function automatic uop_t branch_uop(logic [2:0] funct3, word_t imm, bit pred_taken, word_t pred_target);
    uop_t u = '0;
    u.d.pc          = PC;
    u.d.fu          = FU_ALU;
    u.d.is_branch   = 1'b1;
    u.d.funct3      = funct3;
    u.d.imm         = imm;
    u.d.pred_taken  = pred_taken;
    u.d.pred_target = pred_target;
    return u;
  endfunction

  // ---- Running one uop --------------------------------------------------
  // Issue `u`, then capture what comes out one cycle later. Also checks that
  // the result carries this uop's prd / rob_idx and that br_out lasts one cycle.
  cdb_t        got;
  br_resolve_t got_br;
  logic        got_valid;

  task automatic run(uop_t u, word_t r1, word_t r2);
    tag++;
    u.prd     = preg_t'(tag);
    u.rob_idx = rob_idx_t'(tag);
    u.ckpt_id = ckpt_id_t'(tag);

    @(negedge clk);
    uop      = u;
    rs1_val  = r1;
    rs2_val  = r2;
    in_valid = 1'b1;
    if (!in_ready) fail("in_ready low with an empty output register");

    @(negedge clk);                       // a rising edge has passed: accepted
    in_valid  = 1'b0;
    got_valid = out_valid;
    got       = out;
    got_br    = br;

    if (!got_valid)                         fail($sformatf("tag %0d: no result", tag));
    else if (got.prd != preg_t'(tag) || got.rob_idx != rob_idx_t'(tag))
                                            fail($sformatf("tag %0d: wrong prd/rob_idx", tag));
    if (out.valid !== out_valid)            fail("out.valid differs from out_valid");

    @(negedge clk);                       // the CDB took it; br_out must be gone too
    if (out_valid) fail($sformatf("tag %0d: result stayed after the CDB took it", tag));
    if (br.valid)  fail($sformatf("tag %0d: br_out lasted more than one cycle", tag));
  endtask

  // ---- Checks -----------------------------------------------------------
  task automatic check_op(alu_op_t op, word_t a, word_t b, word_t expected, string name);
    checks++;
    run(alu_uop(op, 1'b0, '0), a, b);
    if (got_valid && got.value !== expected)
      fail($sformatf("%-12s a=%08x b=%08x: got %08x, expected %08x", name, a, b, got.value, expected));
    if (got_br.valid) fail($sformatf("%s: br_out fired for a non-branch", name));
  endtask

  task automatic check_branch(string name, logic [2:0] funct3, word_t r1, word_t r2,
                              bit exp_taken);
    word_t target = PC + 32'h40;
    checks++;
    run(branch_uop(funct3, 32'h40, 1'b0, '0), r1, r2);   // predicted not taken
    if (!got_br.valid)                          fail($sformatf("%s: no br_out", name));
    else begin
      if (got_br.taken != exp_taken)            fail($sformatf("%s: taken=%0d, expected %0d", name, got_br.taken, exp_taken));
      if (got_br.mispredict != exp_taken)       fail($sformatf("%s: mispredict should equal taken here", name));
      if (got_br.target != (exp_taken ? target : PC + 4))
                                                fail($sformatf("%s: target %08x", name, got_br.target));
      if (!got_br.is_cond)                      fail($sformatf("%s: is_cond should be 1", name));
      if (got_br.pc != PC || got_br.rob_idx != rob_idx_t'(tag) || got_br.ckpt_id != ckpt_id_t'(tag))
                                                fail($sformatf("%s: wrong pc/rob_idx/ckpt_id", name));
    end
    if (got_valid && got.writes_rd)             fail($sformatf("%s: a branch must not write a register", name));
  endtask

  // Check br_out after a run() of any branch or jump.
  task automatic check_resolve(string name, bit exp_taken, word_t exp_next, bit exp_mispredict);
    checks++;
    if (!got_br.valid) begin
      fail($sformatf("%s: no br_out", name));
      return;
    end
    if (got_br.taken != exp_taken)          fail($sformatf("%s: taken=%0d", name, got_br.taken));
    if (got_br.target != exp_next)          fail($sformatf("%s: next pc %08x, expected %08x", name, got_br.target, exp_next));
    if (got_br.mispredict != exp_mispredict) fail($sformatf("%s: mispredict=%0d, expected %0d", name, got_br.mispredict, exp_mispredict));
  endtask

  // An operand that is often an edge value, otherwise random.
  function automatic word_t pick();
    case ($urandom_range(0, 7))
      0: return 32'h0000_0000;
      1: return 32'hFFFF_FFFF;
      2: return 32'h8000_0000;
      3: return 32'h7FFF_FFFF;
      4: return word_t'($urandom_range(0, 40));      // small: shift amounts, near-equal compares
      default: return $urandom;
    endcase
  endfunction

  uop_t    u;
  alu_op_t r_op;                  // random test: declared here so they get new values each loop
  bit      r_use_imm;
  word_t   r_a, r_b, r_imm, r_exp;
  word_t   a_q [4];
  word_t b_q [4];

  initial begin
    rst       = 1'b1;
    in_valid  = 1'b0;
    out_ready = 1'b1;
    uop       = '0;
    rs1_val   = '0;
    rs2_val   = '0;
    br_tb     = '0;
    fb        = 1'b0;
    head_tb   = '0;
    repeat (2) @(negedge clk);
    if (out_valid || br.valid) fail("outputs valid during reset");
    rst = 1'b0;

    // ---- 1. Each operation ----------------------------------------------
    check_op(ALU_ADD,  32'd2,        32'd3,        32'd5,        "add");
    check_op(ALU_ADD,  32'hFFFFFFFF, 32'd1,        32'd0,        "add wrap");
    check_op(ALU_SUB,  32'd2,        32'd3,        32'hFFFFFFFF, "sub");
    check_op(ALU_SUB,  32'h80000000, 32'd1,        32'h7FFFFFFF, "sub wrap");
    check_op(ALU_AND,  32'hF0F0F0F0, 32'hFF00FF00, 32'hF000F000, "and");
    check_op(ALU_OR,   32'hF0F0F0F0, 32'h0F000F00, 32'hFFF0FFF0, "or");
    check_op(ALU_XOR,  32'hF0F0F0F0, 32'hFF00FF00, 32'h0FF00FF0, "xor");
    check_op(ALU_XOR,  32'h12345678, 32'hFFFFFFFF, 32'hEDCBA987, "xor not");
    check_op(ALU_SLL,  32'h00000003, 32'd2,        32'h0000000C, "sll");
    check_op(ALU_SLL,  32'h00000001, 32'd31,       32'h80000000, "sll 31");
    check_op(ALU_SLL,  32'h12345678, 32'd0,        32'h12345678, "sll 0");
    check_op(ALU_SLL,  32'h00000001, 32'd33,       32'h00000002, "sll 33=1");   // only b[4:0]
    check_op(ALU_SRL,  32'h80000000, 32'd4,        32'h08000000, "srl");
    check_op(ALU_SRL,  32'h80000000, 32'd31,       32'h00000001, "srl 31");
    check_op(ALU_SRA,  32'hFFFFFFF0, 32'd2,        32'hFFFFFFFC, "sra neg");
    check_op(ALU_SRA,  32'h80000000, 32'd31,       32'hFFFFFFFF, "sra 31");
    check_op(ALU_SRA,  32'h7FFFFFF0, 32'd4,        32'h07FFFFFF, "sra pos");
    check_op(ALU_SRA,  32'h80000000, 32'd32,       32'h80000000, "sra 32=0");
    check_op(ALU_SLT,  32'hFFFFFFFF, 32'd1,        32'd1,        "slt -1<1");
    check_op(ALU_SLT,  32'd1,        32'hFFFFFFFF, 32'd0,        "slt 1<-1");
    check_op(ALU_SLT,  32'd5,        32'd5,        32'd0,        "slt equal");
    check_op(ALU_SLT,  32'h80000000, 32'h7FFFFFFF, 32'd1,        "slt min<max");
    check_op(ALU_SLTU, 32'hFFFFFFFF, 32'd1,        32'd0,        "sltu big<1");
    check_op(ALU_SLTU, 32'd1,        32'hFFFFFFFF, 32'd1,        "sltu 1<big");
    check_op(ALU_SLTU, 32'd0,        32'd1,        32'd1,        "sltu snez");
    check_op(ALU_PASS_B, 32'hDEADBEEF, 32'h12345000, 32'h12345000, "pass_b");

    // ---- 2. Immediates, auipc, jumps --------------------------------------
    checks++;
    run(alu_uop(ALU_ADD, 1'b1, 32'hFFFFFFFF), 32'd10, 32'hBAD);          // addi x, x, -1
    if (got.value !== 32'd9) fail($sformatf("addi: got %08x (b must be the imm, not rs2)", got.value));

    checks++;
    run(alu_uop(ALU_PASS_B, 1'b1, 32'hABCDE000), 32'hBAD, 32'hBAD);      // lui
    if (got.value !== 32'hABCDE000) fail($sformatf("lui: got %08x", got.value));

    checks++;
    u = alu_uop(ALU_ADD, 1'b1, 32'h12345000);                             // auipc
    u.d.op1_is_pc = 1'b1;
    run(u, 32'hBAD, 32'hBAD);
    if (got.value !== PC + 32'h12345000) fail($sformatf("auipc: got %08x", got.value));

    u = alu_uop(ALU_ADD, 1'b0, 32'h800);                                  // jal x1, +2048
    u.d.is_jal = 1'b1;  u.d.op1_is_pc = 1'b1;
    run(u, 32'hBAD, 32'hBAD);
    if (got.value !== PC + 4) fail($sformatf("jal: link %08x", got.value));
    check_resolve("jal", 1'b1, PC + 32'h800, 1'b1);                       // not predicted
    if (got_br.is_cond) fail("jal: is_cond should be 0");

    u = alu_uop(ALU_ADD, 1'b1, 32'h10);                                   // jalr x1, 16(x5)
    u.d.is_jalr = 1'b1;  u.d.pred_taken = 1'b1;  u.d.pred_target = 32'h2010;
    run(u, 32'h2001, 32'hBAD);                                            // 0x2011 -> bit 0 cleared
    if (got.value !== PC + 4) fail($sformatf("jalr: link %08x", got.value));
    check_resolve("jalr bit0", 1'b1, 32'h2010, 1'b0);

    u = alu_uop(ALU_ADD, 1'b1, 32'h0);                                    // ret, wrong target
    u.d.is_jalr = 1'b1;  u.d.writes_rd = 1'b0;
    u.d.pred_taken = 1'b1;  u.d.pred_target = 32'h3000;
    run(u, 32'h4000, 32'hBAD);
    check_resolve("jalr target", 1'b1, 32'h4000, 1'b1);

    // ---- 3. Branches --------------------------------------------------------
    check_branch("beq taken",   3'b000, 32'd5,        32'd5,        1);
    check_branch("beq not",     3'b000, 32'd5,        32'd6,        0);
    check_branch("bne taken",   3'b001, 32'd5,        32'd6,        1);
    check_branch("bne not",     3'b001, 32'd5,        32'd5,        0);
    check_branch("blt -1<1",    3'b100, 32'hFFFFFFFF, 32'd1,        1);
    check_branch("blt 1<-1",    3'b100, 32'd1,        32'hFFFFFFFF, 0);
    check_branch("blt equal",   3'b100, 32'd3,        32'd3,        0);
    check_branch("bge 1>=-1",   3'b101, 32'd1,        32'hFFFFFFFF, 1);
    check_branch("bge -1>=1",   3'b101, 32'hFFFFFFFF, 32'd1,        0);
    check_branch("bge equal",   3'b101, 32'd3,        32'd3,        1);
    check_branch("bltu 1<big",  3'b110, 32'd1,        32'hFFFFFFFF, 1);
    check_branch("bltu big<1",  3'b110, 32'hFFFFFFFF, 32'd1,        0);
    check_branch("bgeu big>=1", 3'b111, 32'hFFFFFFFF, 32'd1,        1);
    check_branch("bgeu 1>=big", 3'b111, 32'd1,        32'hFFFFFFFF, 0);
    check_branch("bgeu equal",  3'b111, 32'd3,        32'd3,        1);

    // Prediction cases (beq, offset +0x40)
    run(branch_uop(3'b000, 32'h40, 1'b1, PC + 32'h40), 32'd1, 32'd1);
    check_resolve("pred taken, taken",     1'b1, PC + 32'h40, 1'b0);
    run(branch_uop(3'b000, 32'h40, 1'b1, PC + 32'h40), 32'd1, 32'd2);
    check_resolve("pred taken, not taken", 1'b0, PC + 4,      1'b1);
    run(branch_uop(3'b000, 32'h40, 1'b1, 32'h9999_0000), 32'd1, 32'd1);
    check_resolve("pred wrong target",     1'b1, PC + 32'h40, 1'b1);
    run(branch_uop(3'b000, 32'h40, 1'b0, '0), 32'd1, 32'd2);
    check_resolve("pred not, not taken",   1'b0, PC + 4,      1'b0);
    run(branch_uop(3'b001, 32'hFFFFFFF8, 1'b0, '0), 32'd1, 32'd2);        // backward
    check_resolve("backward offset",       1'b1, PC - 8,      1'b1);

    // ---- 4. Random against the model --------------------------------------
    for (int i = 0; i < 2000; i++) begin
      r_op      = alu_op_t'($urandom_range(0, 10));
      r_use_imm = 1'($urandom_range(0, 1));
      r_a       = pick();
      r_b       = pick();
      r_imm     = pick();
      r_exp     = model(r_op, r_a, r_use_imm ? r_imm : r_b);
      checks++;
      run(alu_uop(r_op, r_use_imm, r_imm), r_a, r_b);
      if (got_valid && got.value !== r_exp) begin
        fail($sformatf("random %s a=%08x b=%08x imm=%08x use_imm=%0d: got %08x, expected %08x",
                       r_op.name(), r_a, r_b, r_imm, r_use_imm, got.value, r_exp));
        if (errors > 10) break;
      end
    end

    // ---- 5a. Back-to-back: one result per cycle, in order -------------------
    checks++;
    for (int i = 0; i < 4; i++) begin a_q[i] = word_t'(i * 100); b_q[i] = word_t'(i); end
    for (int i = 0; i <= 4; i++) begin
      @(negedge clk);
      if (i > 0 && !(out_valid && out.value == a_q[i-1] + b_q[i-1] && out.prd == preg_t'(50 + i - 1)))
        fail($sformatf("back-to-back: result %0d missing or wrong", i - 1));
      if (i < 4) begin
        uop      = alu_uop(ALU_ADD, 1'b0, '0);
        uop.prd  = preg_t'(50 + i);
        rs1_val  = a_q[i];
        rs2_val  = b_q[i];
        in_valid = 1'b1;
        if (!in_ready) fail("back-to-back: in_ready dropped");
      end else in_valid = 1'b0;
    end

    // ---- 5b. CDB busy: the result waits, nothing new gets in ---------------
    checks++;
    @(negedge clk);
    out_ready = 1'b0;
    uop       = alu_uop(ALU_ADD, 1'b0, '0);  uop.prd = 6'd60;
    rs1_val   = 32'd1;  rs2_val = 32'd2;
    in_valid  = 1'b1;
    @(negedge clk);                                       // A (1+2) is in the register
    uop      = alu_uop(ALU_ADD, 1'b0, '0);  uop.prd = 6'd61;
    rs1_val  = 32'd3;  rs2_val = 32'd4;                   // B waits at the input
    repeat (3) begin
      if (!(out_valid && out.value == 32'd3 && out.prd == 6'd60)) fail("busy CDB: result A lost or changed");
      if (in_ready) fail("busy CDB: in_ready should be low while full and stalled");
      @(negedge clk);
    end
    out_ready = 1'b1;
    #1;
    if (!in_ready) fail("busy CDB: in_ready should rise as soon as the CDB is ready");
    @(negedge clk);                                       // A leaves, B enters, same edge
    in_valid = 1'b0;
    if (!(out_valid && out.value == 32'd7 && out.prd == 6'd61)) fail("busy CDB: result B missing or wrong");
    @(negedge clk);
    if (out_valid) fail("busy CDB: result B stayed after the CDB took it");

    // ---- 6a. Misprediction from outside: head 28, branch at ROB index 30 --------
    begin
      typedef struct { int rob; bit bad; bit br; bit keep; string what; } kcase_t;
      kcase_t cs [7];
      cs = '{'{31, 1, 0, 0, "younger"},
             '{1,  1, 0, 0, "younger, wrapped past 31"},
             '{29, 1, 0, 1, "older"},
             '{30, 1, 0, 1, "the branch's own index"},
             '{31, 0, 0, 1, "younger, branch predicted right"},
             '{2,  1, 1, 0, "a younger branch"},
             '{29, 1, 1, 1, "an older branch"}};
      head_tb = rob_idx_t'(28);
      foreach (cs[k]) begin
        checks++;
        @(negedge clk);
        uop = cs[k].br ? branch_uop(3'b000, 32'h40, 1'b0, '0)    // beq, taken, predicted not taken
                       : alu_uop(ALU_ADD, 1'b0, '0);
        uop.prd     = preg_t'(40 + k);
        uop.rob_idx = rob_idx_t'(cs[k].rob);
        rs1_val     = 32'd5;
        rs2_val     = 32'd5;
        in_valid    = 1'b1;
        br_tb            = '0;
        br_tb.valid      = 1'b1;
        br_tb.mispredict = cs[k].bad;
        br_tb.rob_idx    = rob_idx_t'(30);
        @(negedge clk);
        in_valid = 1'b0;
        br_tb    = '0;
        if (out_valid !== cs[k].keep)
          fail($sformatf("misprediction, %s: result %s", cs[k].what, out_valid ? "kept" : "dropped"));
        if (cs[k].br && br.valid !== cs[k].keep)
          fail($sformatf("misprediction, %s: branch %s", cs[k].what, br.valid ? "resolved" : "not resolved"));
        if (out_valid && out.prd != preg_t'(40 + k))
          fail($sformatf("misprediction, %s: wrong result came out", cs[k].what));
        @(negedge clk);
      end
    end

    // ---- 6b. br_out fed back: a mispredicting branch, then at once another uop ---
    fb      = 1'b1;
    head_tb = '0;
    for (int k = 0; k < 2; k++) begin
      checks++;
      @(negedge clk);
      uop         = branch_uop(3'b000, 32'h40, 1'b0, '0);        // taken, predicted not taken
      uop.rob_idx = rob_idx_t'(5);
      uop.prd     = '0;
      rs1_val     = 32'd1;
      rs2_val     = 32'd1;
      in_valid    = 1'b1;
      @(negedge clk);                                            // the branch is resolving now
      if (!(br.valid && br.mispredict)) fail("feedback: the branch did not mispredict");
      uop         = alu_uop(ALU_ADD, 1'b0, '0);
      uop.rob_idx = rob_idx_t'(k == 0 ? 6 : 3);                  // younger, then older
      uop.prd     = preg_t'(55);
      rs1_val     = 32'd2;
      rs2_val     = 32'd3;
      @(negedge clk);
      in_valid = 1'b0;
      if (k == 0 && (out_valid || br.valid))
        fail("feedback: a uop younger than the mispredicted branch was not dropped");
      if (k == 1 && !(out_valid && out.prd == preg_t'(55) && out.value == 32'd5))
        fail("feedback: a uop older than the mispredicted branch was dropped");
      @(negedge clk);
    end
    fb = 1'b0;

    // ---- 7. A waiting result and a misprediction: head 28, branch at 30 ----------------
    begin
      typedef struct { int rob; bit bad; bit keep; string what; } wcase_t;
      wcase_t ws [4];
      ws = '{'{31, 1, 0, "younger"},
             '{1,  1, 0, "younger, wrapped past 31"},
             '{29, 1, 1, "older"},
             '{31, 0, 1, "younger, branch predicted right"}};
      head_tb = rob_idx_t'(28);
      foreach (ws[k]) begin
        checks++;
        @(negedge clk);
        out_ready   = 1'b0;                                      // the CDB is busy
        uop         = alu_uop(ALU_ADD, 1'b0, '0);
        uop.prd     = preg_t'(20 + k);
        uop.rob_idx = rob_idx_t'(ws[k].rob);
        rs1_val     = 32'd7;
        rs2_val     = 32'd8;
        in_valid    = 1'b1;
        @(negedge clk);                                          // waiting in the result register
        in_valid = 1'b0;
        if (!out_valid) fail($sformatf("waiting result, %s: not there", ws[k].what));
        br_tb            = '0;
        br_tb.valid      = 1'b1;
        br_tb.mispredict = ws[k].bad;
        br_tb.rob_idx    = rob_idx_t'(30);
        @(negedge clk);
        br_tb = '0;
        if (out_valid !== ws[k].keep)
          fail($sformatf("waiting result, %s: %s", ws[k].what, out_valid ? "kept" : "dropped"));
        if (out_valid && (out.prd != preg_t'(20 + k) || out.value != 32'd15))
          fail($sformatf("waiting result, %s: changed", ws[k].what));
        out_ready = 1'b1;
        @(negedge clk);
      end
    end

    if (errors == 0) begin
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d failure(s) in %0d checks", errors, checks);
    end
  end

endmodule
