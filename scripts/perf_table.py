#!/usr/bin/env python3
"""Run the benchmarks on several core configurations and print markdown tables.

    python3 scripts/perf_table.py [--width 2] [--tests sum bp_sort] [--mem 1:0 20:0 20:1]
                                  [--slots 1:0 20:1] [--mshrs-lat 20]
    (or: make perf, make perf WIDTH=1)

Every run is a `make check` (so a wrong answer stops the table); the numbers
come from the PERF line tb_top prints. Each run's output goes to
build/perf/<test>_<config>.log. Tables:
  - branch predictors (none, bimodal, TAGE) at memory latency 1, no caches:
    IPC and mispredictions per 1000 instructions
  - memory: IPC with TAGE for each --mem LATENCY:CACHES pair
  - caches: miss rates, joins and writebacks, for the configurations with caches
  - MSHRs: IPC with caches at --mshrs-lat for 1, 2 and 4 D-cache MSHRs
    (the other tables use 4)
  - where the commit slots and the dispatch slots went (% of all slots,
    WIDTH per cycle each), for each --slots LATENCY:CACHES pair, with TAGE;
    at WIDTH > 1 also the group-rule columns, and the fetch packets
"""

import argparse
import pathlib
import re
import subprocess
import sys

PRED_NAMES = {0: "none", 1: "bimodal", 2: "TAGE"}
TESTS = ["sum", "bp_patterns", "bp_sort", "isa_edge", "mem_order", "stream"]
MSHRS = (1, 2, 4)

COMMIT = [("c_commit", "commit"), ("c_empty", "ROB empty"), ("c_load", "load"),
          ("c_store", "store"), ("c_mul", "mul"), ("c_div", "div"), ("c_alu", "alu"),
          ("c_flush", "flush")]
DISPATCH = [("d_disp", "dispatch"), ("d_recover", "recovery"), ("d_refill", "refill"),
            ("d_fetch", "fetch"), ("d_rob", "ROB full"), ("d_iq", "IQ full"),
            ("d_lq", "LQ full"), ("d_sq", "SQ full"), ("d_fence", "fence"), ("d_preg", "no register"),
            ("d_ckpt", "no checkpoint")]
# Only at WIDTH > 1 (at 1 they are always zero, and the tables stay as they were)
COMMIT_W = [("c_group", "group rule")]
DISPATCH_W = [("d_group", "branch in group")]


def name(lat: int, caches: int) -> str:
    return f"lat {lat}" + (", caches" if caches else "")


def run(test: str, lat: int, pred: int, caches: int, mshrs: int, width: int, logs: pathlib.Path) -> dict:
    tag = f"{test}_lat{lat}_p{pred}_c{caches}_m{mshrs}_w{width}"
    cmd = ["make", "--no-print-directory", "check", f"TEST={test}", f"MEM_LATENCY={lat}",
           f"PRED={pred}", f"CACHES={caches}", f"MSHRS={mshrs}", f"WIDTH={width}",
           "MAX_CYCLES=10000000"]
    print(f"  {test}, latency {lat}, {PRED_NAMES[pred]}, caches {caches}, {mshrs} MSHRs",
          file=sys.stderr, flush=True)
    r = subprocess.run(cmd, capture_output=True, text=True)
    out = r.stdout + r.stderr
    (logs / f"{tag}.log").write_text(out)
    m = re.search(r"^PERF (.*)$", out, re.M)
    if r.returncode != 0 or not m:
        sys.exit(f"{test} ({name(lat, caches)}, {PRED_NAMES[pred]}) failed: see {logs}/{tag}.log")
    return {k: int(v) for k, v in (kv.split("=") for kv in m.group(1).split())}


def table(head: list, rows: list) -> str:
    lines = ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    lines += ["| " + " | ".join(str(c) for c in row) + " |" for row in rows]
    return "\n".join(lines)


def ipc(p: dict) -> str:
    return f"{p['retired'] / p['cycles']:.3f}"


def share(p: dict, key: str) -> str:
    """% of the slots: WIDTH per cycle"""
    return "" if p[key] == 0 else f"{100.0 * p[key] / (p['width'] * p['cycles']):.1f}"


def pct(n: int, d: int) -> str:
    return "-" if d == 0 else f"{100.0 * n / d:.1f}"


def pairs(xs: list) -> list:
    return [tuple(int(v) for v in x.split(":")) for x in xs]


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--width", type=int, default=2, help="WIDTH: 1 or 2")
    ap.add_argument("--tests", nargs="+", default=TESTS)
    ap.add_argument("--mem", nargs="+", default=["1:0", "5:0", "5:1", "20:0", "20:1", "50:0", "50:1"],
                    help="LATENCY:CACHES pairs for the memory table")
    ap.add_argument("--slots", nargs="+", default=["1:0", "20:0", "20:1"],
                    help="LATENCY:CACHES pairs for the slot tables")
    ap.add_argument("--mshrs-lat", type=int, default=20,
                    help="memory latency for the MSHR table")
    a = ap.parse_args()
    mem, slots = pairs(a.mem), pairs(a.slots)

    logs = pathlib.Path("build/perf")
    logs.mkdir(parents=True, exist_ok=True)
    res = {}

    def get(t, lat, pred, caches, mshrs=4):
        key = (t, lat, pred, caches, mshrs if caches else 4)   # MSHRs matter only with caches
        if key not in res:
            res[key] = run(t, lat, pred, caches, key[4], a.width, logs)
        return res[key]

    print(f"Width {a.width}\n")
    print("Branch predictors (memory latency 1, no caches): IPC, and mispredictions per 1000 instructions\n")
    head = ["Program", "Instructions", "Branches"] + \
           [f"IPC {PRED_NAMES[p]}" for p in (0, 1, 2)] + [f"MPKI {PRED_NAMES[p]}" for p in (0, 1, 2)]
    rows = []
    for t in a.tests:
        r = [get(t, 1, p, 0) for p in (0, 1, 2)]
        rows.append([t, r[2]["retired"], r[2]["branches"]] + [ipc(x) for x in r] +
                    [f"{1000.0 * x['mispredicts'] / x['retired']:.1f}" for x in r])
    print(table(head, rows))

    print("\nMemory (TAGE): IPC by memory latency, without and with caches\n")
    rows = [[t] + [ipc(get(t, l, 2, c)) for l, c in mem] for t in a.tests]
    print(table(["Program"] + [name(l, c) for l, c in mem], rows))

    cached = [(l, c) for l, c in mem if c]
    if cached:
        l, c = cached[-1]
        print(f"\nCaches ({name(l, c)}, TAGE; {get(a.tests[0], l, 2, c)['ic_bytes']} B I-cache, "
              f"{get(a.tests[0], l, 2, c)['dc_bytes']} B D-cache)\n")
        rows = []
        for t in a.tests:
            p = get(t, l, 2, c)
            rows.append([t, p["ic_acc"], p["ic_miss"], pct(p["ic_miss"], p["ic_acc"]),
                         p["dc_acc"], p["dc_miss"], pct(p["dc_miss"], p["dc_acc"]), p["dc_join"],
                         p["dc_wb"]])
        print(table(["Program", "I accesses", "I misses", "I miss %", "D accesses", "D misses",
                     "D miss %", "D joins", "writebacks"], rows))

    l = a.mshrs_lat
    print(f"\nD-cache MSHRs ({name(l, 1)}, TAGE): IPC, and % of cycles the commit slot waits on a load\n")
    rows = []
    for t in a.tests:
        r = [get(t, l, 2, 1, m) for m in MSHRS]
        rows.append([t] + [ipc(x) for x in r] + [share(x, "c_load") or "0" for x in r])
    print(table(["Program"] + [f"IPC {m}" for m in MSHRS] + [f"load wait {m}" for m in MSHRS], rows))

    commit = COMMIT + (COMMIT_W if a.width > 1 else [])
    dispatch = DISPATCH + (DISPATCH_W if a.width > 1 else [])
    for l, c in slots:
        print(f"\nCommit slots, % of all slots ({name(l, c)}, TAGE): committed, or what the ROB head waits for\n")
        rows = [[t] + [share(get(t, l, 2, c), k) for k, _ in commit] for t in a.tests]
        print(table(["Program"] + [n for _, n in commit], rows))
        print(f"\nDispatch slots, % of all slots ({name(l, c)}, TAGE): dispatched, or why not\n")
        rows = [[t] + [share(get(t, l, 2, c), k) for k, _ in dispatch] for t in a.tests]
        print(table(["Program"] + [n for _, n in dispatch], rows))

    if a.width > 1:
        print("\nFetch packets (latency 1, TAGE). Each cycle fetch gets at most one packet: 2 instructions,\n"
              "or only 1 when the first is a branch or jump, or the second is in the next cache line.\n"
              "Fetch does not get a packet every cycle: it waits while its queue is full.\n")
        rows = []
        for t in a.tests:
            p = get(t, 1, 2, 0)
            rows.append([t, p["f_pkt"], pct(p["f_two"], p["f_pkt"]) + "%", pct(p["f_ctrl"], p["f_pkt"]) + "%",
                         pct(p["f_line"], p["f_pkt"]) + "%", f"{(p['f_pkt'] + p['f_two']) / p['f_pkt']:.2f}",
                         ipc(p)])
        print(table(["Program", "Packets", "2 instructions", "1: branch or jump", "1: cache line ends",
                     "Average per packet", "Actual IPC"], rows))


if __name__ == "__main__":
    main()
