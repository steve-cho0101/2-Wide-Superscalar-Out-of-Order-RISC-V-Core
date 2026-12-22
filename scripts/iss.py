#!/usr/bin/env python3
"""RV32IM instruction-set simulator: the reference model for the core.

Runs a program one instruction at a time, in order, and writes the same
commit trace as tb/tb_top.sv. If the core's trace matches this one line for
line, the core computed the same result.

    python3 scripts/iss.py build/sw/smoke.hex > build/iss/smoke.trace

The program ends when it stores to TOHOST; the stored value is the exit code.

Memory map (as rtl/soc/soc_top.sv and uc_dev.sv):
  0x0000_0000  RAM_BYTES of RAM (cached in the core)
  0x1000_0000  TOHOST
  0x2000_0000  COUNT: a read returns how many reads of COUNT came before it
  0x2000_0004  SNAP: a write copies the uncached RAM word at UC_BASE into it;
               a read returns it
  0x4000_0000  UC_BYTES of uncached RAM
  elsewhere    reads 0, writes are dropped

Supports all of RV32IM; see docs/isa.md for each instruction.
"""

import sys

RAM_BYTES = 64 * 1024
TOHOST_ADDR = 0x1000_0000
COUNT_ADDR = 0x2000_0000
SNAP_ADDR = 0x2000_0004
UC_BASE, UC_BYTES = 0x4000_0000, 4096
MASK = 0xFFFF_FFFF


def sign_extend(value: int, bits: int) -> int:
    """Sign-extend the low `bits` bits of value to a Python int."""
    value &= (1 << bits) - 1
    return value - (1 << bits) if value >> (bits - 1) else value


# Signed division, RISC-V style. Python's // rounds toward negative infinity;
# RISC-V rounds toward zero and never traps.
def div_signed(a: int, b: int) -> int:
    if b == 0:
        return -1                       # divide by zero
    if a == -(1 << 31) and b == -1:
        return a                        # overflow: -2^31 / -1
    q = abs(a) // abs(b)
    return -q if (a < 0) != (b < 0) else q


def rem_signed(a: int, b: int) -> int:
    if b == 0:
        return a                        # divide by zero: remainder is the dividend
    if a == -(1 << 31) and b == -1:
        return 0                        # overflow
    return a - b * div_signed(a, b)     # sign follows the dividend


# Immediate formats
def imm_i(insn: int) -> int:
    return sign_extend(insn >> 20, 12)


def imm_s(insn: int) -> int:
    return sign_extend(((insn >> 25) << 5) | ((insn >> 7) & 0x1F), 12)


def imm_b(insn: int) -> int:
    return sign_extend(((insn >> 31) << 12) | (((insn >> 7) & 1) << 11)
                | (((insn >> 25) & 0x3F) << 5) | (((insn >> 8) & 0xF) << 1), 13)


def imm_u(insn: int) -> int:
    return insn & 0xFFFF_F000


def imm_j(insn: int) -> int:
    return sign_extend(((insn >> 31) << 20) | (((insn >> 12) & 0xFF) << 12)
                | (((insn >> 20) & 1) << 11) | (((insn >> 21) & 0x3FF) << 1), 21)


class Halt(Exception):
    def __init__(self, code: int):
        super().__init__(code)
        self.code = code


class Machine:
    def __init__(self, image: list[int]):
        self.mem = bytearray(RAM_BYTES)
        for i, word in enumerate(image):
            self.mem[4 * i:4 * i + 4] = word.to_bytes(4, "little")
        self.x = [0] * 32
        self.pc = 0
        self.uc = bytearray(UC_BYTES)
        self.count = 0                  # reads of COUNT so far
        self.snap = 0

    # Memory ----------------------------------------------------------------
    def load(self, addr: int, size: int) -> int:
        if addr < RAM_BYTES:
            return int.from_bytes(self.mem[addr:addr + size], "little")
        if UC_BASE <= addr < UC_BASE + UC_BYTES:
            return int.from_bytes(self.uc[addr - UC_BASE:addr - UC_BASE + size], "little")
        if addr & ~3 in (COUNT_ADDR, SNAP_ADDR):  # the word, then the bytes asked for
            if addr & ~3 == COUNT_ADDR:
                word, self.count = self.count, self.count + 1
            else:
                word = self.snap
            return (word >> (8 * (addr & 3))) & ((1 << (8 * size)) - 1)
        return 0

    def store(self, addr: int, size: int, value: int) -> None:
        if addr == TOHOST_ADDR:
            raise Halt(value & MASK)
        data = (value & ((1 << (8 * size)) - 1)).to_bytes(size, "little")
        if addr < RAM_BYTES:
            self.mem[addr:addr + size] = data
        elif UC_BASE <= addr < UC_BASE + UC_BYTES:
            self.uc[addr - UC_BASE:addr - UC_BASE + size] = data
        elif addr & ~3 == SNAP_ADDR:
            self.snap = int.from_bytes(self.uc[0:4], "little")

    # One instruction --------------------------------------------------------
    def step(self) -> str:
        """Execute one instruction and return its trace line."""
        pc = self.pc
        insn = int.from_bytes(self.mem[pc:pc + 4], "little")
        opcode = insn & 0x7F
        rd = (insn >> 7) & 0x1F
        funct3 = (insn >> 12) & 0x7
        rs1 = (insn >> 15) & 0x1F
        rs2 = (insn >> 20) & 0x1F
        funct7 = insn >> 25
        a, b = self.x[rs1], self.x[rs2]

        next_pc = (pc + 4) & MASK
        rd_val = None          # set when the instruction writes rd
        mem_write = None       # (addr, value) for stores

        def unknown() -> NotImplementedError:
            return NotImplementedError(
                f"pc {pc:08x}: insn {insn:08x} (opcode {opcode:#04x}, funct3 {funct3}, "
                f"funct7 {funct7:#04x}) not implemented in iss.py")

        # 1. Upper immediates
        if opcode == 0x37:          # LUI
            rd_val = imm_u(insn)
        elif opcode == 0x17:        # AUIPC
            rd_val = pc + imm_u(insn)

        # 2. Register-immediate
        elif opcode == 0x13:
            imm = imm_i(insn)
            shamt = rs2             # shift amount is in the rs2 field
            if funct3 == 0:         # ADDI
                rd_val = a + imm
            elif funct3 == 1:       # SLLI
                rd_val = a << shamt
            elif funct3 == 2:       # SLTI
                rd_val = 1 if sign_extend(a, 32) < imm else 0
            elif funct3 == 3:       # SLTIU
                rd_val = 1 if a < (imm & MASK) else 0
            elif funct3 == 4:       # XORI
                rd_val = a ^ imm
            elif funct3 == 5:
                if funct7 == 0x20:  # SRAI
                    rd_val = sign_extend(a, 32) >> shamt
                else:               # SRLI
                    rd_val = a >> shamt
            elif funct3 == 6:       # ORI
                rd_val = a | imm
            elif funct3 == 7:       # ANDI
                rd_val = a & imm

        # 3. Register-register and 6. multiply/divide
        elif opcode == 0x33 and funct7 == 0x01:
            sa, sb = sign_extend(a, 32), sign_extend(b, 32)
            if funct3 == 0:         # MUL
                rd_val = a * b
            elif funct3 == 1:       # MULH
                rd_val = (sa * sb) >> 32
            elif funct3 == 2:       # MULHSU
                rd_val = (sa * b) >> 32
            elif funct3 == 3:       # MULHU
                rd_val = (a * b) >> 32
            elif funct3 == 4:       # DIV
                rd_val = div_signed(sa, sb)
            elif funct3 == 5:       # DIVU
                rd_val = MASK if b == 0 else a // b
            elif funct3 == 6:       # REM
                rd_val = rem_signed(sa, sb)
            elif funct3 == 7:       # REMU
                rd_val = a if b == 0 else a % b
        elif opcode == 0x33:
            shamt = b & 31          # register shifts use the low 5 bits of rs2's value
            if funct3 == 0:
                if funct7 == 0x20:  # SUB
                    rd_val = a - b
                else:               # ADD
                    rd_val = a + b
            elif funct3 == 1:       # SLL
                rd_val = a << shamt
            elif funct3 == 2:       # SLT
                rd_val = 1 if sign_extend(a, 32) < sign_extend(b, 32) else 0
            elif funct3 == 3:       # SLTU
                rd_val = 1 if a < b else 0
            elif funct3 == 4:       # XOR
                rd_val = a ^ b
            elif funct3 == 5:
                if funct7 == 0x20:  # SRA
                    rd_val = sign_extend(a, 32) >> shamt
                else:               # SRL
                    rd_val = a >> shamt
            elif funct3 == 6:       # OR
                rd_val = a | b
            elif funct3 == 7:       # AND
                rd_val = a & b

        # 4. Jumps and branches
        elif opcode == 0x6F:        # JAL
            rd_val = pc + 4
            next_pc = (pc + imm_j(insn)) & MASK
        elif opcode == 0x67 and funct3 == 0:   # JALR
            target = (a + imm_i(insn)) & MASK & ~1   # before writing rd: rd may be rs1
            rd_val = pc + 4
            next_pc = target
        elif opcode == 0x63:
            sa, sb = sign_extend(a, 32), sign_extend(b, 32)
            if funct3 == 0:         # BEQ
                taken = a == b
            elif funct3 == 1:       # BNE
                taken = a != b
            elif funct3 == 4:       # BLT
                taken = sa < sb
            elif funct3 == 5:       # BGE
                taken = sa >= sb
            elif funct3 == 6:       # BLTU
                taken = a < b
            elif funct3 == 7:       # BGEU
                taken = a >= b
            else:
                raise unknown()
            if taken:
                next_pc = (pc + imm_b(insn)) & MASK

        # 5. Loads and stores
        elif opcode == 0x03:
            addr = (a + imm_i(insn)) & MASK
            if funct3 == 0:         # LB
                rd_val = sign_extend(self.load(addr, 1), 8)
            elif funct3 == 1:       # LH
                rd_val = sign_extend(self.load(addr, 2), 16)
            elif funct3 == 2:       # LW
                rd_val = self.load(addr, 4)
            elif funct3 == 4:       # LBU
                rd_val = self.load(addr, 1)
            elif funct3 == 5:       # LHU
                rd_val = self.load(addr, 2)
            else:
                raise unknown()
        elif opcode == 0x23:
            addr = (a + imm_s(insn)) & MASK
            size = {0: 1, 1: 2, 2: 4}.get(funct3)   # SB, SH, SW
            if size is None:
                raise unknown()
            value = b & ((1 << (8 * size)) - 1)
            self.store(addr, size, value)
            mem_write = (addr, value)

        # Memory ordering: in program order here, so FENCE has nothing to do
        elif opcode == 0x0F and funct3 == 0:
            pass

        # 7. System
        elif opcode == 0x73 and funct3 == 0:   # ECALL / EBREAK: stop, exit code in a0
            raise Halt(self.x[10])

        else:
            raise unknown()

        # Valid opcode, but a funct3/funct7 combination none of the branches handled
        if rd_val is None and mem_write is None and opcode not in (0x63, 0x0F):
            raise unknown()

        line = f"{pc:08x} {insn:08x}"
        if rd_val is not None and rd != 0:
            self.x[rd] = rd_val & MASK
            line += f" x{rd}={self.x[rd]:08x}"
        if mem_write is not None:
            line += f" mem[{mem_write[0]:08x}]={mem_write[1] & MASK:08x}"
        self.pc = next_pc
        return line


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit("usage: iss.py <program.hex>")
    image = [int(w, 16) for w in open(sys.argv[1]).read().split()]
    m = Machine(image)
    try:
        for _ in range(10_000_000):
            print(m.step())
        sys.exit("iss.py: instruction limit reached")
    except Halt as h:
        # The store to TOHOST is not part of the trace: the core's testbench
        # stops on it too.
        sys.stderr.write(f"exit code {h.code}\n")
        sys.exit(0 if h.code == 0 else 1)


if __name__ == "__main__":
    main()
