# matrix.s — MATRIX 微基准: C[i] = A[i] * B[i] (逐元素)
# A 0x80400000 (ExtRAM), B 0x80500000 (ExtRAM), C 0x80600000 (ExtRAM), 256 字
# 每轮 2 load + 1 store + mul, 用来测 cycles/MAC 与访存吞吐
    .set noreorder
    .set noat
    .text
    .globl __start
__start:
    lui   $t0, 0x8040          # A
    lui   $t1, 0x8050          # B
    lui   $t2, 0x8060          # C
    li    $t3, 256             # count
loop:
    lw    $t4, 0($t0)
    lw    $t5, 0($t1)
    mul   $t6, $t4, $t5
    sw    $t6, 0($t2)
    addiu $t0, $t0, 4
    addiu $t1, $t1, 4
    addiu $t2, $t2, 4
    addiu $t3, $t3, -1
    bne   $t3, $zero, loop
    nop
    jr    $ra
    nop
