// lsq.sv
// Load queue and store queue, with speculative load bypassing.
//
// Both are circular buffers in program order (lap bit, like the ROB). The
// store queue has three pointers:
//
//     sq_head          sq_cmt               sq_tl
//        | committed,     | not committed:     |
//        | not in memory  | may be flushed     |
//
// Committing a store only moves sq_cmt, so commit never waits for memory;
// completed stores drain from sq_head when the port is free.
//
// A load goes as soon as it has its address, checking every older store:
//   - youngest match covering all its bytes -> forward that store's data
//   - match covering only some               -> wait until that store is in memory
//   - none                                   -> read memory
// Older stores with unknown addresses are skipped, and the load records which.
//
// When a store commits, a finished load that skipped it and overlaps it is
// marked violated; the ROB flushes from it when it reaches the head.
//
// Loads read memory several at a time, with their slot as the id. A slot is
// not reused until its read has answered (rd_out), so a late answer for a
// dropped load lands in a free slot and is overwritten at dispatch.
//
// Two ports, by address (core_pkg regions): cached addresses go to dmem,
// the rest to umem. A load from I/O goes only from the ROB head, once every
// older store has left: never down a wrong path, and never forwarded. Uncached
// writes not yet acknowledged are counted; mem_idle (no older store waiting,
// none unacknowledged) lets a FENCE dispatch.

module lsq
  import core_pkg::*;
#(
  parameter int WIDTH = 1                    // dispatches and commits per cycle
)(
  input  logic            clk,
  input  logic            rst,

  // Dispatch, up to WIDTH per cycle, slot 0 oldest. alloc_valid[k]: slot k is
  // a load or store and is dispatched. alloc_ready[k]: the loads and stores
  // among slots 0..k all fit (computed from the uops, not alloc_valid). In a
  // slot, loads get lq_tail + (loads in older slots), stores likewise.
  input  logic [WIDTH-1:0] alloc_valid,
  output logic [WIDTH-1:0] alloc_ready,
  input  uop_t [WIDTH-1:0] alloc_uop,
  output logic [LQ_W-1:0] lq_tail,
  output logic [SQ_W-1:0] sq_tail,

  // Execute (from the issue queue)
  input  logic            in_valid,
  output logic            in_ready,
  input  uop_t            uop,
  input  word_t           rs1_val,
  input  word_t           rs2_val,

  // Result (loads write a register; stores just mark completion)
  output logic            out_valid,
  input  logic            out_ready,
  output cdb_t            out,

  // Commit
  input  logic            commit_store,
  input  logic [$clog2(WIDTH+1)-1:0] commit_loads,  // loads committing this cycle
  output logic            store_commit_ready,
  output logic            commit_store_valid,   // for the commit trace
  output word_t           commit_store_addr,
  output word_t           commit_store_data,
  output logic [WIDTH-1:0] load_violation,     // bit j: the j-th oldest load read a stale value
  input  logic            flush,                // drop everything not committed

  input  br_resolve_t     br,                   // a misprediction drops younger entries
  input  rob_idx_t        rob_head,             // oldest uop in flight, for age comparisons

  // Data memory (or D-cache): request / response
  output mem_req_t        dmem_req,
  input  logic            dmem_req_ready,
  input  mem_resp_t       dmem_resp,

  // Uncached: request / response, write acknowledgements
  output mem_req_t        umem_req,
  input  logic            umem_req_ready,
  input  mem_resp_t       umem_resp,
  input  logic            umem_wack,

  output logic            mem_idle              // committed stores sent and acknowledged
);

  // ---- Entries --------------------------------------------------------------------
  typedef struct packed {
    logic          addr_ok;     // executed: addr and data known
    logic          sent;        // its done packet has been on the CDB
    word_t         addr;
    word_t         data;        // rs2, as is
    logic [2:0]    funct3;      // sb / sh / sw
    rob_idx_t      rob_idx;
  } sq_entry_t;

  typedef struct packed {
    logic          addr_ok;     // executed: addr known
    logic          issued;      // forwarded, or its memory read was sent
    logic          done;        // value known
    logic          sent;        // value has been on the CDB
    logic          violated;    // an older store wrote its bytes after it read them
    logic [SQ_DEPTH-1:0] skipped; // older stores (by slot) it went past with unknown address
    word_t         addr;
    word_t         value;
    logic [2:0]    funct3;      // lb / lh / lw / lbu / lhu
    logic          writes_rd;
    preg_t         prd;
    rob_idx_t      rob_idx;
    logic [SQ_W:0] sq_tail_at;  // store-queue tail at dispatch: older stores are before it
  } lq_entry_t;

  sq_entry_t     sq [SQ_DEPTH];
  lq_entry_t     lq [LQ_DEPTH];
  logic [SQ_W:0] sq_head;          // oldest store not yet in memory (with lap bit)
  logic [SQ_W:0] sq_cmt;           // oldest store not yet committed
  logic [SQ_W:0] sq_tl;
  logic [LQ_W:0] lq_head, lq_tl;   // oldest uncommitted load, next free

  logic            rd_out [LQ_DEPTH];  // the slot's memory read has not answered yet
  logic [15:0]     uc_wr;              // uncached writes not yet acknowledged

  // ---- Byte lanes -------------------------------------------------------------------
  // Bytes a 1/2/4-byte access touches within its word.
  function automatic logic [3:0] byte_mask(logic [2:0] f3, logic [1:0] off);
    case (f3[1:0])
      2'b00:   return 4'b0001 << off;
      2'b01:   return 4'b0011 << off;
      default: return 4'b1111;
    endcase
  endfunction

  // Store data repeated in every lane, so the byte enables alone pick the lane.
  function automatic word_t lanes(logic [2:0] f3, word_t d);
    case (f3[1:0])
      2'b00:   return {4{d[7:0]}};
      2'b01:   return {2{d[15:0]}};
      default: return d;
    endcase
  endfunction

  // A load's value from the word holding it: shift down, then sign or zero extend.
  function automatic word_t load_value(logic [2:0] f3, logic [1:0] off, word_t w);
    word_t s;
    s = w >> (8 * off);
    case (f3)
      3'b000:  return {{24{s[7]}},  s[7:0]};     // lb
      3'b001:  return {{16{s[15]}}, s[15:0]};    // lh
      3'b100:  return {24'b0, s[7:0]};           // lbu
      3'b101:  return {16'b0, s[15:0]};          // lhu
      default: return s;                         // lw
    endcase
  endfunction

  // Do two accesses touch a common byte?
  function automatic logic overlap(word_t a1, logic [2:0] f1, word_t a2, logic [2:0] f2);
    return (a1[31:2] == a2[31:2]) && ((byte_mask(f1, a1[1:0]) & byte_mask(f2, a2[1:0])) != 0);
  endfunction

  // Is load-queue slot i in use?
  function automatic logic lq_live(int i);
    logic [LQ_W:0] off;
    off = (LQ_W+1)'(i) - {1'b0, lq_head[LQ_W-1:0]};
    off[LQ_W] = 1'b0;                                       // distance from head, mod depth
    return off < (lq_tl - lq_head);
  endfunction

  // ---- Dispatch -------------------------------------------------------------------
  logic lq_full, sq_full;
  assign lq_full = (lq_tl[LQ_W] != lq_head[LQ_W]) && (lq_tl[LQ_W-1:0] == lq_head[LQ_W-1:0]);
  assign sq_full = (sq_tl[SQ_W] != sq_head[SQ_W]) && (sq_tl[SQ_W-1:0] == sq_head[SQ_W-1:0]);

  // How many loads and stores fit now (up to WIDTH). A load also waits for an
  // answer still due to the slot it would get.
  int lq_room, sq_room;
  always_comb begin
    logic [LQ_W:0] lp;
    logic          ok;
    lq_room = 0;
    ok      = 1'b1;
    for (int j = 0; j < WIDTH; j++) begin
      lp = lq_tl + (LQ_W+1)'(j);
      ok = ok && ((LQ_W+1)'(j) < (LQ_W+1)'(LQ_DEPTH) - (lq_tl - lq_head)) && !rd_out[lp[LQ_W-1:0]];
      if (ok) lq_room = lq_room + 1;
    end
    sq_room = 0;
    for (int j = 0; j < WIDTH; j++)
      if ((SQ_W+1)'(j) < (SQ_W+1)'(SQ_DEPTH) - (sq_tl - sq_head)) sq_room = sq_room + 1;
  end

  // From the uops, not alloc_valid: alloc_valid is computed from alloc_ready.
  always_comb begin
    int nl, ns;
    nl = 0;  ns = 0;
    for (int k = 0; k < WIDTH; k++) begin
      if (alloc_uop[k].d.is_load)  nl = nl + 1;
      if (alloc_uop[k].d.is_store) ns = ns + 1;
      alloc_ready[k] = (nl <= lq_room) && (ns <= sq_room);
    end
  end
  assign lq_tail     = lq_tl[LQ_W-1:0];
  assign sq_tail     = sq_tl[SQ_W-1:0];

  // ---- Execute: the entry already exists, so execute only fills it in -------------
  assign in_ready = 1'b1;

  word_t ex_addr;
  assign ex_addr = rs1_val + uop.d.imm;

  // ---- Commit -----------------------------------------------------------------------
  // A store: the oldest uncommitted one becomes completed.
  // Loads: the oldest ones leave; a violated one does not commit (the ROB
  // stops there, or flushes if it is the oldest).
  sq_entry_t sq_c, sq_h;
  assign sq_c               = sq[sq_cmt[SQ_W-1:0]];
  assign sq_h               = sq[sq_head[SQ_W-1:0]];
  assign store_commit_ready = 1'b1;
  assign commit_store_valid = commit_store;
  assign commit_store_addr  = sq_c.addr;
  // For the trace: the bytes the store writes (sb: 8 bits, sh: 16), zero-extended
  assign commit_store_data  = (sq_c.funct3[1:0] == 2'b00) ? {24'b0, sq_c.data[7:0]}  :
                              (sq_c.funct3[1:0] == 2'b01) ? {16'b0, sq_c.data[15:0]} : sq_c.data;
  always_comb begin
    logic [LQ_W:0] lp;
    for (int j = 0; j < WIDTH; j++) begin
      lp = lq_head + (LQ_W+1)'(j);
      load_violation[j] = ((LQ_W+1)'(j) < (lq_tl - lq_head)) && lq[lp[LQ_W-1:0]].violated;
    end
  end

  // ---- Loads: the oldest load with an address checks older stores ------------------
  logic                ld_found, ld_wait, ld_fwd, ld_mem;
  logic [LQ_W-1:0]     ld_pick;
  word_t               fwd_value;
  logic [SQ_DEPTH-1:0] ld_skipped;

  always_comb begin
    logic [LQ_W:0]   lp;
    logic [SQ_W:0]   sp;
    logic [SQ_W:0]   n_old;
    logic [3:0]      lmask, smask, match_mask;
    logic            match;
    sq_entry_t       st, match_st;
    lq_entry_t       ld;

    ld_found = 1'b0;
    ld_pick  = '0;
    for (int k = 0; k < LQ_DEPTH; k++) begin
      lp = lq_head + (LQ_W+1)'(k);
      if (!ld_found && (LQ_W+1)'(k) < (lq_tl - lq_head) &&
          lq[lp[LQ_W-1:0]].addr_ok && !lq[lp[LQ_W-1:0]].issued &&
          (!is_io(lq[lp[LQ_W-1:0]].addr) || (lq[lp[LQ_W-1:0]].rob_idx == rob_head && sq_head == sq_cmt))) begin
        ld_found = 1'b1;
        ld_pick  = lp[LQ_W-1:0];
      end
    end

    // Older stores, oldest first: from the store-queue head up to sq_tail_at
    ld         = lq[ld_pick];
    lmask      = byte_mask(ld.funct3, ld.addr[1:0]);
    n_old      = ld.sq_tail_at - sq_head;
    match      = 1'b0;
    match_mask = '0;
    match_st   = '0;
    ld_skipped = '0;
    for (int k = 0; k < SQ_DEPTH; k++) begin
      sp    = sq_head + (SQ_W+1)'(k);
      st    = sq[sp[SQ_W-1:0]];
      smask = byte_mask(st.funct3, st.addr[1:0]);
      if ((SQ_W+1)'(k) < n_old) begin
        if (!st.addr_ok) begin
          ld_skipped[sp[SQ_W-1:0]] = 1'b1;          // bypass it, speculatively
        end else if (st.addr[31:2] == ld.addr[31:2] && (smask & lmask) != 0) begin
          match      = 1'b1;                        // later (younger) matches win
          match_mask = smask;
          match_st   = st;
          // A store that writes every byte hides the older ones: skipping them is safe
          if ((lmask & ~smask) == 0) ld_skipped = '0;
        end
      end
    end

    // Forward only if the store wrote every byte the load reads; otherwise wait
    // until that store is in memory.
    ld_wait   = match && (lmask & ~match_mask) != 0;
    ld_fwd    = ld_found && !ld_wait && match;
    ld_mem    = ld_found && !ld_wait && !match;
    fwd_value = load_value(ld.funct3, ld.addr[1:0], lanes(match_st.funct3, match_st.data));
  end

  // ---- Memory port: a load read first, else drain a completed store ------------------
  // A full store queue drains first, so a stream of loads cannot keep stores
  // out forever. One request a cycle, to the port its address belongs to.
  logic     ld_want, st_drain, ld_req_fire, st_fire, req_uc, port_ready;
  mem_req_t req;
  assign ld_want     = ld_mem;
  assign st_drain    = (sq_head != sq_cmt) && (!ld_want || sq_full);
  assign req_uc      = !cacheable(st_drain ? sq_h.addr : lq[ld_pick].addr);
  assign port_ready  = req_uc ? umem_req_ready : dmem_req_ready;
  assign ld_req_fire = ld_want && !st_drain && port_ready;
  assign st_fire     = st_drain && port_ready;
  assign mem_idle    = (sq_head == sq_cmt) && (uc_wr == '0);

  always_comb begin
    req = '0;
    if (st_drain) begin
      req.valid = 1'b1;
      req.we    = 1'b1;
      req.addr  = sq_h.addr;
      req.be    = byte_mask(sq_h.funct3, sq_h.addr[1:0]);
      req.wdata = lanes(sq_h.funct3, sq_h.data);
    end else if (ld_want) begin
      req.valid = 1'b1;
      req.addr  = lq[ld_pick].addr;
      req.id    = ld_pick;
    end
    dmem_req = req_uc ? '0 : req;
    umem_req = req_uc ? req : '0;
  end

  // ---- To the CDB: a finished load first, else a store's done packet --------------
  logic            out_is_ld;
  logic [LQ_W-1:0] out_lq;
  logic [SQ_W-1:0] out_sq;

  always_comb begin
    logic [LQ_W:0] lp;
    logic [SQ_W:0] sp;
    logic          found_ld, found_st;

    found_ld = 1'b0;
    found_st = 1'b0;
    out_lq   = '0;
    out_sq   = '0;
    for (int k = 0; k < LQ_DEPTH; k++) begin
      lp = lq_head + (LQ_W+1)'(k);
      if (!found_ld && (LQ_W+1)'(k) < (lq_tl - lq_head) &&
          lq[lp[LQ_W-1:0]].done && !lq[lp[LQ_W-1:0]].sent) begin
        found_ld = 1'b1;
        out_lq   = lp[LQ_W-1:0];
      end
    end
    for (int k = 0; k < SQ_DEPTH; k++) begin
      sp = sq_cmt + (SQ_W+1)'(k);                 // completed stores have all been sent
      if (!found_st && (SQ_W+1)'(k) < (sq_tl - sq_cmt) &&
          sq[sp[SQ_W-1:0]].addr_ok && !sq[sp[SQ_W-1:0]].sent) begin
        found_st = 1'b1;
        out_sq   = sp[SQ_W-1:0];
      end
    end

    out_is_ld = found_ld;
    out_valid = found_ld || found_st;
    out       = '0;
    out.valid = out_valid;
    if (found_ld) begin
      out.writes_rd = lq[out_lq].writes_rd;
      out.prd       = lq[out_lq].prd;
      out.rob_idx   = lq[out_lq].rob_idx;
      out.value     = lq[out_lq].value;
    end else begin
      out.writes_rd = 1'b0;                       // a store wakes nothing
      out.rob_idx   = sq[out_sq].rob_idx;
    end
  end

  // ---- Misprediction: new tails -----------------------------------------------------
  // Count the entries that survive (older than the branch). They come first in
  // each queue, so the new tail is just past them. Completed stores (sq_head to
  // sq_cmt) are committed, so older than any branch.
  logic          recover;
  logic [LQ_W:0] lq_keep_tl;
  logic [SQ_W:0] sq_keep_tl;
  assign recover = br.valid && br.mispredict;

  always_comb begin
    logic [LQ_W:0] lp;
    logic [SQ_W:0] sp;
    lq_keep_tl = lq_head;
    for (int k = 0; k < LQ_DEPTH; k++) begin
      lp = lq_head + (LQ_W+1)'(k);
      if ((LQ_W+1)'(k) < (lq_tl - lq_head) && !younger(lq[lp[LQ_W-1:0]].rob_idx, br.rob_idx, rob_head))
        lq_keep_tl = lq_keep_tl + 1'b1;
    end
    sq_keep_tl = sq_cmt;
    for (int k = 0; k < SQ_DEPTH; k++) begin
      sp = sq_cmt + (SQ_W+1)'(k);
      if ((SQ_W+1)'(k) < (sq_tl - sq_cmt) && !younger(sq[sp[SQ_W-1:0]].rob_idx, br.rob_idx, rob_head))
        sq_keep_tl = sq_keep_tl + 1'b1;
    end
  end

  // ---- State ------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    logic [LQ_W:0] nl;   // loads and stores dispatched in older slots of the group
    logic [SQ_W:0] ns;
    if (rst) begin
      lq_head <= '0;
      lq_tl   <= '0;
      sq_head <= '0;
      sq_cmt  <= '0;
      sq_tl   <= '0;
      uc_wr   <= '0;
      for (int i = 0; i < LQ_DEPTH; i++) lq[i]     <= '0;
      for (int i = 0; i < LQ_DEPTH; i++) rd_out[i] <= 1'b0;
      for (int i = 0; i < SQ_DEPTH; i++) sq[i] <= '0;
    end else begin
      // The memory port runs on through a flush: a read already sent still
      // answers, and completed stores keep draining.
      if (ld_req_fire) rd_out[ld_pick] <= 1'b1;
      // Answers from either port (to different slots: one read per slot)
      for (int p = 0; p < 2; p++) begin
        automatic mem_resp_t r = (p == 0) ? dmem_resp : umem_resp;
        if (r.valid) begin
          rd_out[r.id] <= 1'b0;
          // To the load that sent it. If that load has been dropped, its slot is
          // outside the queue and nobody can have it until now (rd_out), so the
          // write is harmless: dispatch rewrites the whole entry.
          lq[r.id].done  <= 1'b1;
          lq[r.id].value <= load_value(lq[r.id].funct3, lq[r.id].addr[1:0], r.rdata);
        end
      end
      uc_wr <= uc_wr + 16'(st_fire && req_uc) - 16'(umem_wack);

      if (st_fire) begin
        sq[sq_head[SQ_W-1:0]] <= '0;
        sq_head               <= sq_head + 1'b1;
      end

      if (flush) begin
        // Everything not committed goes: all loads, the uncommitted stores
        lq_tl   <= lq_head;
        sq_tl   <= sq_cmt;
      end else begin
        // Dispatch, in slot order. A load's older stores include any store in
        // an older slot of the same group.
        nl = '0;  ns = '0;
        for (int k = 0; k < WIDTH; k++)
          if (alloc_valid[k] && alloc_ready[k]) begin
          if (alloc_uop[k].d.is_load) begin
            lq[lq_tail + nl[LQ_W-1:0]] <= '{addr_ok:    1'b0,
                             issued:     1'b0,
                             done:       1'b0,
                             sent:       1'b0,
                             violated:   1'b0,
                             skipped:    '0,
                             addr:       '0,
                             value:      '0,
                             funct3:     alloc_uop[k].d.funct3,
                             writes_rd:  alloc_uop[k].d.writes_rd,
                             prd:        alloc_uop[k].prd,
                             rob_idx:    alloc_uop[k].rob_idx,
                             sq_tail_at: sq_tl + ns};
            nl = nl + 1'b1;
          end else begin
            sq[sq_tail + ns[SQ_W-1:0]] <= '{addr_ok: 1'b0,
                             sent:    1'b0,
                             addr:    '0,
                             data:    '0,
                             funct3:  alloc_uop[k].d.funct3,
                             rob_idx: alloc_uop[k].rob_idx};
            ns = ns + 1'b1;
          end
          end
        lq_tl <= lq_tl + nl;
        sq_tl <= sq_tl + ns;

        // Execute. A wrong-path uop executing as its branch mispredicts writes
        // into a slot past the new tail; dispatch rewrites the whole entry before
        // it is used again, so it is not checked here.
        if (in_valid) begin
          if (uop.d.is_load) begin
            lq[uop.lq_idx].addr    <= ex_addr;
            lq[uop.lq_idx].addr_ok <= 1'b1;
          end else begin
            sq[uop.sq_idx].addr    <= ex_addr;
            sq[uop.sq_idx].data    <= rs2_val;
            sq[uop.sq_idx].addr_ok <= 1'b1;
          end
        end

        // Loads: forward, or send the read; either way remember what was skipped
        if (ld_fwd) begin
          lq[ld_pick].issued  <= 1'b1;
          lq[ld_pick].skipped <= ld_skipped;
          lq[ld_pick].done    <= 1'b1;
          lq[ld_pick].value   <= fwd_value;
        end
        if (ld_req_fire) begin
          lq[ld_pick].issued  <= 1'b1;
          lq[ld_pick].skipped <= ld_skipped;
        end

        // CDB
        if (out_valid && out_ready) begin
          if (out_is_ld) lq[out_lq].sent <= 1'b1;
          else           sq[out_sq].sent <= 1'b1;
        end

        // Store completion: check the finished loads that skipped this store
        if (commit_store) begin
          for (int i = 0; i < LQ_DEPTH; i++) begin
            if (lq_live(i) && lq[i].issued && lq[i].skipped[sq_cmt[SQ_W-1:0]] &&
                overlap(lq[i].addr, lq[i].funct3, sq_c.addr, sq_c.funct3))
              lq[i].violated <= 1'b1;
          end
          sq_cmt <= sq_cmt + 1'b1;
        end

        // Load commit: they leave the finished load buffer
        lq_head <= lq_head + (LQ_W+1)'(commit_loads);

        // Misprediction: drop the younger entries (dispatch is held back this
        // cycle, so these do not race an allocation). A read in flight for a
        // dropped load is ignored when it answers (see rd_out).
        if (recover) begin
          lq_tl <= lq_keep_tl;
          sq_tl <= sq_keep_tl;
        end
      end
    end
  end

endmodule
