# isa_edge.S - corner cases of RV32IM that are easy to get wrong.
# Each check compares a result with the expected value and, on a mismatch,
# exits with the check's number (so the exit code says which one failed).
# Exit code 0 = all passed.

#define CHECK(n, reg, value)  li t6, value; li a0, n; bne reg, t6, fail

    .section .text.init
    .globl _start
_start:
    li   s0, -1                 # 0xFFFFFFFF
    li   s1, 0x80000000         # most negative 32-bit value
    fence                       # a no-op here; the core must run past it

    # --- Compares: signed vs unsigned -------------------------------------
    slti  t0, s0, 0;      CHECK(1,  t0, 1)            # -1 < 0 signed
    sltiu t0, s0, 0;      CHECK(2,  t0, 0)            # 0xFFFFFFFF < 0 unsigned: no
    sltiu t0, zero, -1;   CHECK(3,  t0, 1)            # imm -1 becomes 0xFFFFFFFF
    slt   t0, s1, zero;   CHECK(4,  t0, 1)
    sltu  t0, s1, zero;   CHECK(5,  t0, 0)

    # --- Shifts --------------------------------------------------------------
    srai  t0, s1, 4;      CHECK(6,  t0, 0xF8000000)   # sign bit shifts in
    srli  t0, s1, 4;      CHECK(7,  t0, 0x08000000)   # zero shifts in
    li    t1, 33
    sll   t0, s0, t1;     CHECK(8,  t0, 0xFFFFFFFE)   # only low 5 bits: shift by 1
    sra   t0, s1, t1;     CHECK(9,  t0, 0xC0000000)

    # --- Immediates and wraparound ---------------------------------------------
    addi  t0, s0, 1;      CHECK(10, t0, 0)            # wraps to 0
    xori  t0, zero, -1;   CHECK(11, t0, -1)           # sign-extended immediate
    lui   t0, 0xFFFFF;    CHECK(12, t0, 0xFFFFF000)

    # --- Multiply high ------------------------------------------------------------
    mulh   t0, s0, s0;    CHECK(13, t0, 0)            # (-1)*(-1) = 1, high word 0
    mulhu  t0, s0, s0;    CHECK(14, t0, 0xFFFFFFFE)
    mulhsu t0, s0, s0;    CHECK(15, t0, -1)           # -1 * 0xFFFFFFFF, high word
    mul    t0, s1, s0;    CHECK(16, t0, 0x80000000)

    # --- Divide: rounding toward zero and corner cases -------------------------------
    li    t1, -7
    li    t2, 2
    div   t0, t1, t2;     CHECK(17, t0, -3)           # not -4
    rem   t0, t1, t2;     CHECK(18, t0, -1)           # sign follows dividend
    divu  t0, t1, t2;     CHECK(19, t0, 0x7FFFFFFC)
    div   t0, t1, zero;   CHECK(20, t0, -1)           # divide by zero
    divu  t0, t1, zero;   CHECK(21, t0, 0xFFFFFFFF)
    rem   t0, t1, zero;   CHECK(22, t0, -7)
    div   t0, s1, s0;     CHECK(23, t0, 0x80000000)   # overflow
    rem   t0, s1, s0;     CHECK(24, t0, 0)

    # --- Loads and stores: sizes and sign extension ----------------------------------
    la    t1, scratch
    li    t2, 0x8180FF7F
    sw    t2, 0(t1)
    lb    t0, 0(t1);      CHECK(25, t0, 0x7F)
    lb    t0, 1(t1);      CHECK(26, t0, -1)           # 0xFF sign-extends
    lbu   t0, 1(t1);      CHECK(27, t0, 0xFF)
    lh    t0, 2(t1);      CHECK(28, t0, 0xFFFF8180)
    lhu   t0, 2(t1);      CHECK(29, t0, 0x8180)
    sb    zero, 3(t1)
    lw    t0, 0(t1);      CHECK(30, t0, 0x0080FF7F)   # only one byte overwritten
    li    t2, 0x1234
    sh    t2, 0(t1)
    lw    t0, 0(t1);      CHECK(31, t0, 0x00801234)

    # --- Jumps -------------------------------------------------------------------------------
    la    t1, target + 1          # odd address: jalr must clear bit 0
    jalr  t0, 0(t1)
    li    a0, 32
    j     fail
target:
    # jalr is 3 instructions before target (jalr, li, j), so its link value
    # (its own address + 4) is target - 8.
    la    t2, target - 8
    li    a0, 33
    bne   t0, t2, fail

    jal   ra, sub_ret             # call and return: sub_ret sets t0 = 7
    CHECK(34, t0, 7)

    # --- Branches: signed vs unsigned ---------------------------------------------------------
    li    a0, 35
    blt   zero, s0, fail          # 0 < -1 signed: not taken
    li    a0, 36
    bltu  s0, zero, fail          # 0xFFFFFFFF < 0 unsigned: not taken
    li    a0, 37
    bge   s0, zero, fail          # -1 >= 0: not taken
    li    a0, 38
    bgeu  zero, s0, fail          # 0 >= 0xFFFFFFFF: not taken

    li    a0, 0                   # all passed
fail:
    la    t0, __tohost
    sw    a0, 0(t0)
1:  j     1b

sub_ret:
    li    t0, 7
    ret

    .data
    .align 2
scratch:
    .word 0
