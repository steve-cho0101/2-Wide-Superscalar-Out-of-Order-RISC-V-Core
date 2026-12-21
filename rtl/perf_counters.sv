// perf_counters.sv
// Performance counters: where the cycles go.
//
// Every cycle is counted WIDTH times from the point of view of commit (one per
// commit slot: did an instruction commit there, and if not, why not) and once
// from the point of view of dispatch (did an instruction go into the ROB, and
// if not, why not). The first says which instructions are slow; the second,
// which resource ran out first. The commit slots add up to WIDTH x cycles, the
// dispatch slots to cycles (dispatch is one per cycle until step 14).
//
// Commit slots: the slots that commit count as commits; the rest all count
// under the reason the first of them did not commit (an instruction that
// holds up the group also holds up every slot after it).
//
// Dispatch reasons are taken in pipeline order, from the back: a cycle in
// which the ROB is full and the issue queue is also full counts as ROB full.
//
// The counters are 32 bits and simply wrap. tb_top reads them through the
// hierarchy; nothing in the core uses them (no CSRs yet).

module perf_counters
  import core_pkg::*;
#(
  parameter int WIDTH = 1                    // commit slots per cycle
)(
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

  // Commit, per slot (oldest first)
  input  logic [ROB_W:0]    rob_count,
  input  logic [WIDTH-1:0]  commit_ok,        // a prefix: these slots commit
  input  logic              flush,
  input  logic [WIDTH-1:0]  slot_avail,       // the slot holds an entry
  input  logic [WIDTH-1:0]  slot_viol,        // ... a violated load
  input  logic [WIDTH-1:0]  slot_group,       // ... stopped by a group rule
  input  uop_t [WIDTH-1:0]  slot_uop,
  input  logic [WIDTH-1:0]  commit_mispredict,

  output perf_t    perf
);

  // Set by a redirect, cleared once an instruction reaches rename again
  logic refill;

  // ---- Commit slots: how many committed, and what stopped the first that did not
  typedef enum logic [3:0] {
    R_NONE, R_FLUSH, R_EMPTY, R_GROUP, R_LOAD, R_STORE, R_MUL, R_DIV, R_ALU
  } reason_t;

  count_t  n_ok, n_lost, n_ld, n_st, n_br, n_mp;
  reason_t why;

  always_comb begin
    uop_t u;
    n_ok = '0;  n_ld = '0;  n_st = '0;  n_br = '0;  n_mp = '0;
    why  = R_NONE;
    for (int k = 0; k < WIDTH; k++) begin
      u = slot_uop[k];
      if (commit_ok[k]) begin
        n_ok = n_ok + 1;
        if (u.d.is_load)  n_ld = n_ld + 1;
        if (u.d.is_store) n_st = n_st + 1;
        if (u.d.is_branch || u.d.is_jal || u.d.is_jalr) begin
          n_br = n_br + 1;
          if (commit_mispredict[k]) n_mp = n_mp + 1;
        end
      end else if (why == R_NONE) begin
        if (!slot_avail[k])           why = R_EMPTY;
        else if (slot_viol[k])        why = R_FLUSH;  // flushes now (slot 0) or next cycle
        else if (slot_group[k])       why = R_GROUP;
        else if (u.d.is_load)         why = R_LOAD;
        else if (u.d.is_store)        why = R_STORE;
        else if (u.d.fu == FU_MUL)    why = R_MUL;
        else if (u.d.fu == FU_DIV)    why = R_DIV;
        else                          why = R_ALU;
      end
    end
    n_lost = count_t'(WIDTH) - n_ok;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      perf   <= '0;
      refill <= 1'b0;
    end else begin
      if (recover)      refill <= 1'b1;
      else if (d_valid) refill <= 1'b0;

      perf.cycles  <= perf.cycles + 1;
      perf.rob_occ <= perf.rob_occ + count_t'(rob_count);

      // ---- Commit slots
      perf.c_commit    <= perf.c_commit + n_ok;
      perf.loads       <= perf.loads + n_ld;
      perf.stores      <= perf.stores + n_st;
      perf.branches    <= perf.branches + n_br;
      perf.mispredicts <= perf.mispredicts + n_mp;
      if (flush) perf.flushes <= perf.flushes + 1;
      case (why)
        R_FLUSH: perf.c_flush <= perf.c_flush + n_lost;
        R_EMPTY: perf.c_empty <= perf.c_empty + n_lost;
        R_GROUP: perf.c_group <= perf.c_group + n_lost;
        R_LOAD:  perf.c_load  <= perf.c_load  + n_lost;
        R_STORE: perf.c_store <= perf.c_store + n_lost;
        R_MUL:   perf.c_mul   <= perf.c_mul   + n_lost;
        R_DIV:   perf.c_div   <= perf.c_div   + n_lost;
        R_ALU:   perf.c_alu   <= perf.c_alu   + n_lost;
        default: ;
      endcase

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
