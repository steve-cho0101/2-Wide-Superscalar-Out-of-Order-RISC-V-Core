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
- 2-wide superscalar: two instructions per cycle through every in-order stage

Not goals (for now): interrupts, CSRs beyond what tests need, virtual memory,
wider than 2, fetching past a taken branch in the same cycle, multicore /
coherence.

## Pipeline

![Block diagram](processor-diagram.svg)

Up to `WIDTH` instructions per cycle are fetched (one request, answered
with two words), decoded, renamed and dispatched; up to one per unit per cycle issues out of order; up
to `WIDTH` per cycle commit (2 by default; `WIDTH=1` is the scalar core,
cycle for cycle; see [Superscalar](#superscalar)).

## Parameters

All in `rtl/core_pkg.sv`.

| Parameter | Value | Notes |
|---|---|---|
| Width | `WIDTH=2` (default), 1 | Instructions fetched, decoded, renamed, dispatched and committed per cycle, ALUs and CDBs (see [Superscalar](#superscalar)) |
| Physical registers | 64 | 32 architectural + 32 in flight |
| ROB | 32 entries | |
| Issue queue | 16 entries, unified | Oldest-ready select as a tree, one per unit, 57 gate levels (see [Synthesis](#synthesis)); splitting per unit not needed for timing |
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
`mem_req_t`, `mem_resp_t`, `imem_resp_t`, `commit_trace_t`) are defined in
`core_pkg.sv`. Stages that are `WIDTH` wide pass `WIDTH` of them, slot 0
oldest, with a valid and a ready per slot; slot k goes only if slot k-1
does.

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
| Fetch → memory, LSQ → memory | `mem_req_t` / `req_ready` / `imem_resp_t` (fetch), `mem_resp_t` (LSQ) | See [Memory interface](#memory-interface) |

## Memory interface

Fetch and the LSQ talk to memory through the same request/response interface, so the
caches can be inserted later without changing them:

- A request (`mem_req_t`: address, write enable, byte enables, write data, id) is
  accepted on a cycle where `req.valid && req_ready`. `req_ready` may depend on the
  request (the D-cache takes a hit while it refuses a miss).
- Every read gets exactly one response (`mem_resp_t`: data and the read's id) some
  cycles later. The instruction port answers with two words (`imem_resp_t`):
  the one asked for and the next, or 0 for a second word past the end of the
  RAM or, from the I-cache, past the end of the line. Responses may come back **in any order**; the id says which read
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
interface either way (two words for fetch, one for the LSQ): a hit simply
answers the next cycle.

1. **I-cache** (`rtl/cache/icache.sv`): direct-mapped, blocking. On a miss
   `req_ready` goes low, the line is read, and the two words come back the
   cycle after it arrives. A hit answers the next cycle, so fetch gets one
   packet per cycle. Nothing writes code (no self-modifying code; no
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

Fetch has one request in flight and sends the next one in the cycle a packet
arrives (up to two instructions; a packet ends after a branch or jump, see
[Superscalar](#superscalar)), so it predicts from the packet's last
instruction itself (predecode); the one before it, if any, is never a control
instruction and goes on to pc + 4:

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

Results at memory latency 1 (mispredictions per 1000 instructions, then IPC
1-wide / 2-wide; `make perf WIDTH=1`, `make perf`):

| Program | None | Bimodal | TAGE |
|---|---|---|---|
| `sum` | 220.5 / 0.509 / 0.604 | 13.6 / 0.934 / 1.317 | 13.6 / 0.934 / 1.317 |
| `bp_patterns` (loop exits, repeating and correlated branches) | 163.0 / 0.605 / 0.748 | 65.5 / 0.792 / 1.055 | 1.2 / 0.995 / 1.519 |
| `bp_sort` (insertion sort, binary search, recursive calls) | 150.2 / 0.589 / 0.733 | 27.8 / 0.862 / 1.256 | 17.3 / 0.905 / 1.353 |

(The 2-wide core mispredicts as often, within 0.1 per 1000.) A misprediction
costs more at 2-wide, since twice as many slots are lost while the right path
refills: TAGE over bimodal is +26% IPC on `bp_patterns` 1-wide, +44% 2-wide.

At latency 5 without caches, fetch limits IPC whatever the predictor (one
request in flight, five cycles each): to 0.2 at 1-wide, 0.4 at 2-wide (two
instructions per answer). `bp_patterns` gets 0.172 / 0.188 / 0.200 1-wide.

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

The tables in this section are the 1-wide core (`make perf WIDTH=1`), whose
limit is one instruction per cycle; the 2-wide core's (`make perf`) are in
[Superscalar](#superscalar), next to these.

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

Each block on its own, with the parameters it has in the 2-wide core (the
default; decode and the ALU are one copy each, the core has two):

| Block | SRAM bits | Cells | Flip-flops | Longest path (gates) |
|---|---:|---:|---:|---:|
| fetch (with RAS) |  | 3700 | 892 | 29 |
| bpred (TAGE) | 3584 | 81348 | 14923 | 46 |
| decode |  | 204 | 0 | 10 |
| rename (with free list, 4 checkpoints) |  | 9521 | 1474 | 28 |
| issue_queue (16) |  | 33933 | 3840 | 57 |
| prf (64 x 32, 12 read ports, 2 write) |  | 42540 | 2048 | 9 |
| alu |  | 2447 | 155 | 24 |
| mul |  | 7776 | 203 | 38 |
| div |  | 1180 | 150 | 23 |
| lsq (8 + 8) |  | 13065 | 1389 | 62 |
| cdb_arbiter (5 units, 2 buses) |  | 3173 | 3 | 23 |
| rob (32) |  | 40822 | 8780 | 18 |
| perf_counters |  | 4904 | 865 | 18 |
| **core_top** (all of the above) | 4608 | 202032 | 27984 | 150 |

1-wide vs 2-wide (the blocks that change with `WIDTH`):

| Block | Cells 1-wide | Cells 2-wide | x | Flip-flops 1-wide | 2-wide | Longest path 1-wide | 2-wide |
|---|---:|---:|---:|---:|---:|---:|---:|
| fetch (with RAS) | 1835 | 3700 | 2.02 | 625 | 892 | 23 | 29 |
| rename (with free list, 4 checkpoints) | 6256 | 9521 | 1.52 | 1474 | 1474 | 19 | 28 |
| issue_queue (16) | 21130 | 33933 | 1.61 | 3840 | 3840 | 59 | 57 |
| prf (64 x 32) | 32210 | 42540 | 1.32 | 2048 | 2048 | 8 | 9 |
| lsq (8 + 8) | 13152 | 13065 | 0.99 | 1389 | 1389 | 62 | 62 |
| cdb_arbiter | 839 | 3173 | 3.78 | 2 | 3 | 15 | 23 |
| rob (32) | 580 + 8672 SRAM bits | 40822 | | 113 | 8780 | 15 | 18 |
| perf_counters | 2680 | 4904 | 1.83 | 865 | 865 | 12 | 18 |
| **core_top** (TAGE) | 154154 + 12256 SRAM bits | 202032 + 4608 | 1.31 | 23940 | 27984 | 129 | 150 |

Configurations (2-wide):

| Block | SRAM bits | Cells | Flip-flops | Longest path (gates) |
|---|---:|---:|---:|---:|
| core_top, no prediction |  | 110987 | 10189 | 147 |
| core_top, bimodal | 4608 | 117310 | 11876 | 148 |
| core_top, TAGE | 4608 | 202032 | 27984 | 150 |
| icache (4 KiB) | 37888 | 2739 | 424 | 12 |
| dcache (4 KiB), 1 MSHR | 37888 | 7114 | 1440 | 27 |
| dcache (4 KiB), 2 MSHRs | 37888 | 8752 | 1956 | 43 |
| dcache (4 KiB), 4 MSHRs | 37888 | 11462 | 2986 | 43 |

What this shows:

- **The critical path is one cycle from the LSQ to the ALU**, 150 gate levels
  (129 in the 1-wide core): the LSQ picks a finished load to send (about 30
  levels), the CDB arbiter grants it and muxes it onto a bus (about 40; 17
  at 1-wide), the issue queue wakes up on it and selects (about 50), the
  register file reads it through the CDB bypass (about 10), and the ALU
  computes a branch target and compares it with the prediction (about 25),
  into `br_out`. Going 2-wide added 21 levels, all of them in the arbiter: it
  walks the units in round-robin order counting grants (the second winner
  depends on the first), the order is modulo 5 now that there are five units,
  and each bus has a 5-to-1 mux. Two fixed-priority pickers (one from each
  end of a rotated request vector) could be shallower; nothing else on the
  path grew. Results, wakeup, select, register read and execute are all in
  one cycle; no one block dominates any more. Shortening it further
  means a pipeline stage (between select and register read, say), which
  costs IPC: a dependent uop could no longer issue right after its producer.
- **It used to be 338 levels, 240 of them the issue queue's select**, which
  looked at the 16 entries one after another (a `for` loop, each step
  comparing with the oldest so far through a 16-to-1 mux). The select is now
  a tree (pairs of entries, then pairs of winners: 4 rounds), which picks the
  same entry: every `make perf` number stayed the same to the cycle. The issue
  queue went from 256 to 60 levels and from 31K to 21K cells.
- **TAGE is 40% of the core**: 81K of 202K cells, 15K flip-flops for its
  tables, which have too many read ports for SRAM as written. Bimodal costs
  6K cells over no prediction; TAGE about 85K more. An SRAM TAGE would need
  one read port per table: lookup and update at different times, or banked.
- **The register file** is the next biggest (43K cells): 12 read ports and
  2 write ports of 64 registers each (32K with 9 and 1 at 1-wide). Its CDB
  bypass costs no measurable area, and 1 level in the register file alone.
- **The ROB is the surprise**: 580 cells and 8.7 Kbit of SRAM at 1-wide, 41K
  cells and 8.8K flip-flops at 2-wide. With two allocations and two commits
  per cycle its arrays have two write and two read ports, so they no longer
  count as SRAM and are built from flip-flops and muxes. It is most of the
  48K cells the second lane costs. Banking it by ROB index (even entries in
  one bank, odd in the other: two consecutive instructions always land in
  different banks) could give each bank one port of each again.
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
  A branch or jump ends its rename group, so a checkpoint is never taken in
  the middle of one, and branches resolve on ALU 0 only: one per cycle.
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
3. **Unit tests**: `tb/unit/<block>_tb.sv`, 16 of them (`make unit
   UNIT=<block>`, one at a time): fetch, decode, bpred, rename,
   free list, issue queue, CDB arbiter, register file, ALU, multiplier,
   divider, LSQ, ROB, I-cache, D-cache and the memory model, each against a
   model. The blocks that change with `WIDTH` are tested at 1 and 2. See
   [tb/README.md](../tb/README.md).
4. **Programs**: hand-written assembly for specific hazards, C programs for
   coverage, then randomly generated programs (`scripts/gen_random.py`; `make random N=100`).
5. **Performance counters**: where each cycle's commit and dispatch slots went,
   plus mispredictions and flushes; IPC tables with `make perf` (see
   [Performance](#performance)).

## Superscalar

The core is 2-wide (`WIDTH=2`, the default): up to two instructions per cycle
are fetched, decoded, renamed, dispatched and committed, with two ALUs and two
CDBs so the back end keeps up; issue stays out of order, one uop per unit per
cycle. It was built in steps 12 to 16 (see [Build steps](#build-steps)).

**Width is a parameter.** `WIDTH=1` is the scalar core, cycle for cycle: after
every step the whole of `make perf WIDTH=1` came out the same, the check the
tree select passed. That kept each step a pure addition, and gives the fair
1-wide vs 2-wide comparison below.

**The commit trace does not change.** It lists instructions in program order,
so the reference-model comparison works as it is: tb_top writes up to
`WIDTH` lines per cycle.

Per stage:

| Stage | 1-wide | 2-wide | Rule that keeps it simple |
|---|---|---|---|
| Fetch | one word per request, predecoded | two words per request (pc and pc + 4; the instruction port answers with both, the I-cache 0 for a second word past its line), a 4-entry queue | A packet ends after a branch or jump, and at the end of a 16-byte line: at most one control instruction per packet, and it is the last, so the predictor is looked up once, at that instruction, and the history and return stack change at most once per cycle |
| Decode | one decoder | two, on the fetch queue's two oldest entries | |
| Rename | RAT lookup, one free register, one checkpoint | two lookups; the second instruction's sources and `prd_old` take the first's `prd` when it writes the same register (and such a source is not ready); two free registers | A branch or jump ends the group: its checkpoint is the RAT after it, never after a younger instruction in the same cycle |
| Dispatch | ROB, issue queue, LSQ: one entry each | two allocation ports each | In order: the second goes only if the first does, and each port's ready says whether slots 0..k all fit. In the LSQ a load behind a store in the same group counts that store as older |
| Issue | one ALU | two ALUs | Each ALU uop's ALU is fixed at dispatch by its ROB index (`rob_idx % WIDTH`: consecutive instructions, so the two of a dispatch group, go to different ALUs), so each ALU keeps its own select tree; branches and jumps go to ALU 0 only, so there is still one branch resolution per cycle. ALU 1 drops a waiting result younger than a mispredicted branch |
| CDB | one result per cycle | two | Two winners per cycle from the arbiter (round robin, in order on buses 0 and 1); the register file gets a second write port, wakeup and the busy bypass compare against both |
| Commit | one instruction | two | The second commits only if the first does. A group stops before: a load or store after a store (one write port into the store queue's completed part, and a store's violation check runs as it commits, so a younger load must see its result a cycle later); a branch or `jalr` after another (the predictor trains one per cycle); a violated load (it flushes from the head next cycle) |
| Register file | 9 read ports, 1 write | 12 read (two per unit, five units, one per committed instruction for the trace), 2 write | The trace reads could come from the ROB instead, if the ports cost too much |

Kept as they are: the memory side (one load or store to memory per cycle; the
D-cache already takes a request per cycle), the multiplier and divider, branch
recovery (kill by age, one cycle) and flush (from the ROB head).

### Results

IPC with TAGE, 1-wide / 2-wide (`make perf WIDTH=1`, `make perf`; caches 4
KiB each, 4 D-cache MSHRs):

| Program | lat 1 | lat 5, caches | lat 20, caches | lat 50, caches |
|---|---|---|---|---|
| `sum` | 0.934 / 1.317 (1.41x) | 0.837 / 1.140 (1.36x) | 0.651 / 0.821 (1.26x) | 0.451 / 0.526 (1.17x) |
| `bp_patterns` | 0.995 / 1.519 (1.53x) | 0.989 / 1.506 (1.52x) | 0.972 / 1.467 (1.51x) | 0.940 / 1.396 (1.49x) |
| `bp_sort` | 0.906 / 1.353 (1.49x) | 0.895 / 1.329 (1.48x) | 0.865 / 1.263 (1.46x) | 0.808 / 1.140 (1.41x) |
| `isa_edge` | 0.403 / 0.465 (1.15x) | 0.309 / 0.335 (1.08x) | 0.156 / 0.166 (1.06x) | 0.071 / 0.073 (1.03x) |
| `mem_order` | 0.487 / 0.611 (1.25x) | 0.388 / 0.438 (1.13x) | 0.228 / 0.245 (1.07x) | 0.125 / 0.130 (1.04x) |
| `stream` | 0.998 / 1.493 (1.50x) | 0.996 / 1.539 (1.55x) | 0.956 / 1.279 (1.34x) | 0.709 / 0.809 (1.14x) |

Without caches fetch decides everything, as at 1-wide, but each answer now
brings up to two instructions: at latency 20, 0.056 to 0.088 instead of 0.05.

Where the slots go at latency 1 (% of the 2 x cycles slots; blank is zero):

| Program | commit | ROB empty | head: load | store | mul | div | alu | flush | group rule |
|---|---|---|---|---|---|---|---|---|---|
| `sum` | 65.9 | 3.3 | 10.5 | 0.1 | 6.1 |  | 14.1 |  |  |
| `bp_patterns` | 75.9 | 0.5 | 0.0 | 0.0 |  |  | 23.5 |  |  |
| `bp_sort` | 67.6 | 4.7 | 15.0 | 2.3 | 0.0 |  | 7.4 |  | 2.8 |
| `isa_edge` | 23.1 | 0.8 | 2.2 |  |  | 68.8 | 4.7 |  | 0.3 |
| `mem_order` | 30.3 | 19.2 | 28.9 | 9.7 |  |  | 2.6 | 5.8 | 3.4 |
| `stream` | 74.7 | 0.1 | 2.7 | 5.3 |  |  | 17.1 |  |  |

| Program | dispatch | recovery | refill | fetch | ROB full | LQ full | SQ full | no checkpoint | branch in group |
|---|---|---|---|---|---|---|---|---|---|
| `sum` | 69.3 | 1.8 | 3.6 | 25.3 |  |  |  |  |  |
| `bp_patterns` | 76.5 | 0.2 | 0.4 | 6.8 |  |  |  | 10.5 | 5.6 |
| `bp_sort` | 74.6 | 2.6 | 5.0 | 17.3 |  | 0.3 | 0.2 | 0.0 | 0.0 |
| `isa_edge` | 25.3 | 0.3 | 0.6 | 7.1 | 23.8 |  |  | 41.7 | 1.2 |
| `mem_order` | 62.4 | 8.4 | 16.6 | 12.6 |  |  |  |  |  |
| `stream` | 74.8 | 0.1 | 0.1 | 18.7 |  |  |  | 4.3 | 2.1 |

Fetch packets at latency 1. Each cycle, fetch gets at most one packet from
memory: normally **2 instructions**, but only **1** when the first is a branch
or jump (the next instruction may be somewhere else) or when the second would
be in the next 16-byte cache line. The three percentages add up to 100%, and
the average per packet is the most IPC fetch can supply:

| Program | Packets | 2 instructions | 1: branch or jump | 1: cache line ends | Average per packet (IPC limit) | Actual IPC |
|---|---|---|---|---|---|---|
| `sum` | 322 | 46.6% | 22.7% | 30.7% | 1.47 | 1.317 |
| `bp_patterns` | 7900 | 76.7% | 15.5% | 7.8% | 1.77 | 1.519 |
| `bp_sort` | 10461 | 62.1% | 30.6% | 7.3% | 1.62 | 1.353 |
| `isa_edge` | 120 | 55.8% | 28.3% | 15.8% | 1.56 | 0.465 |
| `mem_order` | 158 | 69.6% | 24.1% | 6.3% | 1.70 | 0.611 |
| `stream` | 17973 | 60.0% | 25.7% | 14.3% | 1.60 | 1.493 |

Example: in `bp_sort`, 62% of packets are full, 31% stop at a branch and 7%
at a line end, so a packet averages 1.62 instructions, and the program runs
at 1.353. Only the second instruction of a packet can be a branch, so a loop
ending in `addi` + `bne` still fetches full packets. `isa_edge` and
`mem_order` are far below their limit because of the divider and of flushes,
not fetch.

Window sizes at 2-wide (`ROB 64` also has 96 physical registers, so the
free list keeps up; all other programs and latency 20 with caches came out
the same to the cycle in every variant):

| Program | as built (ROB 32, IQ 16, 4 checkpoints) | 8 checkpoints | IQ 32 | ROB 64 | all three |
|---|---|---|---|---|---|
| `isa_edge`, lat 1 | 0.465 | 0.464 | 0.465 | 0.465 | 0.464 |
| `stream`, lat 1 | 1.493 | 1.509 | 1.493 | 1.493 | 1.509 |

What this shows:

- **2-wide is 1.4 to 1.5 times as fast** on the programs that run long
  enough to be in steady state (`bp_patterns`, `bp_sort`, `stream`, and
  `sum` at latency 1), and keeps most of that with caches in front of a slow
  memory. `isa_edge` waits on its divides and `mem_order` on loads that are
  flushed and rerun: neither has two instructions per cycle to give.
- **Fetch is the first limit.** With one request in flight, at most one
  packet arrives per cycle, and a packet holds 1.47 to 1.77 instructions: a
  branch or jump ends it (15 to 31% of packets), and so does the end of a
  16-byte line (6 to 31%). That caps IPC below 2 before anything else, and
  fetch leaves 7 to 25% of the dispatch slots empty at latency 1 (`sum`'s
  short loop crosses lines often). Removing the cap means fetching past a
  taken branch (a BTB looked up by PC, so the target is known before the
  instructions arrive) or a second request in flight; either is a new
  project, not a tweak.
- **Dependences are the second.** On the programs that keep both lanes busy,
  the commit slots wait on an ALU result 7 to 24% of the time: a chain of
  dependent instructions runs one per cycle however many ALUs there are.
- **The group rules cost little.** A branch ending a rename group holds 0 to
  5.6% of dispatch slots; the commit group rule (a load or store after a
  store, two branches) 0 to 3.4% of commit slots.
- **The window is big enough.** Checkpoints run out on `bp_patterns` (10.5%
  of dispatch slots) and `isa_edge` (42%, behind a chain of divides), and the
  ROB on `stream` at latency 20 with caches (19%). Making each bigger only
  moves the stall to the next resource: with 8 checkpoints `bp_patterns`
  fills the issue queue instead, with ROB 64 `stream` fills the load queue
  instead, and IPC stays the same (`stream` +1% with 8 checkpoints). What
  limits these programs is fetch, dependences and memory, not the window.
  The sizes stay as they are.
- **MSHRs matter more at 2-wide**: at latency 20 with caches, `stream` runs at
  0.621 / 1.136 / 1.279 with 1 / 2 / 4 MSHRs (1-wide: 0.620 / 0.874 / 0.956).
- **The cost** (see [Synthesis](#synthesis)): the whole core goes from 154K
  to 202K cells (1.31x) and its longest path from 129 to 150 gate levels.
  Most of the area is the ROB, whose arrays now have two ports of each kind
  and are built from flip-flops instead of counting as SRAM; most of the
  extra depth is the CDB arbiter's two grants. Both have known fixes (a
  banked ROB, a shallower two-grant arbiter) if they matter.

## Build steps

The order the core was built in; the docs and the design log refer to these
numbers.

- 1. Parameters decided (this document; settled while building)
- 2. Reference model runs `smoke` and `sum` (`make iss`)
- 3. In order end to end: fetch, decode, rename, ROB, commit, one ALU; no prediction. `smoke` passes `make check`
- 4. Issue queue and CDB: instructions actually execute out of order
- 5. Loads and stores through the LSQ; `sum` passes (with speculative load bypassing)
- 6. Branch prediction, checkpoints, age-based recovery
  - A. Recovery: fetch runs on past branches (always predicts not taken); checkpoints; kill by age
  - B1. Bimodal predictor, BTB (for `jalr`), return address stack, global history
  - B2. TAGE
  - C. Measure: mispredictions and IPC for none / bimodal / TAGE (see [Branch prediction](#branch-prediction))
- 7. Multiplier and divider (done before step 6: `sum` and `isa_edge` need them)
- 8. Random-program tests; performance counters and IPC table
- 9. Caches: I-cache, then D-cache, in front of a slow memory; IPC with and without them
- 10. Non-blocking D-cache (MSHRs)
- 11. Synthesis with Yosys: cell count and longest path per block, to see what IPC features cost (see [Synthesis](#synthesis))

Superscalar (see [Superscalar](#superscalar)); every step kept `WIDTH=1`
identical to the cycle and added unit tests for what it widened:

- 12. `WIDTH` parameter; commit up to `WIDTH` per cycle: ROB, free list
      (two frees), retirement RAT, store commit (one per cycle), commit trace,
      and the performance counters (`WIDTH` commit slots per cycle; the
      dispatch slots widen with dispatch, in step 14)
- 13. Second ALU and second CDB: CDB arbiter with two grants, register file
      write and read ports, wakeup and busy bypass on both CDBs, ROB done
      from both; ALU chosen at dispatch (by ROB index), branches on ALU 0 only
- 14. Rename and dispatch `WIDTH` per cycle: same-cycle dependency check,
      two free registers, a branch ends the group; two allocation ports into
      the ROB, issue queue and LSQ; `WIDTH` dispatch slots in the counters
- 15. Fetch and decode `WIDTH` per cycle: two words per request (I-cache,
      line memory and word memory), predecode both, a packet ends after a
      branch or jump; fetch queue of pairs (built as a 4-entry instruction
      queue; line memory already returns whole lines)
- 16. Measure 1-wide vs 2-wide: IPC (`make perf`), where the slots go,
      window sizes (ROB, issue queue, checkpoints), the packet and group
      rules, and the cost (`make synth`); then 2 became the default

## Possible extensions

Not built; each would be measured the same way (`make perf`, `make synth`).

- **Front end**: fetch past a taken branch, or a second request in flight
  (needs a BTB looked up by PC at request time); I-cache hits under a miss,
  next-line prefetch. Fetch is what limits the 2-wide core first.
- **Timing and area**: a two-grant CDB arbiter that finds both winners at
  once (all of the 21 levels 2-wide added); a ROB banked by index parity, and
  storing only the fields commit needs, so its arrays count as SRAM again.
- **Memory**: younger loads passing an older load that waits for a store; a
  predictor so a load that keeps being flushed waits for its store; a
  write buffer for D-cache victims.
- **Prediction and recovery**: TAGE's "use the alternate for a new entry"
  counter; walk-back recovery as an option, to measure what checkpoints buy.
- **Units**: a divider that finishes early on small dividends.
- **ISA**: exceptions and CSRs (ecall, ebreak and illegal instructions now
  go through as no-ops; programs end with a store to TOHOST).
