#!/usr/bin/env python3
"""Run the benchmarks on several core configurations and print markdown tables.

    python3 scripts/perf_table.py [--lat 1 5] [--pred 0 1 2] [--tests sum bp_sort]
    (or: make perf)

For each memory latency and predictor it runs `make check` on every program
(so a wrong answer stops the table), reads the PERF line tb_top prints, and
prints:
  - IPC for every program and configuration
  - branch mispredictions per 1000 instructions (MPKI) at the first latency
  - where the commit slot and the dispatch slot went, per program, for TAGE
    at each latency (share of the cycles)
Each run's output goes to build/perf/<test>_lat<l>_p<p>.log.
"""

import argparse
import pathlib
import re
import subprocess
import sys

PRED_NAMES = {0: "none", 1: "bimodal", 2: "TAGE"}
TESTS = ["sum", "bp_patterns", "bp_sort", "isa_edge", "mem_order"]

COMMIT = [("c_commit", "commit"), ("c_empty", "ROB empty"), ("c_load", "load"),
          ("c_store", "store"), ("c_mul", "mul"), ("c_div", "div"), ("c_alu", "alu"),
          ("c_flush", "flush")]
DISPATCH = [("d_disp", "dispatch"), ("d_recover", "recovery"), ("d_refill", "refill"),
            ("d_fetch", "fetch"), ("d_rob", "ROB full"), ("d_iq", "IQ full"),
            ("d_lq", "LQ full"), ("d_sq", "SQ full"), ("d_preg", "no register"),
            ("d_ckpt", "no checkpoint")]


def run(test: str, lat: int, pred: int, logs: pathlib.Path) -> dict:
    cmd = ["make", "--no-print-directory", "check", f"TEST={test}",
           f"MEM_LATENCY={lat}", f"PRED={pred}"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    out = r.stdout + r.stderr
    (logs / f"{test}_lat{lat}_p{pred}.log").write_text(out)
    m = re.search(r"^PERF (.*)$", out, re.M)
    if r.returncode != 0 or not m:
        sys.exit(f"{test} (latency {lat}, predictor {PRED_NAMES[pred]}) failed: see "
                 f"{logs}/{test}_lat{lat}_p{pred}.log")
    return {k: int(v) for k, v in (kv.split("=") for kv in m.group(1).split())}


def table(head: list, rows: list) -> str:
    lines = ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    lines += ["| " + " | ".join(str(c) for c in row) + " |" for row in rows]
    return "\n".join(lines)


def share(p: dict, key: str) -> str:
    v = 100.0 * p[key] / p["cycles"]
    return "" if p[key] == 0 else f"{v:.1f}"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--lat", type=int, nargs="+", default=[1, 5], help="memory latencies")
    ap.add_argument("--pred", type=int, nargs="+", default=[0, 1, 2], help="predictors")
    ap.add_argument("--tests", nargs="+", default=TESTS)
    a = ap.parse_args()

    logs = pathlib.Path("build/perf")
    logs.mkdir(parents=True, exist_ok=True)
    res = {}
    for lat in a.lat:
        for pred in a.pred:
            for t in a.tests:
                print(f"  {t}, latency {lat}, {PRED_NAMES[pred]}", file=sys.stderr, flush=True)
                res[t, lat, pred] = run(t, lat, pred, logs)

    print("IPC (instructions per cycle)\n")
    head = ["Program", "Instructions"] + [f"lat {l}, {PRED_NAMES[p]}" for l in a.lat for p in a.pred]
    rows = []
    for t in a.tests:
        first = res[t, a.lat[0], a.pred[0]]
        rows.append([t, first["retired"]] +
                    [f"{res[t, l, p]['retired'] / res[t, l, p]['cycles']:.3f}"
                     for l in a.lat for p in a.pred])
    print(table(head, rows))

    lat0 = a.lat[0]
    print(f"\nMispredictions per 1000 instructions (latency {lat0})\n")
    head = ["Program", "Branches"] + [PRED_NAMES[p] for p in a.pred]
    rows = [[t, res[t, lat0, a.pred[0]]["branches"]] +
            [f"{1000.0 * res[t, lat0, p]['mispredicts'] / res[t, lat0, p]['retired']:.1f}"
             for p in a.pred] for t in a.tests]
    print(table(head, rows))

    pred = 2 if 2 in a.pred else a.pred[-1]
    for lat in a.lat:
        print(f"\nCommit slot, % of cycles (latency {lat}, {PRED_NAMES[pred]}): "
              "committed, or what the ROB head waits for\n")
        rows = [[t] + [share(res[t, lat, pred], k) for k, _ in COMMIT] for t in a.tests]
        print(table(["Program"] + [n for _, n in COMMIT], rows))
        print(f"\nDispatch slot, % of cycles (latency {lat}, {PRED_NAMES[pred]}): "
              "dispatched, or why not\n")
        rows = [[t] + [share(res[t, lat, pred], k) for k, _ in DISPATCH] for t in a.tests]
        print(table(["Program"] + [n for _, n in DISPATCH], rows))


if __name__ == "__main__":
    main()
