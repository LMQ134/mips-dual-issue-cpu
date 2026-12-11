# matrix4.s — MATRIX 微基准(4 路展开, 对齐一等奖的循环结构)
# 每轮: 8 条 load 连发 + 4 mul + 4 store, 共 4 个 MAC
# 访问数 = 3/MAC, 理论总线时间 = 12 次 x 3 拍 = 36 拍/轮 = 9 拍/MAC
    .set noreorder
    .set noat
    .text
    .globl __start
__start:
    lui   $t0, 0x8040          # A
    lui   $t1, 0x8050          # B
    lui   $t2, 0x8060          # C
    li    $t3, 64              # 64 轮 x 4 MAC = 256 MAC
loop:
    lw    $t4, 0($t0)
    lw    $t5, 4($t0)
    lw    $t6, 8($t0)
    lw    $t7, 12($t0)
    lw    $s0, 0($t1)
    lw    $s1, 4($t1)
    lw    $s2, 8($t1)
    lw    $s3, 12($t1)
    mul   $a0, $t4, $s0
    mul   $a1, $t5, $s1
    mul   $a2, $t6, $s2
    mul   $a3, $t7, $s3
    sw    $a0, 0($t2)
    sw    $a1, 4($t2)
    sw    $a2, 8($t2)
    sw    $a3, 12($t2)
    addiu $t0, $t0, 16
    addiu $t1, $t1, 16
    addiu $t2, $t2, 16
    addiu $t3, $t3, -1
    bne   $t3, $zero, loop
    nop
    jr    $ra
    nop
