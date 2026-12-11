# stream.s — STREAM 微基准: BaseRAM -> ExtRAM 逐字拷贝
# 源 0x80200000 (BaseRAM), 目标 0x80600000 (ExtRAM), 256 字
# 用途: 测 cycles/word, 对照优化历程的 9.1 拍/字
    .set noreorder
    .set noat
    .text
    .globl __start
__start:
    lui   $t0, 0x8020          # src = 0x80200000 (BaseRAM)
    lui   $t1, 0x8060          # dst = 0x80600000 (ExtRAM)
    li    $t2, 256             # count
loop:
    lw    $t4, 0($t0)
    sw    $t4, 0($t1)
    addiu $t0, $t0, 4
    addiu $t1, $t1, 4
    addiu $t2, $t2, -1
    bne   $t2, $zero, loop
    nop
    jr    $ra
    nop
