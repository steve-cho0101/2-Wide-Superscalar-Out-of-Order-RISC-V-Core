# mem_order.S - loads that run ahead of an older store to the same address.
#
# Each store gets its address from a load (a pointer in memory), so its address
# is known late. The load after it has its address right away, so it goes ahead
# of the store (speculative load bypassing) and reads the old value. When the
# store completes, the LSQ sees the overlap and the load is flushed and run
# again. The program checks that every load ends up with the right value.
# Passes (stores 0 to TOHOST) only if all of them do.

    .section .text.init
    .globl _start
_start:
    la   s0, ptr             # ptr holds &buf
    la   s1, buf
    la   s2, ptr2            # ptr2 holds &buf2

    # 1. Same word: the load must see the store
    li   t1, 0x1234
    lw   t0, 0(s0)           # t0 = &buf, known late
    sw   t1, 0(t0)
    lw   t2, 0(s1)           # address known at once: runs ahead
    li   x10, 1
    bne  t2, t1, fail

    # 2. A byte store into the word the load reads
    li   t1, 0xab
    lw   t0, 0(s0)
    sb   t1, 1(t0)
    lw   t2, 0(s1)
    li   t3, 0xab34
    li   x10, 2
    bne  t2, t3, fail

    # 3. A different word: running ahead was right, nothing is flushed for it
    li   t1, 0x77
    lw   t0, 0(s2)           # t0 = &buf2
    sw   t1, 0(t0)
    lw   t2, 0(s1)
    li   x10, 3
    bne  t2, t3, fail

    # 4. Same word, different bytes: no overlap
    li   t1, 0x99
    lw   t0, 0(s0)
    sb   t1, 3(t0)
    lhu  t2, 0(s1)           # bytes 0-1
    li   x10, 4
    bne  t2, t3, fail

    # 5. A loop: store i, load it back, add it up (0 + 1 + ... + 9 = 45), with a
    #    store after the load that is flushed along with it
    li   t4, 0               # i
    li   t5, 0               # sum
    li   t6, 10
loop:
    lw   t0, 0(s0)
    sw   t4, 0(t0)
    lw   t2, 0(s1)
    sw   t5, 4(s1)           # younger than the load: flushed with it, then redone
    add  t5, t5, t2
    addi t4, t4, 1
    bne  t4, t6, loop
    li   t3, 45
    li   x10, 5
    bne  t5, t3, fail
    lw   t2, 4(s1)           # the last store of the loop: sum before i = 9
    li   t3, 36
    li   x10, 6
    bne  t2, t3, fail

    li   x10, 0              # exit code 0 = pass
fail:
    la   x11, __tohost
    sw   x10, 0(x11)
1:  j    1b

    .data
    .align 2
ptr:  .word buf
ptr2: .word buf2
buf:  .word 0
buf2: .word 0
