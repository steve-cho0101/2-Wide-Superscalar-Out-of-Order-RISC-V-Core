# Design log

Decisions and surprises, newest first. Each entry: the problem, the options,
what was chosen and why, and what came of it. Step numbers refer to the
[build steps](spec.md#build-steps).

## At a glance

| Step | Decision | Main result |
|---|---|---|
| 16 | [2-wide is the default; window unchanged](#2-wide-is-the-default-the-window-stays-as-it-is) | 1.41–1.53x IPC for 1.31x cells; fetch, not the window, is the limit |
| 15 | [Fetch two words per request; a packet ends at a jump](#fetch-two-instructions-per-request-a-packet-ending-at-a-jump) | IPC passes 1 (up to 1.519) |
| 14 | [Rename and dispatch as an in-order prefix](#rename-and-dispatch-width-per-cycle-as-an-in-order-prefix) | Correct at 2-wide; IPC waits on fetch |
| 13 | [Two ALUs, ALU picked by ROB index](#width-alus-and-cdbs-the-alu-picked-by-rob-index) | No second select needed |
| 12 | [Commit two per cycle, with three group rules](#commit-width-per-cycle-with-three-group-rules) | Group rules cost 0–3% of slots |
| 11 | [Issue queue select as a tree](#issue-queue-select-as-a-tree) | Critical path 338 → 140 levels, same IPC |
| 11 | [Yosys to generic gates; SRAM as a what-if](#synthesis-with-yosys-to-generic-gates-sram-as-a-what-if) | Found the select chain; TAGE is half the core |
| 10 | [Non-blocking D-cache; reads carry an id](#non-blocking-d-cache-with-mshrs-memory-reads-carry-an-id) | `stream` 0.620 → 0.956 IPC at latency 20 |
| 9 | [Blocking direct-mapped caches](#blocking-direct-mapped-caches-compared-at-the-same-memory-latency) | `bp_patterns` 0.050 → 0.972 IPC at latency 20 |
| 8 | [Counters count slots, not events](#performance-counters-count-slots-not-events) | Every cycle has exactly one cause |
| 6 | [TAGE, trained at commit](#tage-for-branch-direction-trained-at-commit) | `bp_patterns` 65.5 → 1.2 mispredictions / 1000 |
| 6 | [Predict from the instruction (predecode)](#fetch-predicts-from-the-instruction-itself-the-btb-holds-jalr-targets-only) | No BTB misses for direct branches |
| 6 | [Checkpoints, kill by age](#misprediction-recovery-rat-checkpoints-wrong-path-uops-killed-by-age) | One-cycle recovery |
| 7 | [Iterative divider](#divider-is-iterative-one-quotient-bit-per-cycle) | 33 cycles, corner cases for free |
| 7 | [3-stage multiplier](#multiplier-is-a-3-stage-pipeline) | One per cycle, far from the critical path |
| 5 | [Speculative load bypassing](#speculative-load-bypassing-with-a-flush-from-the-load-at-commit) | Flush from the load at commit |
| 4 | [Round-robin CDB arbiter](#cdb-arbiter-uses-round-robin) | No unit starves |
| 4 | [Free list restores only its head](#free-list-recovers-from-a-misprediction-by-restoring-only-its-head) | 6 bits per checkpoint |
| 4 | [PRF bypasses the CDB](#register-file-bypasses-the-cdb-value-to-its-read-ports) | Back-to-back dependent ops, no area cost |
| 3 | [Variable-latency memory interface](#variable-latency-memory-interface-caches-planned) | Caches went in without rewriting fetch or the LSQ |

---

## 2-wide is the default; the window stays as it is

*2026-12-20, step 16*

**Problem.** Steps 12–15 made every in-order stage `WIDTH` wide. Measure 2
against 1, decide whether the window (ROB 32, issue queue 16, 4
checkpoints), sized for 1-wide, must grow, and pick the default.

**Options**
- Default: keep 1, or make 2 the default.
- Window: grow the ROB (with more registers), the issue queue, the
  checkpoints, or none.

**Choice: 2 is the default; the window is unchanged.**
- 2-wide gives 1.41–1.53x the IPC at latency 1 on the four programs not bound
  by the divider or flushes (`isa_edge` 1.15x, `mem_order` 1.25x), and
  1.26–1.51x at latency 20 with caches, for 1.31x the cells.
- Window sizes tried alone and together (ROB 64 with 96 registers, issue
  queue 32, 8 checkpoints) on all six programs, at latency 1 and at latency 20
  with caches: IPC moved only on `stream` at latency 1 (+1% with 8
  checkpoints) and `isa_edge` (one cycle).
- A bigger resource just moved the stall to the next one: `bp_patterns`
  filled the issue queue instead of the checkpoints, `stream` the load queue
  instead of the ROB.

**Result**
- What limits 2-wide: **fetch** (1.47–1.77 instructions per packet; 15–31%
  of packets end at a branch or jump, 6–31% at a line end) and chains of
  dependent instructions.
- The group rules cost little: a branch ending a rename group blocks at most
  5.6% of dispatch slots; commit group rules at most 3.4% of commit slots.
- Two cost surprises from `make synth`:
  - **The ROB**: 580 cells + 8.7 Kbit SRAM → 41K cells of flip-flops. Two
    write and two read ports make it no longer an SRAM; it is most of the 48K
    cells added. Fix if it matters: bank it by index parity.
  - **The CDB arbiter**: its round-robin walk over five units with two grants
    added 21 levels to the critical path (129 → 150). Fix if it matters: a
    two-grant arbiter that finds both winners at once.
- Tooling: `make perf`, `make synth`, `make random` and tb_top default to 2;
  `make perf` adds the group-rule columns and a fetch-packet table;
  `make synth` adds a 1-wide vs 2-wide table.

## Fetch two instructions per request, a packet ending at a jump

*2026-12-20, step 15*

**Problem.** Fetch brought one instruction per cycle, so the 2-wide back end
could never pass IPC 1. After step 14, half the dispatch slots waited on
fetch.

**Options**
- More instructions: (a) two requests in flight, which means picking the next
  PC before the instruction arrives (a BTB for every taken branch); or (b) one
  request answered with two words, keeping predecode.
- The packet: predict both instructions (two lookups, two history shifts per
  cycle), or end the packet after the first branch or jump.
- The queue: a queue of pairs, or of instructions twice as deep.

**Choice: (b), the packet ends at a jump, a queue of instructions.**
- The instruction port answers with the word asked for and the next one
  (`imem_resp_t`). The second word counts only inside the same 16-byte line
  (the I-cache reads one line); the word memory follows the same rule, so
  caches on and off fetch the same packets.
- A packet holds at most one branch or jump, as its last instruction. The
  predictor is looked up once, at that instruction, which alone chooses the
  next request, exactly as before.
- The queue holds instructions, 2 x `WIDTH` deep, with room kept for a whole
  packet in flight. Decode takes from it as before; a queue of pairs would
  have split pairs across decode cycles.
- At `WIDTH=1`: a 1-instruction packet and a 2-entry queue, the old fetch to
  the cycle.
- Cost: a longer path (the first word's predecode picks the lookup PC, then
  the predictor, then the next request).

**Result**
- `make perf` at `WIDTH=1`: identical (all 80 rows).
- At `WIDTH=2`, latency 1, TAGE, IPC passes 1: `bp_patterns` 1.519, `stream`
  1.493, `bp_sort` 1.353, `sum` 1.317 (each about 0.9 before). `mem_order`
  0.611 and `isa_edge` 0.465 move less (flushes, mispredictions, checkpoints).
- fetch_tb found one testbench timing bug: it answered the predictor before
  the arriving words had settled.

## Rename and dispatch WIDTH per cycle, as an in-order prefix

*2026-12-20, step 14*

**Problem.** Here two instructions in one cycle stop being two copies of one:
the second may read or overwrite what the first writes, and both may want a
free register and a checkpoint.

**Options**
- Dependencies: (a) chain two RAT writes in one cycle (a long path); or (b)
  read both from the RAT and patch the second where an older slot writes its
  source or `rd` (a compare per pair of slots, the usual approach).
- Group shape: any slot goes when it can, or only a prefix (slot k only if
  slot k-1 goes).

**Choice: (b), and a prefix everywhere.**
- A source taken from an older slot is never ready, even if its old register
  is on a bus that cycle (that result cannot exist yet).
- The k-th writer gets the k-th free register; a checkpoint saves the
  free-list head after them.
- A branch or jump ends the group: at most one checkpoint per cycle, and it
  is the RAT after the whole group.
- Dispatch: the ROB, issue queue and LSQ each have `WIDTH` allocation ports
  whose ready means "slots 0..k all fit" (computed from the uops, not from
  the valids, which depend on it); core_top ANDs them along the slots.
- LSQ: a load's "older stores" mark counts the stores ahead of it in the
  group. Without that, a load dispatched with an older store to the same
  word bypasses it unseen (lsq_tb catches it directly; the core fails few
  random programs, as such pairs are rare).
- `WIDTH` decoders on the queue's two oldest entries; the dispatch counters
  count `WIDTH` slots, with a new reason: a branch ahead in the group.

**Result**
- `make perf` at `WIDTH=1`: identical (all 80 rows); 300 random programs pass
  at `WIDTH=2`.
- IPC at `WIDTH=2` does not move (`bp_sort` 0.916, `mem_order` 0.516,
  `isa_edge` 0.439): fetch still brings one instruction per cycle, so about
  half the dispatch slots wait for it. Step 15 widens fetch.

## WIDTH ALUs and CDBs; the ALU picked by ROB index

*2026-12-20, step 13*

**Problem.** Two instructions per cycle need two ALUs to run on and two buses
to finish on, or the back end caps IPC at 1.

**Options** for which ALU an ALU uop uses
- (a) Its slot in the dispatch group: a new field, and ALU 1 unused until
  dispatch widens.
- (b) Dynamic: send the two oldest ready ALU uops to the two ALUs. Needs a
  second select run after the first (twice the select depth, the path
  synthesis flagged).
- (c) Fixed by ROB index: `rob_idx % WIDTH`.

**Choice: (c), with branches and jumps always on ALU 0.**
- Consecutive instructions have consecutive ROB indices, so the two of a
  dispatch group go to different ALUs, as (a) would, and nothing new is
  stored.
- Each ALU keeps its own select tree, side by side.
- Branches on ALU 0 only: one branch resolves per cycle, and `br` keeps one
  source.
- Cost: two ready ALU uops with the same index parity wait for one ALU while
  the other may idle.
- The arbiter generalises to N units and G grants: round robin from just
  after the last winner; the first G requesters win, the first on bus 0.
- ALU 1 can hold a result younger than a mispredicted branch waiting for a
  bus (it gets no branches), so it now drops it. ALU 0 never needs to.

**Result**
- `make perf` at `WIDTH=1`: identical (all 80 rows); 300 random programs pass
  at `WIDTH=2`.
- IPC moves a little with fetch and dispatch still 1 per cycle: `bp_sort`
  0.906 → 0.916, `mem_order` 0.496 → 0.516, `isa_edge` 0.435 → 0.439.
- tb_top now also checks that two buses never carry the same instruction.

## Commit WIDTH per cycle, with three group rules

*2026-12-20, step 12*

**Problem.** The first superscalar step, built back to front: commit must
drain two per cycle before anything upstream supplies two. Some things one
commit did alone now happen twice in a cycle, or one before the other.

**Options**
- Give every shared resource `WIDTH` ports (two store-queue commits, a second
  predictor training port, a same-cycle violation check from a committing
  store to the loads behind it), or
- let a commit group stop early in the rare cases where two instructions
  need the same port.

**Choice: stop the group.** Slot k commits only if slot k-1 does, and the
group stops before:
1. **A load or store after a store**: one store per cycle enters the store
   queue's completed part, and a store's violation check runs as it commits,
   so a younger load must commit a cycle later to see its violated bit.
2. **A branch or `jalr` after another**: the predictor trains one per cycle.
3. **A violated load**: at the head it flushes; further back it stops the
   group and flushes from the head next cycle. The ROB now raises `flush`
   itself.

Everything else widened directly: free list (`WIDTH` frees), retirement RAT
(the youngest write wins), LSQ (`WIDTH` loads leave), trace read ports. The
counters get `WIDTH` commit slots and a new reason, "group rule".

**Result**
- `make perf` at `WIDTH=1`: identical (all 80 rows).
- At `WIDTH=2` with dispatch still 1 per cycle, IPC is mostly unchanged;
  `isa_edge` 0.403 → 0.435 (a backed-up ROB drains two per cycle after a
  divide). Group rules cost 0–3% of slots (`mem_order` 3.0%, `bp_sort` 1.8%).
- 300 random programs pass in five configurations. They first failed in 69
  seeds, all in the testbench: at `WIDTH=2` an instruction can commit in the
  same cycle as the end-of-program store, after the counters stopped.

## Issue queue select as a tree

*2026-12-20, step 11*

**Problem.** Synthesis put the critical path at 338 gate levels, 240 of them
the issue queue's select: a loop over 16 entries, each comparing with the
oldest ready entry so far, so the 16 steps ran one after another.

**Options**
- (a) Split the queue per unit: smaller selects, but an entry can no longer
  go to whichever queue has room.
- (b) An age matrix: a bit per pair of entries; select becomes a wide AND,
  but the matrix must be updated on every insert.
- (c) The same comparisons, arranged as a tree.

**Choice: (c).** Entries meet in pairs and the older ready one goes on, for
log2(16) = 4 rounds. Ages in flight are all different, so it picks exactly
the same entry. `IQ_DEPTH` must now be a power of two.

**Result**
- Issue queue: 256 → 60 levels, 31K → 21K cells.
- Core critical path: 338 → 140 levels, now spread over the LSQ, arbiter,
  wakeup and select, register read and ALU.
- Every `make perf` number is the same to the cycle (25 configurations); 240
  random programs pass; 7 planted bugs in the tree, all caught.

## Synthesis with Yosys to generic gates; SRAM as a what-if

*2026-12-20, step 11*

**Problem.** What do the IPC features cost in area and timing? Yosys reads
only part of SystemVerilog, and there is no cell library or SRAM compiler.

**Options**
- A real library (an open PDK such as SkyWater 130) for ns and µm², or
  generic gates for relative numbers.
- Every array as flip-flops, or arrays that could be SRAM counted apart.

**Choice: generic gates, through sv2v (`make synth`).**
- Cells as relative area, gate levels as depth.
- Depth is measured on a netlist mapped for delay with Kogge-Stone adders:
  the area mapping turned a 32-bit adder back into a 46–62 level ripple chain
  (11 levels mapped for delay).
- Arrays of at least 1 Kbit with one read and one write port count as SRAM
  bits. Without that, each 4 KiB cache was 100K cells of flip-flops and
  muxes, hiding the logic around it. It is a what-if: those arrays are read
  in the same cycle, where an SRAM answers a cycle later.

**Result**
- Critical path: 338 levels, one cycle from the LSQ through the arbiter,
  issue queue wakeup and select, register read and the ALU's branch check.
  About 240 of them are the issue queue's select → see the previous entry.
- TAGE is half the core (81K of 161K cells): its tables have 8–9 read ports,
  so they stay flip-flops.
- 1 → 4 D-cache MSHRs: +4.3K cells, +16 levels. The multiplier stage (38
  levels) and the PRF bypass (no area, 5 levels) are cheap.

## Non-blocking D-cache with MSHRs; memory reads carry an id

*2026-12-20, step 10*

**Problem.** The blocking D-cache stalls everything behind a miss; the LSQ
had one read in flight, so there was nothing to overlap anyway; and the store
queue filled behind store misses.

**Options**
- Answers: (a) keep them in order, holding a hit's answer behind a miss; or
  (b) give each read an id and answer in any order.
- Writes to a missing line: (c) block them; or (d) keep their bytes in the
  MSHR and merge them when the line arrives.

**Choice: (b) and (d).**
- Reads carry a 3-bit id: the LSQ sends the load's queue slot and keeps up
  to 8 reads in flight. A slot is not reused while its read is out, so a
  flushed load's late answer cannot land on a new load.
- 4 MSHRs of up to 4 waiting reads each; one queue toward memory (a victim's
  write-back goes before the line read); an answer queue of 8 (one per id,
  so it cannot overflow).
- The victim is written back and invalidated when the MSHR is allocated, so
  nothing needs the old line meanwhile.
- A waiting read sees writes accepted after it. The LSQ never lets that
  matter: stores reach the cache only after commit.
- A new test, `stream`, walks an array twice the D-cache's size, so misses
  are frequent and independent.

**Result**
- `stream` at latency 20: IPC 0.620 / 0.874 / 0.956 with 1 / 2 / 4 MSHRs
  (load wait at the ROB head 27% → 3%).
- The other programs gain from non-blocking writes, not extra MSHRs (the
  store queue no longer fills): latency 20, `sum` 0.618 → 0.651, `bp_sort`
  0.846 → 0.865; latency 50, 0.369 → 0.451 and 0.755 → 0.808.
- 14 planted D-cache bugs, all caught; the one survivor was a redundant
  limit, now removed.

## Blocking direct-mapped caches, compared at the same memory latency

*2026-12-19, step 9*

**Problem.** Without caches, fetch delivers one instruction every
`MEM_LATENCY` cycles: IPC 0.05 at latency 20.

**Options.** Direct-mapped or set-associative; blocking or non-blocking;
write-back or write-through; and how to compare with and without caches.

**Choice: direct-mapped, blocking, 16-byte lines, 4 KiB each; a write-back,
write-allocate D-cache.**
- A hit answers in one cycle, so fetch and the LSQ did not change: they
  already waited on `req_ready`, which a cache lowers during a miss.
- Behind the caches, `line_mem` moves a line per request with the same
  `MEM_LATENCY`, so "with" and "without" differ only in the caches.
- Blocking is enough for now: the LSQ has one read in flight (until step
  10).
- Sizes are parameters: random programs run with 32–256-byte caches, so
  lines conflict and get written back all the time.

**Result**
- Latency 20: `bp_patterns` 0.050 → 0.972 IPC, `bp_sort` 0.049 → 0.846; at
  latency 50 they keep 0.940 and 0.755. Short programs gain less
  (first-touch misses).
- The store queue now fills behind store misses → step 10.

## Performance counters count slots, not events

*2026-12-19, step 8*

**Problem.** Counting events (cycles the ROB is full, the issue queue is
full, ...) double-counts: in one cycle all of them can be true, and the
counts no longer say what to fix.

**Options**
- (a) One counter per event, overlapping.
- (b) Exactly one cause per cycle, from one point in the pipeline
  (top-down style).
- (c) The same, from two points.

**Choice: (c).**
- **Commit slot**: what the ROB head waits for → which instructions are
  slow.
- **Dispatch slot**: which resource ran out, from the back first (ROB, issue
  queue, load/store queue, then rename's register or checkpoint) → what to
  make bigger.
- Each set adds up to the cycle count, which tb_top checks, so no cause is
  lost or counted twice.
- The counters are in the RTL, not the testbench: they can be read through
  CSRs later and counted in synthesis.
- The cycle count ends when the store to TOHOST commits, so committed
  instructions match the trace exactly (IPC moved < 0.5%).

**Result.** At latency 1 the core commits 90–99.5% of cycles on the branchy
programs; `isa_edge` runs out of checkpoints behind its divides (31% of
dispatch slots); at latency 5, fetch leaves 78% of dispatch slots empty.

## TAGE for branch direction, trained at commit

*2026-12-19, step 6*

**Problem.** A 2-bit counter per branch learns only each branch's usual
direction: it mispredicts every exit of a short loop and every branch that
depends on the branches before it.

**Options**
- Predictor: (a) bimodal; (b) gshare (one table, PC XOR history); (c) TAGE
  (tagged tables with longer and longer histories; the longest match
  predicts).
- Training: at resolve (out of order, wrong-path branches too), or at commit
  (in order, real branches only).

**Choice: (c), trained at commit; bimodal (`PRED=1`) and none (`PRED=0`) kept
for comparison.**
- 4 tables x 256 entries, histories 4 / 8 / 16 / 32, 9-bit tags, 3-bit
  counters, 2-bit useful counts halved every 2048 branches.
- On a misprediction, a new entry in the first longer table with useful = 0.
- At commit the tables are read again with the branch's PC and history
  (an entry may have changed since fetch; that only affects training).
- Left out: the "use the alternate for a new entry" counter.

**Result** (latency 1; mispredictions per 1000 instructions, IPC)

| Program | None | Bimodal | TAGE |
|---|---|---|---|
| `bp_patterns` | 163.0, 0.605 | 65.5, 0.792 | 1.2, 0.995 |
| `bp_sort` | | 27.8, 0.861 | 17.3, 0.905 |
| `sum` | | 13.6 | 13.6 (too few branches to tell) |

- Random programs cannot show the difference: their branches depend on
  random data.
- Size: 14 Kbit for the tagged tables, against 512 bits for bimodal.

## Fetch predicts from the instruction itself; the BTB holds jalr targets only

*2026-12-19, step 6*

**Problem.** A predictor needs the next PC before the instruction is decoded.
Usually that means a BTB lookup by PC at request time.

**Options**
- (a) A BTB for every taken branch and jump.
- (b) Predecode: with one request in flight, fetch sends the next request
  when an instruction arrives, so it can look at it. Branch and `jal`
  targets are `pc + imm`, returns come from the return stack, and only other
  `jalr` targets need a table.

**Choice: (b).**
- No BTB misses for direct branches and jumps, and the global history holds
  exactly the conditional branches.
- Cost: a path from memory's answer through predecode, the predictor and an
  adder to the next request.
- It stops working with more than one request in flight: then (a) is needed.
- Each instruction carries the history before it and the return-stack
  pointer after it, so a misprediction or flush restores both exactly.

**Result.** `sum` IPC 0.507 → 0.930 with any predictor; a call followed by its
return costs no cycles (fetch_tb checks this).

## Misprediction recovery: RAT checkpoints, wrong-path uops killed by age

*2026-12-19, step 6*

**Problem.** Once fetch runs past unresolved branches, a misprediction must
undo the rename state (RAT and free list) and drop the wrong-path uops in the
issue queue, the units and the LSQ.

**Options for the rename state**
- (a) Checkpoints: a copy of the RAT at each branch, restored in one cycle.
  768 flops plus a 4:1 mux on every RAT bit; rename stalls at a fifth
  unresolved branch.
- (b) Walk-back: undo renames one per cycle from the ROB tail, using the
  `rd` and `prd_old` the ROB already holds. No storage, any number of
  branches, but up to 31 cycles.

**Options for the kill**
- (c) A branch mask per uop: a correct prediction must clear its bit in every
  entry everywhere, including a uop being dispatched that cycle.
- (d) By age: drop a uop whose ROB index is younger than the branch's
  (measured from the ROB head, as the issue queue already does for select).

**Choice: (a) and (d).**
- One-cycle restore. Each checkpoint records its branch's ROB index, so a
  misprediction frees its own and every younger checkpoint.
- Every branch and jump takes one.
- Kill by age: a correct prediction changes nothing but its checkpoint, so
  no mask clearing and no same-cycle corner case, for one subtract and
  compare per entry.
- Dispatch is held off in the mispredict cycle (rename holds wrong-path work
  then). The busy table is not restored.
- Two kills turned out unnecessary: the ALU's result register (it holds the
  resolving branch that cycle) and the LSQ's execute port (a wrong-path
  write lands past the new tail, rewritten before use).

**Result.** With fetch predicting not taken, `sum` goes from IPC 0.44 (stop
at every branch) to 0.51, with 98 of 132 branches mispredicted. Walk-back as
an option, to measure what checkpoints buy, is left for later.

## Divider is iterative, one quotient bit per cycle

*2026-12-19, step 7*

**Problem.** RV32M needs `div`, `divu`, `rem`, `remu`. Division does not split
into independent pieces like a multiply, and programs divide rarely.

**Options**
- (a) Radix-2 restoring: one compare-and-subtract per cycle, 32 cycles.
- (b) Non-restoring: same speed, no restore mux.
- (c) Radix-4 / SRT: two bits per cycle, much more logic.
- (d) Early exit: skip leading zero bits of small dividends.

**Choice: (a), one at a time,** on magnitudes with a sign fix at the end; the
result asks for the CDB 33 cycles after it starts.
- The RISC-V corner cases need no special path: divide by zero subtracts 0
  every step (quotient all ones, remainder = dividend), and -2^31 / -1 works
  because 2^31 fits as an unsigned magnitude.
- Out-of-order execution keeps other instructions moving meanwhile.

**Result.** `isa_edge`'s divide cases and 20000 random divisions match the
models. Early exit (d) is the cheap speed-up if programs divide often.

## Multiplier is a 3-stage pipeline

*2026-12-19, step 7*

**Problem.** RV32M needs `mul`, `mulh`, `mulhsu`, `mulhu`. A 32 x 32 multiply
is too slow for one cycle, and programs multiply in loops.

**Options**
- (a) One cycle: simplest, but the multiply sets the clock.
- (b) A pipeline of 2–4 stages: one per cycle, a few cycles of latency.
- (c) Iterative: small, but about 32 cycles each.

**Choice: (b), 3 stages**: register the operands, multiply, select the half.
- Each operand is extended to 33 bits (sign or zero), so all four variants
  are one signed 33 x 33 multiply.
- The multiply has a full stage to itself, which FPGA DSP blocks or a
  synthesis tool can retime.
- The whole pipeline stalls while its result waits for the CDB.

**Result.** `sum` and `isa_edge`'s multiply cases match. Yosys put the
multiply stage at 38 levels against 338 for the core's critical path: three
stages are plenty.

## Speculative load bypassing, with a flush from the load at commit

*2026-12-19, step 5*

**Problem.** A load whose older stores have unknown addresses either waits
for all of them (safe, slow) or goes ahead and may read a stale value.

**Options**
- (a) Wait (the first version of the LSQ).
- (b) Go ahead, keep finished loads until they commit, and check them as
  each older store completes.
- For (b), undo a violation: flush at once from the load (a RAT checkpoint
  at every load), or when the load reaches the ROB head (only the committed
  state needed).

**Choice: (b), flushed at commit.**
- Each load records which older stores it skipped (a bit per store-queue
  slot; a younger store covering all its bytes clears the older bits).
- When a store commits, any finished load that skipped it and overlaps it is
  marked violated.
- At the ROB head a violated load does not commit: every block drops what is
  not committed, rename copies the retirement RAT, the free list moves its
  head back, completed stores keep draining, and fetch restarts at the load.
  The rerun cannot be flushed again: every older store has committed.
- Checking at store commit finds violations later than at store execute, but
  needs no age comparison (every load in the queue is younger).
- The same flush can serve exceptions later.

**Result**
- `mem_order` matches the reference model with 12 flushes at latency 1 (none
  at 3 or 10: fetch is then too slow for a load to get ahead).
- 8 deliberately broken versions all fail; tb_top's "no register outstanding
  while the ROB is empty" check catches the free-list leak.
- Not done: a predictor so a load that keeps being flushed waits instead.

## CDB arbiter uses round robin

*2026-12-18, step 4*

**Problem.** Four units can finish in the same cycle, but the CDB carries one
result. A unit that loses keeps its result and asks again, so the policy
decides who waits and how long.

**Options**
- (a) Fixed priority: tiny, but a unit can starve.
- (b) Round robin: the last winner goes to the back of the line.
- (c) Oldest first by ROB index: helps commit, but needs age comparisons
  across the ROB wrap.

**Choice: (b).** No unit starves: a waiting result gets the CDB within 3
cycles.

**Result.** cdb_arbiter_tb holds requests until granted; over 5000 random
cycles the longest wait was 3. (With five units and two grants at 2-wide,
this walk became the extra depth on the critical path; see step 16.)

## Free list recovers from a misprediction by restoring only its head

*2026-12-18, step 4*

**Problem.** On a misprediction, every physical register handed out after the
branch must go back to the free list, in one cycle.

**Options**
- (a) Save the head pointer at each branch and restore it.
- (b) Save a copy of the whole free list per checkpoint (32 x 6 bits).
- (c) Walk the ROB and free the wrong-path registers one per cycle.

**Choice: (a), 6 bits per checkpoint.** The free list is a FIFO: rename takes
from the head, commit adds at the tail, and taking a register does not erase
its slot, so restoring the head puts every register taken since the branch
back, in order. It is safe because:
1. **The tail never needs restoring.** Only instructions older than every
   unresolved branch commit, and wrong-path ones never do, so everything
   freed since the checkpoint was freed correctly.
2. **The tail cannot overwrite the restored slots.** They and the free ones
   hold at most 64 − 32 = 32 registers, exactly the FIFO's depth.

The checkpoint saves the head *after* the branch's own allocation: a `jalr`
writes `rd` and takes a checkpoint in the same cycle, and its register must
stay allocated when its own misprediction is undone.

**Result.** free_list_tb checks restores against a queue model, including
nested checkpoints, a `jalr`, and a restore in the same cycle as a free.

## Register file bypasses the CDB value to its read ports

*2026-12-18, step 4*

**Problem.** The PRF is written at the clock edge but read during the cycle.
A uop woken by a CDB broadcast and issued that same cycle would read the old
value.

**Options**
- (a) Bypass: a read of the register the CDB is writing returns the CDB
  value.
- (b) The issue queue waits a cycle after a wakeup.

**Choice: (a).** Dependent instructions issue back to back, for one
comparator and one mux per read port.

**Result** (step 11, Yosys). No measurable area (within ABC's noise; the read
ports cost 30K cells either way); 1 level in the PRF alone, 5 levels on the
core's critical path (137 vs 132).

## Variable-latency memory interface, caches planned

*2026-12-18, step 3*

**Problem.** Caches only help in front of a slow memory, but fetch and the
LSQ were written for a memory that always answers in 1 cycle.

**Options**
- (a) Keep the fixed interface and rewrite fetch and the LSQ when the caches
  arrive.
- (b) Switch now to a request/response interface with variable latency.

**Choice: (b).** `mem_req_t` / `req_ready` / `mem_resp_t`, with the latency
a parameter (default 1). Fetch and the LSQ must pass at a high latency
(`MEM_LATENCY=30`) as well as at 1.

**Result**
- The caches went in behind this interface (step 9). It grew twice: answers
  out of order by id (step 10) and two words per instruction answer (step
  15).
- With TAGE, 1-wide: at latency 20, IPC 0.05 without caches against
  0.65–0.97 with them; at latency 50, 0.02 against 0.45–0.94.

## Project set up

*2026-12-18*

An out-of-order RV32IM core, verified in simulation (no FPGA board):
SystemVerilog, Verilator, a Python reference model, and commit-trace
comparison. Starting parameters are in [spec.md](spec.md).
