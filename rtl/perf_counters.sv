// perf_counters.sv
// Performance counters: where the cycles go.
//
// Every cycle is counted once from the point of view of commit (did the ROB
// head commit, and if not, what is it waiting for) and once from the point of
// view of dispatch (did an instruction go into the ROB, and if not, why not).
// The first says which instructions are slow; the second, which resource ran
// out first. Both sets add up to the number of cycles.
//
// Dispatch reasons are taken in pipeline order, from the back: a cycle in
// which the ROB is full and the issue queue is also full counts as ROB full.
//
// The counters are 32 bits and simply wrap. tb_top reads them through the
// hierarchy; nothing in the core uses them (no CSRs yet).

module perf_counters
  import core_pkg::*;
(
  input  logic     clk,
  input  logic     rst,

  // Dispatch
  input  logic     disp_fire,
  input  logic     recover,          // misprediction or flush this cycle
  input  logic     r_valid,          // rename has an instruction for dispatch
  input  logic     r_is_load,        // (held for the load or store queue otherwise)
  input  logic     rob_ready,
  input  logic     iq_ready,
  input  logic     d_valid,          // decode has an instruction for rename
  input  logic     stall_preg,
  input  logic     stall_ckpt,

  // Commit
  input  logic     rob_empty,
  input  logic [ROB_W:0] rob_count,
  input  logic     commit_ok,
  input  logic     flush,
  input  uop_t     head,             // the ROB head (valid when not empty)
  input  logic     commit_mispredict,

  output perf_t    perf
);

  // Set by a redirect, cleared once an instruction reaches rename again
  logic refill;

  always_ff @(posedge clk) begin
    if (rst) begin
      perf   <= '0;
      refill <= 1'b0;
    end else begin
      if (recover)      refill <= 1'b1;
      else if (d_valid) refill <= 1'b0;

      perf.cycles  <= perf.cycles + 1;
      perf.rob_occ <= perf.rob_occ + count_t'(rob_count);

      // ---- Commit slot
      if (commit_ok) begin
        perf.c_commit <= perf.c_commit + 1;
        if (head.d.is_load)  perf.loads  <= perf.loads + 1;
        if (head.d.is_store) perf.stores <= perf.stores + 1;
        if (head.d.is_branch || head.d.is_jal || head.d.is_jalr) begin
          perf.branches <= perf.branches + 1;
          if (commit_mispredict) perf.mispredicts <= perf.mispredicts + 1;
        end
      end else if (flush) begin
        perf.c_flush <= perf.c_flush + 1;
        perf.flushes <= perf.flushes + 1;
      end else if (rob_empty)           perf.c_empty <= perf.c_empty + 1;
      else if (head.d.is_load)          perf.c_load  <= perf.c_load + 1;
      else if (head.d.is_store)         perf.c_store <= perf.c_store + 1;
      else if (head.d.fu == FU_MUL)     perf.c_mul   <= perf.c_mul + 1;
      else if (head.d.fu == FU_DIV)     perf.c_div   <= perf.c_div + 1;
      else                              perf.c_alu   <= perf.c_alu + 1;

      // ---- Dispatch slot
      if (disp_fire)                    perf.d_disp    <= perf.d_disp + 1;
      else if (recover)                 perf.d_recover <= perf.d_recover + 1;
      else if (r_valid) begin
        if (!rob_ready)                 perf.d_rob <= perf.d_rob + 1;
        else if (!iq_ready)             perf.d_iq  <= perf.d_iq + 1;
        else if (r_is_load)             perf.d_lq  <= perf.d_lq + 1;
        else                            perf.d_sq  <= perf.d_sq + 1;
      end
      else if (d_valid && stall_preg)   perf.d_preg   <= perf.d_preg + 1;
      else if (d_valid && stall_ckpt)   perf.d_ckpt   <= perf.d_ckpt + 1;
      else if (refill)                  perf.d_refill <= perf.d_refill + 1;
      else                              perf.d_fetch  <= perf.d_fetch + 1;
    end
  end

endmodule
