#!/usr/bin/env python3
"""Print the OpenROAD results (make pnr) as a markdown table."""

import json
import pathlib
import sys

REPORT = (pathlib.Path(__file__).resolve().parent.parent /
          "build/pnr/logs/nangate45/core/base/6_report.json")


def main() -> None:
    if not REPORT.exists():
        sys.exit(f"no report: {REPORT} (run make pnr)")
    r = json.loads(REPORT.read_text())
    mm2 = lambda k: r[k] / 1e6                          # um^2 -> mm^2
    rows = [
        ("Cell area", f"{mm2('finish__design__instance__area__stdcell'):.3f} mm²"),
        ("Die", f"{mm2('finish__design__die__area'):.2f} mm² "
                f"({r['finish__design__instance__utilization']:.0%} cell density)"),
        ("Clock", f"{r['finish__timing__fmax'] / 1e6:.0f} MHz "
                  f"(setup slack {r['finish__timing__setup__ws']:.2f} ns, "
                  f"hold slack {r['finish__timing__hold__ws']:.2f} ns)"),
        ("Cells", f"{r['finish__design__instance__count__stdcell']:,}, "
                  f"{r['finish__design__instance__count__class:sequential_cell']:,} flip-flops"),
        ("Power", f"{r['finish__power__total'] * 1e3:.0f} mW"),
    ]
    print("| Result | Value |\n|---|---|")
    for k, v in rows:
        print(f"| {k} | {v} |")


if __name__ == "__main__":
    main()
