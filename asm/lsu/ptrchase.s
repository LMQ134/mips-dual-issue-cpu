# ptrchase.s — 依赖链指针追逐(load-to-use 关键路径)
# Ext 0x80400000 起 256 个结点, node[i] 存 node[i+1] 的地址(最后一个指回 node[0])
# 每轮 4 条指令 lw/addiu/bne/nop, 但 lw 的地址依赖上一条 lw 的结果,
# 因此每轮成本 ≈ 一次 load 往返延迟 + 分支, 用于量化 Ext 缓存能否缩短 load 延迟。
    .set noreorder
    .set noat
    .set nomacro
    .text
    .globl __start
__start:
    lui   $t0, 0x8040
    lui   $t2, 0x0000
    ori   $t2, $t2, 2048           # 8 圈 x 256 结点
loop:
    lw    $t0, 0($t0)
    addiu $t2, $t2, -1
    bne   $t2, $zero, loop
    nop
    jr    $ra
    nop
