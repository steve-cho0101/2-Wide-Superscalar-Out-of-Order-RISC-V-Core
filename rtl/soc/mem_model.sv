// mem_model.sv
// Main memory for simulation: RAM_BYTES of storage with an instruction port
// and a data port, using the request/response interface in core_pkg.
//
// Each port accepts one request per cycle (req_ready is always 1) and returns
// read data LATENCY cycles later, in order, with the read's id. The
// instruction port returns two words, the one asked for and the next
// (core_pkg::imem_resp_t). With LATENCY = 1 it behaves like a
// plain synchronous RAM. Raise LATENCY to model slow DRAM, which is what makes
// the caches and out-of-order execution matter.
//
// Reads and writes happen at the moment the request is accepted, so requests
// on the data port see each other in order. Addresses outside the RAM read as
// 0 and ignore writes (soc_top handles TOHOST_ADDR).

module mem_model
  import core_pkg::*;
#(
  parameter int BYTES   = RAM_BYTES,
  parameter int LATENCY = MEM_LATENCY
)(
  input  logic      clk,
  input  logic      rst,

  // Instruction port (reads only)
  input  mem_req_t  i_req,
  output logic      i_req_ready,
  output imem_resp_t i_resp,

  // Data port
  input  mem_req_t  d_req,
  output logic      d_req_ready,
  output mem_resp_t d_resp
);

  localparam int WORDS  = BYTES / 4;
  localparam int ADDR_W = $clog2(WORDS);

  initial begin
    if (LATENCY < 1) $fatal(1, "mem_model: LATENCY must be at least 1");
  end

  // Loaded by the testbench with $readmemh (one 32-bit word per line).
  logic [31:0] mem [WORDS];

  wire [ADDR_W-1:0] i_idx    = i_req.addr[ADDR_W+1:2];
  wire [ADDR_W-1:0] d_idx    = d_req.addr[ADDR_W+1:2];
  wire              i_in_ram = i_req.addr < BYTES;
  wire              i_in_ram2 = i_req.addr + 32'd4 < BYTES;
  wire [ADDR_W-1:0] i_idx2   = i_idx + 1'b1;
  wire              d_in_ram = d_req.addr < BYTES;

  assign i_req_ready = 1'b1;
  assign d_req_ready = 1'b1;

  // Writes
  always_ff @(posedge clk) begin
    if (d_req.valid && d_req.we && d_in_ram) begin
      for (int i = 0; i < 4; i++)
        if (d_req.be[i]) mem[d_idx][8*i +: 8] <= d_req.wdata[8*i +: 8];
    end
  end

  // Reads: the data is read now and travels down a LATENCY-deep pipeline.
  imem_resp_t i_pipe [LATENCY];
  mem_resp_t d_pipe [LATENCY];

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int k = 0; k < LATENCY; k++) begin
        i_pipe[k] <= '0;
        d_pipe[k] <= '0;
      end
    end else begin
      i_pipe[0].valid <= i_req.valid && !i_req.we;
      i_pipe[0].rdata[0] <= i_in_ram  ? mem[i_idx]  : '0;
      i_pipe[0].rdata[1] <= i_in_ram2 ? mem[i_idx2] : '0;
      i_pipe[0].id    <= i_req.id;
      d_pipe[0].valid <= d_req.valid && !d_req.we;
      d_pipe[0].rdata <= d_in_ram ? mem[d_idx] : '0;
      d_pipe[0].id    <= d_req.id;
      for (int k = 1; k < LATENCY; k++) begin
        i_pipe[k] <= i_pipe[k-1];
        d_pipe[k] <= d_pipe[k-1];
      end
    end
  end

  assign i_resp = i_pipe[LATENCY-1];
  assign d_resp = d_pipe[LATENCY-1];

endmodule
