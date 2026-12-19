// tb_top.sv
// System testbench. Loads a program into RAM, runs the core until the
// program stores its exit code to TOHOST_ADDR, and writes one line per
// retired instruction to a trace file for comparison with the reference model.
//
// Plusargs
//   +HEX=<file>         program image, one 32-bit word per line (required)
//   +TRACE=<file>       write the commit trace here
//   +MAX_CYCLES=<n>     give up after n cycles (default 100000)
//   +WAVE               dump waves to wave.vcd
//
// Parameter
//   MEM_LAT             memory latency in cycles (make sim MEM_LATENCY=30)
//
// Trace line format (scripts/iss.py writes the same):
//   <pc> <insn>[ x<rd>=<value>][ mem[<addr>]=<data>]

module tb_top
  import core_pkg::*;
#(
  parameter int MEM_LAT = core_pkg::MEM_LATENCY
);

  logic          clk;
  logic          rst;
  logic          halt;
  word_t         exit_code;
  commit_trace_t trace;

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  soc_top #(.MEM_LAT(MEM_LAT)) dut (
    .clk       (clk),
    .rst       (rst),
    .halt      (halt),
    .exit_code (exit_code),
    .trace     (trace)
  );

  string  hex_file, trace_file;
  longint max_cycles;
  int     trace_fd;
  longint cycles;
  longint retired;

  initial begin
    rst      = 1'b1;
    trace_fd = 0;
    cycles   = 0;
    retired  = 0;
    if (!$value$plusargs("HEX=%s", hex_file))
      $fatal(1, "missing +HEX=<program.hex>");
    if (!$value$plusargs("MAX_CYCLES=%d", max_cycles))
      max_cycles = 100000;
    if ($value$plusargs("TRACE=%s", trace_file)) begin
      trace_fd = $fopen(trace_file, "w");
      if (trace_fd == 0) $fatal(1, "cannot open %s", trace_file);
    end
    if ($test$plusargs("WAVE")) begin
      $dumpfile("wave.vcd");
      $dumpvars(0, tb_top);
    end

    $readmemh(hex_file, dut.u_mem.mem);

    repeat (5) @(posedge clk);
    rst <= 1'b0;
  end

  always @(posedge clk) begin
    if (!rst) begin
      cycles <= cycles + 1;

      if (trace.valid) begin
        retired <= retired + 1;
        if (trace_fd != 0) begin
          $fwrite(trace_fd, "%08x %08x", trace.pc, trace.insn);
          if (trace.rd_we && trace.rd != 0)
            $fwrite(trace_fd, " x%0d=%08x", trace.rd, trace.rd_val);
          if (trace.mem_we)
            $fwrite(trace_fd, " mem[%08x]=%08x", trace.mem_addr, trace.mem_wdata);
          $fwrite(trace_fd, "\n");
        end
      end

      if (halt) begin
        $display("cycles=%0d retired=%0d IPC=%0.3f (memory latency %0d)", cycles, retired,
                 cycles == 0 ? 0.0 : real'(retired) / real'(cycles), MEM_LAT);
        if (trace_fd != 0) $fclose(trace_fd);
        if (exit_code == 0) begin
          $display("PASS");
          $finish;
        end else begin
          $fatal(1, "FAIL: exit code %0d", exit_code);
        end
      end

      if (cycles >= max_cycles) begin
        if (trace_fd != 0) $fclose(trace_fd);
        $fatal(1, "TIMEOUT after %0d cycles (%0d instructions retired)", cycles, retired);
      end
    end
  end

endmodule
