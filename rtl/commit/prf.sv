// prf.sv
// Physical register file: NUM_PREGS x 32 bits, written from the CDBs (one
// write port per bus).
// Physical register 0 is always zero (x0 maps to it).
//
// A read of a register a CDB is writing this cycle returns the CDB value
// (bypass), so a uop woken by a broadcast can issue in that same cycle. Two
// buses never name the same register in a cycle.

module prf
  import core_pkg::*;
#(
  parameter int NUM_RD  = 2 * NUM_FUS + 1,  // two per unit + one per commit slot (trace)
  parameter int NUM_CDB = 1                 // write ports
)(
  input  logic  clk,
  input  logic  rst,

  input  preg_t rd_addr [NUM_RD],
  output word_t rd_data [NUM_RD],

  input  cdb_t [NUM_CDB-1:0] cdb
);

  word_t              regs [NUM_PREGS];
  logic [NUM_CDB-1:0] cdb_writes;   // bus b writes a register this cycle

  always_comb
    for (int b = 0; b < NUM_CDB; b++)
      cdb_writes[b] = cdb[b].valid && cdb[b].writes_rd && cdb[b].prd != '0;   // p0 stays 0

  // Write ports: one result per bus per cycle
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < NUM_PREGS; i++) regs[i] <= '0;   // matches the reference model
    end else begin
      for (int b = 0; b < NUM_CDB; b++)
        if (cdb_writes[b]) regs[cdb[b].prd] <= cdb[b].value;
    end
  end

  // Read ports, with bypass: a register being written this cycle returns the
  // new value, so a uop can issue in the same cycle its operand arrives.
  always_comb begin
    for (int i = 0; i < NUM_RD; i++) begin
      rd_data[i] = regs[rd_addr[i]];
      for (int b = 0; b < NUM_CDB; b++)
        if (cdb_writes[b] && rd_addr[i] == cdb[b].prd) rd_data[i] = cdb[b].value;
    end
  end

endmodule
