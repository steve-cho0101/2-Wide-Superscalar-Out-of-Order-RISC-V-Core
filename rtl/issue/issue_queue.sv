// issue_queue.sv
// Unified issue queue. Holds renamed uops until both source operands are ready,
// then sends each to its unit, oldest first, at most one per unit per cycle.
//
// TODO
//   [ ] IQ_DEPTH entries of {valid, uop_t}; insert into any free entry
//   [ ] wakeup: set prs*_ready when the CDB broadcasts a matching register
//   [ ] select: for each unit, the oldest ready entry whose unit has fu_ready set
//       (age by ROB index relative to the ROB head, or an age matrix)
//   [ ] misprediction: drop entries whose br_mask has the mispredicted checkpoint;
//       correct prediction: clear that bit from every br_mask
//   [ ] in_ready = at least one free entry
//   [ ] stores: decide whether a store issues when its address is ready or waits
//       for its data too (affects the LSQ)

module issue_queue
  import core_pkg::*;
(
  input  logic               clk,
  input  logic               rst,

  // From dispatch
  input  logic               in_valid,
  output logic               in_ready,
  input  uop_t               in,

  // Wakeup and branch resolution
  input  cdb_t               cdb,
  input  br_resolve_t        br,

  // To units, indexed by fu_t
  input  logic [NUM_FUS-1:0] fu_ready,
  output logic [NUM_FUS-1:0] issue_valid,
  output uop_t               issue_uop [NUM_FUS]
);

  // TODO: replace these placeholders.
  assign in_ready    = 1'b0;
  assign issue_valid = '0;
  always_comb for (int i = 0; i < NUM_FUS; i++) issue_uop[i] = '0;

endmodule
