#!/usr/bin/env python3
"""Synthesize each block with Yosys to generic gates and print markdown tables.

    python3 scripts/synth.py [--jobs 8] [--only alu issue_queue]
    (or: make synth)

Flow (logs, stats and netlists in build/synth/):
  1. sv2v turns the SystemVerilog into Verilog 2005, which Yosys reads fully.
     Its sensitivity lists name whole 2-D arrays, which Yosys refuses; they
     become @(*), which means the same for synthesis.
  2. Each block is synthesized on its own (flattened), with the parameters it
     has in the 2-wide core (the default), and again as in the 1-wide core
     for the blocks that change; a last table compares the two. The front end (`synth -run :fine`)
     runs once and finds the arrays (memories); the design is saved there.
  3. SRAM: an array of at least 1 Kbit with one read port and one write port
     is counted as SRAM bits instead of being built from gates. This is a
     what-if: Yosys has no SRAM here, and most of these arrays are read in
     the same cycle as their address arrives, where an SRAM gives the data a
     cycle later; the second table says which. Every other array becomes
     flip-flops and multiplexers (multi-ported ones, like the register file
     and the TAGE tables, would be flip-flops in a real chip too).
  4. From the saved design, two back ends:
       - area:  gates as `synth` makes them (ABC maps for area). Cells are
         generic 2-input gates, muxes and flip-flops, each counted as one.
       - depth: adders as Kogge-Stone, ABC mapping for delay
         (`strash; dch; map -D 1`); then the SRAMs are cut out (their read
         data starts a path, their inputs end one) and `ltp -noff` gives the
         longest path in gates from an input, flip-flop or SRAM to an output,
         flip-flop or SRAM. ABC's area mapping turns prefix adders back into
         ripple chains, so depth is measured on this second netlist.
"""

import argparse
import concurrent.futures as cf
import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "build" / "synth"

# The blocks that change with the width, as the 2-wide core has them, and as
# the 1-wide one does: (label, module, 2-wide params, 1-wide params)
W2 = {"WIDTH": 2}
W1 = {"WIDTH": 1}
WIDE = [
    ("fetch (with RAS)", "fetch", W2, W1),
    ("rename (with free list, 4 checkpoints)", "rename", W2, W1),
    ("issue_queue (16)", "issue_queue", W2, W1),
    ("prf (64 x 32)", "prf", {"NUM_RD": 12, "NUM_CDB": 2}, {"NUM_RD": 9, "NUM_CDB": 1}),
    ("lsq (8 + 8)", "lsq", W2, W1),
    ("cdb_arbiter", "cdb_arbiter", {"N": 5, "NUM_CDB": 2}, {"N": 4, "NUM_CDB": 1}),
    ("rob (32)", "rob", W2, W1),
    ("perf_counters", "perf_counters", W2, W1),
    ("core_top (TAGE)", "core_top", W2, W1),
]
P2 = {w[0]: w[2] for w in WIDE}

# (label, module, {param: value}, group)
BLOCKS = [
    ("fetch (with RAS)", "fetch", P2["fetch (with RAS)"], "core"),
    ("bpred (TAGE)", "bpred", {}, "core"),
    ("decode (one; two in the core)", "decode", {}, "core"),
    ("rename (with free list, 4 checkpoints)", "rename", P2["rename (with free list, 4 checkpoints)"], "core"),
    ("issue_queue (16)", "issue_queue", P2["issue_queue (16)"], "core"),
    ("prf (64 x 32)", "prf", P2["prf (64 x 32)"], "core"),
    ("alu (one; two in the core)", "alu", {}, "core"),
    ("mul", "mul", {}, "core"),
    ("div", "div", {}, "core"),
    ("lsq (8 + 8)", "lsq", P2["lsq (8 + 8)"], "core"),
    ("cdb_arbiter", "cdb_arbiter", P2["cdb_arbiter"], "core"),
    ("rob (32)", "rob", P2["rob (32)"], "core"),
    ("perf_counters", "perf_counters", P2["perf_counters"], "core"),
    ("core_top (TAGE)", "core_top", P2["core_top (TAGE)"], "total"),
    # bpred with PRED=0 is the bimodal one (fetch ignores it): compare whole cores
    ("bpred: bimodal", "bpred", {"PRED": 1}, "pred"),
    ("core_top: no prediction", "core_top", {"PRED": 0}, "pred"),
    ("core_top: bimodal", "core_top", {"PRED": 1}, "pred"),
    ("icache (4 KiB)", "icache", {}, "cache"),
    ("dcache (4 KiB), 1 MSHR", "dcache", {"MSHRS": 1}, "cache"),
    ("dcache (4 KiB), 2 MSHRs", "dcache", {"MSHRS": 2}, "cache"),
    ("dcache (4 KiB), 4 MSHRs", "dcache", {"MSHRS": 4}, "cache"),
    ("dcache (256 B), 1 MSHR", "dcache", {"BYTES": 256, "MSHRS": 1}, "cache"),
    ("dcache (256 B), 4 MSHRs", "dcache", {"BYTES": 256, "MSHRS": 4}, "cache"),
] + [(f"{w[0]}, 1-wide", w[1], w[3], "w1") for w in WIDE]

SRAM_MIN_BITS = 1024

FRONT = "synth -flatten -top {top} -run :fine"
BACK_AREA = "opt -fast -full; {mmap}; opt -full; techmap; opt -fast; abc; opt -fast"
BACK_DEPTH = ("opt -fast -full; {mmap}; opt -full; "
              "techmap -map +/techmap.v -map +/choices/kogge-stone.v; opt -fast; "
              "abc -script +strash;dch;map,-D,1;topo; opt_clean")


def rtl_files() -> list:
    pkg = ROOT / "rtl" / "core_pkg.sv"
    rest = sorted(p for p in (ROOT / "rtl").rglob("*.sv") if p != pkg)
    return [pkg] + rest


def convert(out: pathlib.Path) -> None:
    r = subprocess.run(["sv2v"] + [str(p) for p in rtl_files()], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("sv2v failed:\n" + r.stderr)
    # always @(a or b or arr ...) -> always @(*); clocked blocks are left alone
    v = re.sub(r"always @\((?!posedge|negedge|\*)[^)]*\)", "always @(*)", r.stdout)
    out.write_text(v)


def tag(module: str, params: dict) -> str:
    return module + "".join(f"_{k}{v}" for k, v in sorted(params.items()))


def yosys(script: str, log: pathlib.Path, what: str) -> None:
    r = subprocess.run(["yosys", "-q", "-l", f"{log}.log", "-p", script],
                       capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"yosys failed ({what}): see {log}.log\n{r.stderr[-2000:]}")


def memories(js: pathlib.Path) -> list:
    """The arrays Yosys found, and which of them count as SRAM."""
    out = []
    for mod in json.loads(js.read_text())["modules"].values():
        for c in mod["cells"].values():
            if c["type"] != "$mem_v2":
                continue
            p = c["parameters"]
            num = lambda k: int(p[k], 2)
            width, size, rd, wr = num("WIDTH"), num("SIZE"), num("RD_PORTS"), num("WR_PORTS")
            out.append({"id": p["MEMID"], "width": width, "size": size, "rd": rd, "wr": wr,
                        "clocked": "0" not in p["RD_CLK_ENABLE"],
                        "sram": rd == 1 and wr == 1 and width * size >= SRAM_MIN_BITS})
    return out


def parse(text: str) -> dict:
    cells = int(re.search(r"^\s+(\d+) cells$", text, re.M).group(1))
    kinds = dict((t, int(n)) for n, t in re.findall(r"^\s+(\d+)\s+(\$\S+)$", text, re.M))
    mems = kinds.get("$mem_v2", 0)
    ffs = sum(n for t, n in kinds.items() if "DFF" in t or "DLATCH" in t)
    m = re.search(r"length=(\d+)", text)
    return {"cells": cells - mems, "ffs": ffs, "levels": int(m.group(1)) if m else 0}


def run(src, label, module, params):
    t = OUT / tag(module, params)
    chparam = "".join(f"chparam -set {k} {v} {module}; " for k, v in params.items())
    yosys(f"read_verilog {src}; {chparam}" + FRONT.format(top=module) +
          f"; write_rtlil {t}.il; write_json {t}.json", t.with_suffix(".front"), label)
    mems = memories(pathlib.Path(f"{t}.json"))
    keep = "t:$mem_v2" + "".join(" r:MEMID=" + m["id"].replace("\\", "\\\\") + " %d"
                                 for m in mems if m["sram"])
    srams = "t:$mem_v2"                      # what is left after memory_map: the SRAMs
    mmap = f"memory_map {keep}"
    yosys(f"read_rtlil {t}.il; " + BACK_AREA.format(mmap=mmap) +
          f"; tee -o {t}.area.stat stat", t.with_suffix(".area"), label)
    yosys(f"read_rtlil {t}.il; " + BACK_DEPTH.format(mmap=mmap) +
          f"; delete {srams}; tee -o {t}.depth.ltp ltp -noff", t.with_suffix(".depth"), label)
    a = parse(pathlib.Path(f"{t}.area.stat").read_text())
    d = parse("  0 cells\n" + pathlib.Path(f"{t}.depth.ltp").read_text())
    sram = [m for m in mems if m["sram"]]
    print(f"  {label}: {a['cells']} cells, {d['levels']} levels, "
          f"{sum(m['width'] * m['size'] for m in sram)} SRAM bits", file=sys.stderr, flush=True)
    return {"cells": a["cells"], "ffs": a["ffs"], "logic": a["cells"] - a["ffs"],
            "levels": d["levels"], "sram": sram}


def table(rows: list) -> str:
    head = ["Block", "SRAM bits", "Cells", "Flip-flops", "Logic cells", "Longest path (gates)"]
    lines = ["| " + " | ".join(head) + " |", "|---|---:|---:|---:|---:|---:|"]
    for label, r in rows:
        bits = sum(m["width"] * m["size"] for m in r["sram"])
        lines.append(f"| {label} | {bits or ''} | {r['cells']} | {r['ffs']} | {r['logic']} "
                     f"| {r['levels']} |")
    return "\n".join(lines)


def width_table(res: dict) -> str:
    head = ["Block", "Cells 1-wide", "Cells 2-wide", "x", "Flip-flops 1-wide", "2-wide",
            "Longest path 1-wide", "2-wide"]
    lines = ["| " + " | ".join(head) + " |", "|---|---:|---:|---:|---:|---:|---:|---:|"]
    for w in WIDE:
        one, two = res.get(f"{w[0]}, 1-wide"), res.get(w[0])
        if not one or not two:
            continue
        lines.append(f"| {w[0]} | {one['cells']} | {two['cells']} | {two['cells'] / one['cells']:.2f} "
                     f"| {one['ffs']} | {two['ffs']} | {one['levels']} | {two['levels']} |")
    return "\n".join(lines)


def sram_table(blocks: list, res: dict) -> str:
    head = ["Block", "Array", "Words x bits", "SRAM bits", "Read"]
    lines = ["| " + " | ".join(head) + " |", "|---|---|---:|---:|---|"]
    seen = set()
    for label, module, params, group in blocks:
        if group not in ("core", "cache"):
            continue
        for m in res[label]["sram"]:
            key = (module, m["id"], m["width"], m["size"])
            if key in seen:
                continue
            seen.add(key)
            read = "at the clock edge" if m["clocked"] else "same cycle (would need to move to the edge)"
            lines.append(f"| {label} | `{m['id'].lstrip(chr(92))}` | {m['size']} x {m['width']} "
                         f"| {m['width'] * m['size']} | {read} |")
    return "\n".join(lines)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--only", nargs="+", help="modules to run (default: all)")
    ap.add_argument("--verilog", metavar="FILE", help="only write the RTL as Verilog 2005 (for make pnr)")
    a = ap.parse_args()
    if a.verilog:
        pathlib.Path(a.verilog).parent.mkdir(parents=True, exist_ok=True)
        convert(pathlib.Path(a.verilog))
        return

    OUT.mkdir(parents=True, exist_ok=True)
    src = OUT / "rtl.v"
    convert(src)
    blocks = [b for b in BLOCKS if not a.only or b[1] in a.only]
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        futs = [ex.submit(run, src, b[0], b[1], b[2]) for b in blocks]
        res = {b[0]: f.result() for b, f in zip(blocks, futs)}

    titles = {"core": "Core blocks (each on its own, as in the 2-wide core)", "total": "Whole core (2-wide)",
              "pred": "Branch predictor", "cache": "Caches"}
    also = {"pred": ["bpred (TAGE)", "core_top (TAGE)"]}   # rows shown in a second table too
    for g, title in titles.items():
        rows = [(b[0], res[b[0]]) for b in blocks if b[3] == g]
        rows += [(l, res[l]) for l in also.get(g, []) if l in res]
        if rows:
            print(f"\n{title}\n\n{table(rows)}")
    if any(b[3] == "w1" for b in blocks):
        print(f"\n1-wide vs 2-wide\n\n{width_table(res)}")
    print("\nArrays counted as SRAM (at least 1 Kbit, one read port, one write port)\n")
    print(sram_table(blocks, res))


if __name__ == "__main__":
    main()
