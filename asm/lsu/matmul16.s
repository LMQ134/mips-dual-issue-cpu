# matmul16.s — 16x16 矩阵乘 C = A * B(带 B 列复用, 用于验证 Ext 缓存)
# A 0x80400000, B 0x80500000, C 0x80600000, 行主序 16x16 字
    .set noreorder
    .set noat
    .set nomacro
    .text
    .globl __start
__start:
    lui   $s0, 0x8040
    lui   $s1, 0x8050
    lui   $s2, 0x8060
    addiu $s3, $zero, 16
    addu  $t0, $zero, $zero        # i
loop_i:
    beq   $t0, $s3, done
    nop
    addu  $t1, $zero, $zero        # j
loop_j:
    beq   $t1, $s3, end_j
    nop
    addu  $t2, $zero, $zero        # k
    addu  $t3, $zero, $zero        # sum
    sll   $t4, $t0, 6              # i*64
    addu  $t4, $s0, $t4            # &A[i][0]
    sll   $t5, $t1, 2              # j*4
    addu  $t5, $s1, $t5            # &B[0][j]
loop_k:
    beq   $t2, $s3, end_k
    nop
    lw    $t6, 0($t4)              # A[i][k]
    lw    $t7, 0($t5)              # B[k][j]
    mul   $t8, $t6, $t7
    addu  $t3, $t3, $t8
    addiu $t4, $t4, 4
    addiu $t5, $t5, 64             # B 行步长 16*4
    addiu $t2, $t2, 1
    b     loop_k
    nop
end_k:
    sll   $t9, $t0, 6
    addu  $t9, $s2, $t9            # &C[i][0]
    sll   $t8, $t1, 2
    addu  $t9, $t9, $t8            # &C[i][j]
    sw    $t3, 0($t9)
    addiu $t1, $t1, 1
    b     loop_j
    nop
end_j:
    addiu $t0, $t0, 1
    b     loop_i
    nop
done:
    jr    $ra
    nop
