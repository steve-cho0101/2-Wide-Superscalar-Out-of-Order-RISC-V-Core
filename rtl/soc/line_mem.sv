// line_mem.sv
// Main memory behind the caches: like mem_model, but a request moves a whole
// line (LINE_BYTES). An instruction port (reads only, for the I-cache) and a
// data port (line reads and writes, for the D-cache).
//
// Each port accepts one request per cycle (req_ready is always 1; the caches
// do not rely on it) and returns a read LATENCY cycles later, in order. Reads
// and writes happen when the request is accepted. Addresses outside the RAM
// read as 0 and ignore writes.
//
// Storage is one 32-bit word per entry, as in mem_model, so the testbench
// loads a program into either with the same $readmemh.

module line_mem
  import core_pkg::*;
#(
  parameter int BYTES   = RAM_BYTES,
  parameter int LATENCY = MEM_LATENCY
)(
  input  logic       clk,
  input  logic       rst,

  input  line_req_t  i_req,
  output logic       i_req_ready,
  output line_resp_t i_resp,

  input  line_req_t  d_req,
  output logic       d_req_ready,
  output line_resp_t d_resp
);

  localparam int WORDS  = BYTES / 4;
  localparam int ADDR_W = $clog2(WORDS);
  localparam int OFF_W  = $clog2(LINE_BYTES);
  localparam int LW_W   = $clog2(LINE_WORDS);

  initial begin
    if (LATENCY < 1) $fatal(1, "line_mem: LATENCY must be at least 1");
  end

  logic [31:0] mem [WORDS];

  assign i_req_ready = 1'b1;
  assign d_req_ready = 1'b1;

  // Word k of the line holding addr
  function automatic logic [ADDR_W-1:0] widx(word_t addr, int k);
    return {addr[ADDR_W+1:OFF_W], LW_W'(k)};
  endfunction

  function automatic line_t read_line(word_t addr);
    line_t l;
    for (int k = 0; k < LINE_WORDS; k++)
      l[32*k +: 32] = (addr < BYTES) ? mem[widx(addr, k)] : '0;
    return l;
  endfunction

  // Writes
  always_ff @(posedge clk) begin
    if (d_req.valid && d_req.we && d_req.addr < BYTES)
      for (int k = 0; k < LINE_WORDS; k++)
        mem[widx(d_req.addr, k)] <= d_req.wdata[32*k +: 32];
  end

  // Reads: the line is read now and travels down a LATENCY-deep pipeline
  line_resp_t i_pipe [LATENCY];
  line_resp_t d_pipe [LATENCY];

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int k = 0; k < LATENCY; k++) begin
        i_pipe[k] <= '0;
        d_pipe[k] <= '0;
      end
    end else begin
      i_pipe[0].valid <= i_req.valid && !i_req.we;
      i_pipe[0].rdata <= read_line(i_req.addr);
      d_pipe[0].valid <= d_req.valid && !d_req.we;
      d_pipe[0].rdata <= read_line(d_req.addr);
      for (int k = 1; k < LATENCY; k++) begin
        i_pipe[k] <= i_pipe[k-1];
        d_pipe[k] <= d_pipe[k-1];
      end
    end
  end

  assign i_resp = i_pipe[LATENCY-1];
  assign d_resp = d_pipe[LATENCY-1];

endmodule
