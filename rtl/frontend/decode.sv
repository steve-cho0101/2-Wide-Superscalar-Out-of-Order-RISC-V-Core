// decode.sv
// Turns a 32-bit RV32IM instruction into decoded_t.
//
// TODO
//   [x] opcode / funct3 / funct7 decode for RV32I and the M extension
//   [x] immediates: I, S, B, U, J formats
//   [x] select the unit (fu_t) and operation (alu_op_t, mul/div variant)
//   [x] uses_rs1 / uses_rs2 / writes_rd (writes_rd = 0 when rd is x0)
//   [x] is_branch, is_jal, is_jalr, is_load, is_store, is_halt (ecall/ebreak)
//   [x] mark anything else illegal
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

  // Pass-through handshake: decode is combinational for now
  assign in_ready  = out_ready;
  assign out_valid = in_valid;

  // Immediates for each format, sign-extended to 32 bits (same as imm_* in iss.py)
  word_t imm_i, imm_s, imm_b, imm_u, imm_j;
  assign imm_i = {{20{in.insn[31]}}, in.insn[31:20]};
  assign imm_s = {{20{in.insn[31]}}, in.insn[31:25], in.insn[11:7]};
  assign imm_b = {{19{in.insn[31]}}, in.insn[31], in.insn[7], in.insn[30:25], in.insn[11:8], 1'b0};
  assign imm_u = {in.insn[31:12], 12'b0};
  assign imm_j = {{11{in.insn[31]}}, in.insn[31], in.insn[19:12], in.insn[20], in.insn[30:21], 1'b0};

  always_comb begin
    logic [31:0] insn;
    logic [6:0]  opcode;
    logic [6:0]  funct7;
    insn   = in.insn;
    opcode = insn[6:0];
    funct7 = insn[31:25];

    // Defaults: everything off. Each case turns on only what it needs.
    out             = '0;
    out.pc          = in.pc;
    out.insn        = insn;
    out.pred_taken  = in.pred_taken;
    out.pred_target = in.pred_target;
    out.ghr         = in.ghr;
    out.ras_ptr     = in.ras_ptr;
    out.rs1         = insn[19:15];
    out.rs2         = insn[24:20];
    out.rd          = insn[11:7];
    out.funct3      = insn[14:12];

    case (opcode)
      // ---- 1. Upper immediates ------------------------------------------
      7'h37: begin                               // LUI: rd = imm
        out.fu         = FU_ALU;
        out.op         = ALU_PASS_B;
        out.writes_rd  = (out.rd != 0);
        out.op2_is_imm = 1'b1;
        out.imm        = imm_u;
      end

      7'h17: begin                               // AUIPC: rd = pc + imm
        out.fu         = FU_ALU;
        out.op         = ALU_ADD;
        out.writes_rd  = (out.rd != 0);
        out.op1_is_pc  = 1'b1;
        out.op2_is_imm = 1'b1;
        out.imm        = imm_u;
      end

      // ---- 2. Register-immediate ------------------------------------------
      7'h13: begin
        out.fu         = FU_ALU;
        out.uses_rs1   = 1'b1;
        out.writes_rd  = (out.rd != 0);
        out.op2_is_imm = 1'b1;
        out.imm        = imm_i;                  // shifts use only imm[4:0]
        case (out.funct3)
          3'd0: out.op = ALU_ADD;                // ADDI
          3'd1: begin                            // SLLI
            out.op = ALU_SLL;
            if (funct7 != 7'h00) out.illegal = 1'b1;
          end
          3'd2: out.op = ALU_SLT;                // SLTI
          3'd3: out.op = ALU_SLTU;               // SLTIU
          3'd4: out.op = ALU_XOR;                // XORI
          3'd5: begin                            // SRLI / SRAI
            out.op = insn[30] ? ALU_SRA : ALU_SRL;
            if (funct7 != 7'h00 && funct7 != 7'h20) out.illegal = 1'b1;
          end
          3'd6: out.op = ALU_OR;                 // ORI
          3'd7: out.op = ALU_AND;                // ANDI
          default: out.illegal = 1'b1;
        endcase
      end

      // ---- 3. Register-register, and 6. multiply/divide --------------------
      7'h33: begin
        out.uses_rs1  = 1'b1;
        out.uses_rs2  = 1'b1;
        out.writes_rd = (out.rd != 0);
        if (funct7 == 7'h01) begin               // M extension; funct3 picks the variant
          out.fu = out.funct3[2] ? FU_DIV : FU_MUL;   // 0-3 mul*, 4-7 div/rem
        end else begin
          out.fu = FU_ALU;
          case (out.funct3)
            3'd0: out.op = insn[30] ? ALU_SUB : ALU_ADD;
            3'd1: out.op = ALU_SLL;
            3'd2: out.op = ALU_SLT;
            3'd3: out.op = ALU_SLTU;
            3'd4: out.op = ALU_XOR;
            3'd5: out.op = insn[30] ? ALU_SRA : ALU_SRL;
            3'd6: out.op = ALU_OR;
            3'd7: out.op = ALU_AND;
            default: ;
          endcase
          // funct7 0x20 exists only for SUB and SRA
          if (!(funct7 == 7'h00 ||
                (funct7 == 7'h20 && (out.funct3 == 3'd0 || out.funct3 == 3'd5))))
            out.illegal = 1'b1;
        end
      end

      // ---- 4. Jumps and branches -------------------------------------------
      7'h6F: begin                               // JAL: rd = pc + 4, jump to pc + imm
        out.fu        = FU_ALU;
        out.is_jal    = 1'b1;
        out.writes_rd = (out.rd != 0);
        out.op1_is_pc = 1'b1;
        out.imm       = imm_j;
      end

      7'h67: begin                               // JALR: rd = pc + 4, jump to (rs1 + imm) & ~1
        out.fu         = FU_ALU;
        out.is_jalr    = 1'b1;
        out.uses_rs1   = 1'b1;
        out.writes_rd  = (out.rd != 0);
        out.op2_is_imm = 1'b1;
        out.imm        = imm_i;
        if (out.funct3 != 3'd0) out.illegal = 1'b1;
      end

      7'h63: begin                               // branches
        out.fu        = FU_ALU;
        out.is_branch = 1'b1;
        out.uses_rs1  = 1'b1;
        out.uses_rs2  = 1'b1;
        // writes_rd stays 0 (from the defaults): bits 11..7 are part of the offset
        out.imm       = imm_b;
        // funct3 already holds the comparison; the ALU reads it.
        if (out.funct3 == 3'd2 || out.funct3 == 3'd3) out.illegal = 1'b1;  // no such branch
      end

      // ---- 5. Loads and stores ----------------------------------------------
      7'h03: begin                               // LB LH LW LBU LHU; funct3 = size and sign
        out.fu         = FU_LSU;
        out.is_load    = 1'b1;
        out.uses_rs1   = 1'b1;
        out.writes_rd  = (out.rd != 0);
        out.op2_is_imm = 1'b1;
        out.imm        = imm_i;
        if (out.funct3 == 3'd3 || out.funct3 == 3'd6 || out.funct3 == 3'd7) out.illegal = 1'b1;
      end

      7'h23: begin                               // SB SH SW; funct3 = size
        out.fu         = FU_LSU;
        out.is_store   = 1'b1;
        out.uses_rs1   = 1'b1;                   // base address
        out.uses_rs2   = 1'b1;                   // data to store
        out.op2_is_imm = 1'b1;
        out.imm        = imm_s;
        if (out.funct3 > 3'd2) out.illegal = 1'b1;
      end

      // ---- Memory ordering ----------------------------------------------------
      7'h0F: begin                               // FENCE: a no-op on one core without caches.
        out.fu = FU_ALU;                         // Flows through as an ALU op that writes nothing.
        if (out.funct3 != 3'd0) out.illegal = 1'b1;   // FENCE.I (Zifencei) is not supported
      end

      // ---- 7. System ------------------------------------------------------------
      7'h73: begin                               // ECALL (0x00000073) / EBREAK (0x00100073)
        out.fu = FU_ALU;
        if (insn == 32'h0000_0073 || insn == 32'h0010_0073) out.is_halt = 1'b1;
        else                                                out.illegal = 1'b1;
      end

      default: out.illegal = 1'b1;
    endcase

    // An illegal instruction must not allocate a register or touch memory.
    if (out.illegal) begin
      out.writes_rd = 1'b0;
      out.is_load   = 1'b0;
      out.is_store  = 1'b0;
    end
  end

endmodule
