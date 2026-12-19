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
  localparam int BHT_ENTRIES     = 256;  // 2-bit counters
  localparam int BTB_ENTRIES     = 64;
  localparam int RAS_DEPTH       = 8;

  localparam int AREG_W = $clog2(NUM_AREGS);
  localparam int PREG_W = $clog2(NUM_PREGS);
  localparam int ROB_W  = $clog2(ROB_DEPTH);
  localparam int LQ_W   = $clog2(LQ_DEPTH);
  localparam int SQ_W   = $clog2(SQ_DEPTH);
  localparam int CKPT_W = $clog2(NUM_CKPTS);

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

  // Functional unit a uop is sent to.
  typedef enum logic [1:0] {
    FU_ALU = 2'd0,   // integer ops, branches, jumps, lui/auipc
    FU_MUL = 2'd1,
    FU_DIV = 2'd2,   // div, divu, rem, remu
    FU_LSU = 2'd3
  } fu_t;
  localparam int NUM_FUS = 4;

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
  typedef struct packed {
    word_t pc;
    word_t insn;
    logic  pred_taken;
    word_t pred_target;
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

  // Common data bus: one result per cycle.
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
    logic     is_cond;       // conditional branch (updates the BHT)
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

  // ---------------------------------------------------------------------------
  // Memory interface (core <-> caches <-> memory)
  //
  // A request is accepted on a cycle where req.valid && req_ready. Every read
  // gets exactly one response, resp.valid with the data, some cycles later;
  // responses come back in the order the reads were accepted. Writes get no
  // response. The number of cycles is not fixed: it depends on MEM_LATENCY now,
  // and on hit or miss once caches exist.
  // ---------------------------------------------------------------------------
  typedef struct packed {
    logic       valid;
    word_t      addr;      // byte address; the low two bits are ignored
    logic       we;        // 1 = write
    logic [3:0] be;        // byte enables for writes
    word_t      wdata;
  } mem_req_t;

  typedef struct packed {
    logic  valid;
    word_t rdata;          // the whole aligned word; the requester selects bytes
  } mem_resp_t;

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

endpackage
