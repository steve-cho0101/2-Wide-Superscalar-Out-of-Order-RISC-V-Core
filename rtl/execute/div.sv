// div.sv
// Iterative divider: div, divu, rem, remu. One operation at a time.
//
// Radix-2 restoring division on the magnitudes, one quotient bit per cycle:
//
//   rem = 0, quo = |dividend|
//   32 times:  shift {rem, quo} left by one
//              if rem >= |divisor|: rem -= |divisor|, set the new low bit of quo
//   then fix the signs: quotient negative if the operands' signs differ,
//   remainder takes the dividend's sign
//
// The result asks for the CDB 33 cycles after the divider takes the operation:
// 32 steps, the last of which writes the result register. Only one is in
// flight; in_ready is high when idle, or when the finished result is leaving
// this cycle.
//
// RISC-V corner cases fall out of the algorithm (no exceptions):
//   divide by zero:  every step subtracts 0, so quo = all ones (-1, or 2^32 - 1
//                    unsigned) and rem = dividend. The quotient's sign fix is
//                    skipped, so a negative dividend still gives -1.
//   -2^31 / -1:      |-2^31| = 2^31 fits as an unsigned magnitude; 2^31 / 1 =
//                    2^31, negated back to -2^31 (0x80000000), rem 0.
//
//   funct3  op     signed  result
//   100     div    yes     quotient
//   101     divu   no      quotient
//   110     rem    yes     remainder
//   111     remu   no      remainder
//
// TODO
//   [x] radix-2 restoring or non-restoring divider, about 32 cycles -> restoring, 32 steps
//   [x] RISC-V corner cases: divide by zero (q = -1, r = dividend) and
//       overflow (-2^31 / -1: q = -2^31, r = 0); no exceptions
//   [x] signed operations through absolute values and sign fix-up
//   [x] in_ready only when idle (or when the result leaves this cycle)
//   [x] abort if the operation is younger than a mispredicted branch
//   [x] flush: drop everything in flight
//   [ ] finish early for small dividends (skip leading zero bits)

module div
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

  input  br_resolve_t br,        // a misprediction aborts a younger operation
  input  rob_idx_t    rob_head,  // oldest uop in flight, for age comparisons
  input  logic        flush      // drop everything in flight (load-ordering violation)
);

  typedef enum logic [1:0] {IDLE, BUSY, DONE} state_t;

  state_t     state;
  logic [4:0] count;             // steps done, 0..31
  logic [32:0] rem;              // partial remainder (one extra bit for the compare)
  word_t      quo;               // dividend bits shift out, quotient bits shift in
  word_t      dsor;              // |divisor|
  logic       neg_q, neg_r;      // sign fix-up for the quotient / remainder
  logic       want_rem;          // rem / remu
  word_t      result;

  // What travels with the operation to the CDB
  logic       writes_rd;
  preg_t      prd;
  rob_idx_t   rob_idx;

  // ---- Accept -------------------------------------------------------------------------
  logic  accept, is_signed;
  word_t a_mag, b_mag;

  assign in_ready  = (state == IDLE) || (state == DONE && out_ready);
  assign accept    = in_valid && in_ready;
  assign is_signed = !uop.d.funct3[0];                         // div, rem
  assign a_mag     = (is_signed && rs1_val[31]) ? -rs1_val : rs1_val;
  assign b_mag     = (is_signed && rs2_val[31]) ? -rs2_val : rs2_val;

  // ---- One step ---------------------------------------------------------------------
  logic [32:0] shifted, diff;
  logic        fits;
  word_t       quo_next;
  logic [32:0] rem_next;

  assign shifted  = {rem[31:0], quo[31]};
  assign diff     = shifted - {1'b0, dsor};
  assign fits     = !diff[32];                                 // shifted >= dsor
  assign rem_next = fits ? diff : shifted;
  assign quo_next = {quo[30:0], fits};

  // ---- Sign fix-up (applied with the last step) ---------------------------------------
  word_t q_final, r_final;
  assign q_final = neg_q ? -quo_next : quo_next;
  assign r_final = neg_r ? -rem_next[31:0] : rem_next[31:0];

  always_ff @(posedge clk) begin
    if (rst || flush) begin
      state <= IDLE;
    end else begin
      case (state)
        IDLE, DONE: begin
          if (state == DONE && out_ready) state <= IDLE;   // the CDB took the result
          if (accept) begin
            state     <= BUSY;
            count     <= '0;
            rem       <= '0;
            quo       <= a_mag;
            dsor      <= b_mag;
            // Quotient: negative if the signs differ, except for a divide by
            // zero, which is -1 whatever the dividend. Remainder: the dividend's sign.
            neg_q     <= is_signed && (rs1_val[31] ^ rs2_val[31]) && (rs2_val != '0);
            neg_r     <= is_signed && rs1_val[31];
            want_rem  <= uop.d.funct3[1];
            writes_rd <= uop.d.writes_rd;
            prd       <= uop.prd;
            rob_idx   <= uop.rob_idx;
          end
        end

        BUSY: begin
          rem   <= rem_next;
          quo   <= quo_next;
          count <= count + 1'b1;
          if (count == 5'd31) begin
            result <= want_rem ? r_final : q_final;
            state  <= DONE;
          end
        end

        default: state <= IDLE;
      endcase

      // Misprediction: a wrong-path operation is dropped, whether it is
      // arriving now or already in progress. (If one arrives, the one before
      // it was leaving anyway, so either way the divider ends up idle.)
      if (accept ? br_kills(br, rob_head, uop.rob_idx)
                 : (state != IDLE && br_kills(br, rob_head, rob_idx)))
        state <= IDLE;
    end
  end

  assign out_valid = (state == DONE);
  always_comb begin
    out           = '0;
    out.valid     = out_valid;
    out.writes_rd = writes_rd;
    out.prd       = prd;
    out.rob_idx   = rob_idx;
    out.value     = result;
  end

endmodule
