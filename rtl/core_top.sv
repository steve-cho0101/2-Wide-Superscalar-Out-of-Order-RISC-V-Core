// core_top.sv
// Connects the blocks of the out-of-order core.
//
//   fetch -> decode -> rename -> dispatch -> issue queue -> ALU / MUL / DIV / LSU
//                                    |                              |
//                                   ROB  <-------- CDB <------------+
//                                    |
//                                 commit -> free list, store queue, commit trace
//
// WIDTH: instructions fetched, decoded, renamed, dispatched and committed per
// cycle, ALUs and CDBs (see docs/spec.md, Superscalar). 2 is the default; with
// WIDTH = 1 the core is the same, cycle for cycle, as the scalar core before
// the parameter existed.
//
// Dispatch slots are in program order, slot 0 oldest, and go as a prefix:
// slot k goes only if slot k-1 does and the ROB, issue queue and (for a load
// or store) LSQ have room for slots 0..k.
//
// Units: 0..3 are ALU 0, MUL, DIV, LSU (fu_t); 4.. are ALUs 1..WIDTH-1.
// Branches and jumps go to ALU 0 only (core_pkg::unit_of), so br comes from
// there; the other ALUs only drop their wrong-path work.
//
// Misprediction: fetch goes on at pc + 4 past every branch. When the ALU finds
// a branch went the other way (br.mispredict), in that same cycle every block
// drops the uops younger than it (core_pkg::br_kills, by ROB index), rename
// restores the RAT from the branch's checkpoint, and fetch restarts at the
// correct PC. Nothing is dispatched in that cycle: it would be wrong-path.
//
// Flush: a load that read a stale value (an older store to the same bytes got
// its address after the load bypassed it) is marked violated in the LSQ. When
// it reaches the ROB head it does not commit, and the ROB raises flush: every
// block drops everything not
// committed, rename goes back to the committed mapping, and fetch restarts at
// the load.
//
// Dispatch is the glue below: a renamed uop leaves rename only when the ROB,
// the issue queue and (for loads and stores) the LSQ can all take it.

module core_top
  import core_pkg::*;
#(
  parameter int PRED  = PRED_TAGE,     // branch predictor: PRED_NONE, PRED_BIMODAL, PRED_TAGE
  parameter int WIDTH = 2              // instructions fetched, renamed, dispatched and committed per cycle (1 or 2)
)(
  input  logic          clk,
  input  logic          rst,

  // Instruction memory (or I-cache)
  output mem_req_t      imem_req,
  input  logic          imem_req_ready,
  input  imem_resp_t    imem_resp,

  // Data memory (or D-cache)
  output mem_req_t      dmem_req,
  input  logic          dmem_req_ready,
  input  mem_resp_t     dmem_resp,

  // Retired instructions, for verification: up to WIDTH per cycle, slot 0 oldest
  output commit_trace_t [WIDTH-1:0] trace
);

  // ---------------------------------------------------------------------------
  // Signals
  // ---------------------------------------------------------------------------
  br_resolve_t br;                 // branch resolution, from the ALU
  cdb_t [WIDTH-1:0] cdb;           // common data buses, one per ALU
  logic        mispredict;
  assign mispredict = br.valid && br.mispredict;
  logic        flush;              // load-ordering violation at the ROB head

  // fetch -> decode
  logic       [WIDTH-1:0] f_valid, f_ready;
  fetch_pkt_t [WIDTH-1:0] f_pkt;
  word_t      bp_pc, bp_btb_target;
  ghr_t       bp_ghr;
  logic       bp_taken, bp_btb_hit;
  ghr_t       redirect_ghr;

  // decode -> rename
  logic     [WIDTH-1:0] d_valid, d_ready;
  decoded_t [WIDTH-1:0] d_inst;

  // rename -> dispatch
  logic     [WIDTH-1:0] r_valid, r_ready;
  uop_t     [WIDTH-1:0] r_uop;

  // dispatch, per slot
  uop_t     [WIDTH-1:0] disp_uop;
  logic     [WIDTH-1:0] disp_needs_lsq, disp_fire;
  rob_idx_t   rob_tail, rob_head;
  logic     [WIDTH-1:0] rob_alloc_ready;
  logic [LQ_W-1:0] lq_tail;
  logic [SQ_W-1:0] sq_tail;
  logic     [WIDTH-1:0] lsq_alloc_ready;
  logic     [WIDTH-1:0] iq_in_ready;
  logic     [WIDTH-1:0] stall_preg, stall_ckpt, stall_group;
  logic     [WIDTH-1:0] r_is_load;

  // issue -> units (indexed by fu_t)
  localparam int NUM_UNITS = NUM_FUS + WIDTH - 1;
  logic [NUM_UNITS-1:0] fu_ready, issue_valid;
  uop_t                 issue_uop [NUM_UNITS];

  // register reads: two per unit, one per commit slot for the commit trace
  localparam int NUM_RD   = 2 * NUM_UNITS + WIDTH;
  localparam int TRACE_RD = 2 * NUM_UNITS;
  preg_t rd_addr [NUM_RD];
  word_t rd_data [NUM_RD];

  // units -> CDB arbiter
  logic [NUM_UNITS-1:0] unit_out_valid, unit_out_grant;
  cdb_t                 unit_out [NUM_UNITS];

  // commit, per slot (slot 0 is the ROB head)
  logic  [WIDTH-1:0] commit_ok;              // these slots commit (a prefix)
  uop_t  [WIDTH-1:0] commit_uop;
  logic  [WIDTH-1:0] commit_br_taken, commit_br_mispredict;
  word_t [WIDTH-1:0] commit_br_target;
  logic  [WIDTH-1:0] slot_avail, slot_viol, slot_group;
  logic  [WIDTH-1:0] load_violation;
  logic  [WIDTH-1:0] c_writes, c_store, c_load, c_train;
  logic  [$clog2(WIDTH+1)-1:0] n_loads;
  uop_t              train_uop;              // the branch or jalr committing (at most one)
  logic              train_taken;
  word_t             train_target;
  logic  store_commit_ready;
  logic  commit_store_valid;
  word_t commit_store_addr, commit_store_data;

  always_comb begin
    train_uop = '0;  train_taken = 1'b0;  train_target = '0;  n_loads = '0;
    for (int k = 0; k < WIDTH; k++) begin
      c_writes[k] = commit_ok[k] && commit_uop[k].d.writes_rd;
      c_store[k]  = commit_ok[k] && commit_uop[k].d.is_store;
      c_load[k]   = commit_ok[k] && commit_uop[k].d.is_load;
      c_train[k]  = commit_ok[k] && (commit_uop[k].d.is_branch || commit_uop[k].d.is_jalr);
      if (c_load[k]) n_loads = n_loads + 1'b1;
      if (c_train[k]) begin
        train_uop    = commit_uop[k];
        train_taken  = commit_br_taken[k];
        train_target = commit_br_target[k];
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Front end
  // ---------------------------------------------------------------------------
  // Redirect: fetch's history goes back to what it was at the branch, with the
  // branch's real direction shifted in (jumps are not in the history); after a
  // flush, to what it was at the load.
  always_comb begin
    if (flush)           redirect_ghr = commit_uop[0].d.ghr;
    else if (br.is_cond) redirect_ghr = {br.ghr[GHR_LEN-2:0], br.taken};
    else                 redirect_ghr = br.ghr;
  end

  fetch #(.PRED(PRED), .WIDTH(WIDTH)) u_fetch (
    .clk              (clk),
    .rst              (rst),
    .redirect_valid   (mispredict || flush),
    .redirect_pc      (flush ? commit_uop[0].d.pc : br.target),
    .redirect_ghr     (redirect_ghr),
    .redirect_ras_ptr (flush ? commit_uop[0].d.ras_ptr : br.ras_ptr),
    .imem_req         (imem_req),
    .imem_req_ready   (imem_req_ready),
    .imem_resp        (imem_resp),
    .bp_pc            (bp_pc),
    .bp_ghr           (bp_ghr),
    .bp_taken         (bp_taken),
    .bp_btb_hit       (bp_btb_hit),
    .bp_btb_target    (bp_btb_target),
    .out_valid        (f_valid),
    .out_ready        (f_ready),
    .out              (f_pkt)
  );

  // Trained at commit: committed branches only, in program order. The ROB
  // commits at most one branch or jalr per cycle.
  bpred #(.PRED(PRED)) u_bpred (
    .clk              (clk),
    .rst              (rst),
    .lookup_pc        (bp_pc),
    .lookup_ghr       (bp_ghr),
    .pred_taken       (bp_taken),
    .btb_hit          (bp_btb_hit),
    .btb_target       (bp_btb_target),
    .train_valid      (|c_train),
    .train_pc         (train_uop.d.pc),
    .train_ghr        (train_uop.d.ghr),
    .train_cond       (train_uop.d.is_branch),
    .train_taken      (train_taken),
    .train_pred_taken (train_uop.d.pred_taken),
    .train_jalr       (train_uop.d.is_jalr),
    .train_target     (train_target)
  );

  for (genvar k = 0; k < WIDTH; k++) begin : g_decode
    decode u_decode (
      .clk       (clk),
      .rst       (rst),
      .flush     (mispredict || flush),
      .in_valid  (f_valid[k]),
      .in_ready  (f_ready[k]),
      .in        (f_pkt[k]),
      .out_valid (d_valid[k]),
      .out_ready (d_ready[k]),
      .out       (d_inst[k])
    );
  end

  preg_t [WIDTH-1:0] prd_olds, prds;
  areg_t [WIDTH-1:0] rds;
  always_comb
    for (int k = 0; k < WIDTH; k++) begin
      prd_olds[k] = commit_uop[k].prd_old;
      prds[k]     = commit_uop[k].prd;
      rds[k]      = commit_uop[k].d.rd;
    end

  rename #(.WIDTH(WIDTH)) u_rename (
    .clk               (clk),
    .rst               (rst),
    .in_valid          (d_valid),
    .in_ready          (d_ready),
    .in                (d_inst),
    .out_valid         (r_valid),
    .out_ready         (r_ready),
    .out               (r_uop),
    .cdb               (cdb),
    .br                (br),
    .rob_tail          (rob_tail),
    .rob_head          (rob_head),
    .commit_free_valid (c_writes),
    .commit_free_preg  (prd_olds),
    .commit_rd         (rds),
    .commit_prd        (prds),
    .flush             (flush),
    .stall_preg        (stall_preg),
    .stall_ckpt        (stall_ckpt),
    .stall_group       (stall_group)
  );

  // ---------------------------------------------------------------------------
  // Dispatch
  // ecall / ebreak (is_halt) and illegal instructions get no special handling:
  // they go to an ALU as no-ops. Programs end with a store to TOHOST instead;
  // exceptions are not implemented.
  // ---------------------------------------------------------------------------
  // Slot k gets the k-th free ROB entry, and the next load or store queue slot
  // after those the loads and stores in slots 0..k-1 take.
  always_comb begin
    logic [LQ_W-1:0] lq_i;
    logic [SQ_W-1:0] sq_i;
    logic            ok;
    lq_i = lq_tail;
    sq_i = sq_tail;
    ok   = !mispredict && !flush;  // nothing goes then: what is in rename is wrong-path
    for (int k = 0; k < WIDTH; k++) begin
      disp_uop[k]         = r_uop[k];
      disp_uop[k].rob_idx = rob_tail + rob_idx_t'(k);
      disp_uop[k].lq_idx  = lq_i;
      disp_uop[k].sq_idx  = sq_i;
      disp_needs_lsq[k]   = r_uop[k].d.is_load || r_uop[k].d.is_store;
      r_is_load[k]        = r_uop[k].d.is_load;
      ok = ok && rob_alloc_ready[k] && iq_in_ready[k] && (!disp_needs_lsq[k] || lsq_alloc_ready[k]);
      r_ready[k]   = ok;
      disp_fire[k] = r_valid[k] && ok;
      if (r_uop[k].d.is_load)  lq_i = lq_i + 1'b1;
      if (r_uop[k].d.is_store) sq_i = sq_i + 1'b1;
    end
  end

  // ---------------------------------------------------------------------------
  // Issue and register read
  // ---------------------------------------------------------------------------
  issue_queue #(.WIDTH(WIDTH)) u_iq (
    .clk         (clk),
    .rst         (rst),
    .in_valid    (disp_fire),       // (a prefix)
    .in_ready    (iq_in_ready),
    .in          (disp_uop),
    .cdb         (cdb),
    .br          (br),
    .rob_head    (rob_head),
    .flush       (flush),
    .fu_ready    (fu_ready),
    .issue_valid (issue_valid),
    .issue_uop   (issue_uop)
  );

  always_comb begin
    for (int i = 0; i < NUM_UNITS; i++) begin
      rd_addr[2*i]   = issue_uop[i].prs1;
      rd_addr[2*i+1] = issue_uop[i].prs2;
    end
    for (int k = 0; k < WIDTH; k++) rd_addr[TRACE_RD + k] = commit_uop[k].prd;
  end

  prf #(.NUM_RD(NUM_RD), .NUM_CDB(WIDTH)) u_prf (
    .clk     (clk),
    .rst     (rst),
    .rd_addr (rd_addr),
    .rd_data (rd_data),
    .cdb     (cdb)
  );

  // ---------------------------------------------------------------------------
  // Execution units
  // ---------------------------------------------------------------------------
  alu u_alu (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (issue_valid[int'(FU_ALU)]),
    .in_ready  (fu_ready[int'(FU_ALU)]),
    .uop       (issue_uop[int'(FU_ALU)]),
    .rs1_val   (rd_data[2*int'(FU_ALU)]),
    .rs2_val   (rd_data[2*int'(FU_ALU)+1]),
    .out_valid (unit_out_valid[int'(FU_ALU)]),
    .out_ready (unit_out_grant[int'(FU_ALU)]),
    .out       (unit_out[int'(FU_ALU)]),
    .br_out    (br),
    .br_in     (br),
    .rob_head  (rob_head),
    .flush     (flush)
  );

  mul u_mul (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (issue_valid[int'(FU_MUL)]),
    .in_ready  (fu_ready[int'(FU_MUL)]),
    .uop       (issue_uop[int'(FU_MUL)]),
    .rs1_val   (rd_data[2*int'(FU_MUL)]),
    .rs2_val   (rd_data[2*int'(FU_MUL)+1]),
    .out_valid (unit_out_valid[int'(FU_MUL)]),
    .out_ready (unit_out_grant[int'(FU_MUL)]),
    .out       (unit_out[int'(FU_MUL)]),
    .br        (br),
    .rob_head  (rob_head),
    .flush     (flush)
  );

  div u_div (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (issue_valid[int'(FU_DIV)]),
    .in_ready  (fu_ready[int'(FU_DIV)]),
    .uop       (issue_uop[int'(FU_DIV)]),
    .rs1_val   (rd_data[2*int'(FU_DIV)]),
    .rs2_val   (rd_data[2*int'(FU_DIV)+1]),
    .out_valid (unit_out_valid[int'(FU_DIV)]),
    .out_ready (unit_out_grant[int'(FU_DIV)]),
    .out       (unit_out[int'(FU_DIV)]),
    .br        (br),
    .rob_head  (rob_head),
    .flush     (flush)
  );

  lsq #(.WIDTH(WIDTH)) u_lsq (
    .clk                (clk),
    .rst                (rst),
    .alloc_valid        (disp_fire & disp_needs_lsq),
    .alloc_ready        (lsq_alloc_ready),
    .alloc_uop          (disp_uop),
    .lq_tail            (lq_tail),
    .sq_tail            (sq_tail),
    .in_valid           (issue_valid[int'(FU_LSU)]),
    .in_ready           (fu_ready[int'(FU_LSU)]),
    .uop                (issue_uop[int'(FU_LSU)]),
    .rs1_val            (rd_data[2*int'(FU_LSU)]),
    .rs2_val            (rd_data[2*int'(FU_LSU)+1]),
    .out_valid          (unit_out_valid[int'(FU_LSU)]),
    .out_ready          (unit_out_grant[int'(FU_LSU)]),
    .out                (unit_out[int'(FU_LSU)]),
    .commit_store       (|c_store),
    .commit_loads       (n_loads),
    .store_commit_ready (store_commit_ready),
    .commit_store_valid (commit_store_valid),
    .commit_store_addr  (commit_store_addr),
    .commit_store_data  (commit_store_data),
    .load_violation     (load_violation),
    .flush              (flush),
    .br                 (br),
    .rob_head           (rob_head),
    .dmem_req           (dmem_req),
    .dmem_req_ready     (dmem_req_ready),
    .dmem_resp          (dmem_resp)
  );

  // ALUs 1..WIDTH-1: no branches, so their br_out is always idle
  for (genvar k = 1; k < WIDTH; k++) begin : g_alu
    localparam int U = NUM_FUS + k - 1;
    br_resolve_t br_unused;
    alu u_alu (
      .clk       (clk),
      .rst       (rst),
      .in_valid  (issue_valid[U]),
      .in_ready  (fu_ready[U]),
      .uop       (issue_uop[U]),
      .rs1_val   (rd_data[2*U]),
      .rs2_val   (rd_data[2*U+1]),
      .out_valid (unit_out_valid[U]),
      .out_ready (unit_out_grant[U]),
      .out       (unit_out[U]),
      .br_out    (br_unused),
      .br_in     (br),
      .rob_head  (rob_head),
      .flush     (flush)
    );
  end

  cdb_arbiter #(.N(NUM_UNITS), .NUM_CDB(WIDTH)) u_cdb_arb (
    .clk   (clk),
    .rst   (rst),
    .req   (unit_out_valid),
    .in    (unit_out),
    .grant (unit_out_grant),
    .cdb   (cdb)
  );

  // ---------------------------------------------------------------------------
  // Reorder buffer and commit
  // ---------------------------------------------------------------------------
  rob #(.WIDTH(WIDTH)) u_rob (
    .clk                (clk),
    .rst                (rst),
    .alloc_valid        (disp_fire),
    .alloc_ready        (rob_alloc_ready),
    .alloc_uop          (disp_uop),
    .tail_idx           (rob_tail),
    .head_idx           (rob_head),
    .cdb                (cdb),
    .br                 (br),
    .commit_valid       (commit_ok),
    .commit_uop         (commit_uop),
    .commit_br_taken    (commit_br_taken),
    .commit_br_target   (commit_br_target),
    .commit_br_mispredict (commit_br_mispredict),
    .store_commit_ready (store_commit_ready),
    .load_violation     (load_violation),
    .flush              (flush),
    .slot_avail         (slot_avail),
    .slot_viol          (slot_viol),
    .slot_group         (slot_group)
  );

  // ---------------------------------------------------------------------------
  // Performance counters (read by tb_top)
  // ---------------------------------------------------------------------------
  // The ROB is empty when head and tail meet and it is not full
  logic [ROB_W:0] rob_count;
  perf_t          perf;
  assign rob_count = (rob_head == rob_tail) ? (rob_alloc_ready[0] ? '0 : (ROB_W+1)'(ROB_DEPTH))
                                            : {1'b0, rob_idx_t'(rob_tail - rob_head)};

  perf_counters #(.WIDTH(WIDTH)) u_perf (
    .clk               (clk),
    .rst               (rst),
    .disp_fire         (disp_fire),
    .recover           (mispredict || flush),
    .r_valid           (r_valid),
    .r_is_load         (r_is_load),
    .rob_ready         (rob_alloc_ready),
    .iq_ready          (iq_in_ready),
    .d_valid           (d_valid),
    .stall_preg        (stall_preg),
    .stall_ckpt        (stall_ckpt),
    .stall_group       (stall_group),
    .rob_count         (rob_count),
    .commit_ok         (commit_ok),
    .flush             (flush),
    .slot_avail        (slot_avail),
    .slot_viol         (slot_viol),
    .slot_group        (slot_group),
    .slot_uop          (commit_uop),
    .commit_mispredict (commit_br_mispredict),
    .perf              (perf)
  );

  // The store committing (at most one) gets the store queue's address and data
  always_comb begin
    trace = '0;
    for (int k = 0; k < WIDTH; k++) begin
      trace[k].valid     = commit_ok[k];
      trace[k].pc        = commit_uop[k].d.pc;
      trace[k].insn      = commit_uop[k].d.insn;
      trace[k].rd_we     = commit_uop[k].d.writes_rd;
      trace[k].rd        = commit_uop[k].d.rd;
      trace[k].rd_val    = rd_data[TRACE_RD + k];
      trace[k].mem_we    = c_store[k] && commit_store_valid;
      trace[k].mem_addr  = commit_store_addr;
      trace[k].mem_wdata = commit_store_data;
    end
  end

endmodule
