// prf.sv
// Physical register file: NUM_PREGS x 32 bits, written from the CDB.
// Physical register 0 is always zero (x0 maps to it).
//
// TODO
//   [ ] NUM_RD combinational read ports
//   [ ] one write port from the CDB (cdb.valid && cdb.writes_rd)
//   [ ] decide whether a read in the same cycle as the write sees the new value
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

  // TODO: replace these placeholders.
  always_comb for (int i = 0; i < NUM_RD; i++) rd_data[i] = '0;

endmodule
