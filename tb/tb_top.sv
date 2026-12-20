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
//   CACHES              1: I-cache and D-cache in front of memory (make sim CACHES=1)
//   IC_BYTES, DC_BYTES  their sizes (make sim CACHES=1 ICACHE=256 DCACHE=256)
//   MSHRS               D-cache misses outstanding at once (make sim CACHES=1 MSHRS=1)
//
// Trace line format (scripts/iss.py writes the same):
//   <pc> <insn>[ x<rd>=<value>][ mem[<addr>]=<data>]
//
// At the end it prints the performance counters (rtl/perf_counters.sv) as they
// were when the store to TOHOST committed, so they cover exactly the program:
// where the commit slot and the dispatch slot went, as a share of the cycles,
// and one "PERF key=value ..." line for scripts/perf_table.py.

module tb_top
  import core_pkg::*;
#(
  parameter int MEM_LAT = core_pkg::MEM_LATENCY,
  parameter int PRED     = core_pkg::PRED_TAGE,
  parameter int CACHES   = 0,
  parameter int IC_BYTES = core_pkg::ICACHE_BYTES,
  parameter int DC_BYTES = core_pkg::DCACHE_BYTES,
  parameter int MSHRS    = core_pkg::DCACHE_MSHRS
);

  logic          clk;
  logic          rst;
  logic          halt;
  word_t         exit_code;
  commit_trace_t trace;
  cache_stats_t  ic_stats, dc_stats;

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  soc_top #(.MEM_LAT(MEM_LAT), .PRED(PRED), .CACHES(CACHES), .IC_BYTES(IC_BYTES),
            .DC_BYTES(DC_BYTES), .MSHRS(MSHRS)) dut (
    .clk       (clk),
    .rst       (rst),
    .halt      (halt),
    .exit_code (exit_code),
    .trace     (trace),
    .ic_stats  (ic_stats),
    .dc_stats  (dc_stats)
  );

  string  hex_file, trace_file;
  longint max_cycles;
  int     trace_fd;
  longint cycles;
  longint retired;
  perf_t  pf;             // the performance counters when the program ended
  cache_stats_t ics, dcs;  // ... and the caches'
  bit     ended;          // the store to TOHOST has committed: the program is over
  logic   to_host;        // this commit is that store
  assign to_host = trace.mem_we && trace.mem_addr == TOHOST_ADDR;

  initial begin
    rst      = 1'b1;
    trace_fd = 0;
    cycles   = 0;
    retired  = 0;
    pf       = '0;
    ics      = '0;
    dcs      = '0;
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

    $readmemh(hex_file, dut.g_mem.u_mem.mem);

    repeat (5) @(posedge clk);
    rst <= 1'b0;
  end

  function automatic string pct(count_t n);
    return $sformatf("%0.1f%%", pf.cycles == 0 ? 0.0 : 100.0 * real'(n) / real'(pf.cycles));
  endfunction

  task automatic report();
    count_t c_sum, d_sum;
    string  pred_name;
    pred_name = (PRED == PRED_NONE) ? "none" : (PRED == PRED_BIMODAL) ? "bimodal" : "tage";
    c_sum = pf.c_commit + pf.c_flush + pf.c_empty + pf.c_load + pf.c_store + pf.c_mul + pf.c_div + pf.c_alu;
    d_sum = pf.d_disp + pf.d_recover + pf.d_rob + pf.d_iq + pf.d_lq + pf.d_sq + pf.d_preg + pf.d_ckpt +
            pf.d_refill + pf.d_fetch;
    if (pf.c_commit != count_t'(retired))
      $fatal(1, "performance counters: %0d commits counted, %0d in the trace", pf.c_commit, retired);
    if (c_sum != pf.cycles || d_sum != pf.cycles)
      $fatal(1, "performance counters: commit slots add up to %0d, dispatch slots to %0d, cycles %0d",
             c_sum, d_sum, pf.cycles);

    $display("cycles=%0d retired=%0d IPC=%0.3f flushes=%0d branches=%0d mispredicts=%0d MPKI=%0.1f (memory latency %0d, predictor %s)",
             pf.cycles, retired, pf.cycles == 0 ? 0.0 : real'(retired) / real'(pf.cycles), pf.flushes,
             pf.branches, pf.mispredicts, retired == 0 ? 0.0 : 1000.0 * real'(pf.mispredicts) / real'(retired),
             MEM_LAT, pred_name);
    $display("  commit slot:   commit %s, ROB empty %s, waiting for: load %s, store %s, mul %s, div %s, alu %s; flush %s",
             pct(pf.c_commit), pct(pf.c_empty), pct(pf.c_load), pct(pf.c_store), pct(pf.c_mul),
             pct(pf.c_div), pct(pf.c_alu), pct(pf.c_flush));
    $display("  dispatch slot: dispatch %s (%0d never committed), recovery %s, refill %s, fetch %s, full: ROB %s, IQ %s, LQ %s, SQ %s; no register %s, no checkpoint %s",
             pct(pf.d_disp), pf.d_disp - pf.c_commit, pct(pf.d_recover), pct(pf.d_refill), pct(pf.d_fetch),
             pct(pf.d_rob), pct(pf.d_iq), pct(pf.d_lq), pct(pf.d_sq), pct(pf.d_preg), pct(pf.d_ckpt));
    $display("  %0d loads, %0d stores; ROB holds %0.1f on average",
             pf.loads, pf.stores, pf.cycles == 0 ? 0.0 : real'(pf.rob_occ) / real'(pf.cycles));
    if (CACHES != 0)
      $display("  I-cache (%0d B): %0d accesses, %0d misses (%0.2f%%); D-cache (%0d B, %0d MSHRs): %0d accesses, %0d misses (%0.2f%%), %0d joined a miss, %0d writebacks",
               IC_BYTES, ics.accesses, ics.misses,
               ics.accesses == 0 ? 0.0 : 100.0 * real'(ics.misses) / real'(ics.accesses),
               DC_BYTES, MSHRS, dcs.accesses, dcs.misses,
               dcs.accesses == 0 ? 0.0 : 100.0 * real'(dcs.misses) / real'(dcs.accesses), dcs.joins, dcs.writebacks);
    $display("PERF lat=%0d pred=%0d caches=%0d mshrs=%0d ic_bytes=%0d dc_bytes=%0d ic_acc=%0d ic_miss=%0d dc_acc=%0d dc_miss=%0d dc_join=%0d dc_wb=%0d cycles=%0d retired=%0d loads=%0d stores=%0d branches=%0d mispredicts=%0d flushes=%0d rob_occ=%0d c_commit=%0d c_flush=%0d c_empty=%0d c_load=%0d c_store=%0d c_mul=%0d c_div=%0d c_alu=%0d d_disp=%0d d_recover=%0d d_rob=%0d d_iq=%0d d_lq=%0d d_sq=%0d d_preg=%0d d_ckpt=%0d d_refill=%0d d_fetch=%0d",
             MEM_LAT, PRED, CACHES, MSHRS, IC_BYTES, DC_BYTES, ics.accesses, ics.misses, dcs.accesses, dcs.misses,
             dcs.joins, dcs.writebacks, pf.cycles, retired, pf.loads, pf.stores, pf.branches, pf.mispredicts, pf.flushes,
             pf.rob_occ, pf.c_commit, pf.c_flush, pf.c_empty, pf.c_load, pf.c_store, pf.c_mul, pf.c_div,
             pf.c_alu, pf.d_disp, pf.d_recover, pf.d_rob, pf.d_iq, pf.d_lq, pf.d_sq, pf.d_preg, pf.d_ckpt,
             pf.d_refill, pf.d_fetch);
  endtask

  always @(posedge clk) begin
    if (!rst) begin
      cycles <= cycles + 1;
      // Counters up to (not including) the cycle the store to TOHOST commits:
      // the same instructions as the trace
      if (!ended) begin
        pf  <= dut.u_core.perf;
        ics <= ic_stats;
        dcs <= dc_stats;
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
        report();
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
