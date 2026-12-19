// free_list.sv
// FIFO of free physical registers. Starts holding registers NUM_AREGS..NUM_PREGS-1
// (registers 0..31 hold the initial architectural state).
//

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

  // Commit-time recovery: a committed instruction that allocated moves the
  // commit head; a flush puts head back there (everything after is returned).
  input  logic     commit_pop,
  input  logic     flush,

  input  logic     ckpt_save,
  input  ckpt_id_t ckpt_save_id,
  input  logic     ckpt_restore,
  input  ckpt_id_t ckpt_restore_id
);

  // At most NUM_PREGS - NUM_AREGS registers are ever free or in flight: the
  // other NUM_AREGS always hold the committed state. So this never overflows.
  localparam int DEPTH = NUM_PREGS - NUM_AREGS;   // 32
  localparam int PTR_W = $clog2(DEPTH);           // 5

  // Pointers carry one extra bit that counts laps, to tell full from empty:
  //   same lap, same slot           -> empty
  //   tail one lap ahead, same slot -> full
  preg_t          slots [DEPTH];
  logic [PTR_W:0] head;                         // next register to hand out
  logic [PTR_W:0] tail;                         // where the next freed register goes
  logic [PTR_W:0] saved_head [NUM_CKPTS];       // head at each unresolved branch
  logic [PTR_W:0] cmt_head;                     // head as of the last committed allocation
  logic           do_alloc;

  assign can_alloc  = (head != tail);
  assign alloc_preg = slots[head[PTR_W-1:0]];   // visible before rename commits to taking it
  assign do_alloc   = alloc && can_alloc;

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < DEPTH; i++)
        slots[i] <= preg_t'(NUM_AREGS + i);       // p32..p63 start free
      head     <= '0;
      cmt_head <= '0;
      tail     <= {1'b1, PTR_W'(0)};              // one lap ahead: full
    end else begin
      // Free (commit): append at the tail
      if (free_valid) begin
        slots[tail[PTR_W-1:0]] <= free_preg;
        tail <= tail + 1'b1;
      end

      // Allocations and commits are both in program order, so the k-th
      // committed allocation took the k-th register handed out.
      if (commit_pop) cmt_head <= cmt_head + 1'b1;

      // Allocate (rename), restore (misprediction) or flush. A flush or restore
      // wins: whatever is being renamed in that cycle is on the wrong path.
      // The registers between cmt_head and head are still in their slots: free
      // plus in-flight registers always number DEPTH, so the tail is exactly one
      // lap ahead of cmt_head and only overwrites the slot of the instruction
      // committing in that same cycle.
      if (flush) head <= cmt_head;
      else if (ckpt_restore) head <= saved_head[ckpt_restore_id];
      else if (do_alloc) head <= head + 1'b1;

      // Checkpoint: the head after this cycle's allocation, because a jalr
      // that takes a checkpoint also allocates its own prd, and that one is kept.
      if (ckpt_save) saved_head[ckpt_save_id] <= do_alloc ? head + 1'b1 : head;
    end
  end

endmodule
