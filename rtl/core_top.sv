// core_top.sv
// Connects the blocks of the out-of-order core.
//
//   fetch -> decode -> rename -> dispatch -> issue queue -> ALU / MUL / DIV / LSU
//                                    |                              |
//                                   ROB  <-------- CDB <------------+
//                                    |
//                                 commit -> free list, store queue, commit trace
//
// Misprediction: fetch goes on at pc + 4 past every branch. When the ALU finds
// a branch went the other way (br.mispredict), in that same cycle every block
// drops the uops younger than it (core_pkg::br_kills, by ROB index), rename
// restores the RAT from the branch's checkpoint, and fetch restarts at the
// correct PC. Nothing is dispatched in that cycle: it would be wrong-path.
//
// Flush: a load that read a stale value (an older store to the same bytes got
// its address after the load bypassed it) is marked violated in the LSQ. When
// it reaches the ROB head it does not commit: every block drops everything not
// committed, rename goes back to the committed mapping, and fetch restarts at
// the load.
//
// Dispatch is the glue below: a renamed uop leaves rename only when the ROB,
// the issue queue and (for loads and stores) the LSQ can all take it.

module core_top
  import core_pkg::*;
#(
  parameter int PRED = PRED_TAGE       // branch predictor: PRED_NONE, PRED_BIMODAL, PRED_TAGE
)(
  input  logic          clk,
  input  logic          rst,

  // Instruction memory (or I-cache)
  output mem_req_t      imem_req,
  input  logic          imem_req_ready,
  input  mem_resp_t     imem_resp,

  // Data memory (or D-cache)
  output mem_req_t      dmem_req,
  input  logic          dmem_req_ready,
  input  mem_resp_t     dmem_resp,

  // One retired instruction per cycle, for verification
  output commit_trace_t trace
);

  // ---------------------------------------------------------------------------
  // Signals
  // ---------------------------------------------------------------------------
  br_resolve_t br;                 // branch resolution, from the ALU
  cdb_t        cdb;                // common data bus
  logic        mispredict;
  assign mispredict = br.valid && br.mispredict;
  logic        flush;              // load-ordering violation at the ROB head

  // fetch -> decode
  logic       f_valid, f_ready;
  fetch_pkt_t f_pkt;
  word_t      bp_pc, bp_btb_target;
  ghr_t       bp_ghr;
  logic       bp_taken, bp_btb_hit;
  ghr_t       redirect_ghr;

  // decode -> rename
  logic       d_valid, d_ready;
  decoded_t   d_inst;

  // rename -> dispatch
  logic       r_valid, r_ready;
  uop_t       r_uop;

  // dispatch
  uop_t       disp_uop;
  logic       disp_needs_lsq, disp_fire;
  rob_idx_t   rob_tail, rob_head;
  logic       rob_alloc_ready;
  logic [LQ_W-1:0] lq_tail;
  logic [SQ_W-1:0] sq_tail;
  logic       lsq_alloc_ready;
  logic       iq_in_ready;
  logic       stall_preg, stall_ckpt;

  // issue -> units (indexed by fu_t)
  logic [NUM_FUS-1:0] fu_ready, issue_valid;
  uop_t               issue_uop [NUM_FUS];

  // register reads: two per unit, one for the commit trace
  localparam int NUM_RD   = 2 * NUM_FUS + 1;
  localparam int TRACE_RD = 2 * NUM_FUS;
  preg_t rd_addr [NUM_RD];
  word_t rd_data [NUM_RD];

  // units -> CDB arbiter
  logic [NUM_FUS-1:0] unit_out_valid, unit_out_grant;
  cdb_t               unit_out [NUM_FUS];

  // commit
  logic  commit_valid;             // the ROB head is ready to commit
  logic  commit_ok;                // ... and does (not flushed)
  uop_t  commit_uop;
  logic  commit_br_taken, commit_br_mispredict;
  word_t commit_br_target;
  logic  load_violation;
  logic  store_commit_ready;
  logic  commit_store_valid;
  word_t commit_store_addr, commit_store_data;

  // ---------------------------------------------------------------------------
  // Front end
  // ---------------------------------------------------------------------------
  // Redirect: fetch's history goes back to what it was at the branch, with the
  // branch's real direction shifted in (jumps are not in the history); after a
  // flush, to what it was at the load.
  always_comb begin
    if (flush)           redirect_ghr = commit_uop.d.ghr;
    else if (br.is_cond) redirect_ghr = {br.ghr[GHR_LEN-2:0], br.taken};
    else                 redirect_ghr = br.ghr;
  end

  fetch #(.PRED(PRED)) u_fetch (
    .clk              (clk),
    .rst              (rst),
    .redirect_valid   (mispredict || flush),
    .redirect_pc      (flush ? commit_uop.d.pc : br.target),
    .redirect_ghr     (redirect_ghr),
    .redirect_ras_ptr (flush ? commit_uop.d.ras_ptr : br.ras_ptr),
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

  // Trained at commit: committed branches only, in program order
  bpred #(.PRED(PRED)) u_bpred (
    .clk              (clk),
    .rst              (rst),
    .lookup_pc        (bp_pc),
    .lookup_ghr       (bp_ghr),
    .pred_taken       (bp_taken),
    .btb_hit          (bp_btb_hit),
    .btb_target       (bp_btb_target),
    .train_valid      (commit_ok && (commit_uop.d.is_branch || commit_uop.d.is_jalr)),
    .train_pc         (commit_uop.d.pc),
    .train_ghr        (commit_uop.d.ghr),
    .train_cond       (commit_uop.d.is_branch),
    .train_taken      (commit_br_taken),
    .train_pred_taken (commit_uop.d.pred_taken),
    .train_jalr       (commit_uop.d.is_jalr),
    .train_target     (commit_br_target)
  );

  decode u_decode (
    .clk       (clk),
    .rst       (rst),
    .flush     (mispredict || flush),
    .in_valid  (f_valid),
    .in_ready  (f_ready),
    .in        (f_pkt),
    .out_valid (d_valid),
    .out_ready (d_ready),
    .out       (d_inst)
  );

  rename u_rename (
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
    .commit_free_valid (commit_ok && commit_uop.d.writes_rd),
    .commit_free_preg  (commit_uop.prd_old),
    .commit_rd         (commit_uop.d.rd),
    .commit_prd        (commit_uop.prd),
    .flush             (flush),
    .stall_preg        (stall_preg),
    .stall_ckpt        (stall_ckpt)
  );

  // ---------------------------------------------------------------------------
  // Dispatch
  // TODO: decide what happens to is_halt and illegal uops (ROB only, no issue?).
  // ---------------------------------------------------------------------------
  always_comb begin
    disp_uop         = r_uop;
    disp_uop.rob_idx = rob_tail;
    disp_uop.lq_idx  = lq_tail;
    disp_uop.sq_idx  = sq_tail;
  end

  assign disp_needs_lsq = r_uop.d.is_load || r_uop.d.is_store;
  // Nothing goes in a misprediction or flush cycle: what is in rename then is wrong-path.
  assign r_ready   = rob_alloc_ready && iq_in_ready && (!disp_needs_lsq || lsq_alloc_ready)
                     && !mispredict && !flush;
  assign disp_fire = r_valid && r_ready;

  // ---------------------------------------------------------------------------
  // Issue and register read
  // ---------------------------------------------------------------------------
  issue_queue u_iq (
    .clk         (clk),
    .rst         (rst),
    .in_valid    (disp_fire),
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
    for (int i = 0; i < NUM_FUS; i++) begin
      rd_addr[2*i]   = issue_uop[i].prs1;
      rd_addr[2*i+1] = issue_uop[i].prs2;
    end
    rd_addr[TRACE_RD] = commit_uop.prd;
  end

  prf #(.NUM_RD(NUM_RD)) u_prf (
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
    .in_valid  (issue_valid[FU_ALU]),
    .in_ready  (fu_ready[FU_ALU]),
    .uop       (issue_uop[FU_ALU]),
    .rs1_val   (rd_data[2*FU_ALU]),
    .rs2_val   (rd_data[2*FU_ALU+1]),
    .out_valid (unit_out_valid[FU_ALU]),
    .out_ready (unit_out_grant[FU_ALU]),
    .out       (unit_out[FU_ALU]),
    .br_out    (br),
    .br_in     (br),
    .rob_head  (rob_head),
    .flush     (flush)
  );

  mul u_mul (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (issue_valid[FU_MUL]),
    .in_ready  (fu_ready[FU_MUL]),
    .uop       (issue_uop[FU_MUL]),
    .rs1_val   (rd_data[2*FU_MUL]),
    .rs2_val   (rd_data[2*FU_MUL+1]),
    .out_valid (unit_out_valid[FU_MUL]),
    .out_ready (unit_out_grant[FU_MUL]),
    .out       (unit_out[FU_MUL]),
    .br        (br),
    .rob_head  (rob_head),
    .flush     (flush)
  );

  div u_div (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (issue_valid[FU_DIV]),
    .in_ready  (fu_ready[FU_DIV]),
    .uop       (issue_uop[FU_DIV]),
    .rs1_val   (rd_data[2*FU_DIV]),
    .rs2_val   (rd_data[2*FU_DIV+1]),
    .out_valid (unit_out_valid[FU_DIV]),
    .out_ready (unit_out_grant[FU_DIV]),
    .out       (unit_out[FU_DIV]),
    .br        (br),
    .rob_head  (rob_head),
    .flush     (flush)
  );

  lsq u_lsq (
    .clk                (clk),
    .rst                (rst),
    .alloc_valid        (disp_fire && disp_needs_lsq),
    .alloc_ready        (lsq_alloc_ready),
    .alloc_uop          (disp_uop),
    .lq_tail            (lq_tail),
    .sq_tail            (sq_tail),
    .in_valid           (issue_valid[FU_LSU]),
    .in_ready           (fu_ready[FU_LSU]),
    .uop                (issue_uop[FU_LSU]),
    .rs1_val            (rd_data[2*FU_LSU]),
    .rs2_val            (rd_data[2*FU_LSU+1]),
    .out_valid          (unit_out_valid[FU_LSU]),
    .out_ready          (unit_out_grant[FU_LSU]),
    .out                (unit_out[FU_LSU]),
    .commit_store       (commit_ok && commit_uop.d.is_store),
    .commit_load        (commit_ok && commit_uop.d.is_load),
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

  cdb_arbiter u_cdb_arb (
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
  rob u_rob (
    .clk                (clk),
    .rst                (rst),
    .alloc_valid        (disp_fire),
    .alloc_ready        (rob_alloc_ready),
    .alloc_uop          (disp_uop),
    .tail_idx           (rob_tail),
    .head_idx           (rob_head),
    .cdb                (cdb),
    .br                 (br),
    .commit_valid       (commit_valid),
    .commit_uop         (commit_uop),
    .commit_br_taken    (commit_br_taken),
    .commit_br_target   (commit_br_target),
    .commit_br_mispredict (commit_br_mispredict),
    .store_commit_ready (store_commit_ready),
    .flush              (flush)
  );

  // The oldest load is always the LSQ's oldest, so its violation bit applies
  assign flush     = commit_valid && commit_uop.d.is_load && load_violation;
  assign commit_ok = commit_valid && !flush;

  // ---------------------------------------------------------------------------
  // Performance counters (read by tb_top)
  // ---------------------------------------------------------------------------
  // The ROB is empty when head and tail meet and it is not full
  logic           rob_empty;
  logic [ROB_W:0] rob_count;
  perf_t          perf;
  assign rob_empty = (rob_head == rob_tail) && rob_alloc_ready;
  assign rob_count = (rob_head == rob_tail) ? (rob_alloc_ready ? '0 : (ROB_W+1)'(ROB_DEPTH))
                                            : {1'b0, rob_idx_t'(rob_tail - rob_head)};

  perf_counters u_perf (
    .clk               (clk),
    .rst               (rst),
    .disp_fire         (disp_fire),
    .recover           (mispredict || flush),
    .r_valid           (r_valid),
    .r_is_load         (r_uop.d.is_load),
    .rob_ready         (rob_alloc_ready),
    .iq_ready          (iq_in_ready),
    .d_valid           (d_valid),
    .stall_preg        (stall_preg),
    .stall_ckpt        (stall_ckpt),
    .rob_empty         (rob_empty),
    .rob_count         (rob_count),
    .commit_ok         (commit_ok),
    .flush             (flush),
    .head              (commit_uop),
    .commit_mispredict (commit_br_mispredict),
    .perf              (perf)
  );

  always_comb begin
    trace           = '0;
    trace.valid     = commit_ok;
    trace.pc        = commit_uop.d.pc;
    trace.insn      = commit_uop.d.insn;
    trace.rd_we     = commit_uop.d.writes_rd;
    trace.rd        = commit_uop.d.rd;
    trace.rd_val    = rd_data[TRACE_RD];
    trace.mem_we    = commit_store_valid;
    trace.mem_addr  = commit_store_addr;
    trace.mem_wdata = commit_store_data;
  end

endmodule
