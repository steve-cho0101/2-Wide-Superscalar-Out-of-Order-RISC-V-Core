# Design log

Decisions and surprises, newest first: the problem, the options considered,
what was chosen and why, and what came of it.

---

## 2026-12-20: 2-wide is the default; the window stays as it is

Context: Steps 12 to 15 made every in-order stage `WIDTH` wide, with
`WIDTH=1` still the scalar core to the cycle. Step 16: measure 2 against 1,
decide whether the window (ROB 32, issue queue 16, 4 checkpoints), sized for
one instruction per cycle, needs to grow, and pick the default.
Options: (a) keep 1 as the default and 2 as an option; (b) make 2 the
default; for the window, grow the ROB (with more physical registers), the
issue queue, the checkpoints, or none.
Decision: (b), window unchanged. 2-wide gives 1.41 to 1.53x the IPC at
latency 1 on the four programs that are not bound by a divider or by flushes
(`isa_edge` 1.15x, `mem_order` 1.25x), and 1.26 to 1.51x at latency 20 with
caches, for 1.31x the cells. Each window size was tried alone and all
together, at 2-wide, on the six programs at latency 1 and at latency 20 with
caches (ROB 64 with 96 registers, issue queue 32, 8 checkpoints): IPC moved
only on `stream` at latency 1 (+1% with 8 checkpoints) and `isa_edge` (one
cycle). Where a resource ran out, the bigger one only moved the stall to the
next: `bp_patterns` filled the issue queue instead of the checkpoints,
`stream` at latency 20 the load queue instead of the ROB.
Result: what limits 2-wide is fetch (one packet per cycle, 1.47 to 1.77
instructions per packet: 15 to 31% end at a branch or jump, 6 to 31% at a
line end) and dependence chains, not the window or the group rules (a branch
ending a rename group: at most 5.6% of dispatch slots; commit group rules:
at most 3.4% of commit slots). The cost has two surprises from `make synth`:
the ROB went from 580 cells plus 8.7 Kbit of SRAM to 41K cells of
flip-flops (two write and two read ports: no longer an SRAM), most of the
48K cells added; and the CDB arbiter's round-robin walk, now over five units
with two grants, added 21 levels to the critical path (129 to 150). A banked
ROB and a shallower two-grant arbiter would answer both, if area or clock
ever matter. Tooling: `make perf`, `make synth`, `make random` and tb_top
default to 2; `make perf` adds the group-rule columns and a fetch-packet
table at 2; `make synth` adds a 1-wide vs 2-wide table.

## 2026-12-20: Fetch two instructions per request, a packet ending at a jump

Context: Step 15. Fetch brought one instruction per cycle, so a 2-wide back
end could never pass IPC 1 (step 14 left IPC unchanged, half the dispatch
slots waiting on fetch).
Options: (a) two requests in flight, which means choosing the next PC before
the instruction arrives, from the PC alone (a BTB for every taken branch and
jump); (b) one request answered with two words, keeping predecode. For the
packet: predict both instructions (two predictor lookups, two history shifts
and possibly two return-stack changes in a cycle), or end the packet after
the first branch or jump. For the queue: a queue of pairs, as planned, or a
queue of instructions twice as deep.
Decision: (b). The instruction port answers with the word asked for and the
next one (a new `imem_resp_t`); the I-cache reads one line, so the second
word counts only inside the same 16-byte line, and the word memory is held to
the same rule so caches on and off fetch the same packets. A packet ends
after a branch or jump, so it holds at most one, as its last instruction:
the predictor is looked up once, at that instruction's PC, and it alone
chooses the next request, exactly as one instruction did before. The queue
holds instructions, 2 x `WIDTH` deep, with room kept for a whole packet in
flight; decode takes from it as before, which a queue of pairs would have
made harder (a pair split across decode cycles). At `WIDTH=1` the packet is
one instruction and the queue two, the old fetch to the cycle.
The cost is on the path: the first word's predecode now picks the lookup PC,
then the predictor, then the next request. Step 16's synthesis will say how
long it is.
Result: `make perf` at `WIDTH=1` is identical (all 80 rows). At `WIDTH=2`,
memory latency 1, TAGE, IPC goes past 1: bp_patterns 1.519, stream 1.493,
bp_sort 1.353, sum 1.317 (each about 0.9 before); mem_order 0.611 and
isa_edge 0.465 move less, held by flushes, mispredictions and checkpoints.
fetch_tb found one testbench timing bug: it answered the predictor lookup
before the arriving words had settled, as `bp_pc` was a register before.

## 2026-12-20: Rename and dispatch WIDTH per cycle, as an in-order prefix

Context: Step 14. Rename is where two instructions in one cycle stop being
two copies of one: the second may read or overwrite what the first writes,
and both may want a free register and a checkpoint.
Options: (a) rename the second from the RAT the first leaves, by chaining two
RAT writes in one cycle (a long path through the RAT); (b) read both from the
RAT as it is and patch the second: where an older slot of the group writes
its source or rd, take that slot's new register instead (a compare per pair
of slots, the usual approach). For the group's shape: let any slot go when it
can, or only a prefix (slot k only if slot k-1 goes).
Decision: (b), and a prefix everywhere. A source taken from an older slot is
never ready (that result cannot exist yet), even if its old register happens
to be on a bus that cycle. The k-th writer gets the k-th free register, so the
free list hands out up to `WIDTH` at once and a checkpoint saves its head
after them. A branch or jump ends the group, so at most one checkpoint per
cycle and it is simply the RAT after the whole group. Dispatch takes a
prefix too: each of the ROB, issue queue and LSQ has `WIDTH` allocation
ports whose ready says "slots 0..k all fit", computed from the uops (not from
the valids, which depend on it), and core_top ANDs them along the slots. In
the LSQ a load gets the store-queue tail plus the stores ahead of it in the
group as its "older stores" mark; without that, a load dispatched with an
older store to the same word would bypass it unseen. lsq_tb catches that
directly; in the core it fails few random programs, because such pairs are
still rare. Fetch now offers the two oldest queue entries, and there are
`WIDTH` decoders. The dispatch counters count `WIDTH` slots, with a new
reason: a branch ahead in the group.
Result: `make perf` at `WIDTH=1` is identical (all 80 rows); 300 random
programs pass at `WIDTH=2`. IPC at `WIDTH=2` does not move (bp_sort 0.916,
mem_order 0.516, isa_edge 0.439, as after step 13): fetch still brings one
instruction per cycle, so about half the dispatch slots wait for fetch and a
pair forms only when the queue has filled behind a stall. Step 15 widens fetch.

## 2026-12-20: WIDTH ALUs and CDBs; the ALU picked by ROB index

Context: Step 13. Two instructions per cycle need two ALUs to run on and two
buses to finish on, or the back end caps IPC at 1 whatever the front end does.
Options for which ALU an ALU uop uses: (a) the plan's "its slot in the
dispatch group", which needs a field set at dispatch and, while dispatch is
still one per cycle (until step 14), would never use ALU 1; (b) dynamic: the
issue queue sends the two oldest ready ALU uops to the two ALUs, which needs
a second select that excludes the first one's pick, run after it (twice the
select depth, the path synthesis flagged); (c) fixed by ROB index:
`rob_idx % WIDTH`.
Decision: (c), with branches and jumps always on ALU 0 so one branch still
resolves per cycle and `br` keeps one source. Consecutive instructions get
consecutive ROB indices, so the two of a dispatch group go to different ALUs,
as (a) would; nothing new is stored; and each ALU keeps its own select tree,
side by side. Cost: two ready ALU uops whose indices have the same parity wait
for one ALU while the other may idle. Step 16 measures how often.
The arbiter generalises to N units and G grants: round robin from just after
the last winner, the first G requesters win, the first on bus 0; the last of
them becomes the last winner. A subtlety: ALU 0's result register could never
hold a uop younger than a mispredicting branch (that cycle it holds the
branch), so it had no kill there. ALU 1 gets no branches, so its waiting
result can be younger, and it now drops it; in ALU 0 the check never fires.
Result: `make perf` at `WIDTH=1` is identical (all 80 rows). At `WIDTH=2`,
with fetch and dispatch still one per cycle, IPC moves a little: bp_sort
0.906 -> 0.916, mem_order 0.496 -> 0.516, isa_edge 0.435 -> 0.439. 300
random programs pass at `WIDTH=2`. tb_top now also checks that two buses never
carry the same instruction.

## 2026-12-20: Commit WIDTH per cycle, with three group rules

Context: Step 12, the first superscalar step, built back to front: commit
must drain two per cycle before anything upstream can supply two. Committing
two at once is not just two copies of commit: some things one commit did
alone now happen twice in a cycle, or one before the other in the same cycle.
Options: give every shared resource `WIDTH` ports (two store-queue commits, a
second predictor training port, a combinational violation check from a
committing store to the loads behind it in the group), or let a commit group
stop early in the rare cases where two instructions would need the same port.
Decision: stop the group. Slot k commits only if slot k-1 does, and it stops
before (1) a load or store after a store: one store per cycle into the store
queue's completed part, and a store's violation check runs as it commits,
so a younger load must commit a cycle later to see its violated bit; (2) a
branch or `jalr` after another: the predictor trains one per cycle; (3) a
violated load: at the head it flushes, as before; further back it stops the
group and flushes from the head the next cycle. The ROB now raises `flush`
itself, since it has the LSQ's violation bits for the oldest `WIDTH` loads.
Everything else widened directly: free list (`WIDTH` frees, in slot order),
retirement RAT (`WIDTH` writes, the youngest wins), LSQ (`WIDTH` loads leave),
trace (`WIDTH` register-file read ports). The ports are packed arrays, so at
`WIDTH=1` every port has its old width and the old testbenches connect
unchanged.
Performance counters: a cycle now has `WIDTH` commit slots. Slots that commit
count as commits; the rest all count under the reason the first one did not
(a new bucket, `group rule`, for the three stops). The dispatch slots widen
with dispatch, in step 14.
Result: `make perf` at `WIDTH=1` is identical to before in all 80 table rows.
At `WIDTH=2` (dispatch still 1 per cycle) IPC is unchanged on most programs, as
expected; isa_edge goes 0.403 -> 0.435, the ROB backed up behind a divide
draining two per cycle. Group rules cost 0-3% of the slots in the programs
(mem_order 3.0%, bp_sort 1.8%). 300 random programs pass at `WIDTH=2` in five
configurations. They first failed in 69 seeds, all in the testbench: the
counters stop before the cycle the end-of-program store commits, and at
`WIDTH=2` an instruction can commit in that cycle ahead of it.

## 2026-12-20: Issue queue select as a tree

Context: Synthesis (step 11) put the core's critical path at 338 gate levels,
240 of them the issue queue's select: a `for` loop over the 16 entries, each
step comparing an entry's age with the oldest ready one so far, so the 16
steps chain one after another. The spec had left the unified queue open,
to be split per unit if select limited timing.
Options: (a) split the queue per unit (smaller selects, but entries can no
longer go to whichever unit's queue has room); (b) an age matrix (one bit per
pair of entries: which is older; select is then a wide AND, but the matrix
must be updated on insert); (c) the same comparisons as a tree.
Decision: (c). Entries meet in pairs and the older ready one goes on, for
log2(16) = 4 rounds, each round side by side. Ages in flight are all
different, so it picks exactly the chain's entry, and nothing else in the
core changes. IQ_DEPTH must now be a power of two.
Result: the issue queue went from 256 to 60 levels and from 31K to 21K cells;
the core's critical path from 338 to 140 levels, now spread over the LSQ,
CDB arbiter, wakeup and select, register read and ALU. Every `make perf`
number is the same to the cycle (25 configurations), issue_queue_tb passes
unchanged, 240 random programs pass, and 7 planted bugs in the tree are all
caught by issue_queue_tb.

## 2026-12-20: Synthesis with Yosys to generic gates; SRAM as a what-if

Context: Step 11: what do the IPC features cost in area and timing? Yosys
reads only part of SystemVerilog (no casts like `rob_idx_t'(x)`), and there is
no cell library or SRAM compiler to map to.
Options: a real library (an open PDK such as SkyWater 130) for nanoseconds and
square microns, or generic gates for relative numbers; every array as
flip-flops, or arrays that could be SRAM counted separately.
Decision: generic gates, through sv2v (`make synth`, scripts/synth.py): cells
as relative area, gate levels as depth. Depth is measured on a netlist mapped
for delay with Kogge-Stone adders, since ABC's area mapping turned a 32-bit
prefix adder back into a 46-62 level ripple chain (11 levels when mapped for
delay). Arrays of at least 1 Kbit with one read and one write port count as
SRAM bits, not gates: without that the 4 KiB caches were 100K cells each,
mostly flip-flops and the muxes reading them, hiding the logic around them.
It is a what-if: the cache arrays and the BTB are read in the same cycle,
where an SRAM answers a cycle later, and the table says so for each array.
Result: the critical path is one cycle from the LSQ's output through the CDB
arbiter, issue queue wakeup and select, register read and the ALU's branch
check: 338 levels, about 240 of them the issue queue's select, which walks
its 16 entries one after another. A tree select (4 rounds of pairwise
"older ready entry wins"), tried on a copy, passes issue_queue_tb and cuts
the issue queue to 60 levels and 21K cells (from 256 and 31K), and the core to
137 levels (adopted: see the next entry). TAGE is half the core (81K of 161K cells): its tables have 8-9
read ports as written, so they stay flip-flops. 1 to 4 D-cache MSHRs adds 4.3K
cells and 16 levels to the D-cache. The multiplier stage (38 levels) and the
PRF bypass (no area, 5 levels on the critical path) are cheap.

## 2026-12-20: Non-blocking D-cache with MSHRs; memory reads carry an id

Context: Step 10. The blocking D-cache stalls everything behind a miss, and
the LSQ had one read in flight, so there was nothing to overlap anyway. With
the blocking cache the store queue filled behind store misses.
Options: (a) keep responses in order and only let hits pass misses inside the
cache, holding their answers back; (b) give each read an id and let answers
come back in any order; for writes to a missing line: (c) block them, or (d)
keep their bytes in the MSHR and merge them when the line arrives.
Decision: (b) and (d). `mem_req_t` / `mem_resp_t` got an id (`MEM_ID_W` = 3
bits); the LSQ sends the load's queue slot and keeps up to 8 reads in flight;
a slot is not reused while its read is out, so a flushed load's late answer
cannot land on a new load (that rule replaced the old "drop the answer" flag).
The D-cache has `MSHRS` = 4 MSHRs of up to 4 waiting reads each, one queue
toward memory (the victim's write-back goes before the line read, so a later
miss to the victim reads it back correctly), and an answer queue of 8 (one per
id, so it cannot overflow). The victim is written back and invalidated when
the MSHR is allocated, not when the line arrives, so nothing else needs the
old line meanwhile. Merging writes at the fill means a waiting read sees
writes accepted after it; the LSQ never lets that matter (stores reach the
cache only after commit, and a load that read past an older store is
flushed). Misses now count line reads only; accesses to a line already on its
way count as joins. A new test, `stream`, walks an array twice the size of
the D-cache so misses are frequent and independent.
Result: `stream` at latency 20 runs at 0.620 IPC with 1 MSHR, 0.874 with 2 and
0.956 with 4 (load wait at the ROB head 27% → 3%). The other programs barely
miss and gain from the non-blocking writes rather than from extra MSHRs: the
store queue no longer fills, and at latency 20 `sum` went from 0.618 to 0.651
and `bp_sort` from 0.846 to 0.865 (at latency 50: 0.369 → 0.451, 0.755 →
0.808). D-cache mutation testing: 14 bugs, all caught; the one survivor (a
limit on reads waiting for an answer) was redundant and removed.

## 2026-12-19: Blocking direct-mapped caches, compared at the same memory latency

Context: Step 9. Without caches, fetch (one request in flight) delivers one
instruction every `MEM_LATENCY` cycles: IPC 0.05 at latency 20.
Options: direct-mapped or set-associative; blocking or non-blocking; write-back
or write-through for the D-cache; and how to compare with and without caches.
Decision: direct-mapped, blocking, 16-byte lines, 4 KiB each; the D-cache is
write-back and write-allocate with a dirty bit. A hit answers in one cycle, so
fetch and the LSQ keep their word interface and did not change: they already
waited on `req_ready`, which a cache lowers during a miss. Behind the caches a
new `line_mem` moves a line per request with the same `MEM_LATENCY` as the
word memory, so "with caches" and "without" differ only in the caches
(`CACHES=1` in the Makefile). Blocking is enough for now: the LSQ has one read
in flight, so a non-blocking cache would have nothing to overlap until the LSQ
changes too (step 10). The sizes are parameters (`ICACHE=`, `DCACHE=`): the
random programs run with caches of 32 to 256 bytes, so lines conflict and get
written back all the time, which 4 KiB never does with these programs.
Result: at latency 20, `bp_patterns` goes from 0.050 to 0.972 IPC and
`bp_sort` from 0.049 to 0.846; at latency 50 they keep 0.940 and 0.755. Short
programs gain less (mostly first-touch misses). The store queue now fills
behind store misses (write-allocate on a blocking cache).

## 2026-12-19: Performance counters count slots, not events

Context: Step 8 asks for stalls by cause. Counting events (cycles the ROB is
full, cycles the issue queue is full, ...) double-counts: in one cycle the
ROB can be full, the issue queue full and the head waiting on a load, and
the counts no longer say what to fix.
Options: (a) one counter per event, overlapping; (b) give each cycle exactly
one cause, top-down style, from one point in the pipeline; (c) the same from
two points.
Decision: (c). The commit slot (what the ROB head is waiting for) says which
instructions are slow; the dispatch slot (which resource is out, taken from
the back of the pipeline first: ROB, issue queue, load/store queue, then
rename's free register or checkpoint) says what ran out. Each set adds up to
the cycle count, which tb_top checks, so a cause cannot be lost or counted
twice. Rename got two outputs (no free register, no free checkpoint): the
only causes core_top could not see. The counters are in the RTL rather than
in the testbench, so they can be read through CSRs later and counted in
synthesis. The cycle count now ends when the store to TOHOST commits (it used
to end at halt, a few cycles later), so committed instructions match the
trace exactly; IPC moved by less than 0.5%.
Result: at latency 1 the core commits 90 to 99.5% of cycles on the branchy
programs; `isa_edge` runs out of checkpoints behind its divides (31% of
dispatch slots); at latency 5 fetch leaves 78% of dispatch slots empty. See
spec.md, Performance.

## 2026-12-19: TAGE for branch direction, trained at commit

Context: A 2-bit counter per branch learns only each branch's usual
direction. It mispredicts every exit of a short loop and every branch whose
direction depends on the branches before it.
Options: (a) bimodal only; (b) gshare: one table indexed by PC XOR history;
(c) TAGE: several tagged tables with geometrically longer histories, the
longest matching one predicts. And for training: at resolve (out of order,
including wrong-path branches) or at commit (in order, committed only).
Decision: (c), with (a) kept as `PRED=1` and no prediction as `PRED=0`, so the
three can be compared. Four tables of 256 entries, histories 4, 8, 16, 32,
9-bit tags, 3-bit counters, 2-bit useful counts halved every 2048 branches;
on a misprediction, a new entry in the first longer table with useful = 0.
Trained at commit, so the useful counts and allocation see only real
branches, in order. The tables are read again at commit with the branch's PC
and history instead of carrying what was read at fetch (an entry may have
changed in between; that only affects training). Folded histories are
computed from the full history each time; hardware would keep them in
registers updated per branch and restore them on a misprediction.
Left out for now: the "use the alternate prediction for a new entry" counter.
Result (latency 1, mispredictions per 1000 instructions, then IPC):
`bp_patterns` 65.5 -> 1.2 and 0.792 -> 0.995 (bimodal -> TAGE; 163.0 and 0.605
with no prediction); `bp_sort` 27.8 -> 17.3 and 0.861 -> 0.905; `sum` 13.6 for
both (too few branches to tell them apart). Random programs cannot show the
difference: their branches depend on random data. At latency 5, fetch caps
IPC near 0.2 for every predictor (one request in flight), so the predictor
matters more once caches or more requests in flight raise that cap. Size:
4 x 256 x 14 bits = 14 Kbit for the tagged tables, against 512 bits for bimodal.

## 2026-12-19: Fetch predicts from the instruction itself; the BTB holds jalr targets only

Context: A branch predictor needs the next PC before the instruction is
decoded. Usually that is a BTB lookup by PC at request time: it says whether
there is a taken branch and where it goes.
Options: (a) a BTB for every taken control instruction; (b) predecode: fetch
has one request in flight and sends the next in the cycle an instruction
arrives, so it can look at that instruction: branch and jal targets are
pc + imm, returns come from the return stack, and only other jalr targets
need a table.
Decision: (b). No BTB misses for direct branches and jumps, and the global
history holds exactly the conditional branches (with a BTB, only the ones it
knows). The cost is a path from the instruction memory's answer through
predecode, the predictor and an adder to the next request, which a real
design would have to fit in a cycle. It stops working once more than one
request is in flight (or with an I-cache returning several instructions):
then (a) is needed, and the history must be built from BTB hits.
Each instruction carries the history before it and the return-stack pointer
after it, so a misprediction or a flush restores both exactly.
Result: `sum` IPC 0.507 -> 0.930 with any predictor (its loop branches); a
call followed by its return costs no cycles (fetch_tb checks this).

## 2026-12-19: Misprediction recovery: RAT checkpoints, wrong-path uops killed by age

Context: Step 6 lets fetch run past unresolved branches, so a misprediction
must undo two things: the rename state (the RAT and the free list) and the
wrong-path uops already in the issue queue, the units and the LSQ.
Options for the rename state: (a) checkpoints: a copy of the RAT at each
branch, restored in one cycle; (b) walk-back: undo the renames one per cycle
from the ROB tail back to the branch, using the `rd` and `prd_old` the ROB
already holds.
Walk-back costs no extra storage and allows any number of branches in flight,
but takes one cycle per squashed instruction (up to 31 here). Checkpoints take
4 x 32 x 6 = 768 flops plus a 4:1 restore mux on every RAT bit, and stall
rename at a fifth unresolved branch.
Options for the kill: (c) a branch mask per uop: drop a uop if it carries the
mispredicted branch's bit; a correctly predicted branch must clear its bit in
every entry of every structure, including a uop being dispatched that cycle;
(d) by age: drop a uop if its ROB index is younger than the branch's, measured
from the ROB head (the issue queue already computes this age for select).
Decision: (a) and (d). Checkpoints for a one-cycle restore; each also records
its branch's ROB index, so a misprediction frees its own and every younger
checkpoint by age. Every branch and jump takes one (jal mispredicts too while
there is no BTB). Kill by age: a correct prediction changes nothing but its
checkpoint, which removes the mask-clearing logic and its same-cycle corner
case, for one subtract and compare per entry. Dispatch is held off in the
mispredict cycle (what is in rename then is wrong-path). The busy table is not
restored: wrong-path registers go back to the free list and are set busy again
when handed out.
Two kills turned out unnecessary, and were left out: the ALU's result register
(branches resolve only in the ALU, one at a time, so in that cycle it holds the
resolving branch itself) and the LSQ's execute port (a wrong-path uop
executing then writes a slot past the new tail, which dispatch rewrites
before it is used).
Result: with fetch predicting not taken, `sum` goes from IPC 0.44 (stop at
every branch) to 0.51, with 98 of 132 branches mispredicted. Walk-back as an
option, to measure what the checkpoints buy, is a later experiment.

## 2026-12-19: Divider is iterative, one quotient bit per cycle

Context: RV32M needs div, divu, rem and remu. Division cannot be split into
independent pieces the way a multiply can, and programs divide far less often
than they multiply.
Options: (a) radix-2 restoring: one compare-and-subtract per cycle, 32 cycles;
(b) non-restoring: the same speed, saves the restore mux; (c) radix-4 / SRT:
two bits per cycle, much more logic; (d) early exit: skip the leading zero
bits of small dividends.
Decision: (a), one operation at a time, on magnitudes with a sign fix-up at
the end. Its result asks for the CDB 33 cycles after it starts. The RISC-V
corner cases need no special path: a divide by zero subtracts 0 every step and
leaves quotient all ones and remainder = dividend (only the quotient's sign
fix is skipped), and -2^31 / -1 works because 2^31 fits as an unsigned
magnitude. Out-of-order execution keeps other instructions moving meanwhile.
Result: isa_edge's divide cases (rounding toward zero, remainder sign, divide
by zero, overflow) match the reference model, as do 20000 random divisions
against a 64-bit model. Early exit (d) is the cheap speed-up to try if
programs turn out to divide often.

## 2026-12-19: Multiplier is a 3-stage pipeline

Context: RV32M needs mul, mulh, mulhsu and mulhu. A 32 x 32 multiply is too
slow for one cycle at a useful clock, and programs (sum.c) multiply in loops.
Options: (a) one cycle: simplest, but the multiply sets the clock period;
(b) a pipeline of 2-4 stages: one multiply per cycle, a few cycles of latency;
(c) iterative (shift-and-add): small, but about 32 cycles each.
Decision: (b), 3 stages: register the operands, multiply, select the half.
Each operand is extended to 33 bits (sign for a signed operand, zero for an
unsigned one), so all four variants are one signed 33 x 33 multiply. With the
operands and the product both registered, the multiply has a full stage to
itself, which an FPGA's DSP blocks or a synthesis tool can retime. The whole
pipeline stalls while its result waits for the CDB.
Result: sum.c and isa_edge's multiply cases match the reference model. At
step 11, Yosys put the multiply stage at 38 gate levels, against 338 for the
core's critical path: three stages are plenty.

## 2026-12-19: Speculative load bypassing, with a flush from the load at commit

Context: A load whose older stores have unknown addresses either waits for all
of them (safe, slow) or goes ahead and risks reading a stale value.
Options: (a) wait (the first version of the LSQ); (b) go ahead, keep finished
loads until they commit, and check them when each older store completes
(speculative load bypassing, as in the "finished / completed store buffer"
scheme). For (b), a violation must be undone: flush at once from the load
(needs a RAT checkpoint at every load), or flush when the load reaches the ROB
head (needs only the committed state).
Decision: (b), with the flush at commit. Each load records which older stores
it skipped (a bit per store-queue slot; a younger store that covers all its
bytes clears the older bits). When a store commits, any finished load that
skipped it and overlaps it is marked violated. At the ROB head a violated load
does not commit: every block drops what is not committed, rename copies a
retirement RAT (updated at commit) into the RAT, the free list moves its head
back to cmt_head (the head as of the last committed allocation), completed
stores keep draining, and fetch restarts at the load. The rerun cannot be
flushed again: by then every older store has committed. Checking at store
commit rather than at store execute finds violations later but needs no
comparison of ages, since every load in the queue is younger than a committing
store. The same flush can serve exceptions and interrupts later.
Result: sw/tests/mem_order.S matches the reference model with 12 flushes at
memory latency 1 (none at 3 or 10: fetch is then too slow for a load to get
ahead). Deliberately broken versions (no flush, no RAT restore, free-list head
not restored, ROB not emptied, flushed stores kept, a flushed read not dropped,
no violation marked, a covering store not hiding older ones) all fail, in
mem_order or the LSQ check; the tb_top check that no register is outstanding
while the ROB is empty catches the free-list leak. To do: a predictor so a load
that keeps being flushed waits instead; more than one load in flight.

## 2026-12-18: CDB arbiter uses round robin

Context: Four units (ALU, MUL, DIV, LSU) can finish in the same cycle, but the
CDB carries one result per cycle. A unit that loses keeps its result in its
output register and asks again, so the policy decides who waits and how long.
Options: (a) fixed priority (e.g. ALU first): tiny, but a unit can starve if a
higher one finishes something every cycle; (b) round robin: the last winner
goes to the back of the line; (c) oldest first by ROB index: helps commit,
which always waits on the oldest instruction, but needs age comparisons that
handle the ROB wrapping around.
Decision: (b). No unit can starve: a waiting result gets the CDB within
NUM_FUS - 1 = 3 cycles. The wrap in the search relies on NUM_FUS being a
power of 2.
Result: cdb_arbiter_tb holds requests until granted, as the units do; over
5000 random cycles the longest wait was 3 cycles. To try at step 8: oldest
first, and whether it changes IPC.

## 2026-12-18: Free list recovers from a misprediction by restoring only its head

Context: On a misprediction, every physical register handed out after the
branch must go back to the free list, in one cycle.
Options: (a) save the head pointer at each branch and restore it; (b) save a
copy of the whole free list (32 x 6 bits) per checkpoint; (c) walk the ROB
and free the wrong-path registers one per cycle.
Decision: (a): 6 bits per checkpoint. The free list is a FIFO: rename takes
from the head, commit adds at the tail, and taking a register does not erase
its slot. Restoring the head therefore puts every register taken since the
branch back, in the same order. This is safe because:
1. The tail is never restored, and does not need to be. Only instructions older
   than every unresolved branch commit, so every register freed since the
   checkpoint was freed correctly. Wrong-path instructions never commit, so
   they never free anything.
2. The tail cannot overwrite the slots being restored. Those slots, together
   with the free ones, hold at most NUM_PREGS - NUM_AREGS = 32 different
   registers (the other 32 always hold the committed state), which is exactly
   the depth of the FIFO, so the tail never wraps onto them.
The checkpoint saves the head as it is *after* the branch's own allocation:
a jalr writes rd and takes a checkpoint in the same cycle, and its register
must stay allocated when its own misprediction is undone.
Result: free_list_tb checks restores against a queue model, including nested
checkpoints, a jalr, and a restore in the same cycle as a free (5155 checks).

## 2026-12-18: Register file bypasses the CDB value to its read ports

Context: The PRF is written at the clock edge, but read combinationally during
the cycle. A uop woken up by a CDB broadcast and issued in that same cycle
would read its operand before the write lands, and get the old value.
Options: (a) bypass: a read of the register the CDB is writing this cycle
returns the CDB value; (b) the issue queue waits one cycle after a wakeup
before issuing.
Decision: (a). Dependent ops can issue back to back with no gap, at the cost of
one comparator and one mux per read port (9 ports). The issue queue may
therefore issue a uop in the same cycle its last operand appears on the CDB.
Result (step 11, Yosys): no measurable area (the PRF without it came out 3%
larger, within ABC's noise; the 9 read ports cost 30K cells either way), and
1 gate level in the PRF alone. On the core's critical path, which runs through
it, it costs 5 levels once the issue queue select is a tree (137 vs 132).

## 2026-12-18: Variable-latency memory interface, caches planned

Context: Want an I-cache and D-cache. With a 1-cycle RAM a cache cannot help, so
the caches only make sense in front of a slow memory. Fetch and the LSQ were
written against a memory that always answers in exactly 1 cycle.
Options: (a) keep the fixed 1-cycle interface and rewrite fetch and the LSQ when
the caches arrive; (b) switch to a request/response interface with variable
latency before fetch and the LSQ are implemented.
Decision: (b). `mem_req_t` / `req_ready` / `mem_resp_t` in core_pkg; responses
return in order; `mem_model.sv` replaces the RAM, with latency as a parameter
(default 1). Caches go in later (step 9) between the core and memory
without changing fetch or the LSQ. Fetch and the LSQ must be tested at a high
latency (`MEM_LATENCY=30`) as well as at 1.
Result: the caches went in behind this interface (step 9). It grew twice
since: answers out of order by id for the non-blocking D-cache (step 10), and
two words per instruction answer for 2-wide fetch (step 15). With TAGE,
1-wide, at latency 20: IPC 0.05 without caches, 0.65 to 0.97 with them on
`sum`, `bp_sort`, `bp_patterns` and `stream`; at latency 50, 0.02 against
0.45 to 0.94 (docs/spec.md, Performance).

## 2026-12-18: Project set up

Context: Starting an out-of-order RV32IM core, verified in simulation (no FPGA board).
Decision: SystemVerilog, Verilator for simulation, a Python reference model and
commit-trace comparison for verification. Starting parameters are in
[spec.md](spec.md).
