// bpred.sv
// Branch predictor: a bimodal table of 2-bit counters (BHT) for direction and
// a branch target buffer (BTB) for targets. Instantiates the return address
// stack for calls and returns.
//
// TODO
//   [ ] BHT: BHT_ENTRIES 2-bit saturating counters indexed by PC bits
//   [ ] BTB: BTB_ENTRIES entries of {valid, tag, target, kind}; kind = branch/jal/call/return
//   [ ] lookup: taken = BTB hit && (unconditional || counter >= 2)
//   [ ] returns: take the target from the RAS instead of the BTB
//   [ ] update the BHT and BTB from br_resolve
//   [ ] decide how the RAS recovers after a misprediction (see ras.sv)

module bpred
  import core_pkg::*;
(
  input  logic        clk,
  input  logic        rst,

  // Lookup (combinational, same cycle as fetch)
  input  word_t       lookup_pc,
  output logic        pred_taken,
  output word_t       pred_target,

  // Training
  input  br_resolve_t update
);

  // TODO: replace these placeholders. Predicting not-taken is always correct
  // functionally, so the core can be brought up with this before the predictor exists.
  assign pred_taken  = 1'b0;
  assign pred_target = '0;

endmodule
