// alu_tb.sv
// Unit test for the ALU. Run with: make unit UNIT=alu
//
// The same pattern works for any block: drive inputs, wait, compare outputs
// with expected values, count failures. Add a tb/unit/<block>_tb.sv per block.
//
// TODO
//   [ ] a case per alu_op_t, including shifts by 0 and 31 and signed compares
//   [ ] branches: each funct3, taken and not taken, correct and wrong prediction
//   [ ] jal / jalr link value and target (jalr clears bit 0)
//   [ ] random operands checked against a SystemVerilog model of the expected result

module alu_tb;
  import core_pkg::*;

  logic        clk;
  logic        rst;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic        in_valid, in_ready, out_valid;
  uop_t        uop;
  word_t       rs1_val, rs2_val;
  cdb_t        out;
  br_resolve_t br;

  alu dut (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (in_valid),
    .in_ready  (in_ready),
    .uop       (uop),
    .rs1_val   (rs1_val),
    .rs2_val   (rs2_val),
    .out_valid (out_valid),
    .out_ready (1'b1),
    .out       (out),
    .br_out    (br),
    .br_in     ('0)
  );

  int errors = 0;

  // Issue one ALU op and check the value that comes back.
  task automatic check_op(alu_op_t op, word_t a, word_t b, word_t expected, string name);
    uop             = '0;
    uop.d.fu        = FU_ALU;
    uop.d.op        = op;
    uop.d.writes_rd = 1'b1;
    uop.prd         = 6'd1;
    rs1_val         = a;
    rs2_val         = b;
    in_valid        = 1'b1;
    @(posedge clk);
    in_valid = 1'b0;
    // Wait for the result (adjust if the ALU latency changes).
    for (int i = 0; i < 4 && !out_valid; i++) @(posedge clk);
    if (!out_valid) begin
      $display("FAIL %s: no result", name);
      errors++;
    end else if (out.value !== expected) begin
      $display("FAIL %s: got %08x, expected %08x", name, out.value, expected);
      errors++;
    end
  endtask

  initial begin
    rst      = 1'b1;
    in_valid = 1'b0;
    uop      = '0;
    rs1_val  = '0;
    rs2_val  = '0;
    repeat (2) @(posedge clk);
    rst = 1'b0;
    @(posedge clk);

    check_op(ALU_ADD, 32'd2, 32'd3, 32'd5, "add");
    check_op(ALU_SUB, 32'd2, 32'd3, 32'hFFFF_FFFF, "sub");
    // TODO: more cases (see the list at the top)

    if (errors == 0) begin
      $display("PASS");
      $finish;
    end else begin
      $fatal(1, "%0d failure(s)", errors);
    end
  end

endmodule
