# smoke.s — 解耦访存正确性冒烟测试
# 覆盖: 连续 load / 紧邻 lw->sw / store->load 同址 / 字节半字 / 多 load 并发
# 输入 A @ 0x80400000, 输出 C @ 0x80600000
    .set noreorder
    .set noat
    .text
    .globl __start
__start:
    lui   $s0, 0x8040          # A
    lui   $s1, 0x8050          # B (未用)
    lui   $s2, 0x8060          # C

    # 1) 两条连续 load, 第三条依赖两者
    lw    $t0, 0($s0)
    lw    $t1, 4($s0)
    addu  $t2, $t0, $t1
    sw    $t2, 0($s2)

    # 2) 紧邻 lw -> sw (store data 必须从响应总线取)
    lw    $t3, 8($s0)
    sw    $t3, 4($s2)

    # 3) store -> 同址 load (顺序必须保持)
    li    $t4, 0x12345678
    sw    $t4, 8($s2)
    lw    $t5, 8($s2)
    sw    $t5, 12($s2)

    # 4) 字节/半字 存取
    lw    $t6, 12($s0)         # A[3] = 0x123480F5
    sb    $t6, 16($s2)         # 存低字节 F5
    lb    $t7, 16($s2)         # 符号扩展 -> FFFFFFF5
    sw    $t7, 20($s2)
    lbu   $t8, 16($s2)         # 零扩展 -> 000000F5
    sw    $t8, 24($s2)
    sh    $t6, 28($s2)         # 存低半字 80F5
    lh    $t7, 28($s2)         # 符号扩展 -> FFFF80F5
    sw    $t7, 32($s2)
    lhu   $t8, 28($s2)         # 零扩展 -> 000080F5
    sw    $t8, 36($s2)

    # 5) 四条 load 同时在途, 再合并
    lw    $a0, 16($s0)
    lw    $a1, 20($s0)
    lw    $a2, 24($s0)
    lw    $a3, 28($s0)
    addu  $v0, $a0, $a1
    addu  $v1, $a2, $a3
    addu  $v0, $v0, $v1
    sw    $v0, 40($s2)

    # 6) 同一地址连续 store (顺序)
    li    $t0, 0xAAAA0001
    sw    $t0, 44($s2)
    li    $t0, 0xBBBB0002
    sw    $t0, 44($s2)
    lw    $t1, 44($s2)
    sw    $t1, 48($s2)

    jr    $ra
    nop
