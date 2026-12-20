// dcache.sv
// Data cache: direct-mapped, non-blocking, write-back, write-allocate.
//
// Toward the core (the LSQ) it has the same word interface as memory, with an
// id on each read; answers may come back in any order. Toward main memory it
// moves whole lines, in order.
//
//   hit:          a read answers the next cycle (if no other answer is queued
//                 ahead of it); a write goes into the line, which becomes dirty
//   miss:         the line gets an MSHR (miss status holding register) and its
//                 read is sent. The cache keeps taking requests meanwhile:
//                   - hits are served as usual (hit under miss)
//                   - a miss to another line gets another MSHR (miss under miss)
//                   - a miss to a line already missing joins its MSHR: a read
//                     waits there (up to MSHR_TARGETS of them), a write's bytes
//                     are kept there and merged when the line arrives
//   line arrives: the line, with the bytes written meanwhile, goes into the
//                 cache; every read waiting on it is answered, one per cycle
//                 through the answer queue
//   uncached:     addresses outside the RAM (TOHOST): a read answers 0, a
//                 write is dropped (soc_top sees it on the core side)
//
// The line being replaced is written back (if dirty) and invalidated when the
// MSHR is allocated, not when the new line arrives. Its write-back and the new
// line's read go into one queue toward memory, in that order, so a later miss
// to the old line reads it after it has been written back.
//
// req_ready depends on the request. It is low when:
//   - the request needs a new MSHR and none is free, or its index already has
//     an MSHR for another line (both would land in the same place)
//   - it is a read joining an MSHR that already has MSHR_TARGETS reads waiting
//   - a line arrives this cycle (it is being installed)
//
// Reads waiting on a missing line get the line as it is when it arrives, with
// every write accepted before then, including writes accepted after the read.
// The LSQ never lets that matter: a store reaches the cache only after it has
// committed, so a younger load cannot be waiting; and a load that read past an
// older store to the same bytes is flushed anyway (load_violation).
//
// The answer queue has 2^MEM_ID_W entries and never overflows: a requester
// keeps the ids of its reads in flight distinct, so no more than that many
// reads wait for an answer at once.
//
// With MSHRS = 1 the cache handles one miss at a time but still serves hits
// meanwhile: about what a blocking cache does, for comparison.
//
// TODO
//   [x] tags, valid and dirty bits, data lines; hit in one cycle
//   [x] MSHRs: miss under miss, hit under miss, reads and writes joining a miss
//   [x] answers out of order, by id; an answer queue for several at once
//   [ ] a write buffer for victims, so a write-back does not delay the fill

module dcache
  import core_pkg::*;
#(
  parameter int BYTES   = DCACHE_BYTES,
  parameter int MSHRS   = DCACHE_MSHRS,
  parameter int TARGETS = MSHR_TARGETS
)(
  input  logic         clk,
  input  logic         rst,

  // Core side (word)
  input  mem_req_t     req,
  output logic         req_ready,
  output mem_resp_t    resp,

  // Memory side (line)
  output line_req_t    m_req,
  input  logic         m_req_ready,
  input  line_resp_t   m_resp,

  output cache_stats_t stats
);

  localparam int LINES  = BYTES / LINE_BYTES;
  localparam int OFF_W  = $clog2(LINE_BYTES);
  localparam int IDX_W  = $clog2(LINES);
  localparam int TAG_W  = 32 - OFF_W - IDX_W;
  localparam int LN_W   = 32 - OFF_W;                  // line number: tag and index
  localparam int WS_W   = $clog2(LINE_WORDS);
  localparam int RQ     = 1 << MEM_ID_W;               // reads waiting for an answer, at most
  localparam int RQ_W   = $clog2(RQ);
  localparam int MQ     = 2 * MSHRS;                   // memory requests: a write-back and a read each
  localparam int MQ_W   = $clog2(MQ);
  localparam int MS_W   = (MSHRS > 1) ? $clog2(MSHRS) : 1;
  localparam int TG_W   = $clog2(TARGETS + 1);         // 0..TARGETS
  localparam int TI_W   = (TARGETS > 1) ? $clog2(TARGETS) : 1;

  initial begin
    if (LINES < 2 || (LINES & (LINES - 1)) != 0)
      $fatal(1, "dcache: BYTES must be a power of two, at least 2 lines (%0d bytes)", 2 * LINE_BYTES);
    if (MSHRS < 1 || (MSHRS & (MSHRS - 1)) != 0)
      $fatal(1, "dcache: MSHRS must be a power of two");
  end

  // ---- Lines -------------------------------------------------------------------------
  logic             valid [LINES];
  logic             dirty [LINES];
  logic [TAG_W-1:0] tags  [LINES];
  line_t            data  [LINES];

  // ---- MSHRs ---------------------------------------------------------------------------
  logic                  ms_v    [MSHRS];
  logic [LN_W-1:0]       ms_line [MSHRS];
  logic [LINE_BYTES-1:0] ms_mask [MSHRS];             // bytes written while missing
  line_t                 ms_data [MSHRS];             // ... and their values
  logic [TG_W-1:0]       ms_n    [MSHRS];             // reads waiting
  mem_id_t               ms_tid  [MSHRS][TARGETS];
  logic [WS_W-1:0]       ms_tws  [MSHRS][TARGETS];    // which word each one wants

  // ---- Queues --------------------------------------------------------------------------
  // Toward memory: write-backs and line reads, in order
  line_req_t       mq    [MQ];
  logic [MQ_W-1:0] mq_hd;
  logic [MQ_W:0]   mq_cnt;
  // Which MSHR each line read in flight belongs to (memory answers in order)
  logic [MS_W-1:0] fq    [1 << MS_W];                 // (2 entries when MSHRS = 1)
  logic [MS_W-1:0] fq_hd;
  logic [MS_W:0]   fq_cnt;
  // Answers toward the core
  mem_id_t         rq_id   [RQ];
  word_t           rq_data [RQ];
  logic [RQ_W-1:0] rq_hd;
  logic [RQ_W:0]   rq_cnt;

  // ---- Lookup of the incoming request -------------------------------------------------
  logic [IDX_W-1:0] idx;
  logic [TAG_W-1:0] tag;
  logic [LN_W-1:0]  ln;
  logic [WS_W-1:0]  ws;
  logic             cached, rd, hit, m_hit, idx_busy, m_free;
  logic [MS_W-1:0]  m_idx, m_new;
  logic             can, accept, filling;

  assign idx     = req.addr[OFF_W +: IDX_W];
  assign tag     = req.addr[31 -: TAG_W];
  assign ln      = req.addr[31:OFF_W];
  assign ws      = req.addr[2 +: WS_W];
  assign cached  = req.addr < RAM_BYTES;
  assign rd      = !req.we;
  assign hit     = valid[idx] && tags[idx] == tag;
  assign filling = m_resp.valid;

  always_comb begin
    m_hit    = 1'b0;
    idx_busy = 1'b0;
    m_idx    = '0;
    m_free   = 1'b0;
    m_new    = '0;
    for (int m = MSHRS - 1; m >= 0; m--) begin
      if (ms_v[m] && ms_line[m] == ln) begin
        m_hit = 1'b1;
        m_idx = MS_W'(m);
      end
      if (ms_v[m] && ms_line[m][IDX_W-1:0] == idx) idx_busy = 1'b1;
      if (!ms_v[m]) begin                             // backwards: the lowest free one wins
        m_free = 1'b1;
        m_new  = MS_W'(m);
      end
    end

    if (!cached || hit)                   can = 1'b1;
    else if (m_hit)                            can = !rd || ms_n[m_idx] < (TG_W)'(TARGETS);
    else                                       can = m_free && !idx_busy;
  end

  assign req_ready = can && !filling;
  assign accept    = req.valid && req_ready;

  // ---- Outputs ------------------------------------------------------------------------
  assign m_req      = (mq_cnt != 0) ? mq[mq_hd] : '0;
  assign resp.valid = (rq_cnt != 0);
  assign resp.id    = rq_id[rq_hd];
  assign resp.rdata = rq_data[rq_hd];

  function automatic word_t merge(word_t old, word_t wd, logic [3:0] be);
    for (int i = 0; i < 4; i++)
      if (be[i]) old[8*i +: 8] = wd[8*i +: 8];
    return old;
  endfunction

  // ---- State ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < LINES; i++) begin
        valid[i] <= 1'b0;
        dirty[i] <= 1'b0;
      end
      for (int m = 0; m < MSHRS; m++) ms_v[m] <= 1'b0;
      mq_hd  <= '0;
      mq_cnt <= '0;
      fq_hd  <= '0;
      fq_cnt <= '0;
      rq_hd  <= '0;
      rq_cnt <= '0;
      stats  <= '0;
    end else begin
      logic [RQ_W-1:0] r_hd;
      logic [RQ_W:0]   r_cnt;
      logic [MQ_W-1:0] q_hd;
      logic [MQ_W:0]   q_cnt;
      logic [MS_W-1:0] f_hd;
      logic [MS_W:0]   f_cnt;

      // Queues: what leaves this cycle
      r_hd  = rq_hd;
      r_cnt = rq_cnt;
      if (rq_cnt != 0) begin                          // the head answer goes out
        r_hd  = r_hd + 1'b1;
        r_cnt = r_cnt - 1'b1;
      end
      q_hd  = mq_hd;
      q_cnt = mq_cnt;
      if (mq_cnt != 0 && m_req_ready) begin           // the head request is taken
        q_hd  = q_hd + 1'b1;
        q_cnt = q_cnt - 1'b1;
      end
      f_hd  = fq_hd;
      f_cnt = fq_cnt;

      // ---- A line arrives: install it with the bytes written meanwhile, answer its reads
      if (filling) begin
        logic [MS_W-1:0]  m;
        logic [IDX_W-1:0] fi;
        line_t            l;
        m  = fq[fq_hd];
        f_hd  = f_hd + 1'b1;
        f_cnt = f_cnt - 1'b1;
        fi = ms_line[m][IDX_W-1:0];
        l  = m_resp.rdata;
        for (int b = 0; b < LINE_BYTES; b++)
          if (ms_mask[m][b]) l[8*b +: 8] = ms_data[m][8*b +: 8];
        data[fi]  <= l;
        tags[fi]  <= ms_line[m][LN_W-1 -: TAG_W];
        valid[fi] <= 1'b1;
        dirty[fi] <= (ms_mask[m] != '0);
        for (int t = 0; t < TARGETS; t++)
          if (TG_W'(t) < ms_n[m]) begin
            rq_id  [RQ_W'(r_hd + r_cnt[RQ_W-1:0])] <= ms_tid[m][t];
            rq_data[RQ_W'(r_hd + r_cnt[RQ_W-1:0])] <= l[32*ms_tws[m][t] +: 32];
            r_cnt = r_cnt + 1'b1;
          end
        ms_v[m] <= 1'b0;
      end

      // ---- A request (never in a cycle a line arrives)
      if (accept) begin
        if (!cached) begin
          if (rd) begin
            rq_id  [RQ_W'(r_hd + r_cnt[RQ_W-1:0])] <= req.id;
            rq_data[RQ_W'(r_hd + r_cnt[RQ_W-1:0])] <= '0;
            r_cnt = r_cnt + 1'b1;
          end
        end else begin
          stats.accesses <= stats.accesses + 1;
          if (hit) begin
            if (rd) begin
              rq_id  [RQ_W'(r_hd + r_cnt[RQ_W-1:0])] <= req.id;
              rq_data[RQ_W'(r_hd + r_cnt[RQ_W-1:0])] <= data[idx][32*ws +: 32];
              r_cnt = r_cnt + 1'b1;
            end else begin
              data[idx][32*ws +: 32] <= merge(data[idx][32*ws +: 32], req.wdata, req.be);
              dirty[idx]             <= 1'b1;
            end
          end else begin
            logic [MS_W-1:0] m;
            m = m_hit ? m_idx : m_new;
            if (m_hit) stats.joins <= stats.joins + 1;
            else begin
              stats.misses <= stats.misses + 1;
              // A new MSHR. The line it replaces goes now: written back if dirty
              ms_v[m]    <= 1'b1;
              ms_line[m] <= ln;
              ms_n[m]    <= '0;
              ms_mask[m] <= '0;
              if (valid[idx] && dirty[idx]) begin
                mq[MQ_W'(q_hd + q_cnt[MQ_W-1:0])] <= '{valid: 1'b1, we: 1'b1,
                                                       addr: {tags[idx], idx, OFF_W'(0)},
                                                       wdata: data[idx]};
                q_cnt = q_cnt + 1'b1;
                stats.writebacks <= stats.writebacks + 1;
              end
              valid[idx] <= 1'b0;
              mq[MQ_W'(q_hd + q_cnt[MQ_W-1:0])] <= '{valid: 1'b1, we: 1'b0,
                                                     addr: {ln, OFF_W'(0)}, wdata: '0};
              q_cnt = q_cnt + 1'b1;
              fq[MS_W'(f_hd + f_cnt[MS_W-1:0])] <= m;
              f_cnt = f_cnt + 1'b1;
            end
            if (rd) begin
              logic [TI_W-1:0] t;
              t = m_hit ? TI_W'(ms_n[m]) : '0;        // the next free target
              ms_tid[m][t] <= req.id;
              ms_tws[m][t] <= ws;
              ms_n[m] <= m_hit ? ms_n[m] + 1'b1 : TG_W'(1);
            end else begin
              for (int i = 0; i < 4; i++)
                if (req.be[i]) begin
                  ms_data[m][32*ws + 8*i +: 8] <= req.wdata[8*i +: 8];
                  ms_mask[m][4*ws + i]         <= 1'b1;
                end
            end
          end
        end
      end

      rq_hd  <= r_hd;
      rq_cnt <= r_cnt;
      mq_hd  <= q_hd;
      mq_cnt <= q_cnt;
      fq_hd  <= f_hd;
      fq_cnt <= f_cnt;
    end
  end

endmodule
