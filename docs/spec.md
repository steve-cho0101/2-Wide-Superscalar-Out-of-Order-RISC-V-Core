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

Up to `WIDTH` instructions per cycle are fetched (one request, answered
with two words), decoded, renamed and dispatched; up to one per unit per cycle issues out of order; up
to `WIDTH` per cycle commit (1 by default; see
[Superscalar](#superscalar-plan)).

## Parameters

All in `rtl/core_pkg.sv`.

| Parameter | Value | Notes |
|---|---|---|
| Width | `WIDTH=1` (default), 2 | Instructions fetched, decoded, renamed, dispatched and committed per cycle, ALUs and CDBs (see [Superscalar](#superscalar-plan)) |
| Physical registers | 64 | 32 architectural + 32 in flight |
| ROB | 32 entries | |
| Issue queue | 16 entries, unified | Oldest-ready select as a tree, 60 gate levels (see [Synthesis](#synthesis)); splitting per unit not needed for timing |
| Load / store queue | 8 + 8 | Committed stores stay in the store queue until they drain to memory; up to 8 loads reading memory at once (the slot is the read's id) |
| Branch checkpoints | 4 | Rename stalls when all are in use |
| Branch predictor | TAGE (default), bimodal, or none | `PRED=2/1/0`; compared in [Branch prediction](#branch-prediction) |
| BHT | 256 × 2-bit | The bimodal predictor, and TAGE's base table |
| TAGE | 4 tagged tables × 256 entries | History lengths 4, 8, 16, 32; 9-bit tags, 3-bit counters, 2-bit useful counts |
| Global history | 32 bits | Conditional branches only |
| BTB | 64 entries | `jalr` targets only: other targets come from the instruction |
| RAS | 8 entries | Pointer restored on a misprediction |
| CDB | `WIDTH` buses, one result each per cycle | Round robin over the units, the first `WIDTH` requesters win |
| ALUs | `WIDTH` | Branches and jumps on ALU 0; other ALU uops on ALU `rob_idx % WIDTH` |
| Multiplier | pipelined, 3 stages | Middle stage 38 gate levels, far from the critical path (see [Synthesis](#synthesis)) |
| Divider | iterative restoring, 33 cycles | One at a time |
| Main memory | 64 KiB at 0x0, `MEM_LATENCY` cycles per read (default 1) | Simulation model: words without caches (`mem_model.sv`), 16-byte lines with them (`line_mem.sv`); one request per cycle per port |
| Caches | off by default (`CACHES=1`) | Compared in [Performance](#performance) |
| I-cache | 4 KiB, direct-mapped, 16-byte lines, blocking | `ICACHE=` bytes; a hit answers the next cycle |
| D-cache | 4 KiB, direct-mapped, 16-byte lines, non-blocking, write-back, write-allocate | `DCACHE=` bytes |
| D-cache MSHRs | 4, up to 4 reads waiting on each | `MSHRS=` (a power of two; 1 handles one miss at a time) |

## Interfaces

Payload types (`fetch_pkt_t`, `decoded_t`, `uop_t`, `cdb_t`, `br_resolve_t`,
`mem_req_t`, `mem_resp_t`, `commit_trace_t`) are defined in `core_pkg.sv`.

Stage-to-stage handshake: `valid` from the producer, `ready` from the consumer,
transfer when both are high. A stage must not make `valid` depend on `ready`.

| From → to | Signal | Meaning |
|---|---|---|
| ALU → everyone | `br_resolve_t br` | A branch or jump resolved. If `mispredict`: fetch redirects, rename restores checkpoint `ckpt_id`, every structure drops the uops younger than the branch (`core_pkg::br_kills`, by ROB index). If not: rename frees the checkpoint; nothing else changes |
| ROB → rename, issue queue, units, LSQ | `rob_head` | The oldest uop in flight; ages are ROB index minus `rob_head` |
| Units → arbiter → everyone | `cdb_t cdb[WIDTH]` | Up to `WIDTH` results: each writes the PRF, wakes up the issue queue, clears the busy table, marks its ROB entry done |
| ROB → rename | per commit slot: commit + `prd_old`, `rd`, `prd` | Return the previous mappings to the free list; update the retirement RAT (in slot order) |
| ROB → LSQ | `commit_store`, `commit_loads` | A store becomes completed (it drains to memory later; at most one per cycle); that many loads leave the load queue |
| LSQ → ROB | `load_violation[WIDTH]` | Bit j: the j-th oldest load read a stale value. It does not commit: at the ROB head the ROB raises `flush`, further back the commit group stops before it |
| ROB → everyone | `flush` | Drop everything not committed; rename copies the retirement RAT; fetch restarts at the load |
| Fetch → memory, LSQ → memory | `mem_req_t` / `req_ready` / `mem_resp_t` | See [Memory interface](#memory-interface) |

## Memory interface

Fetch and the LSQ talk to memory through the same request/response interface, so the
caches can be inserted later without changing them:

- A request (`mem_req_t`: address, write enable, byte enables, write data, id) is
  accepted on a cycle where `req.valid && req_ready`. `req_ready` may depend on the
  request (the D-cache takes a hit while it refuses a miss).
- Every read gets exactly one response (`mem_resp_t`: data and the read's id) some
  cycles later. Responses may come back **in any order**; the id says which read
  it answers. A requester keeps the ids of its reads in flight distinct
  (`MEM_ID_W` = 3 bits, so 8 at most). Writes get no response.
- The number of cycles is **not fixed**: without caches it is `MEM_LATENCY`; with
  caches it is 1 on a hit and `MEM_LATENCY` plus a few cycles on a miss.
  Fetch and the LSQ must work for any latency.
- Fetch has one read in flight and uses id 0. The LSQ sends a load's queue slot
  as the id, and a slot is not given to a new load while its read is still out
  (a flushed load's answer still arrives and is ignored).
- `mem_model` and the I-cache answer in order; only the D-cache reorders.

Test with slow memory from the start: `make check TEST=sum MEM_LATENCY=30` should pass,
only with a lower IPC.

## Caches

With `CACHES=1`, soc_top puts an I-cache in front of fetch and a D-cache in
front of the LSQ, and main memory becomes `line_mem`, which moves a 16-byte
line per request. Memory latency (`MEM_LATENCY`) is the same with and without
caches, so the two can be compared directly. Fetch and the LSQ see the same
word interface either way: a hit simply answers the next cycle.

1. **I-cache** (`rtl/cache/icache.sv`): direct-mapped, blocking. On a miss
   `req_ready` goes low, the line is read, and the instruction comes back the
   cycle after it arrives. Nothing writes code (no self-modifying code; no
   `fence.i`), so the I-cache never sees stores.
2. **D-cache** (`rtl/cache/dcache.sv`): direct-mapped, non-blocking,
   write-back, write-allocate, a dirty bit per line. Addresses outside the RAM
   (TOHOST) bypass it: a read answers 0, a write is dropped (soc_top sees it).
   - A miss takes an MSHR (miss status holding register, `MSHRS` of them) and
     sends the line read. The victim is written back (if dirty) and
     invalidated right then; its write-back goes to memory before the read, in
     one queue, so a later miss to the victim reads what was written back.
   - Meanwhile the cache keeps taking requests: hits are served (hit under
     miss), a miss to another line takes another MSHR (miss under miss), and
     an access to a line already on its way joins its MSHR: a read waits
     there (up to `MSHR_TARGETS` = 4 per MSHR), a write's bytes are kept
     there.
   - When the line arrives, the kept bytes are merged into it, it is
     installed (dirty if anything was merged), and every waiting read is
     answered, one per cycle, through an answer queue. Answers go out by id,
     so a hit answers before an older miss.
   - `req_ready` is low for a miss when no MSHR is free or its index already
     has one for another line; for a read when its MSHR has 4 reads waiting;
     and in a cycle a line arrives.
   - Reads waiting on a line see every write accepted before the line
     arrives, even writes accepted after them. The LSQ never lets that
     matter: stores reach the cache only after they commit (so no younger
     load is waiting), and a load that read past an older store to the same
     bytes is flushed anyway.

A miss costs the memory latency plus two cycles (one to notice the miss, one
to send the request), plus the latency again if a dirty line goes back first
(no write buffer). Several misses overlap: memory takes a request per cycle.
With `MSHRS=1` the cache handles one miss at a time but still serves hits and
joins meanwhile.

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

`rtl/perf_counters.sv` counts, every cycle, what each of the `WIDTH` commit
slots did and what each of the `WIDTH` dispatch slots did, so each set of
counters adds up to `WIDTH` times the cycle count:

- **Commit slots**: an instruction committed; a flush; the ROB had no more
  entries; a group rule (`WIDTH` > 1 only, see Superscalar); or the entry was
  not done yet, by kind: load, store (waiting for its address), multiply,
  divide, other (ALU). Slots that commit count as commits; the others all
  count under the reason the first of them did not commit, since an
  instruction holding up the group holds up every slot after it. This says
  which instructions are slow.
- **Dispatch slots**: an instruction went into the ROB (right path or not); a
  misprediction or flush cycle; nothing to dispatch since a redirect (refill);
  nothing to dispatch otherwise (fetch: waiting for instruction memory); or
  the instruction was held, by the first full resource from the back: ROB,
  issue queue, load or store queue, then rename (a branch or jump ahead of it
  in the group, `WIDTH` > 1 only; no free register; no free checkpoint). As
  with commit, the slots that go count as dispatched and the rest under the
  reason the first of them did not go. This says which resource runs out.

They also count loads, stores, branches, mispredictions, flushes and ROB
occupancy. tb_top prints them as they were when the program's store to TOHOST
committed (so the cycle count ends there, and the committed count equals the
trace), checks that both sets add up to the cycles, and prints a `PERF` line
that `scripts/perf_table.py` (`make perf`) collects into the tables below.

IPC with TAGE, by memory latency, without and with caches (4 KiB each, 4
D-cache MSHRs):

| Program | Instructions | lat 1 | lat 5 | lat 5, caches | lat 20 | lat 20, caches | lat 50 | lat 50, caches |
|---|---|---|---|---|---|---|---|---|
| `sum` | 440 | 0.934 | 0.197 | 0.837 | 0.049 | 0.651 | 0.020 | 0.451 |
| `bp_patterns` | 13836 | 0.995 | 0.200 | 0.989 | 0.050 | 0.972 | 0.020 | 0.940 |
| `bp_sort` | 14997 | 0.906 | 0.196 | 0.895 | 0.049 | 0.865 | 0.020 | 0.808 |
| `isa_edge` | 168 | 0.403 | 0.197 | 0.309 | 0.049 | 0.156 | 0.020 | 0.071 |
| `mem_order` | 116 | 0.487 | 0.194 | 0.388 | 0.049 | 0.228 | 0.019 | 0.125 |
| `stream` | 28703 | 0.998 | 0.200 | 0.996 | 0.050 | 0.956 | 0.020 | 0.709 |

Cache misses (the same at every latency, give or take wrong-path accesses). A
miss is a line read from memory; a join is an access to a line already on its
way, which waits for it without a read of its own:

| Program | I-cache accesses | I misses | D-cache accesses | D misses | D joins | write-backs |
|---|---|---|---|---|---|---|
| `sum` | 462 | 10 (2.2%) | 97 | 9 (9.3%) | 22 | 0 |
| `bp_patterns` | 13886 | 16 (0.1%) | 5 | 2 | 0 | 0 |
| `bp_sort` | 16268 | 39 (0.2%) | 4214 | 40 (0.9%) | 92 | 0 |
| `isa_edge` | 175 | 43 (24.6%) | 10 | 1 | 1 | 0 |
| `mem_order` | 205 | 14 (6.8%) | 66 | 2 (3.0%) | 0 | 0 |
| `stream` | 28755 | 13 (0.0%) | 6657 | 2051 (30.8%) | 4600 | 1026 |

`stream` walks an 8 KiB array (twice the D-cache) four times: the startup
code zeroes it, `main` fills it, sums it, then sums one word per line. Each
pass misses on all 512 lines; in the first three, the other three words of a
line join its miss.

D-cache MSHRs at latency 20 with caches: IPC, and % of cycles the ROB head is
a load still waiting:

| Program | IPC, 1 MSHR | 2 | 4 | load wait, 1 MSHR | 2 | 4 |
|---|---|---|---|---|---|---|
| `sum` | 0.648 | 0.651 | 0.651 | 0.9 | 0.9 | 0.9 |
| `bp_patterns` | 0.972 | 0.972 | 0.972 | 0.0 | 0.0 | 0.0 |
| `bp_sort` | 0.852 | 0.864 | 0.865 | 3.5 | 3.7 | 3.6 |
| `isa_edge` | 0.156 | 0.156 | 0.156 | 1.7 | 1.7 | 1.7 |
| `mem_order` | 0.228 | 0.228 | 0.228 | 21.8 | 17.9 | 17.9 |
| `stream` | 0.620 | 0.874 | 0.956 | 27.2 | 11.7 | 3.4 |

Where the cycles go with TAGE at latency 1 (% of cycles; blank is zero):

| Program | commit | ROB empty | head: load | store | mul | div | alu | flush |
|---|---|---|---|---|---|---|---|---|
| `sum` | 93.4 | 1.9 | 1.3 |  | 1.3 |  | 2.1 |  |
| `bp_patterns` | 99.5 | 0.2 | 0.0 |  |  |  | 0.2 |  |
| `bp_sort` | 90.6 | 2.2 | 3.6 | 1.0 | 0.0 |  | 2.5 |  |
| `isa_edge` | 40.3 | 0.7 | 2.2 |  | 0.5 | 55.9 | 0.5 |  |
| `mem_order` | 48.7 | 17.2 | 23.5 | 3.8 |  |  | 1.7 | 5.0 |
| `stream` | 99.8 | 0.1 | 0.0 | 0.0 |  |  | 0.0 |  |

| Program | dispatch | recovery | refill | fetch | ROB full | no checkpoint |
|---|---|---|---|---|---|---|
| `sum` | 95.8 | 1.3 | 2.5 | 0.4 |  |  |
| `bp_patterns` | 99.6 | 0.1 | 0.2 | 0.0 |  |  |
| `bp_sort` | 95.2 | 1.6 | 3.2 | 0.0 |  |  |
| `isa_edge` | 48.0 | 0.2 | 0.5 | 0.5 | 20.1 | 30.7 |
| `mem_order` | 80.3 | 6.3 | 12.6 | 0.8 |  |  |
| `stream` | 99.9 | 0.0 | 0.1 | 0.0 |  |  |

(The issue queue, load queue, store queue and free list never filled; their
columns are left out.)

At latency 20 with caches:

| Program | commit | ROB empty | head: load | div | dispatch | refill | fetch | ROB full |
|---|---|---|---|---|---|---|---|---|
| `sum` | 65.1 | 29.9 | 0.9 |  | 66.4 | 10.5 | 22.2 |  |
| `bp_patterns` | 97.2 | 2.4 | 0.0 |  | 97.3 | 0.9 | 1.6 |  |
| `bp_sort` | 86.5 | 6.4 | 3.6 |  | 90.8 | 4.6 | 3.1 |  |
| `isa_edge` | 15.6 | 54.7 | 1.7 | 21.7 | 16.0 | 1.9 | 82.0 |  |
| `mem_order` | 22.8 | 53.6 | 17.9 |  | 35.0 | 19.1 | 43.2 |  |
| `stream` | 95.6 | 0.6 | 3.4 |  | 95.7 | 0.3 | 0.6 | 3.3 |

What this shows:

- At latency 1 the core is near its limit of one instruction per cycle; what
  is lost goes mostly to mispredictions (recovery plus refill: 4.8% of
  `bp_sort`'s cycles) and to loads at the ROB head.
- `isa_edge` waits on the divider for 56% of its cycles. Behind a chain of
  divides, the four checkpoints run out before the ROB does (31% of dispatch
  slots): more checkpoints would let more instructions in, but they would
  only wait for the same divides.
- Without caches, fetch decides everything once memory is slow: one request
  in flight means one instruction every `latency` cycles (IPC 0.2 at 5, 0.05
  at 20, 0.02 at 50), and 92 to 95% of dispatch slots find nothing to
  dispatch at latency 20.
- With caches, the two longer programs keep most of their latency-1 speed
  even at latency 50 (`bp_patterns` 0.940, `bp_sort` 0.808): their code and
  data fit, so they miss only the first time they touch a line.
- The short programs (a few hundred instructions) gain less: they are mostly
  first-touch misses. `isa_edge` misses on a quarter of its fetches (it runs
  straight through its code once), and at latency 20 fetch still leaves 82%
  of its dispatch slots empty.
- Several MSHRs pay off when misses are independent: `stream` misses on 31%
  of its accesses and still runs at 0.956 at latency 20 with 4 MSHRs, against
  0.620 with one, because four line reads are in flight at once (load wait
  27% → 3%). Even at latency 50 it keeps 0.709. Programs that rarely miss
  barely change.
- The non-blocking cache also helped with a single MSHR. With the blocking
  cache (step 9), a store that missed held up the stores behind it and the
  store queue filled (`sum` 5.1%, `bp_sort` 2.0% of dispatch slots at latency
  20). Now a write to a missing line joins its MSHR, the store queue never
  fills, and IPC at latency 20 went from 0.618 to 0.651 (`sum`) and from
  0.846 to 0.865 (`bp_sort`); at latency 50 from 0.369 to 0.451 and from
  0.755 to 0.808.
- `mem_order`'s 18 to 22% waiting on loads is not the cache: it is the same
  at latency 1 without caches. The program is built around loads that are
  flushed and run again.

## Synthesis

`make synth` (`scripts/synth.py`) synthesizes each block with Yosys to generic
gates: 2-input gates, muxes and flip-flops, each counted as one cell. sv2v
converts the SystemVerilog first. There is no cell library, so a cell count is
relative area and a path length is gate levels, not nanoseconds; both are good
for comparing blocks and finding the critical path, not for a clock frequency.

- **SRAM**: an array of at least 1 Kbit with one read port and one write port
  is counted as SRAM bits instead of gates. That is a what-if: most of them
  (cache data and tags, the BTB) are read in the same cycle the address
  arrives, where an SRAM gives the data a cycle later, so using SRAM would
  move a read to a clock edge. Multi-ported arrays stay flip-flops, as they
  would on a chip: the register file (9 read ports) and the TAGE tables
  (lookup and update read them in one cycle; 8 or 9 ports as written).
- **Depth** is measured on a second netlist mapped for delay, with
  Kogge-Stone adders (the area mapping turns prefix adders back into ripple
  chains). A path runs from an input, flip-flop or SRAM to an output,
  flip-flop or SRAM.

Each block on its own (default parameters):

| Block | SRAM bits | Cells | Flip-flops | Longest path (gates) |
|---|---:|---:|---:|---:|
| fetch (with RAS) |  | 1834 | 625 | 23 |
| bpred (TAGE) | 3584 | 81348 | 14923 | 46 |
| decode |  | 204 | 0 | 10 |
| rename (with free list, 4 checkpoints) |  | 5406 | 1474 | 16 |
| issue_queue (16) |  | 21062 | 3840 | 60 |
| prf (64 x 32, 9 read ports) |  | 32210 | 2048 | 8 |
| alu |  | 2403 | 155 | 24 |
| mul |  | 7776 | 203 | 38 |
| div |  | 1180 | 150 | 23 |
| lsq (8 + 8) |  | 13114 | 1392 | 62 |
| cdb_arbiter |  | 486 | 2 | 19 |
| rob (32) | 8672 | 550 | 113 | 10 |
| perf_counters |  | 2439 | 801 | 10 |
| **core_top** (all of the above) | 12256 | 152324 | 23943 | 140 |

Configurations:

| Block | SRAM bits | Cells | Flip-flops | Longest path (gates) |
|---|---:|---:|---:|---:|
| core_top, no prediction | 7648 | 69186 | 8190 | 138 |
| core_top, bimodal | 12256 | 75067 | 9596 | 141 |
| core_top, TAGE | 12256 | 152324 | 23943 | 140 |
| icache (4 KiB) | 37888 | 2319 | 392 | 13 |
| dcache (4 KiB), 1 MSHR | 37888 | 7114 | 1440 | 27 |
| dcache (4 KiB), 2 MSHRs | 37888 | 8752 | 1956 | 43 |
| dcache (4 KiB), 4 MSHRs | 37888 | 11462 | 2986 | 43 |

What this shows:

- **The critical path is one cycle from the LSQ to the ALU**, 140 gate levels:
  the LSQ picks a finished load to send (about 30 levels), the CDB arbiter
  grants it (about 25), the issue queue wakes up on it and selects (about
  45), the register file reads it through the CDB bypass (about 10), and the
  ALU computes a branch target and compares it with the prediction (about
  25), into `br_out`. Results, wakeup, select, register read and execute are
  all in one cycle; no one block dominates any more. Shortening it further
  means a pipeline stage (between select and register read, say), which
  costs IPC: a dependent uop could no longer issue right after its producer.
- **It used to be 338 levels, 240 of them the issue queue's select**, which
  looked at the 16 entries one after another (a `for` loop, each step
  comparing with the oldest so far through a 16-to-1 mux). The select is now
  a tree (pairs of entries, then pairs of winners: 4 rounds), which picks the
  same entry: every `make perf` number stayed the same to the cycle. The issue
  queue went from 256 to 60 levels and from 31K to 21K cells.
- **TAGE is half the core**: 81K of 152K cells, 15K flip-flops for its
  tables, which have too many read ports for SRAM as written. Bimodal costs
  6K cells over no prediction; TAGE about 77K more. An SRAM TAGE would need
  one read port per table: lookup and update at different times, or banked.
- **The register file** is the next biggest (32K cells): 9 read ports of 64
  registers each. Its CDB bypass costs no measurable area, and 1 level in the
  register file alone; about 5 levels of the core's critical path.
- **MSHRs**: 1 to 4 MSHRs adds 4.3K cells to the D-cache (+61% of its logic)
  and its longest path goes from 27 to 43 levels (the lookup compares the
  request with every MSHR). Still far below the core's critical path.
- **The multiplier's middle stage** (a 33 x 33 multiply) is 38 levels: three
  stages are enough; it is nowhere near the critical path.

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
5. **Performance counters**: where each cycle's commit and dispatch slots went,
   plus mispredictions and flushes; IPC tables with `make perf` (see
   [Performance](#performance)).

## Superscalar (plan)

The core issues out of order, up to one uop per unit per cycle, but fetches,
renames, dispatches and commits one instruction per cycle, so its IPC can
never pass 1. The plan is 2-wide: up to two instructions per cycle through
every in-order stage, with a second ALU and a second CDB so the back end can
keep up. Decisions marked **(open)** are first guesses, to be measured.

**Width is a parameter (`WIDTH`, default 1 until step 16).** With `WIDTH=1`
every step must reproduce the current `make perf` numbers to the cycle, the
same check the tree select passed. That keeps each step a pure addition, and
gives a fair 1-wide vs 2-wide comparison in `make perf` and `make synth`.

**The commit trace does not change.** It lists instructions in program order,
so the reference-model comparison works as it is: tb_top writes up to
`WIDTH` lines per cycle instead of one.

Per stage, for `WIDTH=2`:

| Stage | Now | 2-wide | Rule that keeps it simple **(open)** |
|---|---|---|---|
| Fetch (done, step 15) | one word per request, predecoded | two words per request (pc and pc + 4; the instruction port answers with both, the I-cache 0 for a second word past its line), a 4-entry queue | A packet ends after a branch or jump, and at the end of a 16-byte line: at most one control instruction per packet, and it is the last, so the predictor is looked up once, at that instruction, and the history and return stack change at most once per cycle |
| Decode (done, step 14) | one decoder | two, on the fetch queue's two oldest entries | |
| Rename (done, step 14) | RAT lookup, one free register, one checkpoint | two lookups; the second instruction's sources and `prd_old` take the first's `prd` when it writes the same register (and such a source is not ready); two free registers | A branch or jump ends the group: its checkpoint is the RAT after it, never after a younger instruction in the same cycle |
| Dispatch (done, step 14) | ROB, issue queue, LSQ: one entry each | two allocation ports each | In order: the second goes only if the first does, and each port's ready says whether slots 0..k all fit. In the LSQ a load behind a store in the same group counts that store as older |
| Issue (done, step 13) | one ALU | two ALUs | Each ALU uop's ALU is fixed at dispatch by its ROB index (`rob_idx % WIDTH`: consecutive instructions, so the two of a dispatch group, go to different ALUs), so each ALU keeps its own select tree; branches and jumps go to ALU 0 only, so there is still one branch resolution per cycle. ALU 1 drops a waiting result younger than a mispredicted branch |
| CDB (done, step 13) | one result per cycle | two | Two winners per cycle from the arbiter (round robin, in order on buses 0 and 1); the register file gets a second write port, wakeup and the busy bypass compare against both |
| Commit (done, step 12) | one instruction | two | The second commits only if the first does. A group stops before: a load or store after a store (one write port into the store queue's completed part, and a store's violation check runs as it commits, so a younger load must see its result a cycle later); a branch or `jalr` after another (the predictor trains one per cycle); a violated load (it flushes from the head next cycle) |
| Register file (done, step 13) | 9 read ports, 1 write | 12 read (two per unit, five units, one per committed instruction for the trace), 2 write | The trace reads could come from the ROB instead, if the ports cost too much |

Kept as they are: the memory side (one load or store to memory per cycle; the
D-cache already takes a request per cycle), the multiplier and divider, branch
recovery (kill by age, one cycle) and flush (from the ROB head).

What to watch:
- **Rename** is the hard part: the same-cycle dependency check, the RAT's
  read and write ports doubling, and keeping checkpoints exact.
- **Wakeup and select** were most of the critical path once; with two CDBs
  every entry compares four tags per cycle instead of two, and with two ALUs
  the select tree runs once per ALU. `make synth` after step 14 says what
  that cost.
- **The window** (ROB 32, issue queue 16, 4 checkpoints) was sized for one
  instruction per cycle; at two it fills twice as fast. Step 16 measures
  which one runs out, with the dispatch-slot counters.
- **Fetch** gets at most one packet per cycle on an I-cache hit (one request
  in flight), so a taken branch costs half a cycle's instructions: the packet
  rule above, measured before loosening it.

## Roadmap

- [x] 1. Parameters decided (this document; settled while building, no separate review)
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
- [x] 9. Caches: I-cache, then D-cache, in front of a slow memory; IPC with and without them
- [x] 10. Non-blocking D-cache (MSHRs) (stretch)
- [x] 11. Synthesis with Yosys: cell count and longest path per block, to see what IPC features cost (see [Synthesis](#synthesis))

Superscalar (see [Superscalar (plan)](#superscalar-plan)); every step keeps
`WIDTH=1` identical to the cycle and adds unit tests for what it widens:

- [x] 12. `WIDTH` parameter; commit up to `WIDTH` per cycle: ROB, free list
      (two frees), retirement RAT, store commit (one per cycle), commit trace,
      and the performance counters (`WIDTH` commit slots per cycle; the
      dispatch slots widen with dispatch, in step 14)
- [x] 13. Second ALU and second CDB: CDB arbiter with two grants, register file
      write and read ports, wakeup and busy bypass on both CDBs, ROB done
      from both; ALU chosen at dispatch (by ROB index), branches on ALU 0 only
- [x] 14. Rename and dispatch `WIDTH` per cycle: same-cycle dependency check,
      two free registers, a branch ends the group; two allocation ports into
      the ROB, issue queue and LSQ; `WIDTH` dispatch slots in the counters
- [x] 15. Fetch and decode `WIDTH` per cycle: two words per request (I-cache,
      line memory and word memory), predecode both, a packet ends after a
      branch or jump; fetch queue of pairs (built as a 4-entry instruction
      queue; line memory already returns whole lines)
- [ ] 16. Measure 1-wide vs 2-wide: IPC (`make perf`), where the slots go,
      window sizes (ROB, issue queue, checkpoints), the packet and group
      rules, and the cost (`make synth`); then make 2 the default
