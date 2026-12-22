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
//   WIDTH               instructions fetched, renamed, dispatched and committed
//                       per cycle (make sim WIDTH=1)
//
// Trace line format (scripts/iss.py writes the same):
//   <pc> <insn>[ x<rd>=<value>][ mem[<addr>]=<data>]
//
// At the end it prints the performance counters (rtl/perf_counters.sv) as they
// were when the store to TOHOST committed, so they cover exactly the program:
// where the commit and dispatch slots (WIDTH per cycle each) went, as a share
// of the slots, and one "PERF key=value ..." line for scripts/perf_table.py.
// It also counts fetch packets (read from fetch's signals; nothing in the core
// counts them): how many held two instructions, and why the others held one.

module tb_top
  import core_pkg::*;
#(
  parameter int MEM_LAT = core_pkg::MEM_LATENCY,
  parameter int PRED     = core_pkg::PRED_TAGE,
  parameter int CACHES   = 0,
  parameter int IC_BYTES = core_pkg::ICACHE_BYTES,
  parameter int DC_BYTES = core_pkg::DCACHE_BYTES,
  parameter int MSHRS    = core_pkg::DCACHE_MSHRS,
  parameter int WIDTH    = 2
);

  logic          clk;
  logic          rst;
  logic          halt;
  word_t         exit_code;
  commit_trace_t [WIDTH-1:0] trace;
  cache_stats_t  ic_stats, dc_stats;

  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  soc_top #(.MEM_LAT(MEM_LAT), .PRED(PRED), .CACHES(CACHES), .IC_BYTES(IC_BYTES),
            .DC_BYTES(DC_BYTES), .MSHRS(MSHRS), .WIDTH(WIDTH)) dut (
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
  longint last_n;         // instructions that committed with it, before it (WIDTH > 1)
  logic   to_host;        // it commits this cycle
  // Fetch packets kept, until the program ends: of two instructions; of one
  // because the first was a branch or jump; because the second was in the
  // next line (WIDTH > 1; at WIDTH = 1 every packet is one instruction)
  longint f_pkt, f_two, f_ctrl, f_line;
  always_comb begin
    to_host = 1'b0;
    for (int k = 0; k < WIDTH; k++)
      if (trace[k].valid && trace[k].mem_we && trace[k].mem_addr == TOHOST_ADDR) to_host = 1'b1;
  end

  initial begin
    rst      = 1'b1;
    trace_fd = 0;
    cycles   = 0;
    retired  = 0;
    pf       = '0;
    ics      = '0;
    dcs      = '0;
    ended    = 1'b0;
    last_n   = 0;
    f_pkt    = 0;  f_two = 0;  f_ctrl = 0;  f_line = 0;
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

  // Share of the commit or dispatch slots: WIDTH of each per cycle
  function automatic string pct(count_t n, int per_cycle = 1);
    real slots;
    slots = real'(pf.cycles) * real'(per_cycle);
    return $sformatf("%0.1f%%", slots == 0.0 ? 0.0 : 100.0 * real'(n) / slots);
  endfunction
  function automatic string cpct(count_t n);
    return pct(n, WIDTH);
  endfunction

  task automatic report();
    count_t c_sum, d_sum;
    string  pred_name;
    pred_name = (PRED == PRED_NONE) ? "none" : (PRED == PRED_BIMODAL) ? "bimodal" : "tage";
    c_sum = pf.c_commit + pf.c_flush + pf.c_empty + pf.c_group + pf.c_load + pf.c_store + pf.c_mul +
            pf.c_div + pf.c_alu;
    d_sum = pf.d_disp + pf.d_recover + pf.d_rob + pf.d_iq + pf.d_lq + pf.d_sq + pf.d_fence + pf.d_group +
            pf.d_preg + pf.d_ckpt + pf.d_refill + pf.d_fetch;
    // The counters stop before the cycle the store to TOHOST commits; the trace
    // also has the instructions that committed in that cycle ahead of it.
    if (longint'(pf.c_commit) + last_n != retired)
      $fatal(1, "performance counters: %0d commits counted (+%0d in the last cycle), %0d in the trace",
             pf.c_commit, last_n, retired);
    if (c_sum != count_t'(WIDTH) * pf.cycles || d_sum != count_t'(WIDTH) * pf.cycles)
      $fatal(1, "performance counters: commit slots add up to %0d, dispatch slots to %0d, cycles %0d, width %0d",
             c_sum, d_sum, pf.cycles, WIDTH);

    $display("cycles=%0d retired=%0d IPC=%0.3f flushes=%0d branches=%0d mispredicts=%0d MPKI=%0.1f (memory latency %0d, predictor %s)",
             pf.cycles, retired, pf.cycles == 0 ? 0.0 : real'(retired) / real'(pf.cycles), pf.flushes,
             pf.branches, pf.mispredicts, retired == 0 ? 0.0 : 1000.0 * real'(pf.mispredicts) / real'(retired),
             MEM_LAT, pred_name);
    if (WIDTH == 1)
      $display("  commit slot:   commit %s, ROB empty %s, waiting for: load %s, store %s, mul %s, div %s, alu %s; flush %s",
               cpct(pf.c_commit), cpct(pf.c_empty), cpct(pf.c_load), cpct(pf.c_store), cpct(pf.c_mul),
               cpct(pf.c_div), cpct(pf.c_alu), cpct(pf.c_flush));
    else
      $display("  commit slots (%0d per cycle): commit %s, ROB empty %s, waiting for: load %s, store %s, mul %s, div %s, alu %s; flush %s, group rule %s",
               WIDTH, cpct(pf.c_commit), cpct(pf.c_empty), cpct(pf.c_load), cpct(pf.c_store), cpct(pf.c_mul),
               cpct(pf.c_div), cpct(pf.c_alu), cpct(pf.c_flush), cpct(pf.c_group));
    if (WIDTH == 1)
      $display("  dispatch slot: dispatch %s (%0d never committed), recovery %s, refill %s, fetch %s, full: ROB %s, IQ %s, LQ %s, SQ %s; fence %s, no register %s, no checkpoint %s",
               cpct(pf.d_disp), pf.d_disp - pf.c_commit, cpct(pf.d_recover), cpct(pf.d_refill), cpct(pf.d_fetch),
               cpct(pf.d_rob), cpct(pf.d_iq), cpct(pf.d_lq), cpct(pf.d_sq), cpct(pf.d_fence), cpct(pf.d_preg),
               cpct(pf.d_ckpt));
    else
      $display("  dispatch slots (%0d per cycle): dispatch %s (%0d never committed), recovery %s, refill %s, fetch %s, full: ROB %s, IQ %s, LQ %s, SQ %s; fence %s, no register %s, no checkpoint %s, branch ahead in group %s",
               WIDTH, cpct(pf.d_disp), pf.d_disp - pf.c_commit, cpct(pf.d_recover), cpct(pf.d_refill), cpct(pf.d_fetch),
               cpct(pf.d_rob), cpct(pf.d_iq), cpct(pf.d_lq), cpct(pf.d_sq), cpct(pf.d_fence), cpct(pf.d_preg),
               cpct(pf.d_ckpt), cpct(pf.d_group));
    $display("  %0d loads, %0d stores; ROB holds %0.1f on average",
             pf.loads, pf.stores, pf.cycles == 0 ? 0.0 : real'(pf.rob_occ) / real'(pf.cycles));
    if (WIDTH > 1)
      $display("  fetch: %0d packets, %0.1f%% of two instructions; of one: %0.1f%% after a branch or jump, %0.1f%% at a line end",
               f_pkt, f_pkt == 0 ? 0.0 : 100.0 * real'(f_two) / real'(f_pkt),
               f_pkt == 0 ? 0.0 : 100.0 * real'(f_ctrl) / real'(f_pkt),
               f_pkt == 0 ? 0.0 : 100.0 * real'(f_line) / real'(f_pkt));
    if (CACHES != 0)
      $display("  I-cache (%0d B): %0d accesses, %0d misses (%0.2f%%); D-cache (%0d B, %0d MSHRs): %0d accesses, %0d misses (%0.2f%%), %0d joined a miss, %0d writebacks",
               IC_BYTES, ics.accesses, ics.misses,
               ics.accesses == 0 ? 0.0 : 100.0 * real'(ics.misses) / real'(ics.accesses),
               DC_BYTES, MSHRS, dcs.accesses, dcs.misses,
               dcs.accesses == 0 ? 0.0 : 100.0 * real'(dcs.misses) / real'(dcs.accesses), dcs.joins, dcs.writebacks);
    $display("PERF width=%0d lat=%0d pred=%0d caches=%0d mshrs=%0d ic_bytes=%0d dc_bytes=%0d ic_acc=%0d ic_miss=%0d dc_acc=%0d dc_miss=%0d dc_join=%0d dc_wb=%0d cycles=%0d retired=%0d loads=%0d stores=%0d branches=%0d mispredicts=%0d flushes=%0d rob_occ=%0d c_commit=%0d c_flush=%0d c_empty=%0d c_group=%0d c_load=%0d c_store=%0d c_mul=%0d c_div=%0d c_alu=%0d d_disp=%0d d_recover=%0d d_rob=%0d d_iq=%0d d_lq=%0d d_sq=%0d d_fence=%0d d_group=%0d d_preg=%0d d_ckpt=%0d d_refill=%0d d_fetch=%0d f_pkt=%0d f_two=%0d f_ctrl=%0d f_line=%0d",
             WIDTH, MEM_LAT, PRED, CACHES, MSHRS, IC_BYTES, DC_BYTES, ics.accesses, ics.misses, dcs.accesses, dcs.misses,
             dcs.joins, dcs.writebacks, pf.cycles, retired, pf.loads, pf.stores, pf.branches, pf.mispredicts, pf.flushes,
             pf.rob_occ, pf.c_commit, pf.c_flush, pf.c_empty, pf.c_group, pf.c_load, pf.c_store, pf.c_mul, pf.c_div,
             pf.c_alu, pf.d_disp, pf.d_recover, pf.d_rob, pf.d_iq, pf.d_lq, pf.d_sq, pf.d_fence, pf.d_group, pf.d_preg,
             pf.d_ckpt, pf.d_refill, pf.d_fetch, f_pkt, f_two, f_ctrl, f_line);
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
        if (dut.u_core.u_fetch.keep) begin
          f_pkt <= f_pkt + 1;
          if (dut.u_core.u_fetch.two)                     f_two  <= f_two + 1;
          else if (WIDTH > 1 && dut.u_core.u_fetch.w0_ctrl) f_ctrl <= f_ctrl + 1;
          else if (WIDTH > 1)                              f_line <= f_line + 1;
        end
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
      // Every bus, and two buses never carry the same instruction.
      for (int b = 0; b < WIDTH; b++) begin
        automatic core_pkg::cdb_t c = dut.u_core.cdb[b];
        if (c.valid) begin
          automatic logic [core_pkg::ROB_W:0] off =
            {1'b0, core_pkg::rob_idx_t'(c.rob_idx - dut.u_core.u_rob.head_idx)};
          if (off >= dut.u_core.u_rob.tail - dut.u_core.u_rob.head)
            $fatal(1, "CDB %0d: result for ROB slot %0d, which holds no instruction (cycle %0d)",
                   b, c.rob_idx, cycles);
          if (c.writes_rd && c.prd != dut.u_core.u_rob.entries[c.rob_idx].prd)
            $fatal(1, "CDB %0d: result for p%0d, but ROB slot %0d is p%0d's (cycle %0d)", b, c.prd,
                   c.rob_idx, dut.u_core.u_rob.entries[c.rob_idx].prd, cycles);
          for (int b2 = 0; b2 < b; b2++)
            if (dut.u_core.cdb[b2].valid && dut.u_core.cdb[b2].rob_idx == c.rob_idx)
              $fatal(1, "CDB %0d and %0d: both carry ROB slot %0d (cycle %0d)", b2, b, c.rob_idx, cycles);
        end
      end

      // Likewise every checkpoint belongs to a branch in the ROB.
      if (dut.u_core.u_rob.empty)
        for (int c = 0; c < core_pkg::NUM_CKPTS; c++)
          if (dut.u_core.u_rename.ckpt_valid[c])
            $fatal(1, "rename: checkpoint %0d still taken with the ROB empty (cycle %0d)", c, cycles);

      // The store to TOHOST ends the program. It reaches memory (and raises
      // halt) a few cycles after it commits, so anything committing after it
      // is not part of the program, and it is not in the reference trace either.
      // Slots in program order; the ones after that store are not counted either.
      if (to_host) ended <= 1'b1;

      begin
        automatic bit     done_now = ended;
        automatic longint n = 0;
        for (int k = 0; k < WIDTH; k++) begin
          if (trace[k].valid && trace[k].mem_we && trace[k].mem_addr == TOHOST_ADDR) done_now = 1'b1;
          if (trace[k].valid && !done_now) begin
            n++;
            if (trace_fd != 0) begin
              $fwrite(trace_fd, "%08x %08x", trace[k].pc, trace[k].insn);
              if (trace[k].rd_we && trace[k].rd != 0)
                $fwrite(trace_fd, " x%0d=%08x", trace[k].rd, trace[k].rd_val);
              if (trace[k].mem_we)
                $fwrite(trace_fd, " mem[%08x]=%08x", trace[k].mem_addr, trace[k].mem_wdata);
              $fwrite(trace_fd, "\n");
            end
          end
        end
        retired <= retired + n;
        if (to_host && !ended) last_n <= n;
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
