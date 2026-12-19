// rename.sv
// Maps architectural registers to physical registers, allocates a new
// physical destination, and takes a checkpoint at every branch so a
// misprediction can be undone in one cycle.
//
// Contains: the register alias table (RAT), a busy table (which physical
// registers do not have their value yet), the free list, and NUM_CKPTS
// checkpoints of the RAT.
//
// TODO
//   [x] RAT: NUM_AREGS entries of preg_t; x0 always maps to physical register 0
//   [x] read prs1/prs2 and prd_old; allocate prd from the free list when writes_rd
//   [x] busy table: set on allocate, clear when the CDB broadcasts that register
//       (and bypass a broadcast in the same cycle into prs*_ready)
//   [ ] checkpoints: on a branch/jalr, copy the RAT (and free-list head) into a free
//       checkpoint; stall if none are free                                  (step 6)
//   [ ] br_mask: every uop carries the set of unresolved checkpoints it depends on (step 6)
//   [ ] on a correct prediction: release the checkpoint                     (step 6)
//   [ ] on a misprediction: restore the RAT and free-list head from the checkpoint (step 6)
//   [x] return prd_old to the free list at commit
//   [x] retirement RAT (the committed mapping); a flush copies it into the RAT,
//       clears the busy table and moves the free-list head back
//
// Until step 6, fetch stops after every branch, so nothing is ever on the wrong
// path: br is unused, every uop has br_mask = 0, and no checkpoints are taken.

module rename
  import core_pkg::*;
(
  input  logic        clk,
  input  logic        rst,

  input  logic        in_valid,
  output logic        in_ready,
  input  decoded_t    in,

  output logic        out_valid,
  input  logic        out_ready,
  output uop_t        out,       // rob_idx, lq_idx, sq_idx are filled in at dispatch

  // Wakeup
  input  cdb_t        cdb,

  // Branch resolution (checkpoint release / restore)
  input  br_resolve_t br,

  // Commit: free the previous mapping, record the committed one
  input  logic        commit_free_valid,  // a committing instruction that writes rd
  input  preg_t       commit_free_preg,   // its prd_old
  input  areg_t       commit_rd,
  input  preg_t       commit_prd,

  // Drop everything not committed (a load-ordering violation at the ROB head)
  input  logic        flush
);

  preg_t rat  [NUM_AREGS];        // x0..x31 -> physical register holding its newest value
  preg_t rrat [NUM_AREGS];        // x0..x31 -> physical register holding its committed value
  logic  busy [NUM_PREGS];        // allocated, result not on the CDB yet

  preg_t fl_alloc_preg;           // next free register (shown before it is taken)
  logic  fl_can_alloc;
  logic  can_go;                  // a register is free, or none is needed
  logic  fire;                    // the instruction leaves rename this cycle
  logic  do_alloc;
  logic  cdb_writes;              // the CDB delivers a register value this cycle

  // ---- Handshake --------------------------------------------------------------
  // Rename is combinational: the instruction passes straight through to
  // dispatch. State (free list, RAT, busy bits) changes only on fire, so a
  // stalled instruction is not renamed twice.
  assign can_go     = !in.writes_rd || fl_can_alloc;   // stall if no free register
  assign out_valid  = in_valid && can_go;
  assign in_ready   = out_ready && can_go;
  assign fire       = in_valid && in_ready;
  assign do_alloc   = fire && in.writes_rd;
  assign cdb_writes = cdb.valid && cdb.writes_rd;

  free_list u_free_list (
    .clk             (clk),
    .rst             (rst),
    .alloc           (do_alloc),
    .alloc_preg      (fl_alloc_preg),
    .can_alloc       (fl_can_alloc),
    .free_valid      (commit_free_valid),
    .free_preg       (commit_free_preg),
    .commit_pop      (commit_free_valid),
    .flush           (flush),
    .ckpt_save       (1'b0),           // step 6
    .ckpt_save_id    ('0),
    .ckpt_restore    (1'b0),           // step 6
    .ckpt_restore_id ('0)
  );

  // ---- Lookup -------------------------------------------------------------------
  // Sources read the RAT as it is now; the RAT changes only at the clock edge,
  // so `add x3, x3, x3` reads x3's old register, as it must.
  always_comb begin
    out         = '0;             // rob_idx, lq_idx, sq_idx are filled in at dispatch
    out.d       = in;
    out.prs1    = rat[in.rs1];
    out.prs2    = rat[in.rs2];
    out.prd_old = rat[in.rd];                         // freed when this commits
    out.prd     = in.writes_rd ? fl_alloc_preg : '0;

    // Ready if unused, already computed, or arriving on the CDB this cycle.
    // Without that last case the uop would wait for a wakeup that has already
    // happened, and hang.
    out.prs1_ready = !in.uses_rs1 || !busy[out.prs1] || (cdb_writes && cdb.prd == out.prs1);
    out.prs2_ready = !in.uses_rs2 || !busy[out.prs2] || (cdb_writes && cdb.prd == out.prs2);
  end

  // ---- RAT and busy table -------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < NUM_AREGS; i++) rat[i]  <= preg_t'(i);   // x_i -> p_i; p32..p63 start free
      for (int i = 0; i < NUM_AREGS; i++) rrat[i] <= preg_t'(i);
      for (int i = 0; i < NUM_PREGS; i++) busy[i] <= 1'b0;         // reset values all exist (zero)
    end else begin
      if (commit_free_valid) rrat[commit_rd] <= commit_prd;

      if (flush) begin
        // Back to the committed state. (Nothing commits in a flush cycle.)
        // Clearing busy is not strictly needed: the only busy registers belong
        // to flushed instructions, go back to the free list, and are set busy
        // again when handed out. It keeps the table simple to reason about.
        for (int i = 0; i < NUM_AREGS; i++) rat[i]  <= rrat[i];
        for (int i = 0; i < NUM_PREGS; i++) busy[i] <= 1'b0;
      end else begin
        if (cdb_writes) busy[cdb.prd] <= 1'b0;                     // result arrived
        if (do_alloc) begin
          rat[in.rd]          <= fl_alloc_preg;                    // later instructions see the new register
          busy[fl_alloc_preg] <= 1'b1;                             // not computed yet
        end
      end
    end
  end

endmodule
