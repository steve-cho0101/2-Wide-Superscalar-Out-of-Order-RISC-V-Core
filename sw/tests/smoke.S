# smoke.S - first program to bring the core up: a few ALU ops and one store.
# Passes (stores 0 to TOHOST) only if every result is right.

    .section .text.init
    .globl _start
_start:
    li   x1, 5
    li   x2, 7
    add  x3, x1, x2          # 12
    sub  x4, x2, x1          # 2
    slli x5, x3, 2           # 48
    xor  x6, x5, x4          # 50

    li   x7, 50
    bne  x6, x7, fail

    li   x10, 0              # exit code 0 = pass
    j    done
fail:
    li   x10, 1
done:
    la   x11, __tohost
    sw   x10, 0(x11)
1:  j    1b
