#!/usr/bin/env python3
"""Random RV32IM program generator, for testing the core against iss.py.

    python3 scripts/gen_random.py --seed 7 > build/random/rand_7.S
    make check TEST=rand_7          # generates, builds and compares
    make random N=100               # seeds 1..100

The program needs no checks of its own: `make check` compares every register
write and store with the reference model, so any wrong value shows up as a
mismatch on the instruction that produced it.

What it contains, so that the core's hard cases come up often:
  - ALU, M (mul/div/rem on edge values too), lui, auipc, all on a small set of
    registers, so most instructions depend on recent ones
  - loads and stores of every size, at fixed offsets or at addresses computed
    from register values (so a store's address can be known late, and a load
    can run ahead of it: speculative load bypassing and its flushes)
  - stores whose address comes out of a divide, followed by a load of the same
    bytes: the load runs ahead and must be flushed
  - forward branches of every kind, loops (counted, so they end), calls and
    returns, direct and through a register
  - branches that wait on a slow result, with multiplies, divides, loads and
    stores behind them that use the same result: these wake up with the branch,
    so some are issuing or in flight in the very cycle it mispredicts
  - with --io (the core's own test system: rtl/soc/uc_dev.sv): some loads and
    stores go to the uncached RAM instead; COUNT reads (each read counts, so
    one down a wrong path changes every later value); a store to the uncached
    RAM, FENCE, then SNAP (copies that word: without the fence it could copy
    the old one); FENCEs on their own

Every program ends: branches only jump forward, loops count down a register
the random code never writes, and calls go to functions that only return.

Registers the random code never writes:
  x0          zero
  ra  (x1)    return address
  s0  (x8)    base of the data area
  s1  (x9)    loop counter
  t6  (x31)   address scratch
  s10 (x26)   base of the uncached RAM (--io)
  s11 (x27)   base of the I/O registers COUNT, SNAP (--io)
"""

import argparse
import random

POOL = ["t0", "t1", "t2", "a0", "a1", "a2", "a3", "a4", "a5", "s2", "s3", "s4"]
EDGE = [0, 1, 2, 7, -1, -2, -7, 0x7FFFFFFF, -0x80000000, 0x80000001 - (1 << 32), 0x1234, 0xFFFF]
DATA_BYTES = 512                # data area at s0; dynamic addresses stay inside it

R_OPS = ["add", "sub", "sll", "slt", "sltu", "xor", "srl", "sra", "or", "and"]
I_OPS = ["addi", "slti", "sltiu", "xori", "ori", "andi"]
SH_OPS = ["slli", "srli", "srai"]
M_OPS = ["mul", "mulh", "mulhsu", "mulhu", "div", "divu", "rem", "remu"]
BRANCHES = ["beq", "bne", "blt", "bge", "bltu", "bgeu"]
LOADS = {"lb": 1, "lbu": 1, "lh": 2, "lhu": 2, "lw": 4}
STORES = {"sb": 1, "sh": 2, "sw": 4}


class Gen:
    def __init__(self, seed: int, length: int, io: bool = False):
        self.r = random.Random(seed)
        self.length = length
        self.io = io
        self.lines = []
        self.labels = 0
        self.funcs = self.r.randint(2, 4)

    def label(self) -> str:
        self.labels += 1
        return f"L{self.labels}"

    def reg(self) -> str:
        return self.r.choice(POOL)

    def emit(self, text: str) -> None:
        self.lines.append("    " + text)

    # Base register of a data access: the cached area, or with --io sometimes
    # the uncached RAM (same size)
    def base(self) -> str:
        return "s10" if self.io and self.r.random() < 0.25 else "s0"

    # ---- I/O (--io) ------------------------------------------------------------------
    def io_item(self) -> None:
        r = self.r
        x = r.random()
        if x < 0.5:
            op = r.choice(list(LOADS))
            self.emit(f"{op} {self.reg()}, {r.randrange(0, 4, LOADS[op])}(s11)   # COUNT")
        elif x < 0.85:
            self.emit(f"sw {self.reg()}, 0(s10)")
            self.emit("fence")
            self.emit("sw zero, 4(s11)              # SNAP: copies the word just stored")
            self.emit(f"lw {self.reg()}, 4(s11)")
        else:
            self.emit("fence")

    # ---- One straight-line instruction (or a short address sequence) --------------
    def simple(self) -> None:
        r = self.r
        kind = r.choices(["r", "i", "sh", "m", "lui", "auipc", "load", "store"],
                         weights=[20, 15, 6, 10, 2, 2, 15, 12])[0]
        rd, rs1, rs2 = self.reg(), self.reg(), self.reg()
        if kind == "r":
            self.emit(f"{r.choice(R_OPS)} {rd}, {rs1}, {rs2}")
        elif kind == "i":
            self.emit(f"{r.choice(I_OPS)} {rd}, {rs1}, {r.randint(-2048, 2047)}")
        elif kind == "sh":
            self.emit(f"{r.choice(SH_OPS)} {rd}, {rs1}, {r.randint(0, 31)}")
        elif kind == "m":
            self.emit(f"{r.choice(M_OPS)} {rd}, {rs1}, {rs2}")
        elif kind == "lui":
            self.emit(f"lui {rd}, {r.randint(0, 0xFFFFF)}")
        elif kind == "auipc":
            self.emit(f"auipc {rd}, {r.randint(0, 0xFFFFF)}")
        else:
            ops = LOADS if kind == "load" else STORES
            op = r.choice(list(ops))
            size = ops[op]
            data = rd if kind == "load" else rs2
            b = self.base()
            if r.random() < 0.5:
                # Fixed address: base + offset
                off = r.randrange(0, DATA_BYTES, size)
                self.emit(f"{op} {data}, {off}({b})")
            else:
                # Address from a register value: known only when that value is
                mask = (DATA_BYTES - 1) & ~(size - 1)
                self.emit(f"andi t6, {rs1}, {mask}")
                self.emit(f"add t6, t6, {b}")
                self.emit(f"{op} {data}, 0(t6)")

    # ---- A store whose address comes late, then a load of the same bytes -------------
    # The address goes through a divide (33 cycles), so the load, whose address is
    # a constant, runs ahead of the store: it must be flushed and run again.
    def late_store_alias(self) -> None:
        r = self.r
        op = r.choice(list(STORES))
        size = STORES[op]
        off = r.randrange(0, DATA_BYTES, size)
        k = r.randint(1, 1000)
        x, y, z = r.sample(POOL, 3)
        self.emit(f"li {x}, {off * k}")
        self.emit(f"li {y}, {k}")
        self.emit(f"div {z}, {x}, {y}              # = {off}, slowly")
        self.emit(f"add t6, {z}, s0")
        self.emit(f"{op} {self.reg()}, 0(t6)")
        ld = r.choice([l for l, s in LOADS.items() if s <= size])
        self.emit(f"{ld} {self.reg()}, {off}(s0)     # same bytes, address known at once")

    # ---- A forward branch over a few instructions ----------------------------------
    def branch_skip(self) -> None:
        lbl = self.label()
        self.emit(f"{self.r.choice(BRANCHES)} {self.reg()}, {self.reg()}, {lbl}")
        for _ in range(self.r.randint(1, 5)):
            self.simple()
        self.lines.append(f"{lbl}:")

    # ---- A branch on a slow value, with work behind it that wakes up at the same time -
    # When the branch is taken (mispredicted: fetch predicts not taken), everything
    # skipped is wrong-path work that is issuing, or inside a unit, as the branch
    # resolves. Every unit must drop it then.
    def slow_branch(self) -> None:
        r = self.r
        lbl = self.label()
        t = self.reg()
        slow = r.choice(["mul", "mulh", "div", "rem", "load"])
        if slow == "load":
            self.emit(f"lw {t}, {r.randrange(0, DATA_BYTES, 4)}(s0)")
        else:
            self.emit(f"{slow} {t}, {self.reg()}, {self.reg()}")
        self.emit(f"{r.choice(BRANCHES)} {t}, {self.reg()}, {lbl}")
        for _ in range(r.randint(2, 6)):
            src = t if r.random() < 0.6 else self.reg()
            kind = r.choice(["m", "m", "alu", "load", "store"] + (["count"] if self.io else []))
            rd = self.reg()
            if kind == "count":
                self.emit(f"lw {rd}, 0(s11)              # COUNT: must not be read if mispredicted")
            elif kind == "m":
                self.emit(f"{r.choice(M_OPS)} {rd}, {src}, {self.reg()}")
            elif kind == "alu":
                self.emit(f"{r.choice(R_OPS)} {rd}, {src}, {self.reg()}")
            else:
                ops = LOADS if kind == "load" else STORES
                op = r.choice(list(ops))
                size = ops[op]
                mask = (DATA_BYTES - 1) & ~(size - 1)
                self.emit(f"andi t6, {src}, {mask}")
                self.emit(f"add t6, t6, {self.base()}")
                self.emit(f"{op} {rd if kind == 'load' else self.reg()}, 0(t6)")
        self.lines.append(f"{lbl}:")

    def call(self) -> None:
        f = f"func{self.r.randrange(self.funcs)}"
        if self.r.random() < 0.7:
            self.emit(f"jal ra, {f}")
        else:
            self.emit(f"la t6, {f}")              # through a register
            self.emit("jalr ra, 0(t6)")

    # A block of straight-line code, skips and calls (no loops: s1 is the only counter)
    def body(self, n: int, calls: bool) -> None:
        for _ in range(n):
            x = self.r.random()
            if x < 0.15:
                self.branch_skip()
            elif calls and x < 0.20:
                self.call()
            else:
                self.simple()

    def loop(self) -> None:
        lbl = self.label()
        self.emit(f"li s1, {self.r.randint(1, 8)}")
        self.lines.append(f"{lbl}:")
        self.body(self.r.randint(3, 12), calls=True)
        self.emit("addi s1, s1, -1")
        self.emit(f"bnez s1, {lbl}")

    # ---- The whole program -----------------------------------------------------------
    def program(self) -> str:
        r = self.r
        out = ["# Random program (scripts/gen_random.py). Checked by trace comparison only.",
               "", "    .section .text.init", "    .globl _start", "_start:",
               "    la s0, data"]
        if self.io:
            out += ["    li s10, 0x40000000", "    li s11, 0x20000000"]
        for reg in POOL:
            v = r.choice(EDGE) if r.random() < 0.4 else r.randint(-(1 << 31), (1 << 31) - 1)
            out.append(f"    li {reg}, {v}")
        self.lines = out

        for _ in range(self.length):
            x = r.random()
            if x < 0.08:
                self.loop()
            elif x < 0.13:
                self.call()
            elif x < 0.25:
                self.branch_skip()
            elif x < 0.28:
                self.late_store_alias()
            elif x < 0.36:
                self.slow_branch()
            elif self.io and x < 0.42:
                self.io_item()
            else:
                self.simple()

        self.emit("la t6, __tohost")
        self.emit("sw zero, 0(t6)              # exit code 0: the trace comparison decides")
        self.lines.append("1:  j 1b")

        for i in range(self.funcs):
            self.lines += ["", f"func{i}:"]
            self.body(r.randint(2, 8), calls=False)   # no calls: ra must survive
            self.emit("ret")

        self.lines += ["", "    .data", "    .align 2", "data:"]
        for _ in range(DATA_BYTES // 4):
            self.lines.append(f"    .word 0x{r.getrandbits(32):08x}")
        return "\n".join(self.lines) + "\n"


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--seed", type=int, required=True)
    p.add_argument("--length", type=int, default=300, help="top-level items (default 300)")
    p.add_argument("--io", action="store_true", help="uncached RAM and I/O (the core's test system)")
    a = p.parse_args()
    print(Gen(a.seed, a.length, a.io).program(), end="")


if __name__ == "__main__":
    main()
