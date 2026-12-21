# Testbenches

Two levels of testing:

- **Unit testbenches** (`tb/unit/<block>_tb.sv`) drive one block on its own and
  check its outputs every cycle. Each block gets one before it is wired into the
  core, so when a whole program fails, the bug is in the wiring, not inside a block.
- **The system testbench** (`tb/tb_top.sv`) runs a whole program on the core and
  writes a commit trace, which `make check` compares with the reference model
  ([scripts/iss.py](../scripts/iss.py)). See [docs/spec.md](../docs/spec.md#verification).

```
make unit UNIT=rob        # one unit test: prints PASS (N checks), or a FAIL line per problem
make check TEST=smoke     # a program on the core vs. the reference model
make random N=100         # 100 random programs on the core vs. the reference model
```

## Random programs

[scripts/gen_random.py](../scripts/gen_random.py) writes a random RV32IM program
from a seed; `make check TEST=rand_<seed>` generates, builds and compares one,
and `make random N=<count> [START=<seed>] [MEM_LATENCY=<n>]` runs a range of
seeds and lists the ones that fail (logs in `build/random/`). The programs check
nothing themselves: the trace comparison catches any wrong register value or store.

Each program mixes ALU, multiply and divide instructions on edge values, loads
and stores of every size at fixed and computed addresses, forward branches,
counted loops, and calls and returns (direct and through a register), on a small
set of registers so most instructions depend on recent ones. It also places
stores whose address comes out of a divide, followed by a load of the same
bytes, so the load runs ahead and has to be flushed. And it places branches
that wait on a slow result (a divide, multiply or load) with multiplies,
divides, loads and stores behind them that use the same result: when the
branch mispredicts, that wrong-path work is issuing or inside a unit in the
very cycle it resolves. Every program ends: branches only jump forward and
loops count down a register the random code never writes.

Besides the trace comparison, [tb_top](tb_top.sv) checks every cycle that:
- every result on the CDB belongs to an instruction in the ROB and names its
  register. A wrong-path result a unit failed to drop usually lands on a ROB
  slot and register nobody uses yet, so the trace alone would miss it
- with the ROB empty, the free list has nothing handed out and no checkpoint
  is taken (nothing leaked by a flush or a misprediction)

and at the end that the performance counters agree with it: as many commits
counted as lines in the trace, and the commit-slot and dispatch-slot buckets
each adding up to `WIDTH` times the cycle count.

At `WIDTH=2` (commit only, step 12), 300 seeds pass: 100 at latency 1, 60 at
latency 5, 60 with caches of 64 and 32 bytes at latency 3, 40 with the bimodal
predictor at latency 2, 40 with no prediction, 128-byte caches and 1 MSHR at
latency 9 (`make random WIDTH=2`). The first run failed 69 of them, all in
tb_top: the counters stop before the cycle the end-of-program store commits,
and at `WIDTH=2` an instruction can commit in that cycle ahead of it. With
the second ALU and CDB (step 13) the same 300 seeds pass again; tb_top also
checks that two buses never carry the same instruction. With rename and
dispatch `WIDTH` wide (step 14), 300 more pass: 60 each at latency 1, at
latency 5, with caches at latency 20, with no prediction, and with the
bimodal predictor, caches and 1 MSHR at latency 5. With fetch two wide (step
15) the same five sets of 60 pass. Since step 16, 2 is the default width
(`make random` runs it; `WIDTH=1` for the scalar core), and 40 more seeds
pass with the defaults.

Before the superscalar steps (1-wide), with TAGE, 200 seeds at memory
latency 1 and 60 at latency 5 passed; with the
bimodal predictor 100 and 30, with no prediction 50 at latency 1 (`make random
PRED=1`). With caches (`CACHES=1`), 230 passed with the blocking D-cache: 100 at
latency 3 with a 64-byte I-cache and 32-byte D-cache, 60 at latency 20 with
256 and 64 bytes, 40 at latency 1 with 4 KiB each, 30 at latency 5 with no
prediction and 128 bytes each. With the non-blocking one, 200 pass (other
seeds): 80 at latency 3 with 64 and 32 bytes, 50 at latency 20 with 256 and
64, 40 at latency 9 with a 128-byte D-cache and 2 MSHRs (`MSHRS=2`), 30 at
latency 5 with no prediction, 128 bytes each and 1 MSHR; and 40 without
caches at latency 6. The tiny caches miss on about a quarter of fetches and half of loads and
stores, with over 100 writebacks per program. About 10 flushes and many
mispredictions per program. The first seed
found a real bug: the commit trace showed the whole `rs2` of an `sb` / `sh`
instead of the bytes stored. Planted bugs (a violation never marked, `lh` not
sign-extended, no CDB bypass in rename, the wrong remainder sign) fail 15 to 20
of 20 seeds.

Planted recovery bugs, 20 seeds at latency 1: the RAT not restored, younger
checkpoints not freed, a jump's own mapping left out of its checkpoint, the
free-list head not restored, no kill in the issue queue or at the ALU input,
the divider not aborted, either LSQ tail not moved back, and dispatching in
the mispredict cycle all fail 20 of 20. The multiplier not killing at its
input or between stages fails 20 of 20 (only through the CDB check); not
killing its stalled last stage fails 4 of 20. A dropped load read not ignored
fails 0 of 20 at latency 1 and 5: the answer always arrives before the
refetched code can reuse the load's slot. It mattered once caches gave loads
and fetches different latencies (lsq_tb test 8 caught it); since step 10 a
slot is not reused until its read is answered, so the flag is gone.

## Unit testbenches

| Testbench | Block | Checks |
|---|---|---|
| [fetch_tb](unit/fetch_tb.sv) | [fetch](../rtl/frontend/fetch.sv) (with prediction) | 152051 |
| [bpred_tb](unit/bpred_tb.sv) | [bpred](../rtl/frontend/bpred.sv) (bimodal and TAGE) | 91599 |
| [decode_tb](unit/decode_tb.sv) | [decode](../rtl/frontend/decode.sv) | 60 |
| [alu_tb](unit/alu_tb.sv) | [alu](../rtl/execute/alu.sv) | 2067 |
| [prf_tb](unit/prf_tb.sv) | [prf](../rtl/commit/prf.sv) | 8266 |
| [free_list_tb](unit/free_list_tb.sv) | [free_list](../rtl/rename/free_list.sv) | 30456 |
| [mul_tb](unit/mul_tb.sv) | [mul](../rtl/execute/mul.sv) | 24452 |
| [div_tb](unit/div_tb.sv) | [div](../rtl/execute/div.sv) | 275653 |
| [cdb_arbiter_tb](unit/cdb_arbiter_tb.sv) | [cdb_arbiter](../rtl/execute/cdb_arbiter.sv) | 10359 |
| [rob_tb](unit/rob_tb.sv) | [rob](../rtl/commit/rob.sv) | 157264 |
| [rename_tb](unit/rename_tb.sv) | [rename](../rtl/rename/rename.sv) (with checkpoints) | 60587 |
| [issue_queue_tb](unit/issue_queue_tb.sv) | [issue_queue](../rtl/issue/issue_queue.sv) | 120727 |
| [lsq_tb](unit/lsq_tb.sv) | [lsq](../rtl/memory/lsq.sv) (speculative load bypassing) | 143064 |
| [icache_tb](unit/icache_tb.sv) | [icache](../rtl/cache/icache.sv) | 95779 |
| [dcache_tb](unit/dcache_tb.sv) | [dcache](../rtl/cache/dcache.sv) | 32128 |
| [mem_model_tb](unit/mem_model_tb.sv) | [mem_model](../rtl/soc/mem_model.sv), [line_mem](../rtl/soc/line_mem.sv) | |

### fetch_tb: the right instructions, in order

Runs at `WIDTH` 1 and 2 (instructions per request, and offered to decode per
cycle), as two testers side by side. Memory answers with the word asked for
and the next one (garbage when that is in the next 16-byte line). At
`WIDTH=2` the model builds packets as fetch should: two instructions, unless
the first is a branch or jump or the second is in the next line, looked up
and predicted at the last one. The testbench plays memory (random latency, not always ready), the program
(the instruction at each address is made from the address; some addresses hold
a branch, `jal` or `jalr`, often calls and returns), the predictor (it answers
fetch's lookup with a direction and a BTB entry made from a hash of the PC and
history) and the branch unit (it resolves the delivered control instructions
in order; one whose real next PC differs from the predicted one redirects
fetch with the history and return-stack pointer it carried, as core_top does).
The model follows fetch: when an instruction arrives, it predicts the next PC
the way fetch should, with its own copy of the history and the return stack.
Every cycle is checked: each request is for the predicted next PC (or the
redirect PC), none goes out in the cycle the PC changes, only one is in
flight, the lookup is for the arriving packet's last instruction with the
right history,
each packet has the right PC, instruction, prediction, history and
return-stack pointer (slot 1's is the one after slot 0's), `out_valid[k]` is
set exactly when k + 1 instructions are queued, a packet decode has not taken
stays put, and fetch never goes 100 cycles without progress.

1. Straight-line code: one instruction per cycle at latency 1, one per
   `LATENCY` cycles above that.
2. Decode stalled: exactly two requests go out (the queue's size), nothing is lost.
3. Predictions: `jal` goes straight to its target; a branch predicted taken;
   one predicted not taken but taken (wrong path, then the redirect); a call
   and its return, back to back, at latencies 1 to 3; a `jalr` with a BTB entry.
4. Correctly predicted control instructions, taken or not, cost nothing: one
   instruction per cycle at latency 1.
5. A redirect at every point of a request: before it, while it is in flight, the
   cycle its answer arrives, with a full queue. The old answer is dropped.
6. 5000 random cycles with a reset in the middle.
7. 3000 random cycles with decode stalled 60% of the time and taking every
   slot otherwise, so the queue fills: at `WIDTH=2` about 700 cycles take two.
8. `WIDTH=2` packets: a `jal` second in its packet (nothing after it is
   fetched), a `jal` first (alone), a line's last word (alone), and nearly two
   instructions a cycle on straight-line code. Section 1 expects `WIDTH` a
   cycle at latency 1, and `WIDTH` per `LATENCY` cycles above it.

Planted bugs, all caught: the history not restored on a redirect, or shifting
in the wrong bit; the return-stack pointer not restored; a call pushing pc
instead of pc + 4; a packet carrying the pointer from before its own push or
the wrong history; a prediction lost when the queue has no room; a call that
also returns treated as a return; a `jalr` predicted taken on a BTB miss; a
wrong branch offset; the stack's top read from the wrong slot. Not caught,
and not needed: ignoring an arriving instruction in a redirect cycle (the
redirect overrides everything it would drive). Two slots (step 14): slot 1
showing the oldest entry, slot 1 valid with one queued, one dequeued when two
are taken (3, all caught); the read pointer moving by one when two are taken
survived and cannot differ: the queue holds two only with nothing in flight,
so taking both empties it, and an empty queue's pointer does not matter.
Two words a request (step 15): a packet crossing the line, going on past a
branch or jump or past a `jalr` first, the lookup or the next PC or a branch
target from the packet's first instruction, the first carrying the stack
pointer after the packet, room for one instruction per answer, a packet of
two counted as one, predecode of the first word only (10, all caught). The
lookup at the packet's first, and a packet going on past a jump, both pass
mem_order and 20 random programs at `WIDTH=2`: they only make fetch predict
worse, and recovery fixes that. Only this testbench sees them.

### bpred_tb: branch predictor (bimodal and TAGE)

Two predictors get the same inputs, one built as bimodal and one as TAGE. Each
is checked every cycle against a model written separately from the RTL (the
folding, indexing and update rules coded again from the description in
`bpred.sv`): the prediction, the BTB hit and target. Every 64 cycles, every
table entry inside each predictor (counters, tags, useful counts, BTB) is
compared with the model's, so a wrong update shows up before it changes a
prediction.

1. After reset: no BTB hits, everything predicted not taken.
2. Bimodal counter: one taken flips it to taken; after three taken, it takes
   two not taken to flip back.
3. BTB: a `jalr`'s target is found; a PC with the same index and another tag
   misses; a new target replaces the old.
4. A period-3 pattern: TAGE 100%, bimodal 66% (must be >= 98% and <= 70%).
5. A loop of 4: TAGE 100%, bimodal 75%.
6. Correlated branches (a random one, then one going the same way): TAGE 100%,
   bimodal 49% on the second.
7. The useful counts halve every 2048 conditional branches.
8. 12000 random cycles: lookups and training on separate PCs and histories,
   outcomes partly biased, fetch-time predictions sometimes wrong, a reset.
9. 6000 random cycles on 8 contexts whose PCs differ by multiples of 0x404:
   the same index in every table but different tags, so they fight over
   entries, build useful counts, and a misprediction finds no free entry.

At the end every TAGE update rule must have run many times (provider updates,
new entries, aging, halving); phase 9 exists because aging otherwise ran once.

Planted bugs, all 16 caught: a 2-bit counter that wraps; bimodal starting
weakly taken; the base trained under a provider; the shortest history
providing; the alternate ignoring the tagged tables; useful counted when the
alternate agrees; a new entry in the provider's own table; new entries always
weakly taken; no aging; halving every 1024; the fold dropping the oldest
history bit; the BTB ignoring its tag; training read with the lookup history;
a new entry replacing a useful one; allocation decided by the re-read
prediction instead of the fetch-time one; the index leaving out the upper PC
bits. (No aging is caught only by phase 9.)

### decode_tb: is every instruction understood correctly?

Decode is combinational, so each check feeds one 32-bit instruction and
compares the decoded fields: which unit, which operation, which registers it
reads and writes, the assembled immediate, the instruction kind (branch, jal,
jalr, load, store, halt), and the fields passed through unchanged.

- Every RV32IM instruction, plus `fence` (a no-op), `ret` and `lui x0` (which
  must not write a register).
- Immediates at their extremes: negative offsets, `-2048`, `blt` by `-4096`.
- Eight encodings that must be rejected as illegal (for example `ld`, a bad
  `funct7`, `fence.i`), and an illegal instruction must write nothing.

The encodings come from the GNU assembler, so the expected values do not
depend on encoding by hand.

### alu_tb: right answers, and handed off correctly

1. Every operation with values chosen to break it: wraparound, shifts by 0, 31
   and 33 (only the low 5 bits count), SRA of a negative number, SLT vs. SLTU on -1.
2. Immediates and jumps: `addi` uses the immediate, not rs2; `lui`, `auipc`;
   `jal`/`jalr` write `pc + 4`; `jalr` clears bit 0 of its target.
3. All six branch conditions, taken and not taken, and every prediction outcome:
   wrong direction either way, and right direction but wrong target.
4. 2000 random operations against a model written differently from the ALU
   (for example SRA through sign extension), so the two cannot share a bug.
5. The handshake: back-to-back ops give one result per cycle in order; a result
   held while the CDB is busy is not lost or changed, and nothing new gets in.
6. Misprediction: a uop arriving as a branch mispredicts is dropped if it is
   younger (by ROB index from the head, across the wrap from 31 to 0), and kept
   if older or if the branch was predicted right; a dropped branch does not
   resolve. Then with `br_out` fed back to `br_in`, as in the core: a
   mispredicting branch followed at once by a younger uop (dropped) or an
   older one (kept).
7. A result waiting for the CDB when a branch mispredicts: dropped if younger
   (across the wrap), kept if older or if the branch was right. ALU 0 never
   meets this (that cycle it holds the branch itself), but ALU 1 of the 2-wide
   core gets no branches, so its waiting result can be younger.

Every operation also checks that the result carries its own `prd` and
`rob_idx`, and that `br_out` lasts exactly one cycle.

### prf_tb: physical register file

1. Reset clears all 64 registers.
2. A CDB write lands only when both `valid` and `writes_rd` are set.
3. p0 stays 0, even when the CDB names it, and is never bypassed.
4. Every register through every port; all 9 ports at once on different registers.
5. Bypass: the register being written this cycle reads as the new value, on
   that port only.
6. 3000 random cycles against a copy of the registers kept in the testbench.
7. Two write ports (the 2-wide core: two CDBs, 12 read ports): 5000 random
   cycles with two writes a cycle to different registers, reads often of
   either one (bypassed from its bus), p0 never written; then every register
   holds what was last written to it.

### free_list_tb: free physical registers

Runs at `WIDTH` 1 and 2 (allocations and frees per cycle), as two testers
side by side. Every cycle (every `can_alloc` / `alloc_preg` slot) is checked
against a model built from a plain queue and a log of
allocations (no pointer arithmetic), which also fails if a register is handed
out while still in use. Frees follow the rule the real core obeys: only
registers from instructions older than every unresolved branch are freed.

1. After reset: p32-p63 in order, then empty.
2. Freed registers come back in the order they were freed.
3. Allocate and free in the same cycle; a register freed while the list is
   empty is not available until the next cycle.
4. A checkpoint restore returns the wrong-path registers, in order.
5. A `jalr` that saves a checkpoint and allocates in the same cycle keeps its
   own register.
6. Nested checkpoints, restore beating an allocate, restore together with a free.
7. 5000 random cycles of allocates (up to `WIDTH` a cycle), frees, saves,
   releases and restores.
8. `WIDTH=2`: two frees in one cycle, and slot 1 alone, come back in slot
   order; two allocations in one cycle take the two oldest, and two asked
   with one free take just it.
9. From reset, 5000 random cycles driven as the core drives it: each commit
   frees a register and pops the commit head (up to `WIDTH` a cycle), with
   allocates, saves, restores and about 100 flushes. A flush must return every
   allocation not yet committed, oldest first. (Sections 1-8 free without
   popping, which no real commit does, so they never flush.)

### mul_tb: the pipelined multiplier

Every cycle is checked against a model: the multiplies in flight, in order,
each with the stage it is in and its expected result, computed with 64-bit
arithmetic per variant (not the 33-bit trick the design uses). A result must
come out exactly when it reaches stage 3, once, in order, with its value, `prd`,
`writes_rd` and `rob_idx`; `in_ready` must equal `!out_valid || out_ready`; a
result the CDB does not take must stay unchanged.

1. `mul`, `mulh`, `mulhsu`, `mulhu` on every pair of edge operands: 0, 1, -1,
   2^31 - 1, -2^31, -2^31 + 1 and a few others (400 multiplies).
2. Back to back: one result per cycle, each 3 cycles after it went in.
3. CDB stall with the pipeline full: it holds, refuses input, loses nothing.
4. Flush with the pipeline full, and with an input in the same cycle: nothing
   comes out afterwards.
5. Misprediction with the pipeline full: the branch before the first, second or
   third multiply in flight, or after all of them (the older ones come out as
   usual); with the last stage stalled; with an input in the same cycle; a
   correct branch drops nothing; ROB indices wrapping from 31 to 0.
6. 5000 random cycles of input, CDB stalls, flushes and branches, then a reset
   mid-work.

### div_tb: the iterative divider

Every cycle is checked against a model of the divider: idle, busy until a due
cycle, or done with a result waiting for the CDB. Expected results follow the
RISC-V rules, computed with 64-bit arithmetic (not the magnitude-and-sign
method the design uses). A result must appear exactly 33 cycles after the
operation is taken and stay, unchanged, until the CDB takes it; `in_ready`
must be high only when idle or when the result leaves that cycle.

1. `div`, `divu`, `rem`, `remu` on every pair of 9 edge operands, covering
   divide by zero, -2^31 / -1, rounding toward zero and the remainder's sign.
2. Back to back: a new operation starts in the cycle the result leaves.
3. CDB stall: the result waits and nothing new is taken.
4. Flush while busy, while done, and in the cycle an operation is taken.
5. Misprediction: a younger operation is dropped while busy, while done and
   waiting, and in the cycle it is taken; an older one finishes; a result
   leaving in that cycle still leaves; a correct branch drops nothing.
6. 20000 random cycles with CDB stalls, flushes and branches, 3000 more random
   operations back to back, then a reset mid-operation.

### cdb_arbiter_tb: results onto the buses, fairly

1. No requests: no grant, `cdb.valid = 0`.
2. A single requester always wins, and the CDB carries its exact packet.
   `cdb.valid` must come from the grant, not from the packet.
3. Everyone requesting every cycle: grants go 0, 1, 2, 3, 0, ...
4. The rotation follows the last winner.
5. 5000 random cycles where units hold a request until granted, as the real
   units do. No request may wait more than 3 cycles.
6. Two buses, five units (the 2-wide core), against a model: every request
   pattern after every last winner (the first two requesters after it win, in
   order on buses 0 and 1, each bus carrying its winner's packet), then 5000
   random cycles; nobody waits more than 2 cycles.

### rob_tb: reorder buffer

Runs at `WIDTH` 1 and 2 (commits per cycle), as two testers side by side.
Every cycle is checked against a model: a queue of entries, each remembering
its tag (carried in `pc`), slot, kind (ALU, store, load, branch, jal, jalr),
done bit and, for loads, whether the LSQ marked it violated. The model works
out the commit group from the rules in rob.sv and checks `commit_valid`,
`flush` and the `slot_*` outputs the counters use; separately, every group
that commits is checked against the rules directly (in order, all done, one
store, no load or store after a store, one branch or `jalr`, no violated
load). An entry resolved as a branch must commit with the outcome it was
resolved with (taken, target, mispredicted), which the predictor trains on.

1. After reset: empty, nothing commits.
2. Fill all 32 entries; the 33rd allocation is refused. Each slot's
   `alloc_ready[k]` is checked every cycle (room for k + 1).
3. Completion out of order, commit strictly in order, stopping at the first
   entry that is not done.
4. A store at the head waits for `store_commit_ready`.
5. Misprediction: a correct branch removes nothing; a wrong one drops every
   younger entry and the next allocation reuses the slot after the branch;
   recovery beats an allocation; a branch whose slot has wrapped below the
   head's.
6. Group rules: two stores, a store then a load, and any two of branch and
   `jalr` take two cycles; ALU pairs, a load then a store, two loads, two
   jals, a branch then a jal, a store then an ALU op or a branch take one at
   `WIDTH=2` (two at 1).
7. Violated load: at the head it flushes, commits nothing and refuses that
   cycle's allocation, and the ROB works on afterwards; behind the head the
   group stops before it and it flushes the next cycle.
8. 20000 random cycles of every kind, completions (up to `WIDTH` a cycle,
   one per bus), allocations (up to `WIDTH` a cycle), mispredictions and
   violations; at `WIDTH=2` about 6500 cycles commit two, about 1000 stop at
   a group rule, about 90 at a violated load behind the head, and about 7300
   allocate two.
9. `WIDTH=2`: two allocations in one cycle take consecutive slots; with one
   entry free, only the first goes in.

### rename_tb: register renaming and checkpoints

Runs at `WIDTH` 1 and 2 (instructions renamed and committed per cycle), as
two testers side by side. Every cycle, every slot is checked against a
model: a RAT, a retirement RAT, busy bits, a
queue for the free list, the four checkpoints, and the in-flight instructions
in order, whose `prd_old` is freed at commit. It also fails if a register is
handed out while still in use, and checks the three stall outputs (no free
register, no free checkpoint, a branch ahead in the group) that the
performance counters use. A group is renamed slot by slot on a copy of the
RAT: a source or rd written by an older slot reads that slot's new register
(and the source is not ready), the k-th writer gets the k-th free register,
and a branch or jump ends the group. The
testbench plays the ROB: each instruction
gets the next ROB index, `rob_head` is the oldest in flight, and branches
resolve in any order. On a misprediction the model drops every younger
instruction, puts its registers back at the front of the free list, and
restores the RAT saved after the branch. As in the core, nothing is renamed in
a mispredict or flush cycle.

1. A dependency chain: the consumer reads the producer's new register, not ready yet.
2. `add x3, x3, x3`: the sources read x3's old register.
3. Busy bypass: a source on the CDB in the same cycle comes out ready; a CDB
   packet with `writes_rd = 0` (a branch or store) wakes nothing.
4. x0 always maps to p0, is always ready, and takes no register.
5. Dispatch stalled: nothing changes, and the same register is offered again.
6. Free list empty: instructions that write a register stall, others pass, and
   a register freed by a commit is usable the next cycle.
7. Misprediction: the RAT is as it was after the branch, and the wrong path's
   registers are handed out again; after a `jal x1` mispredicts, x1 is the
   jal's own register; a correct prediction changes nothing.
8. Checkpoints, with ROB indices wrapping from 31 to 0: four in use, a fifth
   branch stalls (also in the cycle one is released) while other instructions
   pass; a misprediction frees its own checkpoint and the younger ones but not
   the older one.
9. Flush: the RAT comes from the retirement RAT, the free list restarts from
   the last commit, nothing is busy, every checkpoint is free.
10. 20000 random cycles with out-of-order completion and resolution, in-order
    commit, branches, jumps, mispredictions (about 800) and flushes. Up to
    `WIDTH` commits a cycle; half the destinations are x1-x3, so at `WIDTH=2`
    about 120 of the 1500 double commits write the same register, and the
    retirement RAT must keep the younger (every flush checks it); a
    second result on bus 1, which must also bypass and clear busy; and groups
    of up to `WIDTH` with dispatch taking a random prefix (at `WIDTH=2`
    about 1700 groups of two renamed, 200 of them with a dependency inside,
    2400 held by a branch in slot 0).
11. `WIDTH=2` groups: a dependency inside a group, and `add x3, x3, x3` twice
    (slot 1 reads and replaces slot 0's x3, not ready even with x3's old
    register on the CDB); a branch in slot 0 holds slot 1; a writer and a
    `jal` in one group, whose checkpoint holds both mappings; one free
    register for two writers; dispatch taking only slot 0.

### issue_queue_tb: wakeup and select

Runs at `WIDTH` 1 and 2 (ALUs and CDBs), as two testers side by side.
Every cycle is checked against a model: the uops in the queue with their
sequence number (program order), unit (`core_pkg::unit_of`), sources and ready
bits. Each uop's sequence number travels in its `pc`, so the test knows
exactly which uop issued; a branch issuing anywhere but ALU 0 also fails.
Sections 1-7 expect one ALU and run at `WIDTH=1`.

1. After reset: empty, accepting, nothing issued.
2. A uop that is ready on insert issues the next cycle.
3. Wakeup: a waiting uop issues in the same cycle its source is broadcast, and
   stays (and stays ready) while its unit is busy; a packet with
   `writes_rd = 0` wakes nothing.
4. Oldest first rather than lowest entry first, including across the ROB
   wrap-around (head at 28: ROB index 30 before 1).
5. At most one uop per unit per cycle; different units issue together.
6. Full: 16 uops, then inserts are refused, then it drains.
7. Misprediction: the uops younger than the branch go (by ROB index from the
   head, across the wrap), older ones stay and still issue; one issuing in that
   very cycle still goes to its unit; a correct branch drops nothing.
8. 10000 random cycles with a moving ROB head, busy units, random broadcasts
   and branches; at `WIDTH=2` also branch uops, a second bus and two inserts
   a cycle (about 4700 results on bus 1, 390 cycles with both ALUs issuing,
   2700 double inserts). `in_ready[k]` (room for k + 1) is checked every cycle.
9. `WIDTH=2`: consecutive ALU uops go to ALU 0 and ALU 1 and issue in the same
   cycle; branches at even and odd ROB indices both go to ALU 0; a wakeup on
   bus 1 alone; a uop's two sources woken by the two buses in one cycle; two
   inserts in one cycle; with one entry free, only the first goes in.

### lsq_tb: loads, stores, speculation, flushes and mispredictions

The testbench plays dispatch (a program of loads and stores, up to two a
cycle, slot 1 only if slot 0 goes, and sometimes a uop not for the LSQ in
slot 0 with the load or store in slot 1; each slot's queue index computed as
core_top does), issue (each op
executes some cycles after dispatch, in any order, so loads often run ahead of
older stores), the ROB (commits the oldest op once its CDB packet is seen; a
violated load at the head is flushed and the program dispatched again from it),
branches (now and then one between two ops in flight mispredicts: every op
after it is dropped and dispatched again, sometimes replaced by other ops, as
the right path differs from the wrong one) and memory (random latency, not
always ready, several reads in flight, answered in any order by id). It
keeps a golden memory, bytes updated as stores commit, and checks:

- every committed load has the golden value (a stale load that is not flushed fails)
- a flushed load had an older store to its bytes that executed after it
- memory writes arrive in commit order with the right word, byte enables and
  bytes, and memory equals the golden memory at the end
- CDB packets: from a live op, once, after it executed, with its `prd`;
  stores send `writes_rd = 0`
- `commit_store_addr` / `data`, `lq_tail` / `sq_tail`
- each read's id is the slot of an executed load reading that address, with
  no read of its own outstanding; a load is not given a slot whose read has
  not been answered, and dispatch is refused only for a full queue or that
- a dispatch or execute in a flush cycle is ignored (driven on purpose)
- after a misprediction, `lq_tail` / `sq_tail` are back at the first dropped
  load / store, and no CDB packet comes for a dropped op
- no deadlock: something commits at least every 300 cycles
- `load_violation[1]`, the second-oldest load's bit (the LSQ is built with
  `WIDTH=2`, though this ROB commits one op per cycle): when the oldest load
  commits, the next cycle's `load_violation[0]` must equal it (about 3000
  times a run, 80 of them set)

1. Forwarding from a store still in the store queue: no memory read.
2. A load under a byte store waits until the store is in memory.
3. A load that ran ahead of a store to its address: flushed, replayed, right
   value. A flush while a younger load's read is in flight: its slot waits
   for the answer before a new load gets it.
4. Running ahead of stores to another word, and to other bytes: no flush.
5. An unknown older store hidden by a younger store that covers the load: no flush.
6. `lb` / `lbu` / `lh` / `lhu` / `lw` at every offset, with the sign bits set.
7. A full store queue refuses stores and still takes loads.
8. A misprediction while a load's read is in flight (latency 7): the
   replacement load, from another address, waits for the slot until the old
   answer comes back. Then 8 independent loads at latency 10: 6 or more reads
   in flight at once.
9. Two random programs of 3000 ops (about 80 flushes and 100 mispredictions
   each), with a reset between. Memory latency 1 to 8: up to 6 reads in
   flight, about 360 answered out of order and 160 loads waiting for their
   slot per program; about 1100 cycles dispatch two and 500 ops go in slot 1
   behind a uop not for the LSQ.
10. Two in one cycle: a slow store and a load of the same word dispatched
    together (the load must count the store as older: flushed, not stale);
    loads into a queue that does not drain, so the last pair finds one slot
    and only its first load goes; stores and loads in slot 1 behind a uop not
    for the LSQ. Also in 7: with the store queue full, a load then a store is
    ready for the load only, and two loads are both ready.

### icache_tb: instruction cache

The cache under test has 8 lines of 16 bytes and the addresses span 1 KiB, so
lines conflict all the time. The testbench plays fetch (one request at a time,
sometimes changed while the cache is busy) and main memory (a line at a time,
latency 1 to 8, not always ready). Every cycle is checked against a model of
the tags, valid bits and state: `req_ready` exactly when the cache takes
requests; a hit answers the next cycle and a miss the cycle after its line
arrives, with the word from memory and the next one in its line (0 past the
line's end); a miss reads the right line once; nothing
goes to memory on a hit; outside the RAM reads 0; the counters.

1. A miss, then hits on every word of the line, back to back.
2. A conflicting line replaces it; the first misses again.
3. A request changed while the cache is busy: only the one accepted counts.
4. Outside the RAM.
5. 30000 random cycles (about 1700 hits and 3800 misses).

### dcache_tb: data cache (non-blocking)

Two caches run side by side, one with 4 MSHRs and one with 1, each with 8
lines of 16 bytes over 1 KiB of addresses. The testbench plays the LSQ (reads
with distinct ids, writes with any byte enables) and main memory (lines, in
order, latency 1 to 12, not always ready). With answers out of order and
several misses at once, it does not model the cache's state; it checks
properties instead, against two copies of memory: what the program has
written (golden) and what main memory holds.

- every read gets exactly one answer, with its id and the golden value from
  when the read was taken (0 outside the RAM)
- a write-back is line-aligned and holds exactly the golden bytes of its line
  at that moment; a line read is line-aligned
- at the end, after reading every word back: every read answered, and the
  counters agree with memory (misses = line reads, write-backs), with some
  joins

1. A read miss, then a hit that answers the next cycle.
2. Hit under miss: a hit answers while an older miss waits (out of order).
3. Miss under miss: two misses at other indices go to memory at once (with
   1 MSHR the second waits).
4. Reads joining a missing line: one line read, all answered.
5. A write to a missing line: merged when it arrives, then written back dirty.
6. Index conflict: a miss to another line at the index of a pending miss waits.
7. All MSHRs busy: another miss waits, a hit does not.
8. A missing line with 4 reads waiting: a fifth read waits.
9. A dirty line replaced, then missed again: memory has the written bytes.
10. Uncached: TOHOST and beyond the RAM.
11. 30000 random cycles, then every word read back (with 4 MSHRs: about
    7200 misses with up to 4 line reads at once, 1100 joins, 3000
    write-backs; 32128 checks for both caches).

### mem_model_tb: memory model

At latency 1 and 5: read data arrives exactly `LATENCY` cycles after the
request, back-to-back reads come back in order with their ids, byte-enable writes change only
the selected bytes, a read after a write sees the new data, and reads outside
memory return 0. The instruction port answers with the word asked for and
the next one, also across a 16-byte line, and 0 past the end of the RAM.

Then `line_mem` (the memory behind the caches) at latency 3: word k of a line
is the k-th word of the array the testbench loads (so `$readmemh` works the
same for both memories), a written line reads back on both ports, reads come
back after exactly 3 cycles in order, and outside the RAM a line reads 0.

## How the testbenches are checked

A testbench that passes proves little on its own. Each one was checked by
putting deliberate bugs into its block, one at a time, and confirming that it
fails. For example:

- ALU: SRA without `$signed`, signed BLTU, `jalr` keeping bit 0, `br_out`
  lasting two cycles (10 bugs, all caught). Mispredictions: no input kill, a
  dropped branch still resolving, older uops killed, no wrap (4, all caught).
  A waiting result younger than a mispredicted branch kept (caught; in the
  2-wide core it also fails 2 of 20 random programs)
- Two buses and two ALUs (step 13): the arbiter granting one, the last winner
  taken from bus 0, buses swapped, wrapping at a power of two instead of N (4,
  all caught); the issue queue waking from bus 0 only, either ALU taking any
  ALU uop, branches spread over both ALUs (3, all caught); the register file
  writing or bypassing from bus 0 only (2, both caught); rename's busy clear
  or bypass from bus 0 only (2, both caught; the bypass one also fails
  mem_order and 20 of 20 random programs); the ROB marking done from bus 0
  only (caught)
- Free list: no lap bit, checkpoint ignoring the `jalr`'s allocation, restore
  ignored (6, all caught). Several frees a cycle: the tail moving once,
  every free into the same slot, only slot 0 freeing, the commit head moving
  once (4, all caught); a flush going back to the commit head after this
  cycle's commits survived and cannot differ, since nothing commits in a
  flush cycle
- ROB: no lap-bit fix for a wrapped branch, a store committing early, `done`
  not cleared on reuse (8, all caught). Commit groups: a load or a store
  allowed after a store, a `jalr` after a branch, no group rules at all, the
  violation bit of the oldest load used for every load, commits not a prefix,
  the store rule only when the store commits, the head moving one, a flush
  from any slot, an empty slot shown as holding an entry, every slot given
  the head's branch outcome (12, all caught)
- Retirement RAT with two commits: the older one winning, slot 0 only (2,
  both caught)
- Instruction port with two words (step 15): the I-cache's second word
  wrapping around the line, repeating the first, a miss answering one word
  (3, all caught); the memory model's second word repeating the first, or
  not 0 past the RAM (2, both caught)
- Rename and dispatch `WIDTH` wide (step 14). Rename: a source or `prd_old`
  not taken from an older slot, a source from the group marked ready, an
  older slot that does not write taken as the source, a branch not ending
  the group, every writer given the first free register, room checked for
  the first writer only, `in_ready` not a prefix, the RAT taking slots that
  did not go, the checkpoint taken before the group or with slot 0's ROB
  index (11, all caught). Free list: room ignoring the slot, the head moving
  by one, the checkpoint's head before the allocations (3, all caught). ROB:
  room ignoring the slot, every slot writing slot 0's uop, only the first
  slot's done bit cleared (3, all caught). Issue queue: room ignoring the
  slot, both inserts into one entry (2, both caught). LSQ: a load not
  counting a store in the same group as older, room not counted over the
  group, an answer still due checked at the tail only, every load at the
  tail, the store tail moving by one (5, all caught). The core with
  `WIDTH=2`, mem_order plus 20 random seeds: both slots given the same ROB
  index, dispatch ignoring LSQ room, a pair counted as one dispatch (20 of 20
  fail each); slot 1's load or store given slot 0's queue index (2 and 1 of
  20 fail: with fetch at one a cycle, a load or store dispatched with another
  is rare, which is why lsq_tb dispatches pairs directly)
- Rename: no busy bypass, state changing while stalled, a branch's CDB packet
  waking a register (9, all caught). Checkpoints: RAT or free-list head not
  restored, younger checkpoints not freed, ages compared without the wrap, a
  correct prediction not releasing, a jump's rd missing from the checkpoint, no
  stall without a free checkpoint, a flush keeping checkpoints (13, all caught)
- Fetch: requesting past a branch, `jalr` not treated as a jump, wrong-path
  answer not dropped, room check forgetting the request in flight (12, all caught)
- LSQ: no forwarding, skipped stores not recorded, a violation without an
  overlap, completed stores not searched, a flushed read not dropped, a load
  leaving at its CDB packet instead of at commit (15, 14 caught; the one left,
  "no drain when the store queue is full", cannot matter with one read in
  flight). Mispredictions: a tail not moved back, a dropped load's read (in
  flight or sent that cycle) not ignored, ages compared without the wrap (6,
  all caught). Several reads in flight: a slot reused while its read is out,
  no id sent, the wrong slot freed by an answer, one read at a time (4, all
  caught); "an answer for a dropped load not ignored" survived and cannot
  differ, since a slot with its read out is never reused, so the check was
  removed from the LSQ. Commit `WIDTH`: every bit of `load_violation` taken
  from the oldest load (caught); a bit set for a load that is not in the queue
  survived and cannot matter, since the ROB only reads the bit of a load it
  holds (the 1-wide guard was the same). The core with `WIDTH=2`, mem_order
  plus 20 random seeds: one load leaving per cycle (10 of 20 seeds fail),
  every slot's trace showing the store, every slot's trace reading slot 0's
  register port, a load committing after a store (mem_order and 20 of 20
  fail each); the oldest load's bit for all passed everything, as two loads
  committing together with only the second violated is rare, which is why
  lsq_tb checks the bit directly
- Multiplier: `mulhsu` with the wrong operand signed, `mulhu` taking the low
  half, no sign extension, input taken during a CDB stall, a flush that keeps a
  stage, only two stages (11, all caught). Mispredictions: no kill at the
  input, between stages, or in a stalled stage (6, all caught)
- Divider: a divide by zero negated, the remainder taking the quotient's sign,
  `divu` done signed, 31 steps instead of 32, no extra compare bit, a result
  leaving without the CDB, a flush ignored (12, all caught). Mispredictions:
  a younger operation not dropped while busy, while done, or when taken that
  cycle; the kill checking the old operation instead of the one being taken
  (4, all caught)
- I-cache: tag or valid bit not compared, a wrong tag written, the wrong word
  returned on a hit or a miss, a fill sent while memory is not ready or not
  line-aligned, ready while waiting, a miss never answering (10, all caught)
- D-cache (non-blocking): written bytes not merged at the fill, only the
  first waiting read answered, the wrong word or id for a waiting read, the
  index-conflict check removed, a second MSHR for a line already missing, no
  limit on reads per MSHR, taking a request while a line arrives, a merged
  line left clean, the victim not invalidated at allocation, a hit reading
  word 0, a join counted as a miss, joins not counted (14, all caught). The
  limit on reads waiting for an answer survived and cannot matter, since ids
  in flight are distinct and the answer queue holds one per id, so it was
  removed. (The blocking D-cache of step 9: 16, 15 caught.)
- line_mem: words of a line reversed, the instruction port reading the data
  address, reads that also write (3, all caught)
- Issue queue: no same-cycle wakeup, lowest entry instead of oldest, age not
  measured from the ROB head, a uop dropped while its unit is busy (9, all caught).
  Mispredictions: no kill, older uops killed, no wrap, entry 0 never
  killed (4, all caught). The select as a tree: the younger entry winning a
  match, the odd side winning only when the even one is not ready, a
  non-ready entry winning, the winner's ready bit or age not carried up, one
  round short, ages not measured from the ROB head (7, all caught)

## Writing a new unit testbench

- Name it `tb/unit/<block>_tb.sv` with module `<block>_tb`; run it with
  `make unit UNIT=<block>`.
- Change inputs on the falling edge and check outputs before the next rising
  edge, so nothing races the block's registers.
- Count checks, print `PASS (N checks)` and call `$finish`; on failure print a
  `FAIL` line saying what was expected, and end with `$fatal`.
- Prefer a model in the testbench plus a random run over hand-written cases
  alone, and write the model differently from the design.
- Then put a few deliberate bugs into the block and make sure each one fails.
- When a bug is found later, add a check for it so it stays fixed.
