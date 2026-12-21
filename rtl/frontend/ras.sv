// ras.sv
// Return address stack. Fetch pushes pc + 4 for a call (jal/jalr with rd =
// x1/x5) and pops for a return (jalr with rs1 = x1/x5, rd not x1/x5). A jalr
// that is both is treated as a call.
//
// Circular: a ninth nested call overwrites the oldest entry. Every
// instruction carries the pointer after its push or pop, and a redirect
// restores it; entries overwritten on the wrong path are not (that costs a
// misprediction at worst).

module ras
  import core_pkg::*;
(
  input  logic     clk,
  input  logic     rst,

  input  logic     push,
  input  word_t    push_addr,
  input  logic     pop,
  output word_t    top,

  // Recovery
  output ras_ptr_t ptr,          // next free slot; the top is the slot below
  input  logic     restore,
  input  ras_ptr_t restore_ptr
);

  word_t    stack [RAS_DEPTH];
  ras_ptr_t p;

  assign ptr = p;
  assign top = stack[p - 1'b1];

  always_ff @(posedge clk) begin
    if (rst) begin
      p <= '0;
      for (int i = 0; i < RAS_DEPTH; i++) stack[i] <= '0;
    end else if (restore) begin
      p <= restore_ptr;
    end else if (push) begin
      stack[p] <= push_addr;
      p        <= p + 1'b1;
    end else if (pop) begin
      p <= p - 1'b1;
    end
  end

endmodule
