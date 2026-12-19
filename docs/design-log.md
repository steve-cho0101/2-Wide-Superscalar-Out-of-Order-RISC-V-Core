# Design log

One entry per decision or surprise, newest first. Write down what you chose,
what else you considered, and why. This is what you will want in front of you
when someone asks "why did you do it that way?"

Template:

```
## YYYY-MM-DD: <decision>
Context: what problem came up
Options: what you considered
Decision: what you chose, and why
Result: what happened (IPC, timing, area, bugs), filled in later
```

---

## 2026-12-18: Variable-latency memory interface, caches planned

Context: Want an I-cache and D-cache. With a 1-cycle RAM a cache cannot help, so
the caches only make sense in front of a slow memory. Fetch and the LSQ were
written against a memory that always answers in exactly 1 cycle.
Options: (a) keep the fixed 1-cycle interface and rewrite fetch and the LSQ when
the caches arrive; (b) switch to a request/response interface with variable
latency before fetch and the LSQ are implemented.
Decision: (b). `mem_req_t` / `req_ready` / `mem_resp_t` in core_pkg; responses
return in order; `mem_model.sv` replaces the RAM, with latency as a parameter
(default 1). Caches go in later (roadmap step 9) between the core and memory
without changing fetch or the LSQ. Fetch and the LSQ must be tested at a high
latency (`MEM_LATENCY=30`) as well as at 1.
Result: (fill in once caches exist: IPC with and without caches, across latencies)

## 2026-12-18: Project set up

Context: Starting an out-of-order RV32IM core, verified in simulation (no FPGA board).
Decision: SystemVerilog, Verilator for simulation, a Python reference model and
commit-trace comparison for verification. Starting parameters are in
[spec.md](spec.md).
