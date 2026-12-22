// soc_top.sv
// The core plus its memory, for the simulation testbench.
//
//   CACHES = 0:  core --imem/dmem--> mem_model
//   CACHES = 1:  core --imem--> icache --line--> line_mem
//                core --dmem--> dcache --line--> line_mem
//
// Memory answers MEM_LAT cycles after a request either way, and is g_mem.u_mem
// in both, so the testbench loads it the same way. The core's uncached port
// goes to uc_dev (uncached RAM and two I/O registers). A store to TOHOST_ADDR
// ends the program; the value stored is the exit code (0 = pass).

module soc_top
  import core_pkg::*;
#(
  parameter int MEM_LAT = MEM_LATENCY,   // cycles from request to read data
  parameter int PRED    = PRED_TAGE,     // branch predictor (core_pkg::PRED_*)
  parameter int CACHES   = 0,            // 1: I-cache and D-cache in front of memory
  parameter int IC_BYTES = ICACHE_BYTES,
  parameter int DC_BYTES = DCACHE_BYTES,
  parameter int MSHRS    = DCACHE_MSHRS, // D-cache misses at once (1: about blocking)
  parameter int WIDTH    = 2             // instructions fetched, renamed, dispatched and committed per cycle (1 or 2)
)(
  input  logic          clk,
  input  logic          rst,

  output logic          halt,
  output word_t         exit_code,
  output commit_trace_t [WIDTH-1:0] trace,  // slot 0 oldest
  output cache_stats_t  ic_stats,       // all zero without caches
  output cache_stats_t  dc_stats
);

  mem_req_t  imem_req,  dmem_req,  umem_req;
  logic      imem_req_ready, dmem_req_ready, umem_req_ready, umem_wack;
  imem_resp_t imem_resp;
  mem_resp_t  dmem_resp, umem_resp;

  core_top #(.PRED(PRED), .WIDTH(WIDTH)) u_core (
    .clk            (clk),
    .rst            (rst),
    .imem_req       (imem_req),
    .imem_req_ready (imem_req_ready),
    .imem_resp      (imem_resp),
    .dmem_req       (dmem_req),
    .dmem_req_ready (dmem_req_ready),
    .dmem_resp      (dmem_resp),
    .umem_req       (umem_req),
    .umem_req_ready (umem_req_ready),
    .umem_resp      (umem_resp),
    .umem_wack      (umem_wack),
    .trace          (trace)
  );

  uc_dev #(.LAT(MEM_LAT + 11)) u_uc (
    .clk       (clk),
    .rst       (rst),
    .req       (umem_req),
    .req_ready (umem_req_ready),
    .resp      (umem_resp),
    .wack      (umem_wack)
  );

  if (CACHES != 0) begin : g_mem
    line_req_t  ic_m_req,   dc_m_req;
    logic       ic_m_ready, dc_m_ready;
    line_resp_t ic_m_resp,  dc_m_resp;

    icache #(.BYTES(IC_BYTES)) u_icache (
      .clk         (clk),
      .rst         (rst),
      .req         (imem_req),
      .req_ready   (imem_req_ready),
      .resp        (imem_resp),
      .m_req       (ic_m_req),
      .m_req_ready (ic_m_ready),
      .m_resp      (ic_m_resp),
      .stats       (ic_stats)
    );

    dcache #(.BYTES(DC_BYTES), .MSHRS(MSHRS)) u_dcache (
      .clk         (clk),
      .rst         (rst),
      .req         (dmem_req),
      .req_ready   (dmem_req_ready),
      .resp        (dmem_resp),
      .m_req       (dc_m_req),
      .m_req_ready (dc_m_ready),
      .m_resp      (dc_m_resp),
      .stats       (dc_stats)
    );

    line_mem #(.BYTES(RAM_BYTES), .LATENCY(MEM_LAT)) u_mem (
      .clk         (clk),
      .rst         (rst),
      .i_req       (ic_m_req),
      .i_req_ready (ic_m_ready),
      .i_resp      (ic_m_resp),
      .d_req       (dc_m_req),
      .d_req_ready (dc_m_ready),
      .d_resp      (dc_m_resp)
    );
  end else begin : g_mem
    mem_model #(.BYTES(RAM_BYTES), .LATENCY(MEM_LAT)) u_mem (
      .clk         (clk),
      .rst         (rst),
      .i_req       (imem_req),
      .i_req_ready (imem_req_ready),
      .i_resp      (imem_resp),
      .d_req       (dmem_req),
      .d_req_ready (dmem_req_ready),
      .d_resp      (dmem_resp)
    );
    assign ic_stats = '0;
    assign dc_stats = '0;
  end

  // Test exit: a store to TOHOST_ADDR
  always_ff @(posedge clk) begin
    if (rst) begin
      halt      <= 1'b0;
      exit_code <= '0;
    end else if (umem_req.valid && umem_req_ready && umem_req.we && umem_req.addr == TOHOST_ADDR) begin
      halt      <= 1'b1;
      exit_code <= umem_req.wdata;
    end
  end

endmodule
