// free_list.sv
// FIFO of free physical registers. Starts holding registers NUM_AREGS..NUM_PREGS-1
// (registers 0..31 hold the initial architectural state).
//
// TODO
//   [ ] circular buffer with head (allocate) and tail (free) pointers
//   [ ] can_alloc = not empty
//   [ ] checkpoints: save the head pointer; restore it on a misprediction.
//       Restoring the head is enough because registers freed after the checkpoint
//       were added at the tail. Write down why this is safe in docs/design-log.md.

module free_list
  import core_pkg::*;
(
  input  logic     clk,
  input  logic     rst,

  input  logic     alloc,
  output preg_t    alloc_preg,
  output logic     can_alloc,

  input  logic     free_valid,
  input  preg_t    free_preg,

  input  logic     ckpt_save,
  input  ckpt_id_t ckpt_save_id,
  input  logic     ckpt_restore,
  input  ckpt_id_t ckpt_restore_id
);

  // TODO: replace these placeholders.
  assign alloc_preg = '0;
  assign can_alloc  = 1'b0;

endmodule
