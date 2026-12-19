// ram_dp.sv
// Dual-port RAM: port A reads instructions, port B reads and writes data.
// Both ports read synchronously (data is valid the cycle after the request),
// like a typical SRAM macro. Addresses are byte addresses; the low two
// bits are ignored.

module ram_dp #(
  parameter int BYTES = 64 * 1024
)(
  input  logic        clk,

  // Port A: instruction fetch
  input  logic        a_en,
  input  logic [31:0] a_addr,
  output logic [31:0] a_rdata,

  // Port B: data
  input  logic        b_en,
  input  logic        b_we,
  input  logic [3:0]  b_be,
  input  logic [31:0] b_addr,
  input  logic [31:0] b_wdata,
  output logic [31:0] b_rdata
);

  localparam int WORDS  = BYTES / 4;
  localparam int ADDR_W = $clog2(WORDS);

  // Loaded by the testbench with $readmemh (one 32-bit word per line).
  logic [31:0] mem [WORDS];

  wire [ADDR_W-1:0] a_idx = a_addr[ADDR_W+1:2];
  wire [ADDR_W-1:0] b_idx = b_addr[ADDR_W+1:2];

  always_ff @(posedge clk) begin
    if (a_en) a_rdata <= mem[a_idx];
  end

  always_ff @(posedge clk) begin
    if (b_en) begin
      if (b_we) begin
        for (int i = 0; i < 4; i++)
          if (b_be[i]) mem[b_idx][8*i +: 8] <= b_wdata[8*i +: 8];
      end
      b_rdata <= mem[b_idx];
    end
  end

endmodule
