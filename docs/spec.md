# Design specification

Working spec for the core. Sizes and choices marked **(open)** are first
guesses: change them as you learn, and record why in [design-log.md](design-log.md).

## Goals

- RV32IM, out-of-order execution with register renaming and in-order commit
- Branch prediction with checkpoint-based recovery in one cycle
- Loads that execute before older stores when their addresses don't overlap
- Runs C compiled with GCC; verified against an in-order reference model
- Synthesizable RTL: check logic size and the longest path with Yosys

Not goals (for now): interrupts, CSRs beyond what tests need, caches, virtual
memory, superscalar fetch.

## Pipeline

```
 Fetch ──> Decode ──> Rename ──> Dispatch ──┬──> Issue queue ──> ALU ──┐
   ^                    ^                   │                  MUL ──┤
   │ redirect           │ checkpoint        │                  DIV ──┤
   │                    │ restore           │                  LSU ──┤
   │                    │                   └──> ROB              │
   │                    │                         ^               v
   └──── branch resolve ┴─────────────────────────┴──────── CDB (1 result/cycle)
                                                  │
                                               Commit ──> free list, store queue
```

One instruction per cycle enters and leaves the pipeline; up to one per unit per
cycle issues out of order.

## Parameters

All in `rtl/core_pkg.sv`.

| Parameter | Value | Notes |
|---|---|---|
| Physical registers | 64 | 32 architectural + 32 in flight |
| ROB | 32 entries | |
| Issue queue | 16 entries, unified **(open)** | Split per unit if select logic limits timing |
| Load / store queue | 8 + 8 | |
| Branch checkpoints | 4 | Rename stalls when all are in use |
| BHT | 256 × 2-bit | Bimodal **(open: gshare later?)** |
| BTB | 64 entries | |
| RAS | 8 entries | |
| CDB | 1 result per cycle **(open)** | A second CDB is a likely IPC experiment |
| Multiplier | pipelined, 3 stages **(open)** | |
| Divider | iterative, ~32 cycles | |
| Memory | 64 KiB RAM at 0x0, 1-cycle synchronous read | Simulation model only |

## Interfaces

Payload types (`fetch_pkt_t`, `decoded_t`, `uop_t`, `cdb_t`, `br_resolve_t`,
`commit_trace_t`) are defined in `core_pkg.sv`.

Stage-to-stage handshake: `valid` from the producer, `ready` from the consumer,
transfer when both are high. A stage must not make `valid` depend on `ready`.

| From → to | Signal | Meaning |
|---|---|---|
| ALU → everyone | `br_resolve_t br` | A branch or jump resolved. If `mispredict`: fetch redirects, rename restores checkpoint `ckpt_id`, every structure drops uops whose `br_mask` has that bit. If not: that bit is cleared everywhere |
| Units → arbiter → everyone | `cdb_t cdb` | A result: writes the PRF, wakes up the issue queue, sets the busy table, marks the ROB entry done |
| ROB → rename | commit + `prd_old` | Return the previous mapping to the free list |
| ROB → LSQ | `commit_store` | The store at the head of the store queue may write memory |

## Recovery

- **Branch misprediction**: checkpoint restore (RAT + free-list head), branch-mask
  kill in every structure, ROB tail moves back to the branch. One cycle.
- **Other exceptions**: none supported yet. If added, recover at commit by
  rebuilding the RAT from a committed copy.

## Memory ordering **(open)**

First version: a load waits until every older store has a known address, then
forwards from the youngest matching older store or reads memory. Stores write
memory after commit.

Later: let loads go ahead of stores with unknown addresses, detect the conflict
when the store's address arrives, and replay. Measure IPC before and after.

## Verification

1. **Reference model**: `scripts/iss.py`, an in-order RV32IM simulator.
2. **Commit-trace comparison**: the core and the model write one line per retired
   instruction (`pc insn [x<rd>=value] [mem[addr]=data]`); `make check` compares them.
3. **Unit tests**: `tb/unit/<block>_tb.sv` for blocks with tricky corners
   (ALU, divider, free list, LSQ).
4. **Programs**: hand-written assembly for specific hazards, C programs for
   coverage, then randomly generated programs (`scripts/`, to be written).
5. **Performance counters**: cycles, retired, mispredictions, CDB conflicts, stalls
   by cause. Report IPC per program.

## Roadmap

- [ ] 1. Spec reviewed and parameters decided (this document)
- [ ] 2. Reference model runs `smoke` and `sum` (`make iss`)
- [ ] 3. In order end to end: fetch, decode, rename, ROB, commit, one ALU; no prediction. `smoke` passes `make check`
- [ ] 4. Issue queue and CDB: instructions actually execute out of order
- [ ] 5. Loads and stores through the LSQ; `sum` passes
- [ ] 6. Branch prediction, checkpoints, branch-mask recovery
- [ ] 7. Multiplier and divider
- [ ] 8. Random-program tests; performance counters and IPC table
- [ ] 9. Synthesis with Yosys: cell count and longest path per block, to see what IPC features cost
