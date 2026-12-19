#!/usr/bin/env python3
"""Compare the core's commit trace with the reference model's, line by line.

    python3 scripts/compare_trace.py build/sim/smoke.trace build/iss/smoke.trace

Exits 0 if they match. Otherwise prints the first difference with a few lines
of context before it, which is usually enough to find the bad instruction.
"""

import sys

CONTEXT = 5


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit("usage: compare_trace.py <core.trace> <reference.trace>")
    core = open(sys.argv[1]).read().splitlines()
    ref = open(sys.argv[2]).read().splitlines()

    for i, (c, r) in enumerate(zip(core, ref)):
        if c != r:
            print(f"MISMATCH at retired instruction {i}")
            for j in range(max(0, i - CONTEXT), i):
                print(f"           {ref[j]}")
            print(f"  core:    {c}")
            print(f"  ref:     {r}")
            sys.exit(1)

    if len(core) != len(ref):
        print(f"MISMATCH: core retired {len(core)} instructions, reference {len(ref)}")
        shorter = min(len(core), len(ref))
        longer = core if len(core) > len(ref) else ref
        print(f"  first extra line ({'core' if longer is core else 'ref'}): {longer[shorter]}")
        sys.exit(1)

    print(f"MATCH: {len(core)} instructions")


if __name__ == "__main__":
    main()
