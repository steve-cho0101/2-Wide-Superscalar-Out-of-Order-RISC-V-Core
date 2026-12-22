# io_order.S - I/O loads never go down a wrong path; FENCE orders an uncached
# RAM write before an I/O write. Devices: rtl/soc/uc_dev.sv (scripts/iss.py).
#
# 1. A loop whose branch depends on a slow divide and is taken about half the
#    time at random, so it is often mispredicted. On its not-taken side is a
#    COUNT read, which counts every read the device gets. When fetch guesses
#    not taken and the branch is taken, that read is on the wrong path: the
#    core must not send it. The program counts the reads it really makes;
#    COUNT must equal that at the end.
# 2. Store a value to the uncached RAM word 0, FENCE, write SNAP (the device
#    copies RAM word 0), read SNAP: it must be the value. SNAP takes effect at
#    once and the RAM write only after a delay, so without the FENCE the copy
#    is of the old word.
# Passes (stores 0 to TOHOST) only if both do; the trace comparison checks
# every value as well.

    .section .text.init
    .globl _start
_start:
    li   s10, 0x40000000     # uncached RAM
    li   s11, 0x20000000     # COUNT; SNAP at +4

    # 1. COUNT reads behind mispredicted branches
    li   s1, 200             # iterations
    li   s2, 0               # COUNT reads made
    li   s3, 12345           # random state
    li   s4, 1103515245
    li   s5, 3
loop:
    mul  s3, s3, s4
    addi s3, s3, 1013
    srli t0, s3, 16
    div  t0, t0, s5          # slow: the branch waits for it
    andi t0, t0, 1
    bnez t0, skip
    lw   t1, 0(s11)          # COUNT: a wrong-path read whenever bnez is taken
    addi s2, s2, 1
skip:
    addi s1, s1, -1
    bnez s1, loop

    lw   t1, 0(s11)          # one more read: returns the reads before it
    li   x10, 1
    bne  t1, s2, fail

    # 2. Uncached RAM write, FENCE, SNAP
    li   s1, 32
    li   s2, 0x5a5a0001
loop2:
    div  t0, s2, s5          # something slow in flight
    sw   s2, 0(s10)
    fence
    sw   zero, 4(s11)        # SNAP
    lw   t1, 4(s11)
    li   x10, 2
    bne  t1, s2, fail
    addi s2, s2, 7
    addi s1, s1, -1
    bnez s1, loop2

    li   x10, 0              # exit code 0 = pass
fail:
    la   x11, __tohost
    sw   x10, 0(x11)
1:  j    1b
