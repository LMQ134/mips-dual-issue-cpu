# loop.s — 纯 ALU 循环(无访存): 验证分支/延迟槽/重命名在循环里的正确性
    .set noreorder
    .set noat
    .set nomacro
    .text
    .globl __start
__start:
    lui   $t2, 0x0000
    ori   $t2, $t2, 256
loop:
    addiu $t2, $t2, -1
    addiu $t3, $t3, 1
    bne   $t2, $zero, loop
    nop
    jr    $ra
    nop
