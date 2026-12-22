// uc_dev.sv
// What the core's uncached port (umem) reaches in the test system. The map is
// scripts/iss.py's:
//
//   0x4000_0000 + 0..UC_BYTES-1  uncached RAM
//   0x2000_0000  COUNT  R: how many reads of COUNT came before this one
//   0x2000_0004  SNAP   W: copy the RAM word at 0x4000_0000 into SNAP; R: SNAP
//   elsewhere           reads 0, writes are dropped (TOHOST: soc_top watches it)
//
// A RAM write takes effect LAT cycles after it is accepted; an I/O write
// (COUNT, SNAP) at once. So an I/O write can pass a RAM write still on its
// way, as on a real interconnect: only a FENCE between them orders them, and
// a SNAP after an unfenced RAM write can copy the old word. Every write is
// acknowledged (wack) when it has taken effect, in the order accepted.
//
// A read waits until every accepted write has taken effect (the port's rule),
// then answers LAT cycles later (RAM) or the next cycle (I/O). One read at a
// time; COUNT counts when its read is accepted.

module uc_dev
  import core_pkg::*;
#(
  parameter int LAT      = 12,
  parameter int UC_BYTES = 4096
)(
  input  logic      clk,
  input  logic      rst,

  input  mem_req_t  req,
  output logic      req_ready,
  output mem_resp_t resp,
  output logic      wack
);

  localparam logic [31:0] UC_BASE    = 32'h4000_0000;
  localparam logic [31:0] COUNT_ADDR = 32'h2000_0000;
  localparam logic [31:0] SNAP_ADDR  = 32'h2000_0004;
  localparam int          WORDS      = UC_BYTES / 4;
  localparam int          WQ         = 8;              // writes on their way

  word_t ram [WORDS];
  word_t count, snap;

  function automatic logic in_ram(word_t a);
    return a >= UC_BASE && a < UC_BASE + 32'(UC_BYTES);
  endfunction

  // Writes on their way, oldest first (a circular buffer)
  typedef struct packed {
    word_t       addr;
    logic [3:0]  be;
    word_t       wdata;
    logic        ram;         // a RAM write: takes effect when it leaves
    logic [31:0] due;
  } wr_t;
  wr_t         wq [WQ];
  logic [3:0]  wq_head, wq_n;
  logic [31:0] now;
  wr_t         w0;
  assign w0 = wq[wq_head[2:0]];

  logic        rd_busy;
  logic [31:0] rd_due;
  word_t       rd_data;
  mem_id_t     rd_id;

  assign req_ready = req.we ? (wq_n < 4'(WQ)) : (!rd_busy && wq_n == 0);

  always_ff @(posedge clk) begin
    if (rst) begin
      now     <= '0;
      count   <= '0;
      snap    <= '0;
      rd_busy <= 1'b0;
      resp    <= '0;
      wack    <= 1'b0;
      wq_head <= '0;
      wq_n    <= '0;
      for (int i = 0; i < WORDS; i++) ram[i] <= '0;
    end else begin
      now  <= now + 1;
      resp <= '0;
      wack <= 1'b0;

      // The oldest write takes effect when due (RAM) and is acknowledged
      if (wq_n != 0 && w0.due <= now) begin
        if (w0.ram)
          for (int b = 0; b < 4; b++)
            if (w0.be[b]) ram[(w0.addr - UC_BASE) >> 2][8*b +: 8] <= w0.wdata[8*b +: 8];
        wack    <= 1'b1;
        wq_head <= wq_head + 1'b1;
      end
      wq_n <= wq_n + 4'(req.valid && req_ready && req.we) - 4'(wq_n != 0 && w0.due <= now);

      if (req.valid && req_ready) begin
        if (req.we) begin
          // I/O takes effect now; RAM when it leaves the queue
          if ({req.addr[31:2], 2'b00} == SNAP_ADDR) snap <= ram[0];
          wq[3'(wq_head + wq_n)] <= '{addr: req.addr, be: req.be, wdata: req.wdata, ram: in_ram(req.addr),
                                     due: now + (in_ram(req.addr) ? 32'(LAT) : 32'd1)};
        end else begin
          rd_busy <= 1'b1;
          rd_id   <= req.id;
          rd_due  <= now + (in_ram(req.addr) ? 32'(LAT) : 32'd1);
          if (in_ram(req.addr))                          rd_data <= ram[(req.addr - UC_BASE) >> 2];
          else if ({req.addr[31:2], 2'b00} == COUNT_ADDR) begin rd_data <= count; count <= count + 1; end
          else if ({req.addr[31:2], 2'b00} == SNAP_ADDR)  rd_data <= snap;
          else                                           rd_data <= '0;
        end
      end

      if (rd_busy && rd_due <= now) begin
        resp    <= '{valid: 1'b1, rdata: rd_data, id: rd_id};
        rd_busy <= 1'b0;
      end
    end
  end

endmodule
