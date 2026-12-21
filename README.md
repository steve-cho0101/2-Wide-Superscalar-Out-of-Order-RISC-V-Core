# Tomasulo-based Out-of-Order Processor

An out-of-order RISC-V (RV32IM) CPU in SystemVerilog, based on Tomasulo's
algorithm with register renaming, a reorder buffer, branch prediction with
checkpoint recovery, and a load/store queue. Verified in simulation against a
reference model.

**Status: in progress.** The core runs programs end to end and matches the
reference model, with out-of-order execution, the load/store queue, the
multiplier, the divider, and branch prediction (TAGE, a return address stack,
and one-cycle recovery from rename checkpoints), caches with a non-blocking
D-cache, and synthesis numbers from Yosys. It is 2-wide superscalar by
default: it fetches, renames, dispatches and commits two instructions per
cycle, 1.4 to 1.5 times the IPC of the 1-wide core (`WIDTH=1`, still
available) on the longer programs, for 1.3 times the cells. See
[Superscalar](docs/spec.md#superscalar), the
[build steps](docs/spec.md#build-steps) and
[possible extensions](docs/spec.md#possible-extensions).

## Design

![Block diagram of the processor](docs/processor-diagram.svg?v=3)

Instructions are fetched, decoded and renamed in order, wait in the issue queue until
their operands are ready, execute out of order, and broadcast results on the common
data bus. The reorder buffer retires them in program order (thick lines). A
mispredicted branch (dashed lines) redirects fetch and restores the rename
checkpoint taken at that branch.

| Item | Choice |
|---|---|
| ISA | RV32IM |
| Pipeline | Fetch → decode → rename → dispatch → issue → execute → CDB → commit |
| Width | 2-wide: fetch, decode, rename, dispatch and commit two instructions per cycle; two ALUs, two CDBs (`WIDTH=1` for the scalar core) |
| Renaming | 64 physical registers, RAT + free list |
| ROB | 32 entries, in-order commit |
| Issue | Unified 16-entry issue queue, oldest-ready-first, one uop per unit per cycle |
| Units | Two ALUs (branches on the first), pipelined multiplier, iterative divider, load/store |
| Branches | TAGE (4 tagged tables over a bimodal base), BTB for `jalr`, return address stack; 4 checkpoints, 1-cycle recovery |
| Load/store | 8-entry load queue, 8-entry store queue, store-to-load forwarding, speculative load bypassing |
| Memory | Request/response interface with variable latency; main memory latency is a parameter |
| Caches | 4 KiB I-cache and D-cache (direct-mapped) in front of a line-wide memory, `CACHES=1`; the D-cache is write-back and non-blocking (4 MSHRs: hit under miss, miss under miss, answers out of order) |

Details: [docs/spec.md](docs/spec.md). Decisions and their reasons:
[docs/design-log.md](docs/design-log.md).

## Layout

```
rtl/
  core_pkg.sv        parameters and types shared by every block
  core_top.sv        connects the blocks
  perf_counters.sv   where the cycles go: commit and dispatch slots by cause
  frontend/          fetch, decode, branch predictor, return address stack
  rename/            rename (RAT, busy table, checkpoints), free list
  issue/             issue queue
  execute/           ALU, multiplier, divider, CDB arbiter
  memory/            load/store queue
  cache/             I-cache, D-cache
  commit/            reorder buffer, physical register file
  soc/               core + memory (word model, or caches + line memory; configurable
                     latency) + test exit address
tb/
  README.md          what each testbench checks
  tb_top.sv          runs a program, writes the commit trace, prints the counters
  unit/              unit testbenches
sw/
  common/            linker script, C startup
  tests/             test programs (.S and .c)
scripts/
  iss.py             reference model (in-order RV32IM simulator)
  compare_trace.py   compares core and reference traces
  gen_random.py      random test programs from a seed
  run_random.py      runs a range of random programs (make random)
  perf_table.py      IPC and stall tables over programs, latencies, predictors
  synth.py           Yosys synthesis: cells, SRAM bits, longest path per block
  bin2hex.py         program image for $readmemh
docs/                spec, design log, ISA reference, block diagram
```

## Running

Requires Verilator 5, a RISC-V GCC (`riscv64-unknown-elf-gcc`) and Python 3; `make synth` also needs Yosys and sv2v (`brew install yosys sv2v`).

```sh
make lint               # lint the RTL
make sw                 # build the test programs
make sim   TEST=smoke   # run a program on the core (add WAVE=1 for wave.vcd)
make check TEST=sum MEM_LATENCY=30   # same, with 30-cycle memory
make check TEST=sum MEM_LATENCY=30 CACHES=1   # ... with the I-cache and D-cache in front
make iss   TEST=smoke   # run it on the reference model
make check TEST=smoke   # both, then compare the traces
make test               # check every program (2-wide; add WIDTH=1 for the scalar core)
make random N=100       # 100 random programs vs. the reference model
make unit  UNIT=alu     # unit test
make perf               # IPC, cache and stall tables (predictors; latency 1-50, with and without caches; WIDTH=1 for 1-wide)
make synth              # Yosys: cells, SRAM bits and longest path per block, 1-wide vs 2-wide (needs yosys and sv2v)
```

Each run ends with the performance counters: IPC, mispredictions, and where
the commit and dispatch slots went (see [Performance](docs/spec.md#performance)).

Every retired instruction is written as one trace line:
`<pc> <insn> [x<rd>=<value>] [mem[<addr>]=<data>]`. The core is correct on a
program when its trace matches the reference model's exactly.

To add a test, drop `name.S` (with its own `_start`) or `name.c` (with a `main`
that returns 0 on success) in `sw/tests/`.
