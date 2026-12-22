# Design specification

Why each choice was made: [design-log.md](design-log.md).

## Goals

- RV32IM, out of order, with register renaming and in-order commit
- Branch prediction with one-cycle checkpoint recovery
- Loads that run ahead of older stores when their addresses don't overlap
- C compiled with GCC; verified against an in-order reference model
- Caches in front of a slow memory, to measure what out-of-order buys on misses
- Synthesizable RTL, sized and timed with Yosys
- 2-wide superscalar

Not goals: interrupts, CSRs, virtual memory, wider than 2, fetching past a
taken branch in one cycle, multicore.

## Pipeline

![Block diagram](processor-diagram.svg)

Up to `WIDTH` instructions per cycle are fetched, decoded, renamed, dispatched
and committed (2 by default; `WIDTH=1` is the scalar core, cycle for cycle).
Issue is out of order, one uop per unit per cycle.

## Parameters

All in `rtl/core_pkg.sv`.

| Parameter | Value | Notes |
|---|---|---|
| Width | `WIDTH=2` (default), 1 | Also the number of ALUs and CDBs |
| Physical registers | 64 | 32 architectural + 32 in flight |
| ROB | 32 entries | |
| Issue queue | 16 entries, unified | Oldest-ready select as a tree, one per unit |
| Load / store queue | 8 + 8 | Committed stores wait in the store queue until they reach memory |
| Branch checkpoints | 4 | Rename stalls when all are in use |
| Branch predictor | TAGE (default), bimodal, none | `PRED=2/1/0` |
| BHT | 256 × 2-bit | Bimodal, and TAGE's base table |
| TAGE | 4 tagged tables × 256 | Histories 4, 8, 16, 32; 9-bit tags |
| Global history | 32 bits | Conditional branches only |
| BTB | 64 entries | `jalr` targets only |
| RAS | 8 entries | |
| CDB | `WIDTH` buses | Round robin over the units |
| ALUs | `WIDTH` | Branches on ALU 0; other ALU uops on ALU `rob_idx % WIDTH` |
| Multiplier | 3-stage pipeline | |
| Divider | iterative, 33 cycles | One at a time |
| Main memory | 64 KiB, `MEM_LATENCY` cycles (default 1) | One request per cycle per port |
| Caches | off by default (`CACHES=1`) | |
| I-cache | 4 KiB, direct-mapped, 16-byte lines, blocking | `ICACHE=` bytes |
| D-cache | 4 KiB, direct-mapped, non-blocking, write-back | `DCACHE=` bytes |
| D-cache MSHRs | 4, up to 4 reads waiting on each | `MSHRS=` |

## Interfaces

Payload types are in `core_pkg.sv`. Handshake: `valid` from the producer,
`ready` from the consumer; `valid` never depends on `ready`. `WIDTH`-wide
stages pass `WIDTH` slots, slot 0 oldest, and slot k goes only if slot k-1
does.

| From → to | Signal | Meaning |
|---|---|---|
| ALU 0 → everyone | `br` | A branch resolved. Mispredicted: fetch redirects, rename restores the checkpoint, everyone drops younger uops. Otherwise: the checkpoint is freed |
| ROB → everyone | `rob_head` | Oldest uop in flight; age = ROB index − `rob_head` |
| Units → arbiter → everyone | `cdb[WIDTH]` | Results: write the PRF, wake the issue queue, clear busy bits, mark the ROB entry done |
| ROB → rename | per commit slot | Free `prd_old`; update the retirement RAT |
| ROB → LSQ | `commit_store`, `commit_loads` | A store becomes completed (one per cycle); committed loads leave |
| LSQ → ROB | `load_violation` | A load read a stale value: it flushes when it reaches the head |
| ROB → everyone | `flush` | Drop everything not committed; restart fetch at the load |

## Memory interface

- A request is accepted when `req.valid && req_ready`; `req_ready` may depend
  on the request.
- Every read gets one response, with its id, after any number of cycles.
  Writes get none. Only the D-cache answers out of order.
- The instruction port answers with two words: the one asked for and the
  next (0 past the end of a 16-byte line).
- Fetch has one read in flight (id 0). The LSQ uses the load's queue slot as
  the id, up to 8 reads in flight.
- Responses have no ready signal: whatever drives `dmem_resp` or
  `umem_resp` must deliver at most one per cycle and never hold one back.
- Two data ports, by address (`core_pkg`): below `RAM_BYTES` to `dmem`
  (the D-cache), everything else to `umem` (uncached). `umem` acknowledges
  each write once it has taken effect (`umem_wack`), and a read sent after a
  write sees it.
- `0x1000_0000`–`0x3FFF_FFFF` is I/O (TOHOST, device registers); above it,
  uncached memory.

## Using the core in a larger system

What a system around the core (memory-mapped devices, accelerators, DMA)
must allow for:

- **Stores** go to memory only after they commit, so they are never on a
  wrong path. The LSQ counts a store as sent once its request is accepted;
  on `umem` the system must acknowledge it (`umem_wack`) once it has taken
  effect, and FENCE waits for that.
- **Loads** to RAM and uncached memory are speculative: they can run before
  older branches resolve and before older stores' addresses are known, and
  may run again after a flush. **I/O loads** are not: they go only from the
  ROB head, after every older store has left, so device registers may have
  read side effects.
- **FENCE** orders everything: it dispatches only with the ROB empty, no
  store waiting and no uncached write unacknowledged. FENCE.I is illegal:
  there is no way to synchronize instruction fetch with stores.
- **Cacheable range**: only addresses below `RAM_BYTES` (64 KiB) go to the
  D-cache; the core sends the rest to `umem`. Instruction fetch is from
  RAM only (the I-cache answers 0 above it).
- **No interrupts, exceptions or CSRs.**

## Caches

With `CACHES=1`, an I-cache and a D-cache sit in front of `line_mem`, which
moves a 16-byte line per request at the same `MEM_LATENCY`, so "with" and
"without" compare directly. A hit answers the next cycle.

- **I-cache**: direct-mapped, blocking, read-only.
- **D-cache**: direct-mapped, non-blocking, write-back, write-allocate.
  - A miss takes an MSHR and reads the line; the victim is written back first.
  - Meanwhile hits are served, other misses take other MSHRs, and accesses
    to a line already missing join its MSHR (writes are merged at the fill).
  - TOHOST bypasses it.
- A miss costs the memory latency plus two cycles, plus the latency again for
  a dirty victim.

## Branch prediction

Fetch predicts from the last instruction of each packet (predecode):

- conditional branch: direction from the predictor, target pc + imm
- `jal`: taken, target pc + imm
- return (`jalr`, rs1 = x1/x5, rd not x1/x5): target from the RAS
- other `jalr`: target from the BTB, else pc + 4
- calls push pc + 4 on the RAS

Direction comes from a bimodal table, or TAGE: the bimodal table plus four
tagged tables indexed by PC and the last 4, 8, 16 or 32 branch directions;
the longest-history match predicts. Training is at commit, on committed
branches only. Each instruction carries the history and RAS pointer, so a
redirect restores both.

Results at latency 1 (mispredictions per 1000 instructions / IPC 1-wide / IPC
2-wide):

| Program | None | Bimodal | TAGE |
|---|---|---|---|
| `sum` | 220.5 / 0.509 / 0.604 | 13.6 / 0.934 / 1.317 | 13.6 / 0.934 / 1.317 |
| `bp_patterns` (loop exits, patterns, correlated branches) | 163.0 / 0.605 / 0.748 | 65.5 / 0.792 / 1.055 | 1.2 / 0.995 / 1.519 |
| `bp_sort` (sorting, binary search, recursion) | 150.2 / 0.589 / 0.733 | 27.8 / 0.862 / 1.256 | 17.3 / 0.905 / 1.353 |

A misprediction costs more at 2-wide (twice the slots lost): TAGE over
bimodal is +26% IPC on `bp_patterns` 1-wide, +44% 2-wide.

## Performance

`rtl/perf_counters.sv` gives every cycle `WIDTH` commit slots and `WIDTH`
dispatch slots, each with one cause, so each side adds up to `WIDTH` ×
cycles (tb_top checks this):

- **Commit slots**: committed, or what the ROB head waits for (a load, store,
  multiply, divide or ALU result; an empty ROB; a flush; a group rule). Says
  which instructions are slow.
- **Dispatch slots**: dispatched, or what stopped it (recovery or refill
  after a redirect, waiting on fetch, or the first full resource from the
  back: ROB, issue queue, load or store queue, branch in the group, free
  register, checkpoint). Says what runs out.

Slots that go count as such; the rest count under the reason the first of
them did not. `make perf` collects the counters into tables. The tables here
are 1-wide (`make perf WIDTH=1`); the 2-wide ones are in [Superscalar](#superscalar).

IPC with TAGE by memory latency, without and with caches:

| Program | Instructions | lat 1 | lat 5 | lat 5, caches | lat 20 | lat 20, caches | lat 50 | lat 50, caches |
|---|---|---|---|---|---|---|---|---|
| `sum` | 440 | 0.934 | 0.197 | 0.837 | 0.049 | 0.651 | 0.020 | 0.451 |
| `bp_patterns` | 13836 | 0.995 | 0.200 | 0.989 | 0.050 | 0.972 | 0.020 | 0.940 |
| `bp_sort` | 14997 | 0.906 | 0.196 | 0.895 | 0.049 | 0.865 | 0.020 | 0.808 |
| `isa_edge` | 168 | 0.403 | 0.197 | 0.309 | 0.049 | 0.156 | 0.020 | 0.071 |
| `mem_order` | 116 | 0.487 | 0.194 | 0.388 | 0.049 | 0.228 | 0.019 | 0.125 |
| `stream` | 28703 | 0.998 | 0.200 | 0.996 | 0.050 | 0.956 | 0.020 | 0.709 |

Cache misses (a join is an access to a line already being read):

| Program | I-cache accesses | I misses | D-cache accesses | D misses | D joins | write-backs |
|---|---|---|---|---|---|---|
| `sum` | 462 | 10 (2.2%) | 97 | 9 (9.3%) | 22 | 0 |
| `bp_patterns` | 13886 | 16 (0.1%) | 5 | 2 | 0 | 0 |
| `bp_sort` | 16268 | 39 (0.2%) | 4214 | 40 (0.9%) | 92 | 0 |
| `isa_edge` | 175 | 43 (24.6%) | 10 | 1 | 1 | 0 |
| `mem_order` | 205 | 14 (6.8%) | 66 | 2 (3.0%) | 0 | 0 |
| `stream` | 28755 | 13 (0.0%) | 6657 | 2051 (30.8%) | 4600 | 1026 |

D-cache MSHRs at latency 20 with caches (IPC, and % of cycles the ROB head
waits on a load):

| Program | IPC, 1 MSHR | 2 | 4 | load wait, 1 MSHR | 2 | 4 |
|---|---|---|---|---|---|---|
| `sum` | 0.648 | 0.651 | 0.651 | 0.9 | 0.9 | 0.9 |
| `bp_patterns` | 0.972 | 0.972 | 0.972 | 0.0 | 0.0 | 0.0 |
| `bp_sort` | 0.852 | 0.864 | 0.865 | 3.5 | 3.7 | 3.6 |
| `isa_edge` | 0.156 | 0.156 | 0.156 | 1.7 | 1.7 | 1.7 |
| `mem_order` | 0.228 | 0.228 | 0.228 | 21.8 | 17.9 | 17.9 |
| `stream` | 0.620 | 0.874 | 0.956 | 27.2 | 11.7 | 3.4 |

What this shows:

- At latency 1 the 1-wide core is near its limit of 1 IPC; the loss is mostly
  mispredictions and loads.
- `isa_edge` waits on the divider for 56% of its cycles.
- Without caches, fetch decides everything: one instruction per `latency`
  cycles.
- With caches, the long programs keep most of their speed even at latency 50:
  their code and data fit.
- Several MSHRs pay off when misses are independent: `stream` goes from 0.620
  to 0.956 at latency 20 with 4 MSHRs.
- `mem_order` waits on loads because it is built around loads that get
  flushed, not because of the cache.

## Synthesis

`make synth` synthesizes each block with Yosys to generic gates (sv2v first).
With no cell library, cells are relative area and depth is gate levels, not
ns. Arrays of at least 1 Kbit with one read and one write port count as SRAM
bits (a what-if: they are read in the same cycle, where an SRAM answers a
cycle later). Depth is measured on a netlist mapped for delay.

Each block as in the 2-wide core (decode and the ALU: one copy each):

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
| **core_top** | 4608 | 202032 | 27984 | 150 |

1-wide vs 2-wide (the blocks that change):

| Block | Cells 1-wide | Cells 2-wide | x | Flip-flops 1-wide | 2-wide | Longest path 1-wide | 2-wide |
|---|---:|---:|---:|---:|---:|---:|---:|
| fetch (with RAS) | 1835 | 3700 | 2.02 | 625 | 892 | 23 | 29 |
| rename | 6256 | 9521 | 1.52 | 1474 | 1474 | 19 | 28 |
| issue_queue (16) | 21130 | 33933 | 1.61 | 3840 | 3840 | 59 | 57 |
| prf (64 x 32) | 32210 | 42540 | 1.32 | 2048 | 2048 | 8 | 9 |
| lsq (8 + 8) | 13152 | 13065 | 0.99 | 1389 | 1389 | 62 | 62 |
| cdb_arbiter | 839 | 3173 | 3.78 | 2 | 3 | 15 | 23 |
| rob (32) | 580 + 8672 SRAM bits | 40822 | | 113 | 8780 | 15 | 18 |
| perf_counters | 2680 | 4904 | 1.83 | 865 | 865 | 12 | 18 |
| **core_top** | 154154 + 12256 SRAM bits | 202032 + 4608 | 1.31 | 23940 | 27984 | 129 | 150 |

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

- **Critical path: 150 levels in one cycle** (129 at 1-wide), from the LSQ
  through the CDB arbiter (about 40), issue queue wakeup and select (about
  50), register read (about 10) and the ALU's branch check (about 25). The
  21 levels 2-wide added are all in the arbiter, whose two grants are found
  one after the other.
- **TAGE is 40% of the core** (81K of 202K cells): its tables have too many
  read ports to be SRAM. Bimodal costs 6K cells over no prediction.
- **The register file** is 43K cells: 12 read and 2 write ports.
- **The ROB is the surprise**: with two writes and two reads per cycle its
  arrays are no longer SRAM, so it grows from 580 cells to 41K, most of what
  2-wide costs. Banking it by index parity could fix that.
- **MSHRs**: 1 → 4 adds 4.3K cells and 16 levels to the D-cache.

## Recovery

- **Branch misprediction, one cycle**: rename restores the branch's
  checkpoint and frees it and the younger ones; every structure drops uops
  younger than the branch (by age); fetch restarts at the correct PC. Nothing
  dispatches that cycle.
- **Load-ordering violation, at commit**: the violated load does not commit;
  everything not committed is dropped, rename copies the retirement RAT, and
  fetch restarts at the load.

## Memory ordering

Speculative load bypassing. A load goes as soon as it has its address: it
forwards from the youngest older store covering its bytes, waits if one
covers only some, else reads memory. It skips older stores with unknown
addresses and records which. Stores write memory only after they commit.
When a store commits, a finished load that skipped it and overlaps it is
marked violated and flushes from the ROB head.

Uncached memory is ordered like RAM. Two more rules, for devices:

- **I/O loads** go only from the ROB head, once every older store has left
  the store queue: never down a wrong path, never forwarded from a store.
- **FENCE** dispatches only in slot 0 with the ROB empty and the LSQ idle
  (no committed store waiting, no uncached write unacknowledged), so nothing
  after it starts before everything before it is done. Waiting shows as the
  `fence` dispatch slot.

The test system's `uc_dev` makes both visible: COUNT counts its reads (a
wrong-path read changes later values), and SNAP copies an uncached RAM word,
with I/O writes passing slower RAM writes unless a FENCE is between them.

## Verification

1. **Reference model**: `scripts/iss.py`, an in-order RV32IM simulator.
2. **Commit-trace comparison**: one line per retired instruction, compared by
   `make check`.
3. **Unit tests**: 16 testbenches in `tb/unit/`, each against a model; the
   blocks that change with `WIDTH` are tested at 1 and 2. See
   [tb/README.md](../tb/README.md).
4. **Programs**: hand-written assembly, C programs, and random programs
   (`make random`; with uncached RAM, COUNT and fenced SNAP accesses).
5. **Performance counters**: `make perf`.

## Superscalar

The core is 2-wide by default, built in steps 12–16. `WIDTH=1` stayed
identical to the cycle after every step, so the comparison below is fair. The
commit trace is unchanged: tb_top writes up to `WIDTH` lines per cycle.

| Stage | 2-wide | Rule that keeps it simple |
|---|---|---|
| Fetch | two words per request, a 4-entry queue | A packet ends after a branch or jump, or at a line end, so the predictor is looked up once per cycle |
| Decode | two decoders | |
| Rename | two lookups, two free registers | A source written by the first instruction takes its new register; a branch ends the group, so a checkpoint is never mid-group |
| Dispatch | two allocation ports in the ROB, issue queue and LSQ | In order: the second goes only if the first does |
| Issue | two ALUs | ALU chosen by ROB index; branches on ALU 0 only |
| CDB | two buses | Two winners per cycle from the arbiter |
| Commit | two per cycle | The group stops before a load or store after a store, a second branch, or a violated load |
| Register file | 12 read, 2 write ports | |

Unchanged: one memory access per cycle, the multiplier and divider, and
recovery.

### Results

IPC with TAGE, 1-wide / 2-wide:

| Program | lat 1 | lat 5, caches | lat 20, caches | lat 50, caches |
|---|---|---|---|---|
| `sum` | 0.934 / 1.317 (1.41x) | 0.837 / 1.140 (1.36x) | 0.651 / 0.821 (1.26x) | 0.451 / 0.526 (1.17x) |
| `bp_patterns` | 0.995 / 1.519 (1.53x) | 0.989 / 1.506 (1.52x) | 0.972 / 1.467 (1.51x) | 0.940 / 1.396 (1.49x) |
| `bp_sort` | 0.906 / 1.353 (1.49x) | 0.895 / 1.329 (1.48x) | 0.865 / 1.263 (1.46x) | 0.808 / 1.140 (1.41x) |
| `isa_edge` | 0.403 / 0.465 (1.15x) | 0.309 / 0.335 (1.08x) | 0.156 / 0.166 (1.06x) | 0.071 / 0.073 (1.03x) |
| `mem_order` | 0.487 / 0.611 (1.25x) | 0.388 / 0.438 (1.13x) | 0.228 / 0.245 (1.07x) | 0.125 / 0.130 (1.04x) |
| `stream` | 0.998 / 1.493 (1.50x) | 0.996 / 1.539 (1.55x) | 0.956 / 1.279 (1.34x) | 0.709 / 0.809 (1.14x) |

Where the slots go at latency 1 (% of slots; blank is zero):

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

Fetch packets at latency 1. Each cycle fetch gets at most one packet:
**2 instructions**, or **1** when the first is a branch or jump or the second
is in the next cache line. Fetch does not get a packet every cycle: it waits
while its queue is full.

| Program | Packets | 2 instructions | 1: branch or jump | 1: cache line ends | Average per packet | Actual IPC |
|---|---|---|---|---|---|---|
| `sum` | 322 | 46.6% | 22.7% | 30.7% | 1.47 | 1.317 |
| `bp_patterns` | 7900 | 76.7% | 15.5% | 7.8% | 1.77 | 1.519 |
| `bp_sort` | 10461 | 62.1% | 30.6% | 7.3% | 1.62 | 1.353 |
| `isa_edge` | 120 | 55.8% | 28.3% | 15.8% | 1.56 | 0.465 |
| `mem_order` | 158 | 69.6% | 24.1% | 6.3% | 1.70 | 0.611 |
| `stream` | 17973 | 60.0% | 25.7% | 14.3% | 1.60 | 1.493 |

Window sizes (ROB 64 also has 96 registers). Every other program, and
latency 20 with caches, ran the same to the cycle in every variant:

| Program | as built (ROB 32, IQ 16, 4 checkpoints) | 8 checkpoints | IQ 32 | ROB 64 | all three |
|---|---|---|---|---|---|
| `isa_edge`, lat 1 | 0.465 | 0.464 | 0.465 | 0.465 | 0.464 |
| `stream`, lat 1 | 1.493 | 1.509 | 1.493 | 1.493 | 1.509 |

What this shows:

- **2-wide is 1.4–1.5x as fast** on the longer programs, and keeps most of
  that with caches. `isa_edge` (divides) and `mem_order` (flushes) gain less.
- **No single limit**: the commit slots wait on an ALU result (chains of
  dependent instructions) 7–24% of the time and on loads up to 15% (29% in
  `mem_order`); the dispatch slots wait on fetch 7–25%.
- **The group rules cost little**: at most 5.6% of dispatch slots and 3.4% of
  commit slots.
- **The window is big enough**: a bigger ROB, issue queue or checkpoint count
  only moves the stall to the next resource.
- **MSHRs matter more at 2-wide**: `stream` at latency 20 with caches runs
  0.621 / 1.136 / 1.279 with 1 / 2 / 4 MSHRs.
- **Cost**: 1.31x the cells and 129 → 150 levels, mostly the ROB and the
  arbiter (see [Synthesis](#synthesis)).

## Build steps

1. Parameters decided
2. Reference model runs `smoke` and `sum`
3. In order end to end: fetch, decode, rename, ROB, commit, one ALU
4. Issue queue and CDB: out-of-order execution
5. Loads and stores through the LSQ, with speculative load bypassing
6. Branch prediction: recovery with checkpoints, bimodal, BTB, RAS, then TAGE
7. Multiplier and divider (done before step 6)
8. Random-program tests; performance counters
9. Caches in front of a slow memory
10. Non-blocking D-cache (MSHRs)
11. Synthesis with Yosys
12. Commit `WIDTH` per cycle
13. Two ALUs and two CDBs
14. Rename and dispatch `WIDTH` per cycle
15. Fetch and decode `WIDTH` per cycle
16. Measure 1-wide vs 2-wide; 2 becomes the default

Every superscalar step (12–16) kept `WIDTH=1` identical to the cycle.

## Possible extensions

- **Front end**: fetch past a taken branch or keep a second request in
  flight (needs a BTB looked up by PC); I-cache prefetch.
- **Timing and area**: a two-grant arbiter that finds both winners at once;
  a ROB banked by index parity.
- **Memory**: loads passing an older waiting load; a predictor for loads
  that keep getting flushed; a write buffer for D-cache victims.
- **Prediction and recovery**: TAGE's alternate-prediction counter;
  walk-back recovery, to measure what checkpoints buy.
- **Divider**: finish early on small dividends.
- **ISA**: exceptions and CSRs (ecall, ebreak and illegal instructions are
  no-ops now).
