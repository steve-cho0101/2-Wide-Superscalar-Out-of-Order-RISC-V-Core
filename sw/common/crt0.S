# crt0.S - startup for C tests: set the stack, clear .bss, call main,
# and store main's return value to TOHOST (0 = pass).

    .section .text.init
    .globl _start
_start:
    la   sp, __stack_top

    la   t0, __bss_start
    la   t1, __bss_end
1:  bgeu t0, t1, 2f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    1b
2:
    call main

    la   t0, __tohost
    sw   a0, 0(t0)
3:  j    3b
