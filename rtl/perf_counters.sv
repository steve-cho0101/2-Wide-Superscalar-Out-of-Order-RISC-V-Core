// perf_counters.sv
// Performance counters: where the cycles go.
//
// Every cycle is counted WIDTH times from the point of view of commit (one per
// commit slot: did an instruction commit there, and if not, why not) and WIDTH
// times from the point of view of dispatch (one per dispatch slot: did an
// instruction go into the ROB there, and if not, why not). The first says
// which instructions are slow; the second, which resource ran out first. Each
// side adds up to WIDTH x cycles.
//
// In both, the slots that went count as such; the rest all count under the
// reason the first of them did not go (an instruction held up holds up every
// slot after it).
//
// Dispatch reasons are taken in pipeline order, from the back: a slot whose
// instruction finds the ROB full and the issue queue also full counts as ROB
// full.
//
// The counters are 32 bits and simply wrap. tb_top reads them through the
// hierarchy; nothing in the core uses them (no CSRs yet).

module perf_counters
  import core_pkg::*;
#(
  parameter int WIDTH = 1                    // commit and dispatch slots per cycle
)(
  input  logic     clk,
  input  logic     rst,

  // Dispatch, per slot (oldest first)
  input  logic [WIDTH-1:0]  disp_fire,        // a prefix: these slots dispatch
  input  logic              recover,          // misprediction or flush this cycle
  input  logic [WIDTH-1:0]  r_valid,          // rename has an instruction for dispatch
  input  logic [WIDTH-1:0]  r_is_load,        // (held for the load or store queue otherwise)
  input  logic [WIDTH-1:0]  rob_ready,
  input  logic [WIDTH-1:0]  iq_ready,
  input  logic [WIDTH-1:0]  d_valid,          // decode has an instruction for rename
  input  logic [WIDTH-1:0]  stall_preg,
  input  logic [WIDTH-1:0]  stall_ckpt,
  input  logic [WIDTH-1:0]  stall_group,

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

  // ---- Dispatch slots: how many went, and what stopped the first that did not
  typedef enum logic [3:0] {
    D_NONE, D_RECOVER, D_ROB, D_IQ, D_LQ, D_SQ, D_GROUP, D_PREG, D_CKPT, D_REFILL, D_FETCH
  } d_reason_t;

  count_t    n_disp, n_dlost;
  d_reason_t dwhy;

  always_comb begin
    n_disp = '0;
    dwhy   = D_NONE;
    for (int k = 0; k < WIDTH; k++) begin
      if (disp_fire[k])                       n_disp = n_disp + 1;
      else if (dwhy == D_NONE) begin
        if (recover)                          dwhy = D_RECOVER;
        else if (r_valid[k]) begin
          if (!rob_ready[k])                  dwhy = D_ROB;
          else if (!iq_ready[k])              dwhy = D_IQ;
          else if (r_is_load[k])              dwhy = D_LQ;
          else                                dwhy = D_SQ;
        end
        else if (d_valid[k] && stall_group[k]) dwhy = D_GROUP;
        else if (d_valid[k] && stall_preg[k])  dwhy = D_PREG;
        else if (d_valid[k] && stall_ckpt[k])  dwhy = D_CKPT;
        else if (refill)                      dwhy = D_REFILL;
        else                                  dwhy = D_FETCH;
      end
    end
    n_dlost = count_t'(WIDTH) - n_disp;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      perf   <= '0;
      refill <= 1'b0;
    end else begin
      if (recover)      refill <= 1'b1;
      else if (d_valid[0]) refill <= 1'b0;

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

      // ---- Dispatch slots
      perf.d_disp <= perf.d_disp + n_disp;
      case (dwhy)
        D_RECOVER: perf.d_recover <= perf.d_recover + n_dlost;
        D_ROB:     perf.d_rob     <= perf.d_rob     + n_dlost;
        D_IQ:      perf.d_iq      <= perf.d_iq      + n_dlost;
        D_LQ:      perf.d_lq      <= perf.d_lq      + n_dlost;
        D_SQ:      perf.d_sq      <= perf.d_sq      + n_dlost;
        D_GROUP:   perf.d_group   <= perf.d_group   + n_dlost;
        D_PREG:    perf.d_preg    <= perf.d_preg    + n_dlost;
        D_CKPT:    perf.d_ckpt    <= perf.d_ckpt    + n_dlost;
        D_REFILL:  perf.d_refill  <= perf.d_refill  + n_dlost;
        D_FETCH:   perf.d_fetch   <= perf.d_fetch   + n_dlost;
        default: ;
      endcase
    end
  end

endmodule
