// dcache.sv
// Data cache: direct-mapped, blocking, write-back, write-allocate.
//
// Toward the core (the LSQ) it has the same word interface as memory, so the
// LSQ does not know it is there. Toward main memory it moves whole lines.
//
//   hit, read:   the word comes back the next cycle
//   hit, write:  the bytes are written into the line, which becomes dirty
//   miss:        req_ready goes low. If the line being replaced is dirty it is
//                written back first; then the new line is read, and the
//                request finishes (a read answers, a write merges its bytes)
//   uncached:    addresses outside the RAM (TOHOST): a read answers 0 the next
//                cycle, a write is dropped (soc_top sees it on the core side)
//
// Blocking means one miss at a time and nothing else meanwhile. The LSQ has
// at most one read in flight anyway; a non-blocking cache (MSHRs) is roadmap
// step 10.
//
// TODO
//   [x] tags, valid and dirty bits, data lines; hit in one cycle
//   [x] miss: write back a dirty victim, fill, finish the request
//   [ ] non-blocking (step 10): hits under a miss, several misses at once
//   [ ] a write buffer, so a dirty victim does not delay the fill

module dcache
  import core_pkg::*;
#(
  parameter int BYTES = DCACHE_BYTES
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

  localparam int LINES = BYTES / LINE_BYTES;
  localparam int OFF_W = $clog2(LINE_BYTES);
  localparam int IDX_W = $clog2(LINES);
  localparam int TAG_W = 32 - OFF_W - IDX_W;
  localparam int WS_W  = $clog2(LINE_WORDS);

  initial begin
    if (LINES < 2 || (LINES & (LINES - 1)) != 0)
      $fatal(1, "dcache: BYTES must be a power of two, at least 2 lines (%0d bytes)", 2 * LINE_BYTES);
  end

  logic             valid [LINES];
  logic             dirty [LINES];
  logic [TAG_W-1:0] tags  [LINES];
  line_t            data  [LINES];

  typedef enum logic [1:0] {
    IDLE,          // taking requests
    WB,            // writing the dirty victim back
    FILL,          // asking for the missing line
    WAIT           // waiting for it
  } state_t;
  state_t   state;
  mem_req_t pend;                      // the request that missed

  // ---- Lookup of the incoming request -------------------------------------------
  logic [IDX_W-1:0] idx;
  logic [TAG_W-1:0] tag;
  logic [WS_W-1:0]  ws;
  logic             cached, hit, accept;

  assign idx       = req.addr[OFF_W +: IDX_W];
  assign tag       = req.addr[31 -: TAG_W];
  assign ws        = req.addr[2 +: WS_W];
  assign cached    = req.addr < RAM_BYTES;
  assign hit       = valid[idx] && tags[idx] == tag;
  assign req_ready = (state == IDLE);
  assign accept    = req.valid && req_ready;

  logic [IDX_W-1:0] p_idx;
  logic [TAG_W-1:0] p_tag;
  logic [WS_W-1:0]  p_ws;
  assign p_idx = pend.addr[OFF_W +: IDX_W];
  assign p_tag = pend.addr[31 -: TAG_W];
  assign p_ws  = pend.addr[2 +: WS_W];

  function automatic word_t merge(word_t old, word_t wd, logic [3:0] be);
    for (int i = 0; i < 4; i++)
      if (be[i]) old[8*i +: 8] = wd[8*i +: 8];
    return old;
  endfunction

  // ---- Memory side ------------------------------------------------------------------
  always_comb begin
    m_req = '0;
    case (state)
      WB: begin
        m_req.valid = 1'b1;
        m_req.we    = 1'b1;
        m_req.addr  = {tags[p_idx], p_idx, OFF_W'(0)};
        m_req.wdata = data[p_idx];
      end
      FILL: begin
        m_req.valid = 1'b1;
        m_req.addr  = {pend.addr[31:OFF_W], OFF_W'(0)};
      end
      default: ;
    endcase
  end

  // ---- State ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (rst) begin
      state <= IDLE;
      pend  <= '0;
      resp  <= '0;
      stats <= '0;
      for (int i = 0; i < LINES; i++) begin
        valid[i] <= 1'b0;
        dirty[i] <= 1'b0;
      end
    end else begin
      resp.valid <= 1'b0;
      case (state)
        IDLE: if (accept) begin
          if (!cached) begin
            if (!req.we) begin
              resp.valid <= 1'b1;
              resp.rdata <= '0;
            end
          end else begin
            stats.accesses <= stats.accesses + 1;
            if (hit) begin
              if (req.we) begin
                data[idx][32*ws +: 32] <= merge(data[idx][32*ws +: 32], req.wdata, req.be);
                dirty[idx]             <= 1'b1;
              end else begin
                resp.valid <= 1'b1;
                resp.rdata <= data[idx][32*ws +: 32];
              end
            end else begin
              stats.misses <= stats.misses + 1;
              pend         <= req;
              if (valid[idx] && dirty[idx]) begin
                stats.writebacks <= stats.writebacks + 1;
                state            <= WB;
              end else begin
                state <= FILL;
              end
            end
          end
        end

        WB:   if (m_req_ready) state <= FILL;
        FILL: if (m_req_ready) state <= WAIT;

        WAIT: if (m_resp.valid) begin
          // Install the line; a write merges its bytes, a read answers
          line_t l;
          l = m_resp.rdata;
          if (pend.we) l[32*p_ws +: 32] = merge(l[32*p_ws +: 32], pend.wdata, pend.be);
          else begin
            resp.valid <= 1'b1;
            resp.rdata <= l[32*p_ws +: 32];
          end
          data[p_idx]  <= l;
          tags[p_idx]  <= p_tag;
          valid[p_idx] <= 1'b1;
          dirty[p_idx] <= pend.we;
          state        <= IDLE;
        end

        default: state <= IDLE;
      endcase
    end
  end

endmodule
