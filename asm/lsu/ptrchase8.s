# ptrchase8.s — 指针追逐展开 8 次: 把分支/循环开销摊薄, 直接暴露 load 往返延迟
# Ext 0x80400000 起 256 结点环; 每轮 8 条依赖 lw
    .set noreorder
    .set noat
    .set nomacro
    .text
    .globl __start
__start:
    lui   $t0, 0x8040
    lui   $t2, 0x0000
    ori   $t2, $t2, 256             # 256 x 8 = 2048 次 load
loop:
    lw    $t0, 0($t0)
    lw    $t0, 0($t0)
    lw    $t0, 0($t0)
    lw    $t0, 0($t0)
    lw    $t0, 0($t0)
    lw    $t0, 0($t0)
    lw    $t0, 0($t0)
    lw    $t0, 0($t0)
    addiu $t2, $t2, -1
    bne   $t2, $zero, loop
    nop
    jr    $ra
    nop
