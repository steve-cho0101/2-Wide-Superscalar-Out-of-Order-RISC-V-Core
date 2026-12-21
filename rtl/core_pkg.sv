// core_pkg.sv
// Parameters and types shared by every block of the core.
// The sizes here are starting points; see docs/spec.md for the reasoning and
// record any change in docs/design-log.md.

package core_pkg;

  // ---------------------------------------------------------------------------
  // Sizes
  // ---------------------------------------------------------------------------
  localparam int XLEN            = 32;
  localparam int NUM_AREGS       = 32;   // architectural registers x0..x31
  localparam int NUM_PREGS       = 64;   // physical registers
  localparam int ROB_DEPTH       = 32;
  localparam int IQ_DEPTH        = 16;   // unified issue queue
  localparam int LQ_DEPTH        = 8;    // load queue
  localparam int SQ_DEPTH        = 8;    // store queue
  localparam int NUM_CKPTS       = 4;    // unresolved branches in flight
  localparam int BHT_ENTRIES     = 256;  // 2-bit counters (TAGE's base table too)
  localparam int BTB_ENTRIES     = 64;   // jalr targets (other targets come from the instruction)
  localparam int RAS_DEPTH       = 8;
  localparam int GHR_LEN         = 32;   // global history: directions of the last 32 conditional branches
  localparam int TAGE_TABLES     = 4;    // tagged tables, history lengths 4, 8, 16, 32
  localparam int TAGE_ENTRIES    = 256;
  localparam int TAGE_TAG_W      = 9;

  // Branch predictor (a parameter of the core: make sim PRED=1)
  localparam int PRED_NONE    = 0;     // everything predicted not taken (pc + 4)
  localparam int PRED_BIMODAL = 1;     // 2-bit counters per PC, BTB for jalr, return address stack
  localparam int PRED_TAGE    = 2;     // TAGE for direction; the rest as bimodal

  localparam int AREG_W = $clog2(NUM_AREGS);
  localparam int PREG_W = $clog2(NUM_PREGS);
  localparam int ROB_W  = $clog2(ROB_DEPTH);
  localparam int LQ_W   = $clog2(LQ_DEPTH);
  localparam int SQ_W   = $clog2(SQ_DEPTH);
  localparam int CKPT_W = $clog2(NUM_CKPTS);
  localparam int RAS_W  = $clog2(RAS_DEPTH);

  // ---------------------------------------------------------------------------
  // Memory map
  // ---------------------------------------------------------------------------
  localparam logic [31:0] RESET_PC    = 32'h0000_0000;
  localparam int          RAM_BYTES   = 64 * 1024;      // code + data, at 0x0
  localparam logic [31:0] TOHOST_ADDR = 32'h1000_0000;  // store here ends the test
  localparam int          MEM_LATENCY = 1;              // default cycles from request to read data

  // ---------------------------------------------------------------------------
  // Basic types
  // ---------------------------------------------------------------------------
  typedef logic [XLEN-1:0]    word_t;
  typedef logic [AREG_W-1:0]  areg_t;
  typedef logic [PREG_W-1:0]  preg_t;
  typedef logic [ROB_W-1:0]   rob_idx_t;
  typedef logic [CKPT_W-1:0]  ckpt_id_t;
  typedef logic [GHR_LEN-1:0] ghr_t;      // bit 0 = the most recent branch, 1 = taken
  typedef logic [RAS_W-1:0]   ras_ptr_t;

  // Functional unit a uop is sent to.
  typedef enum logic [1:0] {
    FU_ALU = 2'd0,   // integer ops, branches, jumps, lui/auipc
    FU_MUL = 2'd1,
    FU_DIV = 2'd2,   // div, divu, rem, remu
    FU_LSU = 2'd3
  } fu_t;
  localparam int NUM_FUS = 4;

  // Execution units: unit f < NUM_FUS is the unit of fu_t f (unit 0 is ALU 0);
  // with WIDTH > 1, units NUM_FUS .. NUM_FUS + WIDTH - 2 are ALUs 1 .. WIDTH - 1.
  // See unit_of below for which ALU a uop goes to.
  function automatic int num_units(int width);
    return NUM_FUS + width - 1;
  endfunction

  // Operation within a unit. The meaning depends on fu_t; for FU_ALU branches
  // the condition comes from funct3 in decoded_t.
  typedef enum logic [3:0] {
    ALU_ADD, ALU_SUB, ALU_SLL, ALU_SLT, ALU_SLTU,
    ALU_XOR, ALU_SRL, ALU_SRA, ALU_OR,  ALU_AND,
    ALU_PASS_B                                  // lui: result = operand b
  } alu_op_t;

  // ---------------------------------------------------------------------------
  // Pipeline payloads
  // ---------------------------------------------------------------------------

  // Fetch -> decode
  // ghr and ras_ptr travel with every instruction so that a misprediction or a
  // flush can put fetch's history and return stack back as they were there.
  typedef struct packed {
    word_t    pc;
    word_t    insn;
    logic     pred_taken;
    word_t    pred_target;
    ghr_t     ghr;           // global history before this instruction
    ras_ptr_t ras_ptr;       // return-stack pointer after this instruction
  } fetch_pkt_t;

  // Decode -> rename (architectural register names)
  typedef struct packed {
    word_t      pc;
    word_t      insn;
    fu_t        fu;
    logic [3:0] op;          // alu_op_t for FU_ALU; unit-specific otherwise
    logic [2:0] funct3;      // branch condition, load/store size, mul/div variant
    areg_t      rs1, rs2, rd;
    logic       uses_rs1, uses_rs2, writes_rd;
    word_t      imm;
    logic       op1_is_pc;   // auipc, jal
    logic       op2_is_imm;
    logic       is_branch, is_jal, is_jalr;
    logic       is_load, is_store;
    logic       is_halt;     // ecall / ebreak
    logic       illegal;
    logic       pred_taken;
    word_t      pred_target;
    ghr_t       ghr;
    ras_ptr_t   ras_ptr;
  } decoded_t;

  // Rename -> dispatch -> issue queue / ROB / LSQ (physical register names)
  typedef struct packed {
    decoded_t  d;
    preg_t     prs1, prs2;
    logic      prs1_ready, prs2_ready;
    preg_t     prd;          // new physical destination
    preg_t     prd_old;      // previous mapping of rd, freed at commit
    rob_idx_t  rob_idx;
    ckpt_id_t  ckpt_id;      // branches and jumps: the checkpoint taken at rename
    logic [LQ_W-1:0] lq_idx;
    logic [SQ_W-1:0] sq_idx;
  } uop_t;

  // Common data bus: one result per bus per cycle (WIDTH buses).
  typedef struct packed {
    logic     valid;
    preg_t    prd;
    logic     writes_rd;
    rob_idx_t rob_idx;
    word_t    value;
  } cdb_t;

  // Branch / jump resolution from the ALU.
  typedef struct packed {
    logic     valid;
    rob_idx_t rob_idx;
    ckpt_id_t ckpt_id;
    logic     mispredict;
    logic     taken;
    word_t    pc;
    word_t    target;        // correct next PC
    logic     is_cond;       // conditional branch (enters the global history)
    ghr_t     ghr;           // fetch's history and return stack at the branch,
    ras_ptr_t ras_ptr;       // to restore on a misprediction
  } br_resolve_t;

  // Age, as distance from the ROB head: smaller is older. Wraps like the ROB.
  function automatic logic younger(rob_idx_t a, rob_idx_t b, rob_idx_t head);
    return rob_idx_t'(a - head) > rob_idx_t'(b - head);
  endfunction

  // Does this cycle's branch resolution kill the uop at ROB index idx?
  // It does if the branch mispredicted and the uop is younger: it was fetched
  // down the wrong path. Every block drops such uops in that same cycle, so
  // nothing from the wrong path is left the cycle after.
  function automatic logic br_kills(br_resolve_t br, rob_idx_t head, rob_idx_t idx);
    return br.valid && br.mispredict && younger(idx, br.rob_idx, head);
  endfunction

  // The unit a uop issues to. ALU uops are spread over the WIDTH ALUs by ROB
  // index (consecutive instructions go to different ALUs), except branches and
  // jumps, which all go to ALU 0: one branch resolves per cycle, as before.
  // Fixed when the uop is dispatched (its ROB index does not change), so each
  // ALU has its own select in the issue queue.
  function automatic int unit_of(uop_t u, int width);
    int k;
    if (u.d.fu != FU_ALU) return int'(u.d.fu);
    if (u.d.is_branch || u.d.is_jal || u.d.is_jalr) return int'(FU_ALU);
    k = int'(u.rob_idx) % width;
    return (k == 0) ? int'(FU_ALU) : NUM_FUS + k - 1;
  endfunction

  // ---------------------------------------------------------------------------
  // Memory interface (core <-> caches <-> memory)
  //
  // A request is accepted on a cycle where req.valid && req_ready. Every read
  // gets exactly one response, resp.valid with the data, some cycles later,
  // carrying the id the read was sent with. Responses may come back in any
  // order (the non-blocking D-cache answers a hit while an older miss waits);
  // the requester matches them by id. Writes get no response. The number of
  // cycles is not fixed: it is MEM_LATENCY without caches, and depends on hit
  // or miss with them. req_ready may depend on the request itself.
  //
  // The LSQ uses the load-queue slot as the id; fetch has one request in
  // flight and sends 0.
  // ---------------------------------------------------------------------------
  localparam int MEM_ID_W = LQ_W;
  typedef logic [MEM_ID_W-1:0] mem_id_t;

  typedef struct packed {
    logic       valid;
    word_t      addr;      // byte address; the low two bits are ignored
    logic       we;        // 1 = write
    logic [3:0] be;        // byte enables for writes
    word_t      wdata;
    mem_id_t    id;        // reads: returned with the response
  } mem_req_t;

  typedef struct packed {
    logic    valid;
    word_t   rdata;        // the whole aligned word; the requester selects bytes
    mem_id_t id;           // the read's id
  } mem_resp_t;

  // The instruction port answers with two words: rdata[0] is the word asked
  // for, rdata[1] the one after it. rdata[1] is meaningful only inside the
  // same 16-byte line (the I-cache answers 0 past the line's end); fetch only
  // uses it there, and only when WIDTH > 1.
  typedef struct packed {
    logic        valid;
    word_t [1:0] rdata;
    mem_id_t     id;
  } imem_resp_t;

  // ---------------------------------------------------------------------------
  // Caches and the memory behind them (CACHES = 1 in soc_top)
  //
  // The caches talk to main memory a line at a time, with the same handshake:
  // a request is accepted when valid && req_ready, a read gets one response
  // (the whole line) some cycles later, a write (a dirty line going back) gets
  // none. Addresses are line-aligned.
  // ---------------------------------------------------------------------------
  localparam int LINE_BYTES   = 16;                     // 4 words per line
  localparam int LINE_WORDS   = LINE_BYTES / 4;
  localparam int ICACHE_BYTES = 4096;                   // default sizes; soc_top parameters
  localparam int DCACHE_BYTES = 4096;
  localparam int DCACHE_MSHRS = 4;                      // lines missing at once
  localparam int MSHR_TARGETS = 4;                      // reads waiting on one missing line

  typedef logic [8*LINE_BYTES-1:0] line_t;              // word k in bits 32k+31..32k

  typedef struct packed {
    logic  valid;
    word_t addr;           // line-aligned byte address
    logic  we;             // 1 = write the whole line
    line_t wdata;
  } line_req_t;

  typedef struct packed {
    logic  valid;
    line_t rdata;
  } line_resp_t;

  // One retired instruction, for verification against the reference model.
  typedef struct packed {
    logic  valid;
    word_t pc;
    word_t insn;
    logic  rd_we;
    areg_t rd;
    word_t rd_val;
    logic  mem_we;
    word_t mem_addr;
    word_t mem_wdata;
  } commit_trace_t;

  // Performance counters (perf_counters.sv). Each cycle goes WIDTH times into
  // the c_* buckets (what each commit slot did) and WIDTH times into the d_*
  // buckets (what each dispatch slot did): each side adds up to WIDTH x cycles.
  typedef logic [31:0] count_t;

  // Cache counters (soc_top -> tb_top)
  typedef struct packed {
    count_t accesses;      // requests to cached addresses
    count_t misses;        // lines fetched from memory
    count_t joins;         // D-cache: accesses to a line already on its way (they join its MSHR)
    count_t writebacks;    // dirty lines written back (D-cache)
  } cache_stats_t;
  typedef struct packed {
    count_t cycles;
    // Events
    count_t loads, stores;        // committed
    count_t branches;             // committed branches and jumps
    count_t mispredicts;          // ... that had been mispredicted
    count_t flushes;              // load-ordering violations
    count_t rob_occ;              // sum over cycles of entries in the ROB
    // Commit slot
    count_t c_commit;             // an instruction committed
    count_t c_flush;              // a violated load: flushed (now, or next cycle from the head)
    count_t c_empty;              // the ROB has no more entries
    count_t c_group;              // a group rule: one store, one branch trained, no load after a store
    count_t c_load, c_store;      // the head is waiting: for a load's value,
    count_t c_mul, c_div, c_alu;  // a store's address, or a result
    // Dispatch slot
    count_t d_disp;               // an instruction went into the ROB (right path or not)
    count_t d_recover;            // a misprediction or flush this cycle
    count_t d_rob, d_iq;          // the ROB, the issue queue,
    count_t d_lq, d_sq;           // the load queue or the store queue is full
    count_t d_group;              // rename: a branch or jump ahead of it in the group
    count_t d_preg, d_ckpt;       // rename: no free register, no free checkpoint
    count_t d_refill;             // nothing to dispatch since a redirect
    count_t d_fetch;              // nothing to dispatch otherwise (instruction memory)
  } perf_t;

endpackage
