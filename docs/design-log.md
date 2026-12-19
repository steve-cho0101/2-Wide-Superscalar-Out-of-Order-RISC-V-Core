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

## 2026-12-18: Project set up

Context: Starting an out-of-order RV32IM core, verified in simulation (no FPGA board).
Decision: SystemVerilog, Verilator for simulation, a Python reference model and
commit-trace comparison for verification. Starting parameters are in
[spec.md](spec.md).
