// icache.sv
// Instruction cache: direct-mapped, blocking, read-only.
//
// Toward fetch it has the same interface as memory, so fetch does not know it
// is there: a word request, answered with that word and the next one in the
// line (0 past the line's end; core_pkg::imem_resp_t). Toward main memory it
// reads whole lines.
//
//   hit:   the two words come back the next cycle, so fetch (one request in
//          flight) gets one packet, up to two instructions, per cycle
//   miss:  req_ready goes low, the line is read, then the two words come
//          back and req_ready goes high again
//   outside the RAM: answers 0 the next cycle
//
// Nothing writes code, so the I-cache never has to be told about stores
// (no self-modifying code; fence.i is not supported).
//
// TODO
//   [x] tags, valid bits, data lines; hit in one cycle
//   [x] miss: fill, then answer
//   [ ] with more than one fetch in flight: hits under a miss, next-line prefetch

module icache
  import core_pkg::*;
#(
  parameter int BYTES = ICACHE_BYTES
)(
  input  logic         clk,
  input  logic         rst,

  // Core side (word)
  input  mem_req_t     req,
  output logic         req_ready,
  output imem_resp_t   resp,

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
      $fatal(1, "icache: BYTES must be a power of two, at least 2 lines (%0d bytes)", 2 * LINE_BYTES);
  end

  logic             valid [LINES];
  logic [TAG_W-1:0] tags  [LINES];
  line_t            data  [LINES];

  typedef enum logic [1:0] {
    IDLE,          // taking requests
    FILL,          // asking for the missing line
    WAIT           // waiting for it
  } state_t;
  state_t state;
  word_t   pend_addr;                  // the request that missed
  mem_id_t pend_id;

  logic [IDX_W-1:0] idx, p_idx;
  logic [TAG_W-1:0] tag, p_tag;
  logic [WS_W-1:0]  ws, p_ws;
  logic             cached, hit, accept;

  assign idx       = req.addr[OFF_W +: IDX_W];
  assign tag       = req.addr[31 -: TAG_W];
  assign ws        = req.addr[2 +: WS_W];
  assign cached    = req.addr < RAM_BYTES;
  assign hit       = valid[idx] && tags[idx] == tag;
  assign req_ready = (state == IDLE);
  assign accept    = req.valid && req_ready;

  assign p_idx = pend_addr[OFF_W +: IDX_W];
  assign p_tag = pend_addr[31 -: TAG_W];
  assign p_ws  = pend_addr[2 +: WS_W];

  // Word ws of a line and the one after it (0 past the end)
  function automatic logic [1:0][31:0] two_words(line_t l, logic [WS_W-1:0] w);
    two_words[0] = l[32*w +: 32];
    two_words[1] = (int'(w) == LINE_WORDS - 1) ? 32'd0 : l[32*(int'(w)+1) +: 32];
  endfunction

  always_comb begin
    m_req = '0;
    if (state == FILL) begin
      m_req.valid = 1'b1;
      m_req.addr  = {pend_addr[31:OFF_W], OFF_W'(0)};
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      state     <= IDLE;
      pend_addr <= '0;
      pend_id   <= '0;
      resp      <= '0;
      stats     <= '0;
      for (int i = 0; i < LINES; i++) valid[i] <= 1'b0;
    end else begin
      resp.valid <= 1'b0;
      case (state)
        IDLE: if (accept) begin
          resp.id <= req.id;
          if (!cached) begin
            resp.valid <= 1'b1;
            resp.rdata <= '0;
          end else begin
            stats.accesses <= stats.accesses + 1;
            if (hit) begin
              resp.valid <= 1'b1;
              resp.rdata <= two_words(data[idx], ws);
            end else begin
              stats.misses <= stats.misses + 1;
              pend_addr    <= req.addr;
              pend_id      <= req.id;
              state        <= FILL;
            end
          end
        end

        FILL: if (m_req_ready) state <= WAIT;

        WAIT: if (m_resp.valid) begin
          data[p_idx]  <= m_resp.rdata;
          tags[p_idx]  <= p_tag;
          valid[p_idx] <= 1'b1;
          resp.valid   <= 1'b1;
          resp.rdata   <= two_words(m_resp.rdata, p_ws);
          resp.id      <= pend_id;
          state        <= IDLE;
        end

        default: state <= IDLE;
      endcase
    end
  end

endmodule
