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
//   PRED                branch predictor: 0 none, 1 bimodal, 2 TAGE (make sim PRED=1)
//
// Trace line format (scripts/iss.py writes the same):
//   <pc> <insn>[ x<rd>=<value>][ mem[<addr>]=<data>]

module tb_top
  import core_pkg::*;
#(
  parameter int MEM_LAT = core_pkg::MEM_LATENCY,
  parameter int PRED    = core_pkg::PRED_TAGE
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

  soc_top #(.MEM_LAT(MEM_LAT), .PRED(PRED)) dut (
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
  longint flushes;        // load-ordering violations (each refetches from the load)
  longint branches;       // branches and jumps committed
  longint mispredicts;    // ... that had been mispredicted (direction or target)
  bit     ended;          // the store to TOHOST has committed: the program is over
  logic   to_host;        // this commit is that store
  assign to_host = trace.mem_we && trace.mem_addr == TOHOST_ADDR;

  initial begin
    rst      = 1'b1;
    trace_fd = 0;
    cycles   = 0;
    retired  = 0;
    flushes  = 0;
    branches    = 0;
    mispredicts = 0;
    ended    = 1'b0;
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
      if (dut.u_core.flush) flushes <= flushes + 1;
      if (dut.u_core.commit_ok && !ended &&
          (dut.u_core.commit_uop.d.is_branch || dut.u_core.commit_uop.d.is_jal ||
           dut.u_core.commit_uop.d.is_jalr)) begin
        branches <= branches + 1;
        if (dut.u_core.commit_br_mispredict) mispredicts <= mispredicts + 1;
      end

      // Every register rename handed out belongs to an instruction in the ROB.
      // With the ROB empty, none may be outstanding (a flush that loses
      // registers would otherwise only show up when the free list runs dry).
      if (dut.u_core.u_rob.empty &&
          dut.u_core.u_rename.u_free_list.head != dut.u_core.u_rename.u_free_list.cmt_head)
        $fatal(1, "free list: registers handed out with the ROB empty (cycle %0d)", cycles);

      // Every result on the CDB belongs to an instruction in the ROB, and names
      // that instruction's register. A wrong-path result that a unit failed to
      // drop usually does no visible harm (its ROB slot and register are not
      // reused yet when it arrives), so the trace comparison alone misses it.
      // In the mispredict cycle itself the wrong-path entries are still in the
      // ROB, so a broadcast then passes, as it should.
      if (dut.u_core.cdb.valid) begin
        automatic logic [core_pkg::ROB_W:0] off =
          {1'b0, core_pkg::rob_idx_t'(dut.u_core.cdb.rob_idx - dut.u_core.u_rob.head_idx)};
        if (off >= dut.u_core.u_rob.tail - dut.u_core.u_rob.head)
          $fatal(1, "CDB: result for ROB slot %0d, which holds no instruction (cycle %0d)",
                 dut.u_core.cdb.rob_idx, cycles);
        if (dut.u_core.cdb.writes_rd &&
            dut.u_core.cdb.prd != dut.u_core.u_rob.entries[dut.u_core.cdb.rob_idx].prd)
          $fatal(1, "CDB: result for p%0d, but ROB slot %0d is p%0d's (cycle %0d)", dut.u_core.cdb.prd,
                 dut.u_core.cdb.rob_idx, dut.u_core.u_rob.entries[dut.u_core.cdb.rob_idx].prd, cycles);
      end

      // Likewise every checkpoint belongs to a branch in the ROB.
      if (dut.u_core.u_rob.empty)
        for (int c = 0; c < core_pkg::NUM_CKPTS; c++)
          if (dut.u_core.u_rename.ckpt_valid[c])
            $fatal(1, "rename: checkpoint %0d still taken with the ROB empty (cycle %0d)", c, cycles);

      // The store to TOHOST ends the program. It reaches memory (and raises
      // halt) a few cycles after it commits, so anything committing after it
      // is not part of the program, and it is not in the reference trace either.
      if (trace.valid && to_host) ended <= 1'b1;

      if (trace.valid && !ended && !to_host) begin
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
        $display("cycles=%0d retired=%0d IPC=%0.3f flushes=%0d branches=%0d mispredicts=%0d MPKI=%0.1f (memory latency %0d, predictor %s)",
                 cycles, retired, cycles == 0 ? 0.0 : real'(retired) / real'(cycles), flushes,
                 branches, mispredicts, retired == 0 ? 0.0 : 1000.0 * real'(mispredicts) / real'(retired),
                 MEM_LAT, PRED == PRED_NONE ? "none" : PRED == PRED_BIMODAL ? "bimodal" : "tage");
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
