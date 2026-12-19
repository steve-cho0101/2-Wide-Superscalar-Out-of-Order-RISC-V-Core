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
| BHT | 256 × 2-bit | Bimodal **(open: gshare later?)** |
| BTB | 64 entries | |
| RAS | 8 entries | |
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
5. **Performance counters**: cycles, retired, mispredictions, CDB conflicts, stalls
   by cause. Report IPC per program.

## Roadmap

- [ ] 1. Spec reviewed and parameters decided (this document)
- [x] 2. Reference model runs `smoke` and `sum` (`make iss`)
- [x] 3. In order end to end: fetch, decode, rename, ROB, commit, one ALU; no prediction. `smoke` passes `make check`
- [x] 4. Issue queue and CDB: instructions actually execute out of order
- [x] 5. Loads and stores through the LSQ; `sum` passes (with speculative load bypassing)
- [ ] 6. Branch prediction, checkpoints, age-based recovery
  - [x] A. Recovery: fetch runs on past branches (always predicts not taken); checkpoints; kill by age
  - [ ] B. Predictor: BHT, BTB, return address stack
  - [ ] C. Measure: mispredictions and IPC, against always-not-taken
- [x] 7. Multiplier and divider (done before step 6: `sum` and `isa_edge` need them)
- [ ] 8. Random-program tests; performance counters and IPC table
- [ ] 9. Caches: I-cache, then D-cache, in front of a slow memory; IPC with and without them
- [ ] 10. Non-blocking D-cache (MSHRs) (stretch)
- [ ] 11. Synthesis with Yosys: cell count and longest path per block, to see what IPC features cost
