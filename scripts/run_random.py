#!/usr/bin/env python3
"""Run `make check` on a range of random programs and report which seeds fail.

    python3 scripts/run_random.py --start 1 --count 100 [--latency 5] [--pred 1]
                                  [--caches 1 --icache 256 --dcache 256 --mshrs 1] [--width 2]
    (or: make random N=100 START=1 MEM_LATENCY=5 CACHES=1 ICACHE=256 DCACHE=256)

Each seed's full output goes to build/random/rand_<seed>.log. A failing seed
can be rerun on its own with `make check TEST=rand_<seed>`.
"""

import argparse
import pathlib
import re
import subprocess
import sys


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--start", type=int, default=1)
    p.add_argument("--count", type=int, default=20)
    p.add_argument("--latency", type=int, default=1, help="MEM_LATENCY for the core")
    p.add_argument("--pred", type=int, default=2, help="PRED: 0 none, 1 bimodal, 2 TAGE")
    p.add_argument("--caches", type=int, default=0, help="CACHES: 1 for the I-cache and D-cache")
    p.add_argument("--icache", type=int, default=4096, help="I-cache bytes")
    p.add_argument("--dcache", type=int, default=4096, help="D-cache bytes")
    p.add_argument("--mshrs", type=int, default=4, help="D-cache misses at once")
    p.add_argument("--width", type=int, default=1, help="instructions committed per cycle")
    a = p.parse_args()

    logs = pathlib.Path("build/random")
    logs.mkdir(parents=True, exist_ok=True)
    failed = []
    for seed in range(a.start, a.start + a.count):
        test = f"rand_{seed}"
        r = subprocess.run(["make", "--no-print-directory", "check", f"TEST={test}",
                            f"MEM_LATENCY={a.latency}", f"PRED={a.pred}", f"CACHES={a.caches}",
                            f"ICACHE={a.icache}", f"DCACHE={a.dcache}", f"MSHRS={a.mshrs}", f"WIDTH={a.width}",
                            "MAX_CYCLES=500000"],
                           capture_output=True, text=True)
        out = r.stdout + r.stderr
        (logs / f"{test}.log").write_text(out)
        stats = re.search(r"cycles=\d+ retired=\d+ IPC=[\d.]+ flushes=\d+", out)
        if r.returncode == 0:
            print(f"{test}: ok   {stats.group(0) if stats else ''}")
        else:
            reason = next((l for l in out.splitlines() if re.search(r"MISMATCH|Fatal|Error", l)), "")
            print(f"{test}: FAIL {reason.strip()}")
            failed.append(seed)

    if failed:
        print(f"{len(failed)} of {a.count} failed: seeds {' '.join(map(str, failed))}")
        sys.exit(1)
    print(f"all {a.count} passed")


if __name__ == "__main__":
    main()
