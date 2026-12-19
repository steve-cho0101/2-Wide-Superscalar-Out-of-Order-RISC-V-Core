// decode_tb.sv
// Unit test for decode. Run with: make unit UNIT=decode
//
// Each check feeds one instruction (encodings taken from the GNU assembler)
// and compares the fields later stages depend on. Add a line whenever you
// find a decode bug, so it stays fixed.

// Operation codes (4 bits) are passed in an int so ANY_OP can mean "don't check".
/* verilator lint_off WIDTHEXPAND */
module decode_tb;
  import core_pkg::*;

  fetch_pkt_t in;
  decoded_t   out;
  logic       in_ready, out_valid;

  decode dut (
    .clk       (1'b0),
    .rst       (1'b0),
    .flush     (1'b0),
    .in_valid  (1'b1),
    .in_ready  (in_ready),
    .in        (in),
    .out_valid (out_valid),
    .out_ready (1'b1),
    .out       (out)
  );

  int errors = 0;
  int checks = 0;

  // Flags, in the order of the `flags` argument below
  localparam bit [5:0] F_BRANCH = 6'b100000;
  localparam bit [5:0] F_JAL    = 6'b010000;
  localparam bit [5:0] F_JALR   = 6'b001000;
  localparam bit [5:0] F_LOAD   = 6'b000100;
  localparam bit [5:0] F_STORE  = 6'b000010;
  localparam bit [5:0] F_HALT   = 6'b000001;

  localparam int ANY_OP = -1;   // the unit ignores op for this instruction

  task automatic check(
    string     name,
    word_t     insn,
    fu_t       fu,
    int        op,            // alu_op_t, or ANY_OP
    bit        uses_rs1,
    bit        uses_rs2,
    bit        writes_rd,
    bit        op1_is_pc,
    bit        op2_is_imm,
    word_t     imm,
    bit [5:0]  flags
  );
    bit [5:0] got_flags;
    string    problems = "";

    in      = '0;
    in.pc   = 32'h0000_1000;
    in.insn = insn;
    #1;
    checks++;

    got_flags = {out.is_branch, out.is_jal, out.is_jalr, out.is_load, out.is_store, out.is_halt};

    if (out.illegal)                     problems = {problems, " illegal"};
    if (out.fu != fu)                    problems = {problems, $sformatf(" fu=%0d(exp %0d)", out.fu, fu)};
    if (op != ANY_OP && out.op != 4'(op)) problems = {problems, $sformatf(" op=%0d(exp %0d)", out.op, op)};
    if (out.uses_rs1 != uses_rs1)        problems = {problems, " uses_rs1"};
    if (out.uses_rs2 != uses_rs2)        problems = {problems, " uses_rs2"};
    if (out.writes_rd != writes_rd)      problems = {problems, " writes_rd"};
    if (out.op1_is_pc != op1_is_pc)      problems = {problems, " op1_is_pc"};
    if (out.op2_is_imm != op2_is_imm)    problems = {problems, " op2_is_imm"};
    if (out.imm != imm)                  problems = {problems, $sformatf(" imm=%08x(exp %08x)", out.imm, imm)};
    if (got_flags != flags)              problems = {problems, $sformatf(" flags=%06b(exp %06b)", got_flags, flags)};
    if (out.rs1 != insn[19:15] || out.rs2 != insn[24:20] || out.rd != insn[11:7] ||
        out.funct3 != insn[14:12] || out.pc != in.pc || out.insn != insn)
                                         problems = {problems, " pass-through fields"};

    if (problems != "") begin
      $display("FAIL %-10s %08x:%s", name, insn, problems);
      errors++;
    end
  endtask

  task automatic check_illegal(string name, word_t insn);
    in      = '0;
    in.insn = insn;
    #1;
    checks++;
    if (!out.illegal || out.writes_rd || out.is_load || out.is_store) begin
      $display("FAIL %-10s %08x: should be illegal and write nothing", name, insn);
      errors++;
    end
  endtask

  initial begin
    //     name        insn          fu      op          rs1 rs2 rd  pc  imm  imm            flags
    // 1. Upper immediates
    check("lui",     32'habcde2b7, FU_ALU, ALU_PASS_B, 0, 0, 1, 0, 1, 32'hABCDE000, 0);
    check("auipc",   32'h12345317, FU_ALU, ALU_ADD,    0, 0, 1, 1, 1, 32'h12345000, 0);

    // 2. Register-immediate
    check("addi",    32'hfff10093, FU_ALU, ALU_ADD,    1, 0, 1, 0, 1, 32'hFFFFFFFF, 0);
    check("slti",    32'h00512093, FU_ALU, ALU_SLT,    1, 0, 1, 0, 1, 32'd5,        0);
    check("sltiu",   32'hfff13093, FU_ALU, ALU_SLTU,   1, 0, 1, 0, 1, 32'hFFFFFFFF, 0);
    check("xori",    32'h7ff14093, FU_ALU, ALU_XOR,    1, 0, 1, 0, 1, 32'h000007FF, 0);
    check("srai",    32'h41f15093, FU_ALU, ALU_SRA,    1, 0, 1, 0, 1, 32'h0000041F, 0);
    check("srli",    32'h00315093, FU_ALU, ALU_SRL,    1, 0, 1, 0, 1, 32'd3,        0);
    check("slli",    32'h00711093, FU_ALU, ALU_SLL,    1, 0, 1, 0, 1, 32'd7,        0);
    check("addi x0", 32'h00108013, FU_ALU, ALU_ADD,    1, 0, 0, 0, 1, 32'd1,        0);
    check("andi",    32'h80017093, FU_ALU, ALU_AND,    1, 0, 1, 0, 1, 32'hFFFFF800, 0);
    check("ori",     32'h12316093, FU_ALU, ALU_OR,     1, 0, 1, 0, 1, 32'h00000123, 0);
    check("lui x0",  32'h00001037, FU_ALU, ALU_PASS_B, 0, 0, 0, 0, 1, 32'h00001000, 0);

    // 3. Register-register
    check("add",     32'h005201b3, FU_ALU, ALU_ADD,    1, 1, 1, 0, 0, 32'd0,        0);
    check("sub",     32'h405201b3, FU_ALU, ALU_SUB,    1, 1, 1, 0, 0, 32'd0,        0);
    check("sra",     32'h405251b3, FU_ALU, ALU_SRA,    1, 1, 1, 0, 0, 32'd0,        0);
    check("sltu",    32'h005231b3, FU_ALU, ALU_SLTU,   1, 1, 1, 0, 0, 32'd0,        0);
    check("sll",     32'h005211b3, FU_ALU, ALU_SLL,    1, 1, 1, 0, 0, 32'd0,        0);
    check("slt",     32'h005221b3, FU_ALU, ALU_SLT,    1, 1, 1, 0, 0, 32'd0,        0);
    check("xor",     32'h005241b3, FU_ALU, ALU_XOR,    1, 1, 1, 0, 0, 32'd0,        0);
    check("srl",     32'h005251b3, FU_ALU, ALU_SRL,    1, 1, 1, 0, 0, 32'd0,        0);
    check("or",      32'h005261b3, FU_ALU, ALU_OR,     1, 1, 1, 0, 0, 32'd0,        0);
    check("and",     32'h005271b3, FU_ALU, ALU_AND,    1, 1, 1, 0, 0, 32'd0,        0);

    // 6. Multiply / divide
    check("mul",     32'h025201b3, FU_MUL, ANY_OP,     1, 1, 1, 0, 0, 32'd0,        0);
    check("mulhu",   32'h025231b3, FU_MUL, ANY_OP,     1, 1, 1, 0, 0, 32'd0,        0);
    check("div",     32'h025241b3, FU_DIV, ANY_OP,     1, 1, 1, 0, 0, 32'd0,        0);
    check("remu",    32'h025271b3, FU_DIV, ANY_OP,     1, 1, 1, 0, 0, 32'd0,        0);
    check("mulh",    32'h025211b3, FU_MUL, ANY_OP,     1, 1, 1, 0, 0, 32'd0,        0);
    check("mulhsu",  32'h025221b3, FU_MUL, ANY_OP,     1, 1, 1, 0, 0, 32'd0,        0);
    check("divu",    32'h025251b3, FU_DIV, ANY_OP,     1, 1, 1, 0, 0, 32'd0,        0);
    check("rem",     32'h025261b3, FU_DIV, ANY_OP,     1, 1, 1, 0, 0, 32'd0,        0);

    // 4. Jumps and branches
    check("jal +2k", 32'h001000ef, FU_ALU, ANY_OP,     0, 0, 1, 1, 0, 32'd2048,     F_JAL);
    check("j -4",    32'hffdff06f, FU_ALU, ANY_OP,     0, 0, 0, 1, 0, 32'hFFFFFFFC, F_JAL);
    check("jalr",    32'hff0380e7, FU_ALU, ANY_OP,     1, 0, 1, 0, 1, 32'hFFFFFFF0, F_JALR);
    check("beq -8",  32'hfe208ce3, FU_ALU, ANY_OP,     1, 1, 0, 0, 0, 32'hFFFFFFF8, F_BRANCH);
    check("bgeu",    32'h7e20ffe3, FU_ALU, ANY_OP,     1, 1, 0, 0, 0, 32'd4094,     F_BRANCH);
    check("bne +16", 32'h00209863, FU_ALU, ANY_OP,     1, 1, 0, 0, 0, 32'd16,       F_BRANCH);
    check("blt -4k", 32'h8020c063, FU_ALU, ANY_OP,     1, 1, 0, 0, 0, 32'hFFFFF000, F_BRANCH);
    check("bge +8",  32'h0020d463, FU_ALU, ANY_OP,     1, 1, 0, 0, 0, 32'd8,        F_BRANCH);
    check("bltu +2", 32'h0020e163, FU_ALU, ANY_OP,     1, 1, 0, 0, 0, 32'd2,        F_BRANCH);
    check("ret",     32'h00008067, FU_ALU, ANY_OP,     1, 0, 0, 0, 1, 32'd0,        F_JALR);

    // 5. Loads and stores
    check("lw",      32'hffc4a403, FU_LSU, ANY_OP,     1, 0, 1, 0, 1, 32'hFFFFFFFC, F_LOAD);
    check("lbu",     32'h7ff4c403, FU_LSU, ANY_OP,     1, 0, 1, 0, 1, 32'd2047,     F_LOAD);
    check("sw",      32'h80a5a023, FU_LSU, ANY_OP,     1, 1, 0, 0, 1, 32'hFFFFF800, F_STORE);
    check("sb",      32'h00a582a3, FU_LSU, ANY_OP,     1, 1, 0, 0, 1, 32'd5,        F_STORE);
    check("lb",      32'hfff48403, FU_LSU, ANY_OP,     1, 0, 1, 0, 1, 32'hFFFFFFFF, F_LOAD);
    check("lh",      32'h00249403, FU_LSU, ANY_OP,     1, 0, 1, 0, 1, 32'd2,        F_LOAD);
    check("lhu",     32'h8004d403, FU_LSU, ANY_OP,     1, 0, 1, 0, 1, 32'hFFFFF800, F_LOAD);
    check("sh",      32'h00a59323, FU_LSU, ANY_OP,     1, 1, 0, 0, 1, 32'd6,        F_STORE);

    // Memory ordering: fence is a no-op
    check("fence",   32'h0ff0000f, FU_ALU, ANY_OP,     0, 0, 0, 0, 0, 32'd0,        0);

    // 7. System
    check("ecall",   32'h00000073, FU_ALU, ANY_OP,     0, 0, 0, 0, 0, 32'd0,        F_HALT);
    check("ebreak",  32'h00100073, FU_ALU, ANY_OP,     0, 0, 0, 0, 0, 32'd0,        F_HALT);

    // Encodings that are not RV32IM instructions
    check_illegal("all ones",   32'hffffffff);
    check_illegal("add f7=40",  32'h805201b3);   // funct7 0x40
    check_illegal("slli f7=20", 32'h40711093);   // SLLI has no 0x20 variant
    check_illegal("branch f3=2", 32'hfe20ace3);
    check_illegal("ld (rv64)",  32'hffc4b403);   // load funct3 3
    check_illegal("sd (rv64)",  32'h80a5b023);   // store funct3 3
    check_illegal("jalr f3=1",  32'hff0390e7);
    check_illegal("fence.i",    32'h0000100f);   // Zifencei: not supported

    if (errors == 0) begin
      $display("PASS (%0d checks)", checks);
      $finish;
    end else begin
      $fatal(1, "%0d of %0d checks failed", errors, checks);
    end
  end

endmodule
