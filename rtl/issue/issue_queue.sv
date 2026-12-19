// issue_queue.sv
// Unified issue queue. Holds renamed uops until both source operands are ready,
// then sends each to its unit, oldest first, at most one per unit per cycle.
// Entries hold register numbers, not values: the register file is read after issue.
//
// TODO
//   [x] IQ_DEPTH entries of {valid, uop_t}; insert into any free entry
//   [x] wakeup: set prs*_ready when the CDB broadcasts a matching register
//   [x] select: for each unit, the oldest ready entry whose unit has fu_ready set
//       (age by ROB index relative to the ROB head, or an age matrix)
//       -> ROB index relative to the ROB head
//   [x] misprediction: drop entries younger than the branch (by ROB index);
//       a correct prediction needs nothing
//   [x] in_ready = at least one free entry
//   [x] stores: decide whether a store issues when its address is ready or waits
//       for its data too (affects the LSQ)
//       -> waits for both for now; issuing on the address alone is a step-5 option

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
  input  br_resolve_t        br,           // a misprediction drops younger entries
  input  rob_idx_t           rob_head,     // oldest uop in flight: ages are measured from here
  input  logic               flush,        // drop everything

  // To units, indexed by fu_t. A uop leaves when issue_valid and fu_ready are both 1.
  input  logic [NUM_FUS-1:0] fu_ready,
  output logic [NUM_FUS-1:0] issue_valid,
  output uop_t               issue_uop [NUM_FUS]
);

  localparam int IQ_W = $clog2(IQ_DEPTH);      // 4 bits for 16 entries

  // Not a FIFO: uops leave in any order, so a new one goes into any free entry.
  logic            valid [IQ_DEPTH];
  uop_t            ent   [IQ_DEPTH];           // the uop, including prs*_ready

  logic            has_free;
  logic [IQ_W-1:0] free_idx;                   // lowest free entry
  logic            cdb_writes;                 // the CDB delivers a register value this cycle
  logic            rdy1 [IQ_DEPTH];            // source ready now (stored, or on the CDB)
  logic            rdy2 [IQ_DEPTH];
  rob_idx_t        age  [IQ_DEPTH];            // distance from the ROB head: smaller is older
  logic [IQ_W-1:0] pick [NUM_FUS];             // entry selected for each unit

  // Branch and store packets write no register; they must not wake anything.
  assign cdb_writes = cdb.valid && cdb.writes_rd;

  // ---- Insert -----------------------------------------------------------------------
  always_comb begin
    has_free = 1'b0;
    free_idx = '0;
    for (int i = IQ_DEPTH - 1; i >= 0; i--)     // backwards, so the lowest free entry wins
      if (!valid[i]) begin
        has_free = 1'b1;
        free_idx = IQ_W'(i);
      end
  end

  assign in_ready = has_free;

  // ---- Wakeup -----------------------------------------------------------------------
  // Selecting on "ready now" lets a uop issue in the same cycle its last operand
  // is broadcast; the register file bypasses the CDB value to it.
  always_comb begin
    for (int i = 0; i < IQ_DEPTH; i++) begin
      rdy1[i] = ent[i].prs1_ready || (cdb_writes && cdb.prd == ent[i].prs1);
      rdy2[i] = ent[i].prs2_ready || (cdb_writes && cdb.prd == ent[i].prs2);
    end
  end

  // ---- Select: oldest ready entry for each unit ---------------------------------------
  // Age is the ROB index minus the ROB head, in ROB_W bits, so it wraps like the ROB:
  // with the head at 28, ROB index 1 has age 5 and is younger than index 30 (age 2).
  always_comb begin
    for (int i = 0; i < IQ_DEPTH; i++) age[i] = ent[i].rob_idx - rob_head;

    for (int f = 0; f < NUM_FUS; f++) begin
      issue_valid[f] = 1'b0;
      pick[f]        = '0;
      for (int i = 0; i < IQ_DEPTH; i++)
        if (valid[i] && rdy1[i] && rdy2[i] && ent[i].d.fu == fu_t'(f)
            && (!issue_valid[f] || age[i] < age[pick[f]])) begin
          issue_valid[f] = 1'b1;
          pick[f]        = IQ_W'(i);
        end
      issue_uop[f]            = ent[pick[f]];
      issue_uop[f].prs1_ready = 1'b1;           // true by the time it issues
      issue_uop[f].prs2_ready = 1'b1;
    end
  end

  // ---- State ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst || flush) begin
      for (int i = 0; i < IQ_DEPTH; i++) valid[i] <= 1'b0;
    end else begin
      // Wakeup: remember broadcasts for later cycles
      for (int i = 0; i < IQ_DEPTH; i++) begin
        if (cdb_writes && cdb.prd == ent[i].prs1) ent[i].prs1_ready <= 1'b1;
        if (cdb_writes && cdb.prd == ent[i].prs2) ent[i].prs2_ready <= 1'b1;
      end

      // Issue: an entry leaves only when its unit takes it
      for (int f = 0; f < NUM_FUS; f++)
        if (issue_valid[f] && fu_ready[f]) valid[pick[f]] <= 1'b0;

      // Misprediction: drop everything younger than the branch. (One issuing to
      // a unit this cycle is dropped by the unit.)
      for (int i = 0; i < IQ_DEPTH; i++)
        if (br_kills(br, rob_head, ent[i].rob_idx)) valid[i] <= 1'b0;

      // Insert: free_idx was free before this cycle, so it never collides with an
      // issuing entry, and the new uop's ready bits already include this cycle's
      // broadcast (rename bypasses it).
      if (in_valid && in_ready) begin
        ent[free_idx]   <= in;
        valid[free_idx] <= 1'b1;
      end
    end
  end

endmodule
