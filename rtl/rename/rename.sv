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
// Up to WIDTH instructions per cycle (a rename group), oldest in slot 0. Slot
// k goes only if slot k-1 does, and:
//   - its sources and prd_old come from the RAT, or from the youngest older
//     slot in the group that writes that register (then not ready: that
//     result cannot be on a bus yet)
//   - the k-th writer of the group gets the k-th free register
//   - a branch or jump ends the group: nothing after it goes in that cycle, so
//     its checkpoint is the RAT after the whole group, never after a younger
//     instruction (and a group takes at most one checkpoint)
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
//   [x] WIDTH per cycle (superscalar step 14), with the group rules above
//   [ ] walk-back recovery as an option, to measure what checkpoints buy

module rename
  import core_pkg::*;
#(
  parameter int WIDTH = 1                    // instructions renamed and committed per cycle
)(
  input  logic        clk,
  input  logic        rst,

  // From decode, slot 0 oldest. in_valid is a prefix. in_ready[k]: slot k is
  // taken this cycle if it is valid (then every older slot is taken too).
  input  logic     [WIDTH-1:0] in_valid,
  output logic     [WIDTH-1:0] in_ready,
  input  decoded_t [WIDTH-1:0] in,

  // To dispatch. out_valid is a prefix and does not depend on out_ready;
  // out_ready must be a prefix too (dispatch takes the oldest ones).
  output logic     [WIDTH-1:0] out_valid,
  input  logic     [WIDTH-1:0] out_ready,
  output uop_t     [WIDTH-1:0] out,      // rob_idx, lq_idx, sq_idx are filled in at dispatch

  // Wakeup, from every bus
  input  cdb_t [WIDTH-1:0] cdb,

  // Branch resolution (checkpoint release / restore)
  input  br_resolve_t br,
  input  rob_idx_t    rob_tail,  // ROB index slot 0 will get (slot k gets rob_tail + k)
  input  rob_idx_t    rob_head,  // oldest uop in flight, for age comparisons

  // Commit, per commit slot (oldest first): free the previous mapping, record
  // the committed one
  input  logic  [WIDTH-1:0] commit_free_valid,  // a committing instruction that writes rd
  input  preg_t [WIDTH-1:0] commit_free_preg,   // its prd_old
  input  areg_t [WIDTH-1:0] commit_rd,
  input  preg_t [WIDTH-1:0] commit_prd,

  // Drop everything not committed (a load-ordering violation at the ROB head)
  input  logic        flush,

  // Why each slot is held (for the performance counters)
  output logic [WIDTH-1:0] stall_preg,  // it writes rd and no register is free for it
  output logic [WIDTH-1:0] stall_ckpt,  // a branch or jump, and no checkpoint is free
  output logic [WIDTH-1:0] stall_group  // a branch or jump is ahead of it in the group
);

  localparam int CNT_W = $clog2(WIDTH + 1);

  preg_t rat  [NUM_AREGS];        // x0..x31 -> physical register holding its newest value
  preg_t rrat [NUM_AREGS];        // x0..x31 -> physical register holding its committed value
  logic  busy [NUM_PREGS];        // allocated, result not on the CDB yet

  // Checkpoints
  preg_t    ckpt_rat [NUM_CKPTS][NUM_AREGS];  // the RAT just after the branch
  logic     ckpt_valid [NUM_CKPTS];           // taken, branch not resolved yet
  rob_idx_t ckpt_rob   [NUM_CKPTS];           // the branch's ROB index
  logic     ckpt_free;                        // a checkpoint is free
  ckpt_id_t ckpt_new;                         // the lowest free one
  logic     do_ckpt;                          // a branch or jump is renamed this cycle
  rob_idx_t ckpt_rob_new;                     // ... with this ROB index
  logic     recover;                          // a branch mispredicted this cycle

  preg_t [WIDTH-1:0] fl_alloc_preg;  // next free registers (shown before they are taken)
  logic  [WIDTH-1:0] fl_can_alloc;   // bit j: at least j + 1 are free
  logic  [WIDTH-1:0] is_ctrl;        // slot k takes a checkpoint
  logic  [WIDTH-1:0] can_go;         // slot k has what it needs (register, checkpoint, group)
  logic  [WIDTH-1:0] fire;           // slot k leaves rename this cycle
  logic  [CNT_W-1:0] n_alloc;        // registers taken this cycle
  preg_t             rat_next [NUM_AREGS];   // the RAT after this cycle's group
  logic  [WIDTH-1:0] cdb_writes;     // bus b delivers a register value this cycle

  always_comb
    for (int b = 0; b < WIDTH; b++) cdb_writes[b] = cdb[b].valid && cdb[b].writes_rd;

  // Is register p arriving on a bus this cycle?
  function automatic logic on_cdb(preg_t p);
    on_cdb = 1'b0;
    for (int b = 0; b < WIDTH; b++)
      if (cdb_writes[b] && cdb[b].prd == p) on_cdb = 1'b1;
  endfunction

  assign recover = br.valid && br.mispredict;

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
    .alloc_n         (n_alloc),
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

  // ---- Handshake and lookup -------------------------------------------------------
  // Rename is combinational: the group passes straight through to dispatch.
  // State (free list, RAT, busy bits) changes only on fire, so a stalled
  // instruction is not renamed twice.
  //
  // Sources read the RAT as it is now; the RAT changes only at the clock edge,
  // so `add x3, x3, x3` reads x3's old register, as it must. Within a group, a
  // source written by an older slot reads that slot's new register instead.
  //
  // Two blocks: out_valid must not depend on out_ready (dispatch computes
  // out_ready from out_valid), and one block for both would look like a loop.
  always_comb begin
    int  wb;                      // writers in older slots: this slot's free register
    logic ctrl_before, prev_valid;
    logic from1, from2;
    wb = 0;  ctrl_before = 1'b0;  prev_valid = 1'b1;
    for (int k = 0; k < WIDTH; k++) begin
      is_ctrl[k]     = in[k].is_branch || in[k].is_jal || in[k].is_jalr;
      can_go[k]      = (!in[k].writes_rd || fl_can_alloc[wb]) && (!is_ctrl[k] || ckpt_free) && !ctrl_before;
      stall_preg[k]  = in_valid[k] && in[k].writes_rd && !fl_can_alloc[wb];
      stall_ckpt[k]  = in_valid[k] && is_ctrl[k] && !ckpt_free;
      stall_group[k] = in_valid[k] && ctrl_before;
      out_valid[k]   = in_valid[k] && can_go[k] && prev_valid;
      prev_valid     = out_valid[k];

      out[k]         = '0;        // rob_idx, lq_idx, sq_idx are filled in at dispatch
      out[k].d       = in[k];
      out[k].prs1    = rat[in[k].rs1];
      out[k].prs2    = rat[in[k].rs2];
      out[k].prd_old = rat[in[k].rd];                  // freed when this commits
      from1 = 1'b0;  from2 = 1'b0;
      for (int j = 0; j < k; j++)                      // older slots, the youngest last
        if (in[j].writes_rd) begin
          if (in[j].rd == in[k].rs1) begin out[k].prs1 = out[j].prd; from1 = 1'b1; end
          if (in[j].rd == in[k].rs2) begin out[k].prs2 = out[j].prd; from2 = 1'b1; end
          if (in[j].rd == in[k].rd)  out[k].prd_old = out[j].prd;
        end
      out[k].prd     = in[k].writes_rd ? fl_alloc_preg[wb] : '0;
      out[k].ckpt_id = ckpt_new;                       // meaningful for branches and jumps

      // Ready if unused, already computed, or arriving on a bus this cycle.
      // Without that last case the uop would wait for a wakeup that has already
      // happened, and hang. From an older slot of the group: not computed yet.
      out[k].prs1_ready = !in[k].uses_rs1 || (!from1 && (!busy[out[k].prs1] || on_cdb(out[k].prs1)));
      out[k].prs2_ready = !in[k].uses_rs2 || (!from2 && (!busy[out[k].prs2] || on_cdb(out[k].prs2)));

      if (in[k].writes_rd) wb = wb + 1;
      if (is_ctrl[k])      ctrl_before = 1'b1;
    end
  end

  // What fires, and the state it changes
  always_comb begin
    logic prev_fire;
    prev_fire    = 1'b1;
    n_alloc      = '0;
    do_ckpt      = 1'b0;
    ckpt_rob_new = rob_tail;
    for (int k = 0; k < WIDTH; k++) begin
      in_ready[k] = out_ready[k] && can_go[k] && prev_fire;
      fire[k]     = in_valid[k] && in_ready[k];
      prev_fire   = fire[k];
      if (fire[k] && in[k].writes_rd) n_alloc = n_alloc + 1'b1;
      if (fire[k] && is_ctrl[k]) begin
        do_ckpt      = 1'b1;
        ckpt_rob_new = rob_tail + rob_idx_t'(k);
      end
    end

    // The RAT after the group: what a checkpoint taken this cycle holds (a
    // jump's own rd included; the branch is the group's last)
    for (int i = 0; i < NUM_AREGS; i++) rat_next[i] = rat[i];
    for (int k = 0; k < WIDTH; k++)
      if (fire[k] && in[k].writes_rd) rat_next[in[k].rd] = out[k].prd;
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

          // Later instructions see the new registers, not computed yet
          for (int i = 0; i < NUM_AREGS; i++) rat[i] <= rat_next[i];
          for (int k = 0; k < WIDTH; k++)
            if (fire[k] && in[k].writes_rd) busy[out[k].prd] <= 1'b1;

          // Checkpoint: the RAT including this group's mappings (a jump's rd too)
          if (do_ckpt) begin
            for (int i = 0; i < NUM_AREGS; i++) ckpt_rat[ckpt_new][i] <= rat_next[i];
            ckpt_valid[ckpt_new] <= 1'b1;
            ckpt_rob[ckpt_new]   <= ckpt_rob_new;
          end
        end
      end
    end
  end

endmodule
