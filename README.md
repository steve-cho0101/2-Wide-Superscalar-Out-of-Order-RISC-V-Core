# 2-Wide Superscalar Out-of-Order RISC-V Core

An out-of-order RISC-V (RV32IM) CPU in SystemVerilog, based on Tomasulo's
algorithm with register renaming, a reorder buffer, branch prediction with
checkpoint recovery, and a load/store queue. Verified in simulation against a
reference model. 

Inspired by contents taught from USC EE 457: Computer Systems Organization, 
EE 560L: Digital System Design, and CMU 18-740: Modern Computer Architecture and Design.

2-wide by default, with TAGE prediction, one-cycle
checkpoint recovery, speculative load bypassing and a non-blocking D-cache:
1.4–1.5x the IPC of the 1-wide core (`WIDTH=1`) on the longer programs, for
1.3x the cells. Placed and routed in 45 nm with OpenROAD: 0.46 mm² of cells at
116 MHz. See [Superscalar](docs/spec.md#superscalar) and
[possible extensions](docs/spec.md#possible-extensions).

## Design

![Block diagram of the processor](docs/processor-diagram.svg?v=10)

Instructions are renamed in order, execute out of order when their operands
are ready, and commit in order (thick lines). A misprediction (dashed lines)
redirects fetch and restores the branch's rename checkpoint.

| Item | Choice |
|---|---|
| ISA | RV32IM |
| Pipeline | Fetch → decode → rename → dispatch → issue → execute → CDB → commit |
| Width | 2 instructions per cycle; two ALUs, two CDBs (`WIDTH=1` for scalar) |
| Renaming | 64 physical registers, RAT + free list |
| ROB | 32 entries, in-order commit |
| Issue | 16-entry unified issue queue, oldest ready first |
| Units | Two ALUs (branches on the first), pipelined multiplier, iterative divider, load/store |
| Branches | TAGE, BTB for `jalr`, return address stack; 4 checkpoints, 1-cycle recovery |
| Load/store | 8 + 8 entries, forwarding, speculative load bypassing; I/O loads only at the ROB head; FENCE |
| Memory | Variable-latency request/response interface: a cached port and an uncached one (write acknowledgements) |
| Caches | 4 KiB direct-mapped I-cache and D-cache (`CACHES=1`); the D-cache is non-blocking with 4 MSHRs |

Details: [docs/spec.md](docs/spec.md). Decisions: [docs/design-log.md](docs/design-log.md).

## Physical design

The 2-wide core with TAGE, without caches, through OpenROAD-flow-scripts
(Yosys, OpenROAD, KLayout) on the open Nangate 45 nm library, with a 10 ns clock
target and 40% cell density (`make pnr`, config in [pnr/](pnr/)):

| Result | Value |
|---|---|
| Cell area | 0.456 mm² (about 570K NAND2 equivalents) |
| Die | 1.14 mm² (1.07 x 1.07 mm, set by the 40% density) |
| Clock | 116 MHz (8.6 ns), setup and hold met, no routing DRC errors |
| Cells | 248K, of which 33K flip-flops |
| Power | 57 mW at 100 MHz (tool estimate) |

- TAGE is about half the area (0.34 vs 0.18 mm² with bimodal, before layout):
  its tables need several reads per cycle, so they are flip-flops, like the
  ROB, register file and issue queue.
- 116 MHz is what the 10 ns target reached, not a pushed maximum.
- Nangate 45 nm is a research library: the layout cannot be manufactured.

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
  soc/               core + memory (with or without caches)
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
  pnr_report.py      OpenROAD results (make pnr)
  bin2hex.py         program image for $readmemh
pnr/                 OpenROAD-flow-scripts config and clock constraint
docs/                spec, design log, ISA reference, block diagram
```

## Running

Requires Verilator 5, a RISC-V GCC (`riscv64-unknown-elf-gcc`) and Python 3; `make synth` also needs Yosys and sv2v (`brew install yosys sv2v`); `make pnr` needs sv2v and Docker.

```sh
make lint               # lint the RTL
make sw                 # build the test programs
make sim   TEST=smoke   # run a program on the core (add WAVE=1 for wave.vcd)
make check TEST=sum MEM_LATENCY=30   # same, with 30-cycle memory
make check TEST=sum MEM_LATENCY=30 CACHES=1   # ... with caches
make iss   TEST=smoke   # run it on the reference model
make check TEST=smoke   # both, then compare the traces
make test               # check every program (2-wide; add WIDTH=1 for the scalar core)
make random N=100       # 100 random programs vs. the reference model
make unit  UNIT=alu     # unit test
make perf               # IPC and stall tables (WIDTH=1 for 1-wide)
make synth              # Yosys: cells and longest path per block (needs yosys, sv2v)
make pnr                # OpenROAD place and route: area, clock, GDSII (Docker, ~40 min)
```

Each run ends with the performance counters (see
[Performance](docs/spec.md#performance)). A program passes when its commit
trace (`<pc> <insn> [x<rd>=<value>] [mem[<addr>]=<data>]`) matches the
reference model's. To add a test, drop `name.S` or `name.c` (a `main` that
returns 0) in `sw/tests/`.
