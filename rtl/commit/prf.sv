// prf.sv
// Physical register file: NUM_PREGS x 32 bits, written from the CDBs (one
// write port per bus).
// Physical register 0 is always zero (x0 maps to it).
//
// TODO
//   [x] NUM_RD combinational read ports
//   [x] one write port per CDB (cdb.valid && cdb.writes_rd); two buses never
//       name the same register in a cycle (two different instructions)
//   [x] decide whether a read in the same cycle as the write sees the new value
//       -> yes: the CDB value is bypassed to the read ports
//   [x] 2*NUM_FUS read ports make this a large flop array with wide muxes;
//       check its size in Yosys -> 32K cells with 9 read ports and 1 write
//       (1-wide), 43K with 12 and 2 (2-wide); docs/spec.md, Synthesis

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
