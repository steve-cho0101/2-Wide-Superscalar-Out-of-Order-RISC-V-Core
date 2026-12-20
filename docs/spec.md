# Design specification

Working spec for the core. Sizes and choices marked **(open)** are first
guesses: change them as you learn, and record why in [design-log.md](design-log.md).

## Goals

- RV32IM, out-of-order execution with register renaming and in-order commit
- Branch prediction with checkpoint-based recovery in one cycle
- Loads that execute before older stores when their addresses don't overlap
- Runs C compiled with GCC; verified against an in-order reference model
- Instruction and data caches in front of a slow main memory, so the benefit of
  out-of-order execution on cache misses can be measured
- Synthesizable RTL: check logic size and the longest path with Yosys

Not goals (for now): interrupts, CSRs beyond what tests need, virtual memory,
superscalar fetch, multicore / coherence.

## Pipeline

![Block diagram](processor-diagram.svg)

One instruction per cycle enters and leaves the pipeline; up to one per unit per
cycle issues out of order.

## Parameters

All in `rtl/core_pkg.sv`.

| Parameter | Value | Notes |
|---|---|---|
| Physical registers | 64 | 32 architectural + 32 in flight |
| ROB | 32 entries | |
| Issue queue | 16 entries, unified **(open)** | Split per unit if select logic limits timing |
| Load / store queue | 8 + 8 | Committed stores stay in the store queue until they drain to memory |
| Branch checkpoints | 4 | Rename stalls when all are in use |
| Branch predictor | TAGE (default), bimodal, or none | `PRED=2/1/0`; compared in [Branch prediction](#branch-prediction) |
| BHT | 256 × 2-bit | The bimodal predictor, and TAGE's base table |
| TAGE | 4 tagged tables × 256 entries | History lengths 4, 8, 16, 32; 9-bit tags, 3-bit counters, 2-bit useful counts |
| Global history | 32 bits | Conditional branches only |
| BTB | 64 entries | `jalr` targets only: other targets come from the instruction |
| RAS | 8 entries | Pointer restored on a misprediction |
| CDB | 1 result per cycle **(open)** | A second CDB is a likely IPC experiment |
| Multiplier | pipelined, 3 stages | Revisit at step 11 with timing |
| Divider | iterative restoring, 33 cycles | One at a time |
| Main memory | 64 KiB at 0x0, `MEM_LATENCY` cycles per read (default 1) | Simulation model (`mem_model.sv`); one request per cycle per port |
| I-cache | direct-mapped, blocking **(open: size, line size)** | Planned, roadmap step 9 |
| D-cache | direct-mapped, blocking, write-back **(open)** | Planned, roadmap step 9; non-blocking later |

## Interfaces

Payload types (`fetch_pkt_t`, `decoded_t`, `uop_t`, `cdb_t`, `br_resolve_t`,
`mem_req_t`, `mem_resp_t`, `commit_trace_t`) are defined in `core_pkg.sv`.

Stage-to-stage handshake: `valid` from the producer, `ready` from the consumer,
transfer when both are high. A stage must not make `valid` depend on `ready`.

| From → to | Signal | Meaning |
|---|---|---|
| ALU → everyone | `br_resolve_t br` | A branch or jump resolved. If `mispredict`: fetch redirects, rename restores checkpoint `ckpt_id`, every structure drops the uops younger than the branch (`core_pkg::br_kills`, by ROB index). If not: rename frees the checkpoint; nothing else changes |
| ROB → rename, issue queue, units, LSQ | `rob_head` | The oldest uop in flight; ages are ROB index minus `rob_head` |
| Units → arbiter → everyone | `cdb_t cdb` | A result: writes the PRF, wakes up the issue queue, sets the busy table, marks the ROB entry done |
| ROB → rename | commit + `prd_old`, `rd`, `prd` | Return the previous mapping to the free list; update the retirement RAT |
| ROB → LSQ | `commit_store`, `commit_load` | A store becomes completed (it drains to memory later); a load leaves the load queue |
| LSQ → core | `load_violation` | The oldest load read a stale value: at the ROB head it raises `flush` instead of committing |
| Core → everyone | `flush` | Drop everything not committed; rename copies the retirement RAT; fetch restarts at the load |
| Fetch → memory, LSQ → memory | `mem_req_t` / `req_ready` / `mem_resp_t` | See [Memory interface](#memory-interface) |

## Memory interface

Fetch and the LSQ talk to memory through the same request/response interface, so the
caches can be inserted later without changing them:

- A request (`mem_req_t`: address, write enable, byte enables, write data) is accepted
  on a cycle where `req.valid && req_ready`.
- Every read gets exactly one response (`mem_resp_t`) some cycles later. Responses come
  back **in the order the reads were accepted**. Writes get no response.
- The number of cycles is **not fixed**: today it is `MEM_LATENCY`; with caches it will
  be 1 on a hit and much more on a miss. Fetch and the LSQ must work for any latency.

Test with slow memory from the start: `make check TEST=sum MEM_LATENCY=30` should pass,
only with a lower IPC.

## Caches (planned)

Added after the core works (roadmap step 9), between the core and `mem_model`:

1. **I-cache**: direct-mapped, blocking. A miss stalls fetch until the line arrives.
2. **D-cache**: direct-mapped, blocking, write-back with a dirty bit per line.
3. **Stretch: non-blocking D-cache.** Miss status holding registers (MSHRs) let several
   loads miss at once and let hits be served while misses are outstanding. This is
   where out-of-order execution pays off most.

Main memory then gets a line-sized interface (a burst of words per miss) and a high
latency. Measure IPC with and without caches, and across memory latencies.

## Branch prediction

Fetch has one request in flight and sends the next one in the cycle an
instruction arrives, so it predicts from the instruction itself (predecode):

- conditional branch: direction from the predictor, target pc + imm
- `jal`: taken, target pc + imm
- return (`jalr`, rs1 = x1/x5, rd not x1/x5): target from the return address stack
- other `jalr`: target from the BTB if it has one, else pc + 4
- calls (`jal`/`jalr` with rd = x1/x5) push pc + 4

Direction: a bimodal table of 2-bit counters, or TAGE: the bimodal table plus
four tagged tables indexed by the PC hashed with the last 4, 8, 16 and 32
branch directions; the longest-history table whose tag matches predicts.

Fetch keeps the global history of predicted directions. Every instruction
carries the history before it and the return-stack pointer after it; a
misprediction restores both (the history with the branch's real direction
shifted in), and so does a flush. The predictor trains at commit, in program
order, on committed branches only.

With more requests in flight (or caches), the next PC must be chosen before the
instruction arrives: that needs a BTB lookup by PC for every taken
control instruction, and then the history only knows the branches the BTB knows.

Results at memory latency 1 (mispredictions per 1000 instructions, and IPC;
`make perf`):

| Program | None | Bimodal | TAGE |
|---|---|---|---|
| `sum` | 220.5 / 0.509 | 13.6 / 0.934 | 13.6 / 0.934 |
| `bp_patterns` (loop exits, repeating and correlated branches) | 163.0 / 0.605 | 65.5 / 0.792 | 1.2 / 0.995 |
| `bp_sort` (insertion sort, binary search, recursive calls) | 150.2 / 0.589 | 27.8 / 0.862 | 17.3 / 0.905 |

At latency 5, fetch limits IPC to about 0.2 whatever the predictor (one request
in flight, five cycles each): `bp_patterns` goes 0.172 / 0.188 / 0.200.

## Performance

`rtl/perf_counters.sv` counts, every cycle, what the commit slot did and what
the dispatch slot did (one instruction each per cycle), so each set of
counters adds up to the cycle count:

- **Commit slot**: an instruction committed; a flush; the ROB was empty; or the
  head was not done yet, by kind: load, store (waiting for its address),
  multiply, divide, other (ALU). This says which instructions are slow.
- **Dispatch slot**: an instruction went into the ROB (right path or not); a
  misprediction or flush cycle; nothing to dispatch since a redirect (refill);
  nothing to dispatch otherwise (fetch: waiting for instruction memory); or
  the instruction was held, by the first full resource from the back: ROB,
  issue queue, load or store queue, then rename (no free register, no free
  checkpoint). This says which resource runs out.

They also count loads, stores, branches, mispredictions, flushes and ROB
occupancy. tb_top prints them as they were when the program's store to TOHOST
committed (so the cycle count ends there, and the committed count equals the
trace), checks that both sets add up to the cycles, and prints a `PERF` line
that `scripts/perf_table.py` (`make perf`) collects into the tables below.

IPC:

| Program | Instructions | lat 1, none | lat 1, bimodal | lat 1, TAGE | lat 5, none | lat 5, bimodal | lat 5, TAGE |
|---|---|---|---|---|---|---|---|
| `sum` | 440 | 0.509 | 0.934 | 0.934 | 0.163 | 0.197 | 0.197 |
| `bp_patterns` | 13836 | 0.605 | 0.792 | 0.995 | 0.172 | 0.188 | 0.200 |
| `bp_sort` | 14997 | 0.589 | 0.862 | 0.905 | 0.174 | 0.194 | 0.196 |
| `isa_edge` | 168 | 0.404 | 0.403 | 0.403 | 0.194 | 0.197 | 0.197 |
| `mem_order` | 116 | 0.425 | 0.487 | 0.487 | 0.183 | 0.194 | 0.194 |

Where the cycles go with TAGE at latency 1 (% of cycles; blank is zero):

| Program | commit | ROB empty | head: load | store | mul | div | alu | flush |
|---|---|---|---|---|---|---|---|---|
| `sum` | 93.4 | 1.9 | 1.3 |  | 1.3 |  | 2.1 |  |
| `bp_patterns` | 99.5 | 0.2 | 0.0 |  |  |  | 0.2 |  |
| `bp_sort` | 90.5 | 2.2 | 3.9 | 1.0 | 0.0 |  | 2.3 |  |
| `isa_edge` | 40.3 | 0.7 | 2.2 |  | 0.5 | 55.9 | 0.5 |  |
| `mem_order` | 48.7 | 17.2 | 23.5 | 3.8 |  |  | 1.7 | 5.0 |

| Program | dispatch | recovery | refill | fetch | ROB full | no checkpoint |
|---|---|---|---|---|---|---|
| `sum` | 95.8 | 1.3 | 2.5 | 0.4 |  |  |
| `bp_patterns` | 99.6 | 0.1 | 0.2 | 0.0 |  |  |
| `bp_sort` | 95.2 | 1.6 | 3.2 | 0.0 |  |  |
| `isa_edge` | 48.0 | 0.2 | 0.5 | 0.5 | 20.1 | 30.7 |
| `mem_order` | 80.3 | 6.3 | 12.6 | 0.8 |  |  |

(The issue queue, load queue, store queue and free list never filled; their
columns are left out.)

What this shows:

- At latency 1 the core is near its limit of one instruction per cycle; what
  is lost goes mostly to mispredictions (recovery plus refill: 4.8% of
  `bp_sort`'s cycles) and to loads at the ROB head.
- `isa_edge` waits on the divider for 56% of its cycles. Behind a chain of
  divides, the four checkpoints run out before the ROB does (31% of dispatch
  slots): more checkpoints would let more instructions in, but they would
  only wait for the same divides.
- At latency 5 about 78% of dispatch slots find nothing to dispatch: fetch
  has one request in flight, so it delivers one instruction every five
  cycles. The ROB holds about one instruction, and the head waits for its own
  execution (25 to 40% "alu" at the commit slot). This is what an I-cache and
  more fetches in flight (roadmap step 9) are for.

## Recovery

- **Branch misprediction**: one cycle. Every branch and jump takes a checkpoint
  at rename (the RAT after it, the free-list head, and its ROB index); a fifth
  unresolved one waits in rename. On a misprediction, rename restores the RAT
  and the free-list head from the branch's checkpoint and frees it and every
  younger one; every other structure drops the uops younger than the branch,
  by age (ROB index minus the ROB head), in that same cycle; the ROB tail moves
  back to just after the branch; fetch restarts at the correct PC. Nothing is
  dispatched in that cycle. A correct prediction only frees the checkpoint.
  Killing by age rather than a per-uop branch mask means a correct prediction
  touches nothing else (see the design log).
- **Load-ordering violation**: recovered at commit. The violated load does not
  commit; every structure drops what is not committed, rename copies the
  retirement RAT into the RAT, the free list moves its head back to its commit
  position, and fetch restarts at the load. Exceptions, if added, can use the
  same path.

## Memory ordering

Speculative load bypassing. A load goes as soon as it has its address: it
forwards from the youngest older store that covers its bytes, waits if a store
covers only some of them, and otherwise reads memory. Older stores whose
address is not known yet are skipped, and the load records which ones.

Stores write memory only after they commit. A committed store stays in the
store queue (the completed part) until it drains to memory, so commit never
waits for memory, and loads still forward from it.

When a store commits, it checks the finished loads that skipped it; one that
reads any of its bytes is marked violated and is flushed at the ROB head (see
Recovery). Later: a predictor so a load that keeps being flushed waits instead,
and an IPC comparison with the conservative version.

## Verification

1. **Reference model**: `scripts/iss.py`, an in-order RV32IM simulator.
2. **Commit-trace comparison**: the core and the model write one line per retired
   instruction (`pc insn [x<rd>=value] [mem[addr]=data]`); `make check` compares them.
3. **Unit tests**: `tb/unit/<block>_tb.sv` for blocks with tricky corners
   (ALU, divider, free list, LSQ).
4. **Programs**: hand-written assembly for specific hazards, C programs for
   coverage, then randomly generated programs (`scripts/gen_random.py`; `make random N=100`).
5. **Performance counters**: where each cycle's commit and dispatch slot went,
   plus mispredictions and flushes; IPC tables with `make perf` (see
   [Performance](#performance)).

## Roadmap

- [ ] 1. Spec reviewed and parameters decided (this document)
- [x] 2. Reference model runs `smoke` and `sum` (`make iss`)
- [x] 3. In order end to end: fetch, decode, rename, ROB, commit, one ALU; no prediction. `smoke` passes `make check`
- [x] 4. Issue queue and CDB: instructions actually execute out of order
- [x] 5. Loads and stores through the LSQ; `sum` passes (with speculative load bypassing)
- [x] 6. Branch prediction, checkpoints, age-based recovery
  - [x] A. Recovery: fetch runs on past branches (always predicts not taken); checkpoints; kill by age
  - [x] B1. Bimodal predictor, BTB (for `jalr`), return address stack, global history
  - [x] B2. TAGE
  - [x] C. Measure: mispredictions and IPC for none / bimodal / TAGE (see [Branch prediction](#branch-prediction))
- [x] 7. Multiplier and divider (done before step 6: `sum` and `isa_edge` need them)
- [x] 8. Random-program tests; performance counters and IPC table
- [ ] 9. Caches: I-cache, then D-cache, in front of a slow memory; IPC with and without them
- [ ] 10. Non-blocking D-cache (MSHRs) (stretch)
- [ ] 11. Synthesis with Yosys: cell count and longest path per block, to see what IPC features cost
