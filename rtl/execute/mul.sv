// mul.sv
// Pipelined multiplier: mul, mulh, mulhsu, mulhu (funct3 selects).
// Three stages, so a result asks for the CDB three cycles after the multiplier
// takes it, and a new multiply can start every cycle.
//
//   stage 1: register the operands, extended to 33 bits (sign or zero, per variant)
//   stage 2: 33 x 33 -> 66-bit signed product
//   stage 3: pick the low or high 32 bits; this is the output register
//
// Extending each operand by one bit makes every variant one signed multiply:
// an unsigned operand gets a 0 on top, so it stays positive.
//
//   funct3  op       rs1       rs2       result
//   000     mul      either    either    product[31:0]  (the same for any signedness)
//   001     mulh     signed    signed    product[63:32]
//   010     mulhsu   signed    unsigned  product[63:32]
//   011     mulhu    unsigned  unsigned  product[63:32]
//
// The whole pipeline stops while the last stage holds a result the CDB has
// not taken (out_ready low), so nothing is overwritten.
//
// TODO
//   [x] choose the pipeline depth (start with 3) and note why in docs/design-log.md
//   [x] signed / unsigned handling for the three mulh variants
//   [x] carry prd, rob_idx and br_mask down the pipeline with the operands
//       -> prd, writes_rd, rob_idx (rob_idx also decides what a misprediction kills)
//   [x] stall the whole pipeline when the last stage is valid and out_ready is low
//   [x] kill stages younger than a mispredicted branch
//   [x] flush: drop everything in flight

module mul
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

  input  br_resolve_t br,        // a misprediction kills younger stages
  input  rob_idx_t    rob_head,  // oldest uop in flight, for age comparisons
  input  logic        flush      // drop everything in flight (load-ordering violation)
);

  // What travels with the operands to the CDB
  typedef struct packed {
    logic     valid;
    logic     hi;                // mulh*: the upper 32 bits
    logic     writes_rd;
    preg_t    prd;
    rob_idx_t rob_idx;
  } tag_t;

  tag_t               t1, t2, t3;
  logic signed [32:0] a1, b1;    // stage 1: extended operands
  logic signed [65:0] p2;        // stage 2: full product
  word_t              r3;        // stage 3: result

  // Everything moves forward together, unless the result at the end is stuck
  logic advance;
  assign advance  = !t3.valid || out_ready;
  assign in_ready = advance;

  logic a_signed, b_signed;
  assign a_signed = (uop.d.funct3[1:0] == 2'b01) || (uop.d.funct3[1:0] == 2'b10);  // mulh, mulhsu
  assign b_signed = (uop.d.funct3[1:0] == 2'b01);                                 // mulh

  always_ff @(posedge clk) begin
    if (rst || flush) begin
      t1.valid <= 1'b0;
      t2.valid <= 1'b0;
      t3.valid <= 1'b0;
    end else if (advance) begin
      // Stage 1: operands
      t1 <= '{valid:     in_valid && !br_kills(br, rob_head, uop.rob_idx),
              hi:        uop.d.funct3[1:0] != 2'b00,
              writes_rd: uop.d.writes_rd,
              prd:       uop.prd,
              rob_idx:   uop.rob_idx};
      a1 <= {a_signed && rs1_val[31], rs1_val};
      b1 <= {b_signed && rs2_val[31], rs2_val};

      // Stage 2: multiply
      t2       <= t1;
      t2.valid <= t1.valid && !br_kills(br, rob_head, t1.rob_idx);
      p2       <= 66'(a1) * 66'(b1);

      // Stage 3: select
      t3       <= t2;
      t3.valid <= t2.valid && !br_kills(br, rob_head, t2.rob_idx);
      r3       <= t2.hi ? p2[63:32] : p2[31:0];
    end else begin
      // Stalled: nothing moves, but wrong-path work still goes
      if (br_kills(br, rob_head, t1.rob_idx)) t1.valid <= 1'b0;
      if (br_kills(br, rob_head, t2.rob_idx)) t2.valid <= 1'b0;
      if (br_kills(br, rob_head, t3.rob_idx)) t3.valid <= 1'b0;
    end
  end

  assign out_valid = t3.valid;
  always_comb begin
    out           = '0;
    out.valid     = t3.valid;
    out.writes_rd = t3.writes_rd;
    out.prd       = t3.prd;
    out.rob_idx   = t3.rob_idx;
    out.value     = r3;
  end

endmodule
