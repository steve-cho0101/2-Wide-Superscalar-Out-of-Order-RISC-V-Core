// prf.sv
// Physical register file: NUM_PREGS x 32 bits, written from the CDB.
// Physical register 0 is always zero (x0 maps to it).
//
// TODO
//   [x] NUM_RD combinational read ports
//   [x] one write port from the CDB (cdb.valid && cdb.writes_rd)
//   [x] decide whether a read in the same cycle as the write sees the new value
//       -> yes: the CDB value is bypassed to the read ports
//   [ ] 2*NUM_FUS read ports make this a large flop array with wide muxes;
//       check its size in Yosys and note it in docs/design-log.md

module prf
  import core_pkg::*;
#(
  parameter int NUM_RD = 2 * NUM_FUS + 1   // two per unit + one for the commit trace
)(
  input  logic  clk,
  input  logic  rst,

  input  preg_t rd_addr [NUM_RD],
  output word_t rd_data [NUM_RD],

  input  cdb_t  cdb
);

  word_t regs [NUM_PREGS];
  logic  cdb_writes;              // the CDB writes a register this cycle

  assign cdb_writes = cdb.valid && cdb.writes_rd && cdb.prd != '0;   // p0 stays 0

  // Write port: one result per cycle from the CDB
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < NUM_PREGS; i++) regs[i] <= '0;   // matches the reference model
    end else if (cdb_writes) begin
      regs[cdb.prd] <= cdb.value;
    end
  end

  // Read ports, with bypass: a register being written this cycle returns the
  // new value, so a uop can issue in the same cycle its operand arrives.
  always_comb begin
    for (int i = 0; i < NUM_RD; i++) begin
      if (cdb_writes && rd_addr[i] == cdb.prd)
        rd_data[i] = cdb.value;
      else
        rd_data[i] = regs[rd_addr[i]];
    end
  end

endmodule
