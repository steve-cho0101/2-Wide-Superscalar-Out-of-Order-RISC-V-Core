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
//   [ ] RAT: NUM_AREGS entries of preg_t; x0 always maps to physical register 0
//   [ ] read prs1/prs2 and prd_old; allocate prd from the free list when writes_rd
//   [ ] busy table: set on allocate, clear when the CDB broadcasts that register
//       (and bypass a broadcast in the same cycle into prs*_ready)
//   [ ] checkpoints: on a branch/jalr, copy the RAT (and free-list head) into a free
//       checkpoint; stall if none are free
//   [ ] br_mask: every uop carries the set of unresolved checkpoints it depends on
//   [ ] on a correct prediction: release the checkpoint
//   [ ] on a misprediction: restore the RAT and free-list head from the checkpoint
//   [ ] return prd_old to the free list at commit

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

  // Commit: free the previous mapping
  input  logic        commit_free_valid,
  input  preg_t       commit_free_preg
);

  preg_t fl_alloc_preg;
  logic  fl_can_alloc;

  free_list u_free_list (
    .clk          (clk),
    .rst          (rst),
    .alloc        (1'b0),          // TODO
    .alloc_preg   (fl_alloc_preg),
    .can_alloc    (fl_can_alloc),
    .free_valid   (commit_free_valid),
    .free_preg    (commit_free_preg),
    .ckpt_save    (1'b0),          // TODO
    .ckpt_save_id ('0),
    .ckpt_restore (1'b0),          // TODO
    .ckpt_restore_id ('0)
  );

  // TODO: replace these placeholders.
  assign in_ready  = 1'b0;
  assign out_valid = 1'b0;
  assign out       = '0;

endmodule
