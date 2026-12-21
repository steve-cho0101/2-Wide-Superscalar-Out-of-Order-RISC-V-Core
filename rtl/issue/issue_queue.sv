// issue_queue.sv
// Unified issue queue. Holds renamed uops until both source operands are ready,
// then sends each to its unit, oldest first, at most one per unit per cycle.
// With WIDTH > 1 there are WIDTH ALUs and WIDTH CDBs: an ALU uop's ALU is
// fixed by core_pkg::unit_of, so each unit has its own select tree, and every
// entry watches every bus.
// Entries hold register numbers, not values: the register file is read after issue.
//
// TODO
//   [x] IQ_DEPTH entries of {valid, uop_t}; insert into any free entry
//   [x] wakeup: set prs*_ready when the CDB broadcasts a matching register
//   [x] select: for each unit, the oldest ready entry whose unit has fu_ready set
//       (age by ROB index relative to the ROB head, or an age matrix)
//       -> ROB index relative to the ROB head
//   [x] select as a tree (log2(IQ_DEPTH) rounds), not a chain over the entries:
//       the chain was most of the core's critical path (see the design log)
//   [x] misprediction: drop entries younger than the branch (by ROB index);
//       a correct prediction needs nothing
//   [x] in_ready = at least one free entry
//   [x] stores: decide whether a store issues when its address is ready or waits
//       for its data too (affects the LSQ)
//       -> waits for both for now; issuing on the address alone is a step-5 option

module issue_queue
  import core_pkg::*;
#(
  parameter int WIDTH     = 1,                 // ALUs and CDBs
  parameter int NUM_UNITS = NUM_FUS + WIDTH - 1
)(
  input  logic               clk,
  input  logic               rst,

  // From dispatch, up to WIDTH per cycle: in_valid is a prefix;
  // in_ready[k]: room for k + 1 uops
  input  logic [WIDTH-1:0]   in_valid,
  output logic [WIDTH-1:0]   in_ready,
  input  uop_t [WIDTH-1:0]   in,

  // Wakeup and branch resolution
  input  cdb_t [WIDTH-1:0]   cdb,
  input  br_resolve_t        br,           // a misprediction drops younger entries
  input  rob_idx_t           rob_head,     // oldest uop in flight: ages are measured from here
  input  logic               flush,        // drop everything

  // To units (see core_pkg::unit_of). A uop leaves when issue_valid and
  // fu_ready are both 1.
  input  logic [NUM_UNITS-1:0] fu_ready,
  output logic [NUM_UNITS-1:0] issue_valid,
  output uop_t                 issue_uop [NUM_UNITS]
);

  localparam int IQ_W = $clog2(IQ_DEPTH);      // 4 bits for 16 entries

  initial if ((1 << IQ_W) != IQ_DEPTH) $fatal(1, "issue_queue: IQ_DEPTH must be a power of two (the select tree)");

  // Not a FIFO: uops leave in any order, so a new one goes into any free entry.
  logic            valid [IQ_DEPTH];
  uop_t            ent   [IQ_DEPTH];           // the uop, including prs*_ready

  logic [IQ_W-1:0] free_idx [WIDTH];          // the lowest free entries, in order
  logic [WIDTH-1:0] cdb_writes;                // bus b delivers a register value this cycle
  logic            rdy1 [IQ_DEPTH];            // source ready now (stored, or on the CDB)
  logic            rdy2 [IQ_DEPTH];
  rob_idx_t        age  [IQ_DEPTH];            // distance from the ROB head: smaller is older
  logic [IQ_W-1:0] pick [NUM_UNITS];           // entry selected for each unit
  logic            wake1 [IQ_DEPTH];           // a source arrives on a bus this cycle
  logic            wake2 [IQ_DEPTH];

  // Branch and store packets write no register; they must not wake anything.
  always_comb
    for (int b = 0; b < WIDTH; b++) cdb_writes[b] = cdb[b].valid && cdb[b].writes_rd;

  // ---- Insert -----------------------------------------------------------------------
  // Slot k goes into the (k+1)-th lowest free entry
  always_comb begin
    int n;
    n = 0;
    for (int k = 0; k < WIDTH; k++) free_idx[k] = '0;
    for (int i = 0; i < IQ_DEPTH; i++)
      if (!valid[i]) begin
        for (int k = 0; k < WIDTH; k++)
          if (n == k) free_idx[k] = IQ_W'(i);
        n++;
      end
    for (int k = 0; k < WIDTH; k++) in_ready[k] = n > k;
  end

  // ---- Wakeup -----------------------------------------------------------------------
  // Selecting on "ready now" lets a uop issue in the same cycle its last operand
  // is broadcast; the register file bypasses the CDB value to it.
  always_comb begin
    for (int i = 0; i < IQ_DEPTH; i++) begin
      wake1[i] = 1'b0;
      wake2[i] = 1'b0;
      for (int b = 0; b < WIDTH; b++) begin
        if (cdb_writes[b] && cdb[b].prd == ent[i].prs1) wake1[i] = 1'b1;
        if (cdb_writes[b] && cdb[b].prd == ent[i].prs2) wake2[i] = 1'b1;
      end
      rdy1[i] = ent[i].prs1_ready || wake1[i];
      rdy2[i] = ent[i].prs2_ready || wake2[i];
    end
  end

  // ---- Select: oldest ready entry for each unit ---------------------------------------
  // Age is the ROB index minus the ROB head, in ROB_W bits, so it wraps like the ROB:
  // with the head at 28, ROB index 1 has age 5 and is younger than index 30 (age 2).
  //
  // A tournament: entries 0 and 1, 2 and 3, ... meet in pairs, and the older of
  // the ready ones goes on; then the winners meet in pairs, and so on, for
  // log2(IQ_DEPTH) rounds. Every match in a round happens side by side, so the
  // depth is 4 compare-and-mux steps for 16 entries, where walking the entries
  // one after another took 16. Ages in flight are all different (different ROB
  // indices), so the winner is the same as the chain's.
  logic            t_v   [IQ_W+1][IQ_DEPTH];     // round r, match n: a ready entry won
  rob_idx_t        t_age [IQ_W+1][IQ_DEPTH];     // ... its age
  logic [IQ_W-1:0] t_idx [IQ_W+1][IQ_DEPTH];     // ... and which entry it is

  always_comb begin
    for (int i = 0; i < IQ_DEPTH; i++) age[i] = ent[i].rob_idx - rob_head;

    for (int f = 0; f < NUM_UNITS; f++) begin
      // Round 0: every entry stands alone
      for (int i = 0; i < IQ_DEPTH; i++) begin
        t_v  [0][i] = valid[i] && rdy1[i] && rdy2[i] && unit_of(ent[i], WIDTH) == f;
        t_age[0][i] = age[i];
        t_idx[0][i] = IQ_W'(i);
      end
      // Rounds 1..IQ_W: match n of round r is between matches 2n and 2n+1 of round r-1
      for (int r = 1; r <= IQ_W; r++)
        for (int n = 0; n < IQ_DEPTH; n++)
          if (n < (IQ_DEPTH >> r)) begin
            logic right;                          // the odd side wins
            right = t_v[r-1][2*n+1] &&
                    (!t_v[r-1][2*n] || t_age[r-1][2*n+1] < t_age[r-1][2*n]);
            t_v  [r][n] = t_v[r-1][2*n] || t_v[r-1][2*n+1];
            t_age[r][n] = right ? t_age[r-1][2*n+1] : t_age[r-1][2*n];
            t_idx[r][n] = right ? t_idx[r-1][2*n+1] : t_idx[r-1][2*n];
          end else begin                          // no match here: unused
            t_v  [r][n] = 1'b0;
            t_age[r][n] = '0;
            t_idx[r][n] = '0;
          end
      issue_valid[f] = t_v  [IQ_W][0];
      pick[f]        = t_idx[IQ_W][0];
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
        if (wake1[i]) ent[i].prs1_ready <= 1'b1;
        if (wake2[i]) ent[i].prs2_ready <= 1'b1;
      end

      // Issue: an entry leaves only when its unit takes it
      for (int f = 0; f < NUM_UNITS; f++)
        if (issue_valid[f] && fu_ready[f]) valid[pick[f]] <= 1'b0;

      // Misprediction: drop everything younger than the branch. (One issuing to
      // a unit this cycle is dropped by the unit.)
      for (int i = 0; i < IQ_DEPTH; i++)
        if (br_kills(br, rob_head, ent[i].rob_idx)) valid[i] <= 1'b0;

      // Insert: free_idx was free before this cycle, so it never collides with an
      // issuing entry, and the new uop's ready bits already include this cycle's
      // broadcast (rename bypasses it).
      for (int k = 0; k < WIDTH; k++)
        if (in_valid[k] && in_ready[k]) begin
          ent[free_idx[k]]   <= in[k];
          valid[free_idx[k]] <= 1'b1;
        end
    end
  end

endmodule
