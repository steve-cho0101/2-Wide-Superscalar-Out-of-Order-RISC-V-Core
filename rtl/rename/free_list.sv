// free_list.sv
// FIFO of free physical registers. Starts holding registers NUM_AREGS..NUM_PREGS-1
// (registers 0..31 hold the initial architectural state).
//
// Up to WIDTH registers are handed out per cycle (one per renamed instruction
// that writes rd: alloc_preg[j] is the j-th), and up to WIDTH come back (one
// per committing instruction that writes rd), at the tail in program order.
//

module free_list
  import core_pkg::*;
#(
  parameter int WIDTH = 1                    // allocations and frees per cycle
)(
  input  logic     clk,
  input  logic     rst,

  // Take the first alloc_n of alloc_preg (more than are free: only those).
  // can_alloc[j]: at least j + 1 are free. Both show the list before this cycle.
  input  logic  [$clog2(WIDTH+1)-1:0] alloc_n,
  output preg_t [WIDTH-1:0] alloc_preg,
  output logic  [WIDTH-1:0] can_alloc,

  // Bit k: commit slot k frees free_preg[k]. Any subset, kept in slot order.
  input  logic  [WIDTH-1:0] free_valid,
  input  preg_t [WIDTH-1:0] free_preg,

  // Commit-time recovery: a committed instruction that allocated moves the
  // commit head; a flush puts head back there (everything after is returned).
  input  logic  [WIDTH-1:0] commit_pop,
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
  logic [PTR_W:0] n_free;                       // registers free, 0..DEPTH
  logic [PTR_W:0] n_take;                       // registers handed out this cycle

  // Visible before rename commits to taking them
  assign n_free = tail - head;
  always_comb begin
    logic [PTR_W:0] h;
    n_take = '0;
    for (int j = 0; j < WIDTH; j++) begin
      h             = head + (PTR_W+1)'(j);
      alloc_preg[j] = slots[h[PTR_W-1:0]];
      can_alloc[j]  = n_free > (PTR_W+1)'(j);
      if (can_alloc[j] && (PTR_W+1)'(j) < (PTR_W+1)'(alloc_n)) n_take = n_take + 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    logic [PTR_W:0] t, c;
    if (rst) begin
      for (int i = 0; i < DEPTH; i++)
        slots[i] <= preg_t'(NUM_AREGS + i);       // p32..p63 start free
      head     <= '0;
      cmt_head <= '0;
      tail     <= {1'b1, PTR_W'(0)};              // one lap ahead: full
    end else begin
      // Free (commit): append at the tail, in slot order
      t = tail;
      for (int k = 0; k < WIDTH; k++)
        if (free_valid[k]) begin
          slots[t[PTR_W-1:0]] <= free_preg[k];
          t = t + 1'b1;
        end
      tail <= t;

      // Allocations and commits are both in program order, so the k-th
      // committed allocation took the k-th register handed out.
      c = cmt_head;
      for (int k = 0; k < WIDTH; k++)
        if (commit_pop[k]) c = c + 1'b1;
      cmt_head <= c;

      // Allocate (rename), restore (misprediction) or flush. A flush or restore
      // wins: whatever is being renamed in that cycle is on the wrong path.
      // The registers between cmt_head and head are still in their slots: free
      // plus in-flight registers always number DEPTH, so the tail is exactly one
      // lap ahead of cmt_head and only overwrites the slots of the instructions
      // committing in that same cycle.
      if (flush) head <= cmt_head;
      else if (ckpt_restore) head <= saved_head[ckpt_restore_id];
      else head <= head + n_take;

      // Checkpoint: the head after this cycle's allocations, because a jalr
      // that takes a checkpoint also allocates its own prd, and that one is
      // kept; a branch ends its rename group, so every other allocation of the
      // cycle is older than it and is kept too.
      if (ckpt_save) saved_head[ckpt_save_id] <= head + n_take;
    end
  end

endmodule
