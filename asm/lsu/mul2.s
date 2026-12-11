# mul2.s — 背靠背两条独立 mul(检查 MDU 结果寄存器是否被覆盖)
    .set noreorder
    .set noat
    .set nomacro
    .text
    .globl __start
__start:
    lui   $s0, 0x8040
    lw    $t1, 0($s0)
    lw    $t2, 4($s0)
    addiu $t3, $zero, 3
    addiu $t4, $zero, 5
    mul   $t5, $t1, $t2
    mul   $t6, $t3, $t4
    lui   $s2, 0x8060
    sw    $t5, 0($s2)
    sw    $t6, 4($s2)
    jr    $ra
    nop
