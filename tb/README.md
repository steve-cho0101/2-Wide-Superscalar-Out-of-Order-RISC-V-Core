# Testbenches

- **Unit testbenches** (`tb/unit/<block>_tb.sv`) drive one block and check it
  every cycle against a model, so a failing program points at the wiring,
  not a block.
- **The system testbench** (`tb/tb_top.sv`) runs a program on the core and
  writes a commit trace, which `make check` compares with the reference model
  ([scripts/iss.py](../scripts/iss.py)).

```
make unit UNIT=rob        # one unit test: PASS (N checks), or FAIL lines
make check TEST=smoke     # a program on the core vs. the reference model
make random N=100         # 100 random programs vs. the reference model
```

## Random programs

[scripts/gen_random.py](../scripts/gen_random.py) writes a random RV32IM
program from a seed; `make random N=<count> [START=<seed>]` runs a range and
lists the failures (logs in `build/random/`). Each program has:

- ALU, multiply and divide instructions on edge values, on a few registers so
  most instructions depend on recent ones
- loads and stores of every size; stores whose address comes from a divide,
  followed by a load of the same bytes (so the load runs ahead and is flushed)
- forward branches, counted loops, calls and returns
- branches waiting on slow results, with work behind them that uses the same
  result (so wrong-path work is in flight when they mispredict)
- uncached RAM accesses, COUNT reads (also on wrong paths), and a store to
  uncached RAM, FENCE, SNAP write and read (`rtl/soc/uc_dev.sv`)

Besides the trace, [tb_top](tb_top.sv) checks:

- every cycle: each CDB result belongs to an instruction in the ROB; with the
  ROB empty, no register is handed out and no checkpoint taken; two buses
  never carry the same instruction
- at the end: the commit count equals the trace, and the commit and dispatch
  slots each add up to `WIDTH` × cycles

Programs run (all passed):

| Core | Configurations | Programs |
|---|---|---|
| 1-wide | TAGE, bimodal, no prediction; latency 1–6 | 480 |
| 1-wide | caches of 32 B to 4 KiB, blocking and non-blocking, 1–4 MSHRs, latency 1–20 | 430 |
| 2-wide, steps 12–15 | latency 1–20, caches, all three predictors, 1 MSHR | 300 per step |
| 2-wide, step 16 | defaults | 40 |
| 2-wide, uncached port and FENCE | latency 1–30, caches, 1 MSHR, 1-wide, all three predictors | 590 |

The first random seed found a real bug: the trace showed the whole `rs2` of
an `sb` / `sh` instead of the bytes stored.

## Unit testbenches

Each testbench was checked by planting bugs in its block, one at a time, and
confirming it fails. A planted bug that survived either cannot change
behavior (noted) or led to a new check.

| Testbench | Block | Checks | Planted bugs |
|---|---|---|---|
| [fetch_tb](unit/fetch_tb.sv) | [fetch](../rtl/frontend/fetch.sv) | 152051 | all caught but 2 that cannot change behavior |
| [bpred_tb](unit/bpred_tb.sv) | [bpred](../rtl/frontend/bpred.sv) | 91599 | 16, all caught |
| [decode_tb](unit/decode_tb.sv) | [decode](../rtl/frontend/decode.sv) | 60 | |
| [alu_tb](unit/alu_tb.sv) | [alu](../rtl/execute/alu.sv) | 2067 | 15, all caught |
| [prf_tb](unit/prf_tb.sv) | [prf](../rtl/commit/prf.sv) | 8266 | all caught |
| [free_list_tb](unit/free_list_tb.sv) | [free_list](../rtl/rename/free_list.sv) | 30456 | all caught but 1 that cannot change behavior |
| [mul_tb](unit/mul_tb.sv) | [mul](../rtl/execute/mul.sv) | 24452 | 17, all caught |
| [div_tb](unit/div_tb.sv) | [div](../rtl/execute/div.sv) | 275653 | 16, all caught |
| [cdb_arbiter_tb](unit/cdb_arbiter_tb.sv) | [cdb_arbiter](../rtl/execute/cdb_arbiter.sv) | 10359 | all caught |
| [rob_tb](unit/rob_tb.sv) | [rob](../rtl/commit/rob.sv) | 157264 | all caught |
| [rename_tb](unit/rename_tb.sv) | [rename](../rtl/rename/rename.sv) | 60587 | all caught |
| [issue_queue_tb](unit/issue_queue_tb.sv) | [issue_queue](../rtl/issue/issue_queue.sv) | 120727 | all caught |
| [lsq_tb](unit/lsq_tb.sv) | [lsq](../rtl/memory/lsq.sv) | 143064 | all caught but 3 that cannot change behavior |
| [icache_tb](unit/icache_tb.sv) | [icache](../rtl/cache/icache.sv) | 95779 | all caught |
| [dcache_tb](unit/dcache_tb.sv) | [dcache](../rtl/cache/dcache.sv) | 32128 | 14, all caught |
| [mem_model_tb](unit/mem_model_tb.sv) | [mem_model](../rtl/soc/mem_model.sv), [line_mem](../rtl/soc/line_mem.sv) | | all caught |

What planting bugs showed:

- **Some bugs only a unit test sees.** Two fetch bugs (looking up the
  predictor at the packet's first instruction, a packet going on past a jump)
  only make prediction worse, and recovery hides that, so every program
  still passes. A load dispatched in slot 1 with slot 0's queue index fails
  only 1–2 of 20 random programs, because such pairs are rare; lsq_tb
  dispatches pairs directly.
- **Two survivors were dead logic**: a "drop the answer" flag in the LSQ and
  a limit in the D-cache could never matter, so they were removed.

The blocks that change with `WIDTH` (fetch, free list, ROB, rename, issue
queue, LSQ) are tested at 1 and 2, as two testers side by side.

### fetch_tb

The testbench plays memory (random latency), the program (instructions made
from their address, with branches, calls and returns), the predictor and the
branch unit. A model predicts every next PC the way fetch should and checks
each request, packet, prediction, history and RAS pointer.

1. Straight-line code: `WIDTH` instructions per request
2. Decode stalled: nothing lost
3. Predictions: `jal`, taken and not-taken branches, mispredictions, call
   and return, `jalr` with a BTB entry
4. Correct predictions cost nothing
5. A redirect at every point of a request
6. 5000 random cycles with a reset
7. 3000 random cycles with decode often stalled
8. `WIDTH=2` packets: a `jal` first or second, a line's last word

### bpred_tb

A bimodal and a TAGE predictor get the same inputs, checked every cycle
against a separately written model; every 64 cycles every table entry is
compared too.

1. After reset: nothing predicted taken
2. Bimodal counter behavior; BTB hit, miss and replace
3. Patterns: period 3 (TAGE 100%, bimodal 66%), a loop of 4, correlated
   branches
4. Useful counts halve every 2048 branches
5. 12000 random cycles; 6000 more on PCs that fight over the same entries

### decode_tb

Every RV32IM instruction (encoded by the GNU assembler), immediates at their
extremes, and eight encodings that must be rejected as illegal.

### alu_tb

1. Every operation on edge values; immediates and jumps
2. All branch conditions and every prediction outcome
3. 2000 random operations against a differently written model
4. Handshake: a result held while the CDB is busy is kept
5. Misprediction: younger uops dropped, at the input and while waiting for a
   bus, across the ROB wrap

### prf_tb

Reset, writes, p0 stays 0, every port, the CDB bypass, and random cycles with
one and two write ports against a copy of the registers.

### free_list_tb

Checked against a plain queue model, which also fails if a register is handed
out while in use.

1. After reset, order, allocate and free together
2. Checkpoint restore, a `jalr` keeping its own register, nested checkpoints
3. Two frees and two allocations per cycle
4. 5000 random cycles; 5000 more driven as the core does, with flushes

### mul_tb

Checked against a model of the pipeline, using 64-bit arithmetic.

1. All four variants on every pair of edge operands
2. Back to back; CDB stall with the pipeline full
3. Flush and misprediction at every stage
4. 5000 random cycles, then a reset

### div_tb

Checked against a model of the divider, using 64-bit arithmetic; a result
must appear exactly 33 cycles after it starts.

1. All four operations on edge operands (divide by zero, -2^31 / -1)
2. Back to back; CDB stall
3. Flush and misprediction while busy, done, or arriving
4. 20000 random cycles, then a reset

### cdb_arbiter_tb

Grants rotate fairly; random requests never wait more than 3 cycles (1 bus)
or 2 (2 buses, 5 units, checked against a model).

### rob_tb

Checked against a queue model that works out each commit group.

1. Fill, completion out of order, commit in order
2. A store waits for the store queue
3. Misprediction, including a branch that wrapped
4. Group rules and violated loads
5. 20000 random cycles

### rename_tb

Checked against a model of the RAT, retirement RAT, busy bits, free list and
checkpoints; the testbench plays the ROB.

1. Dependencies, `add x3, x3, x3`, the busy bypass, x0
2. Stalls: dispatch, free list, checkpoints
3. Misprediction and flush recovery
4. 20000 random cycles
5. `WIDTH=2` groups: a dependency inside, a branch in slot 0, one free
   register for two writers

### issue_queue_tb

Checked against a model of the queued uops; each uop's number travels in its
`pc`, so the test knows exactly what issued.

1. Wakeup in the cycle a source is broadcast
2. Oldest first, across the ROB wrap; one per unit per cycle
3. Full queue; misprediction
4. 10000 random cycles
5. `WIDTH=2`: ALU by ROB index, branches on ALU 0, wakeup from both buses

### lsq_tb

The testbench plays dispatch, issue (loads often run ahead of stores), the
ROB, branches and memory (random latency, answers in any order). It keeps a
golden memory and checks every committed load's value, every flush's reason,
every memory write, every CDB packet, and the tails after a misprediction.

1. Forwarding; a load waiting under a partial store
2. A load that ran ahead of a store: flushed and replayed
3. Running ahead of other addresses: no flush
4. Every load size and offset
5. Full store queue; misprediction with a read in flight
6. Two random programs of 3000 ops
7. Two in one cycle: a store and a load to the same word

### icache_tb

8 lines over 1 KiB, so lines conflict constantly; checked against a model of
the tags. Misses, hits, conflicts, a request changed while busy, and 30000
random cycles.

### dcache_tb

Two caches (4 MSHRs and 1) checked by properties against a golden memory:
every read answered once with the right value, write-backs hold the right
bytes, counters agree. Hit under miss, miss under miss, joins, writes to a
missing line, conflicts, full MSHRs, dirty victims, uncached addresses, and
30000 random cycles.

### mem_model_tb

Latency, order, byte enables, both instruction words, and `line_mem`'s
layout.

## Writing a new unit testbench

- Name it `tb/unit/<block>_tb.sv` with module `<block>_tb`; run it with
  `make unit UNIT=<block>`.
- Change inputs on the falling edge and check outputs before the next rising
  edge.
- Count checks, print `PASS (N checks)` and `$finish`; on failure print a
  `FAIL` line and end with `$fatal`.
- Prefer a model plus a random run, and write the model differently from the
  design.
- Plant a few bugs and make sure each one fails.
