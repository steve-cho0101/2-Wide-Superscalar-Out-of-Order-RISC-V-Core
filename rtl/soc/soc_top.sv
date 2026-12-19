// soc_top.sv
// The core plus its memory. Used by the simulation testbench.
//
// Memory map (core_pkg):
//   0x0000_0000 .. RAM_BYTES-1   RAM, code and data
//   TOHOST_ADDR                  a store here ends the program; the stored
//                                value is the exit code (0 = pass)

module soc_top
  import core_pkg::*;
(
  input  logic          clk,
  input  logic          rst,

  output logic          halt,
  output word_t         exit_code,
  output commit_trace_t trace
);

  logic       imem_req;
  word_t      imem_addr, imem_rdata;
  logic       dmem_req, dmem_we;
  logic [3:0] dmem_be;
  word_t      dmem_addr, dmem_wdata, dmem_rdata;

  core_top u_core (
    .clk        (clk),
    .rst        (rst),
    .imem_req   (imem_req),
    .imem_addr  (imem_addr),
    .imem_rdata (imem_rdata),
    .dmem_req   (dmem_req),
    .dmem_we    (dmem_we),
    .dmem_be    (dmem_be),
    .dmem_addr  (dmem_addr),
    .dmem_wdata (dmem_wdata),
    .dmem_rdata (dmem_rdata),
    .trace      (trace)
  );

  wire dmem_is_ram    = dmem_addr < RAM_BYTES;
  wire dmem_is_tohost = dmem_addr == TOHOST_ADDR;

  ram_dp #(.BYTES(RAM_BYTES)) u_ram (
    .clk     (clk),
    .a_en    (imem_req),
    .a_addr  (imem_addr),
    .a_rdata (imem_rdata),
    .b_en    (dmem_req && dmem_is_ram),
    .b_we    (dmem_we),
    .b_be    (dmem_be),
    .b_addr  (dmem_addr),
    .b_wdata (dmem_wdata),
    .b_rdata (dmem_rdata)
  );

  always_ff @(posedge clk) begin
    if (rst) begin
      halt      <= 1'b0;
      exit_code <= '0;
    end else if (dmem_req && dmem_we && dmem_is_tohost) begin
      halt      <= 1'b1;
      exit_code <= dmem_wdata;
    end
  end

endmodule
