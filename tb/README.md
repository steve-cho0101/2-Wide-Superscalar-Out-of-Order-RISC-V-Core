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
queue, LSQ) are tested at 1 and 2, as two testers side by side. What each
testbench covers is listed at the top of its file.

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
