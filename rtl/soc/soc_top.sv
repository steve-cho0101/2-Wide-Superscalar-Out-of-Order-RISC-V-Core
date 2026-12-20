// soc_top.sv
// The core plus its memory. Used by the simulation testbench.
//
//   core --imem--> [I-cache, planned] --> mem_model instruction port
//   core --dmem--> [D-cache, planned] --> mem_model data port
//
// Memory map (core_pkg):
//   0x0000_0000 .. RAM_BYTES-1   RAM, code and data
//   TOHOST_ADDR                  a store here ends the program; the stored
//                                value is the exit code (0 = pass)

module soc_top
  import core_pkg::*;
#(
  parameter int MEM_LAT = MEM_LATENCY,   // cycles from request to read data
  parameter int PRED    = PRED_TAGE      // branch predictor (core_pkg::PRED_*)
)(
  input  logic          clk,
  input  logic          rst,

  output logic          halt,
  output word_t         exit_code,
  output commit_trace_t trace
);

  mem_req_t  imem_req,  dmem_req;
  logic      imem_req_ready, dmem_req_ready;
  mem_resp_t imem_resp, dmem_resp;

  core_top #(.PRED(PRED)) u_core (
    .clk            (clk),
    .rst            (rst),
    .imem_req       (imem_req),
    .imem_req_ready (imem_req_ready),
    .imem_resp      (imem_resp),
    .dmem_req       (dmem_req),
    .dmem_req_ready (dmem_req_ready),
    .dmem_resp      (dmem_resp),
    .trace          (trace)
  );

  // TODO (caches roadmap step): insert icache and dcache between the core and memory.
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

  // Test exit: a store to TOHOST_ADDR
  always_ff @(posedge clk) begin
    if (rst) begin
      halt      <= 1'b0;
      exit_code <= '0;
    end else if (dmem_req.valid && dmem_req_ready && dmem_req.we && dmem_req.addr == TOHOST_ADDR) begin
      halt      <= 1'b1;
      exit_code <= dmem_req.wdata;
    end
  end

endmodule
