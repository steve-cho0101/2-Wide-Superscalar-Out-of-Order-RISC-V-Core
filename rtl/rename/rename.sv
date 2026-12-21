// rename.sv
// Maps architectural registers to physical registers, allocates a new
// physical destination, and takes a checkpoint at every branch and jump so a
// misprediction can be undone in one cycle.
//
// Contains: the register alias table (RAT), a busy table (which physical
// registers do not have their value yet), the free list, and NUM_CKPTS
// checkpoints of the RAT.
//
// Checkpoints: every branch, jal and jalr takes one as it is renamed. It holds
// the RAT as it is after that instruction (a jump's own rd mapping is kept),
// and the free-list head (kept in the free list). It also remembers the
// branch's ROB index, so checkpoints can be ordered by age.
//   - correct prediction: the branch's checkpoint is freed
//   - misprediction: the RAT is copied back from it; it and every checkpoint of
//     a younger branch are freed (those branches were on the wrong path)
//   - flush: the RAT comes from the retirement RAT; every checkpoint is freed
// A branch with no free checkpoint waits in rename.
//
// The busy table is not restored: registers handed out on the wrong path go
// back to the free list and are set busy again when handed out next time.
//
// TODO
//   [x] RAT: NUM_AREGS entries of preg_t; x0 always maps to physical register 0
//   [x] read prs1/prs2 and prd_old; allocate prd from the free list when writes_rd
//   [x] busy table: set on allocate, clear when the CDB broadcasts that register
//       (and bypass a broadcast in the same cycle into prs*_ready)
//   [x] checkpoints: on a branch or jump, copy the RAT (and free-list head) into a
//       free checkpoint; stall if none are free
//   [x] on a correct prediction: release the checkpoint
//   [x] on a misprediction: restore the RAT and free-list head from the checkpoint
//   [x] return prd_old to the free list at commit
//   [x] retirement RAT (the committed mapping); a flush copies it into the RAT,
//       clears the busy table and moves the free-list head back
//   [ ] walk-back recovery as an option, to measure what checkpoints buy

module rename
  import core_pkg::*;
#(
  parameter int WIDTH = 1                    // commits per cycle
)(
  input  logic        clk,
  input  logic        rst,

  input  logic        in_valid,
  output logic        in_ready,
  input  decoded_t    in,

  output logic        out_valid,
  input  logic        out_ready,
  output uop_t        out,       // rob_idx, lq_idx, sq_idx are filled in at dispatch

  // Wakeup, from every bus
  input  cdb_t [WIDTH-1:0] cdb,

  // Branch resolution (checkpoint release / restore)
  input  br_resolve_t br,
  input  rob_idx_t    rob_tail,  // ROB index the uop being renamed will get
  input  rob_idx_t    rob_head,  // oldest uop in flight, for age comparisons

  // Commit, per commit slot (oldest first): free the previous mapping, record
  // the committed one
  input  logic  [WIDTH-1:0] commit_free_valid,  // a committing instruction that writes rd
  input  preg_t [WIDTH-1:0] commit_free_preg,   // its prd_old
  input  areg_t [WIDTH-1:0] commit_rd,
  input  preg_t [WIDTH-1:0] commit_prd,

  // Drop everything not committed (a load-ordering violation at the ROB head)
  input  logic        flush,

  // Why the instruction offered is held (for the performance counters)
  output logic        stall_preg,  // it writes rd and no register is free
  output logic        stall_ckpt   // a branch or jump, and no checkpoint is free
);

  preg_t rat  [NUM_AREGS];        // x0..x31 -> physical register holding its newest value
  preg_t rrat [NUM_AREGS];        // x0..x31 -> physical register holding its committed value
  logic  busy [NUM_PREGS];        // allocated, result not on the CDB yet

  // Checkpoints
  preg_t    ckpt_rat [NUM_CKPTS][NUM_AREGS];  // the RAT just after the branch
  logic     ckpt_valid [NUM_CKPTS];           // taken, branch not resolved yet
  rob_idx_t ckpt_rob   [NUM_CKPTS];           // the branch's ROB index
  logic     is_ctrl;                          // the uop being renamed takes a checkpoint
  logic     ckpt_free;                        // a checkpoint is free
  ckpt_id_t ckpt_new;                         // the lowest free one
  logic     do_ckpt;
  logic     recover;                          // a branch mispredicted this cycle

  preg_t fl_alloc_preg;           // next free register (shown before it is taken)
  logic  fl_can_alloc;
  logic  can_go;                  // a register is free, or none is needed
  logic  fire;                    // the instruction leaves rename this cycle
  logic  do_alloc;
  logic [WIDTH-1:0] cdb_writes;   // bus b delivers a register value this cycle

  // ---- Handshake --------------------------------------------------------------
  // Rename is combinational: the instruction passes straight through to
  // dispatch. State (free list, RAT, busy bits) changes only on fire, so a
  // stalled instruction is not renamed twice.
  // Stall if no free register, or a branch finds no free checkpoint
  assign can_go     = (!in.writes_rd || fl_can_alloc) && (!is_ctrl || ckpt_free);
  assign out_valid  = in_valid && can_go;
  assign in_ready   = out_ready && can_go;
  assign fire       = in_valid && in_ready;
  assign do_alloc   = fire && in.writes_rd;
  always_comb
    for (int b = 0; b < WIDTH; b++) cdb_writes[b] = cdb[b].valid && cdb[b].writes_rd;

  // Is register p arriving on a bus this cycle?
  function automatic logic on_cdb(preg_t p);
    on_cdb = 1'b0;
    for (int b = 0; b < WIDTH; b++)
      if (cdb_writes[b] && cdb[b].prd == p) on_cdb = 1'b1;
  endfunction
  assign is_ctrl    = in.is_branch || in.is_jal || in.is_jalr;
  assign do_ckpt    = fire && is_ctrl;
  assign recover    = br.valid && br.mispredict;
  assign stall_preg = in_valid && in.writes_rd && !fl_can_alloc;
  assign stall_ckpt = in_valid && is_ctrl && !ckpt_free;

  always_comb begin
    ckpt_free = 1'b0;
    ckpt_new  = '0;
    for (int i = NUM_CKPTS - 1; i >= 0; i--)    // backwards, so the lowest free one wins
      if (!ckpt_valid[i]) begin
        ckpt_free = 1'b1;
        ckpt_new  = ckpt_id_t'(i);
      end
  end

  free_list #(.WIDTH(WIDTH)) u_free_list (
    .clk             (clk),
    .rst             (rst),
    .alloc           (do_alloc),
    .alloc_preg      (fl_alloc_preg),
    .can_alloc       (fl_can_alloc),
    .free_valid      (commit_free_valid),
    .free_preg       (commit_free_preg),
    .commit_pop      (commit_free_valid),
    .flush           (flush),
    .ckpt_save       (do_ckpt),
    .ckpt_save_id    (ckpt_new),
    .ckpt_restore    (recover),
    .ckpt_restore_id (br.ckpt_id)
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
    out.ckpt_id = ckpt_new;                           // meaningful for branches and jumps

    // Ready if unused, already computed, or arriving on the CDB this cycle.
    // Without that last case the uop would wait for a wakeup that has already
    // happened, and hang.
    out.prs1_ready = !in.uses_rs1 || !busy[out.prs1] || on_cdb(out.prs1);
    out.prs2_ready = !in.uses_rs2 || !busy[out.prs2] || on_cdb(out.prs2);
  end

  // ---- RAT and busy table -------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < NUM_AREGS; i++) rat[i]  <= preg_t'(i);   // x_i -> p_i; p32..p63 start free
      for (int i = 0; i < NUM_AREGS; i++) rrat[i] <= preg_t'(i);
      for (int i = 0; i < NUM_PREGS; i++) busy[i] <= 1'b0;         // reset values all exist (zero)
      for (int c = 0; c < NUM_CKPTS; c++) ckpt_valid[c] <= 1'b0;
    end else begin
      // In slot order, so the youngest of a group writing the same rd wins
      for (int k = 0; k < WIDTH; k++)
        if (commit_free_valid[k]) rrat[commit_rd[k]] <= commit_prd[k];

      if (flush) begin
        // Back to the committed state. (Nothing commits in a flush cycle.)
        // Clearing busy is not strictly needed: the only busy registers belong
        // to flushed instructions, go back to the free list, and are set busy
        // again when handed out. It keeps the table simple to reason about.
        for (int i = 0; i < NUM_AREGS; i++) rat[i]  <= rrat[i];
        for (int i = 0; i < NUM_PREGS; i++) busy[i] <= 1'b0;
        for (int c = 0; c < NUM_CKPTS; c++) ckpt_valid[c] <= 1'b0;
      end else begin
        for (int b = 0; b < WIDTH; b++)
          if (cdb_writes[b]) busy[cdb[b].prd] <= 1'b0;             // result arrived

        if (recover) begin
          // Back to the mapping just after the branch. Nothing is renamed in
          // this cycle: dispatch holds it back (it is on the wrong path).
          for (int i = 0; i < NUM_AREGS; i++) rat[i] <= ckpt_rat[br.ckpt_id][i];
          for (int c = 0; c < NUM_CKPTS; c++)
            if (c == int'(br.ckpt_id) || younger(ckpt_rob[c], br.rob_idx, rob_head))
              ckpt_valid[c] <= 1'b0;
        end else begin
          if (br.valid) ckpt_valid[br.ckpt_id] <= 1'b0;            // predicted right: release

          if (do_alloc) begin
            rat[in.rd]          <= fl_alloc_preg;                  // later instructions see the new register
            busy[fl_alloc_preg] <= 1'b1;                           // not computed yet
          end

          // Checkpoint: the RAT including this instruction's own mapping (a jump's rd)
          if (do_ckpt) begin
            for (int i = 0; i < NUM_AREGS; i++)
              ckpt_rat[ckpt_new][i] <= (do_alloc && in.rd == areg_t'(i)) ? fl_alloc_preg : rat[i];
            ckpt_valid[ckpt_new] <= 1'b1;
            ckpt_rob[ckpt_new]   <= rob_tail;
          end
        end
      end
    end
  end

endmodule
