#!/usr/bin/env python3
"""RV32IM instruction-set simulator: the reference model for the core.

Runs a program one instruction at a time, in order, and writes the same
commit trace as tb/tb_top.sv. If the core's trace matches this one line for
line, the core computed the same result.

    python3 scripts/iss.py build/sw/smoke.hex > build/iss/smoke.trace

The program ends when it stores to TOHOST; the stored value is the exit code.

TODO (this is step 2 of the roadmap in docs/spec.md)
  [ ] LUI, AUIPC
  [ ] JAL, JALR (clear bit 0 of the target)
  [ ] BEQ BNE BLT BGE BLTU BGEU
  [ ] LB LH LW LBU LHU, SB SH SW
  [ ] OP-IMM: ADDI (done, as the example) SLTI SLTIU XORI ORI ANDI SLLI SRLI SRAI
  [ ] OP: ADD SUB SLL SLT SLTU XOR SRL SRA OR AND
  [ ] M extension: MUL MULH MULHSU MULHU DIV DIVU REM REMU (with RISC-V's
      divide-by-zero and overflow results)
  [ ] ECALL / EBREAK: stop
"""

import sys

RAM_BYTES = 64 * 1024
TOHOST_ADDR = 0x1000_0000
MASK = 0xFFFF_FFFF


def sext(value: int, bits: int) -> int:
    """Sign-extend the low `bits` bits of value to a Python int."""
    value &= (1 << bits) - 1
    return value - (1 << bits) if value >> (bits - 1) else value


# Immediate formats
def imm_i(insn: int) -> int:
    return sext(insn >> 20, 12)


def imm_s(insn: int) -> int:
    return sext(((insn >> 25) << 5) | ((insn >> 7) & 0x1F), 12)


def imm_b(insn: int) -> int:
    return sext(((insn >> 31) << 12) | (((insn >> 7) & 1) << 11)
                | (((insn >> 25) & 0x3F) << 5) | (((insn >> 8) & 0xF) << 1), 13)


def imm_u(insn: int) -> int:
    return insn & 0xFFFF_F000


def imm_j(insn: int) -> int:
    return sext(((insn >> 31) << 20) | (((insn >> 12) & 0xFF) << 12)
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

    # Memory ----------------------------------------------------------------
    def load(self, addr: int, size: int) -> int:
        return int.from_bytes(self.mem[addr:addr + size], "little")

    def store(self, addr: int, size: int, value: int) -> None:
        if addr == TOHOST_ADDR:
            raise Halt(value & MASK)
        self.mem[addr:addr + size] = (value & ((1 << (8 * size)) - 1)).to_bytes(size, "little")

    # One instruction --------------------------------------------------------
    def step(self) -> str:
        """Execute one instruction and return its trace line."""
        pc = self.pc
        insn = self.load(pc, 4)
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

        if opcode == 0x13 and funct3 == 0:          # ADDI
            rd_val = a + imm_i(insn)
        # TODO: the rest of RV32IM (see the list at the top of this file)
        else:
            raise NotImplementedError(
                f"pc {pc:08x}: insn {insn:08x} (opcode {opcode:#04x}, funct3 {funct3}, "
                f"funct7 {funct7:#04x}) not implemented in iss.py")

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
