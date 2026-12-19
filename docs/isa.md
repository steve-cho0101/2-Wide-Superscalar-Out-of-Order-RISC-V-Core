# RV32IM instruction reference

Every instruction the core supports: how to recognize it and what it does.
Source: *The RISC-V Instruction Set Manual, Volume I: Unprivileged ISA*,
chapters "RV32I Base Integer Instruction Set" and "M Extension".

## Notation

| Symbol | Meaning |
|---|---|
| `a`, `b` | Values of registers `rs1`, `rs2` (unsigned 32-bit in `iss.py`) |
| `s(x)` | `x` read as signed: `sign_extend(x, 32)` |
| `imm` | The instruction's immediate, already sign-extended (`imm_i`, `imm_s`, `imm_b`, `imm_j`) or shifted (`imm_u`) |
| `shamt` | Shift amount: the low 5 bits of the second operand |
| `M8/M16/M32[addr]` | 1, 2 or 4 bytes of memory at `addr`, little-endian |
| `pc` | Address of this instruction |

Every result written to `rd` is truncated to 32 bits. Writes to `x0` are ignored.

## Instruction fields

```
         31       25 24   20 19   15 14  12 11      7 6      0
R-type  | funct7    | rs2   | rs1   |funct3| rd       | opcode |
I-type  | imm[11:0]         | rs1   |funct3| rd       | opcode |
S-type  | imm[11:5] | rs2   | rs1   |funct3| imm[4:0] | opcode |
B-type  | imm[12|10:5] | rs2| rs1   |funct3| imm[4:1|11] | opcode |
U-type  | imm[31:12]                       | rd       | opcode |
J-type  | imm[20|10:1|11|19:12]            | rd       | opcode |
```

---

## 1. Upper immediates

| Instruction | Format | opcode | funct3 | funct7 | Operation |
|---|---|---|---|---|---|
| `lui rd, imm` | U | `0x37` | — | — | `rd = imm_u` |
| `auipc rd, imm` | U | `0x17` | — | — | `rd = pc + imm_u` |

## 2. Register–immediate

opcode `0x13`, format I.

| Instruction | funct3 | funct7 | Operation | Notes |
|---|---|---|---|---|
| `addi`  | 0 | — | `rd = a + imm` | `li` and `mv` are `addi` |
| `slti`  | 2 | — | `rd = 1 if s(a) < imm else 0` | signed compare |
| `sltiu` | 3 | — | `rd = 1 if a < (imm & 0xFFFFFFFF) else 0` | immediate sign-extended, then compared unsigned |
| `xori`  | 4 | — | `rd = a ^ imm` | `not rd, rs` is `xori rd, rs, -1` |
| `ori`   | 6 | — | `rd = a \| imm` | |
| `andi`  | 7 | — | `rd = a & imm` | |
| `slli`  | 1 | `0x00` | `rd = a << shamt` | `shamt` = instruction bits 24..20 (the `rs2` field) |
| `srli`  | 5 | `0x00` | `rd = a >> shamt` | logical: zeros shift in |
| `srai`  | 5 | `0x20` | `rd = s(a) >> shamt` | arithmetic: the sign bit shifts in |

## 3. Register–register

opcode `0x33`, format R.

| Instruction | funct3 | funct7 | Operation | Notes |
|---|---|---|---|---|
| `add`  | 0 | `0x00` | `rd = a + b` | |
| `sub`  | 0 | `0x20` | `rd = a - b` | |
| `sll`  | 1 | `0x00` | `rd = a << (b & 31)` | only the low 5 bits of `b` count |
| `slt`  | 2 | `0x00` | `rd = 1 if s(a) < s(b) else 0` | signed |
| `sltu` | 3 | `0x00` | `rd = 1 if a < b else 0` | unsigned |
| `xor`  | 4 | `0x00` | `rd = a ^ b` | |
| `srl`  | 5 | `0x00` | `rd = a >> (b & 31)` | logical |
| `sra`  | 5 | `0x20` | `rd = s(a) >> (b & 31)` | arithmetic |
| `or`   | 6 | `0x00` | `rd = a \| b` | |
| `and`  | 7 | `0x00` | `rd = a & b` | |

## 4. Jumps and branches

| Instruction | Format | opcode | funct3 | Operation | Notes |
|---|---|---|---|---|---|
| `jal rd, off`        | J | `0x6F` | — | `rd = pc + 4; next_pc = pc + imm_j` | `j off` is `jal x0, off`; `call` uses `jal ra` |
| `jalr rd, off(rs1)`  | I | `0x67` | 0 | `t = (a + imm_i) & ~1; rd = pc + 4; next_pc = t` | compute `t` before writing `rd` (rd may equal rs1); `ret` is `jalr x0, 0(ra)` |
| `beq`  | B | `0x63` | 0 | `if a == b: next_pc = pc + imm_b` | |
| `bne`  | B | `0x63` | 1 | `if a != b: …` | |
| `blt`  | B | `0x63` | 4 | `if s(a) < s(b): …` | signed |
| `bge`  | B | `0x63` | 5 | `if s(a) >= s(b): …` | signed |
| `bltu` | B | `0x63` | 6 | `if a < b: …` | unsigned |
| `bgeu` | B | `0x63` | 7 | `if a >= b: …` | unsigned |

Branches write no register. Pseudo-instructions like `bgt`, `ble`, `beqz` and `bnez`
are these with the operands swapped or `x0`.

## 5. Loads and stores

Address for both: `addr = (a + imm) & 0xFFFFFFFF`, with `imm_i` for loads and `imm_s` for stores.

| Instruction | Format | opcode | funct3 | Operation |
|---|---|---|---|---|
| `lb`  | I | `0x03` | 0 | `rd = sign_extend(M8[addr], 8)` |
| `lh`  | I | `0x03` | 1 | `rd = sign_extend(M16[addr], 16)` |
| `lw`  | I | `0x03` | 2 | `rd = M32[addr]` |
| `lbu` | I | `0x03` | 4 | `rd = M8[addr]` (zero-extended) |
| `lhu` | I | `0x03` | 5 | `rd = M16[addr]` (zero-extended) |
| `sb`  | S | `0x23` | 0 | `M8[addr] = b & 0xFF` |
| `sh`  | S | `0x23` | 1 | `M16[addr] = b & 0xFFFF` |
| `sw`  | S | `0x23` | 2 | `M32[addr] = b` |

Stores write no register. In `iss.py`, set `mem_write = (addr, value)` so the store
appears in the trace, and call `self.store(...)`, which also ends the program on a
store to `TOHOST_ADDR`.

Misaligned accesses (a `lw` whose address is not a multiple of 4): GCC never
generates them for normal code; this core does not need to support them.

## 6. Multiply and divide (M extension)

opcode `0x33`, funct7 `0x01`, format R.

| Instruction | funct3 | Operation | Notes |
|---|---|---|---|
| `mul`    | 0 | `rd = a * b` (low 32 bits) | same result signed or unsigned |
| `mulh`   | 1 | `rd = (s(a) * s(b)) >> 32` | high 32 bits, both signed |
| `mulhsu` | 2 | `rd = (s(a) * b) >> 32` | `a` signed, `b` unsigned |
| `mulhu`  | 3 | `rd = (a * b) >> 32` | both unsigned |
| `div`    | 4 | `rd = s(a) / s(b)`, rounded toward zero | see corner cases |
| `divu`   | 5 | `rd = a / b`, rounded down | |
| `rem`    | 6 | `rd = s(a) - s(b) * div` | sign of the result follows `a` |
| `remu`   | 7 | `rd = a % b` | |

**Rounding trap:** Python's `//` rounds toward negative infinity (`-7 // 2 == -4`);
RISC-V rounds toward zero (`-7 / 2 = -3`, remainder `-1`). Divide the absolute values
and fix the sign.

**Corner cases** (RISC-V never traps on division):

| Case | `div` | `divu` | `rem` | `remu` |
|---|---|---|---|---|
| Divide by zero (`b == 0`) | `-1` (`0xFFFFFFFF`) | `0xFFFFFFFF` | `a` | `a` |
| Overflow (`a = -2^31`, `b = -1`) | `-2^31` (`0x80000000`) | — | `0` | — |

## 7. System

| Instruction | opcode | funct3 | Operation |
|---|---|---|---|
| `ecall`  | `0x73` | 0 | Ends the program in this project (instruction bits 31..20 = 0) |
| `ebreak` | `0x73` | 0 | Ends the program in this project (instruction bits 31..20 = 1) |

The test programs end by storing their exit code to `TOHOST_ADDR` instead, so these are optional.
