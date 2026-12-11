# -*- coding: utf-8 -*-
"""gen_random.py — 生成随机 MIPS 测试程序(本核 ISA 子集)

设计:
  - 直线代码(无分支),末尾 jr $ra;nop,便于黄金模型与 RTL 终态比对;
  - 保留 $gp(28) 作为 ExtRAM 基址 0x80400000,不用作目的寄存器;
  - 保留 $ra(31) 用于返回;
  - 覆盖 ALU/立即数/移位/乘除 HI-LO/字节半字字访存/同址读写。
"""
import random
import argparse

ALLOWED = [r for r in range(1, 31) if r not in (28, 31)]  # 1..27,29,30
GPR = ['$%d' % r for r in range(32)]
ALU3 = ['addu', 'subu', 'and', 'or', 'xor', 'nor', 'slt', 'sltu', 'add', 'sub']
SHIFT = ['sll', 'srl', 'sra']
SHIFTV = ['sllv', 'srlv', 'srav']
IMM = ['addiu', 'andi', 'ori', 'xori', 'slti', 'sltiu']
LOADS = [('lw', 4), ('lb', 1), ('lbu', 1), ('lh', 2), ('lhu', 2)]
STORES = [('sw', 4), ('sb', 1), ('sh', 2)]


EXCL = set()   # 生成带计数器的循环体时, 暂时排除循环计数器寄存器

def rd(r):
    # 必须用传入的 Random 实例: 用全局 random 会让"同一个种子"每次生成不同程序
    while True:
        g = r.choice(ALLOWED)
        if g not in EXCL:
            return g


def emit_op(r):
    k = r.random()
    if k < 0.42:
        return '    %s %s, %s, %s' % (r.choice(ALU3), GPR[rd(r)], GPR[rd(r)], GPR[rd(r)])
    if k < 0.54:
        sh = r.randrange(0, 32)
        return '    %s %s, %s, %d' % (r.choice(SHIFT), GPR[rd(r)], GPR[rd(r)], sh)
    if k < 0.62:
        return '    %s %s, %s, %s' % (r.choice(SHIFTV), GPR[rd(r)], GPR[rd(r)], GPR[rd(r)])
    if k < 0.74:
        return '    %s %s, %s, %d' % (r.choice(IMM), GPR[rd(r)], GPR[rd(r)], r.randrange(0, 0x8000))
    if k < 0.80:
        return '    lui %s, %d' % (GPR[rd(r)], r.randrange(0, 0x10000))
    if k < 0.85:
        return '    mul %s, %s, %s' % (GPR[rd(r)], GPR[rd(r)], GPR[rd(r)])
    if k < 0.91:
        # 除法: 除数先写成小的正数; 用 .word 绕过汇编器的 div 宏
        # (宏会插入 break/$at, 本核不支持)
        rt = rd(r)
        rs = rd(r)
        kk = r.randrange(1, 32)
        funct = 0x1A if r.random() < 0.5 else 0x1B   # div / divu
        enc = (rs << 21) | (rt << 16) | funct
        return ('    addiu %s, $0, %d\n'
                '    .word 0x%08x          # div/divu $%d, $%d\n'
                '    %s %s' % (GPR[rt], kk, enc, rs, rt,
                              r.choice(['mflo', 'mfhi']), GPR[rd(r)]))
    # 访存: 以 $gp 为基址, 偏移按宽度对齐
    base = 28
    if k < 0.96:
        op, sz = r.choice(LOADS)
        off = r.randrange(0, 4096 // sz) * sz
        return '    %s %s, %d(%s)' % (op, GPR[rd(r)], off, GPR[base])
    else:
        op, sz = r.choice(STORES)
        off = r.randrange(0, 4096 // sz) * sz
        return '    %s %s, %d(%s)' % (op, GPR[rd(r)], off, GPR[base])


def gen_branch(r, uid):
    """随机分支块: 前向条件分支 或 小计数循环(保证可终止)"""
    global EXCL
    nl = chr(10)
    if r.random() < 0.5:
        # 前向条件分支: 跳过 1~3 条
        a = r.choice([0, rd(r)])
        b = r.choice([0, rd(r)])
        cnt = r.randrange(1, 4)
        lbl = 'Lskip%d' % uid
        body = nl.join(emit_op(r) for _ in range(cnt))
        return nl.join(['    %s %s, %s, %s' % (r.choice(['beq', 'bne']), GPR[a], GPR[b], lbl),
                        '    nop', body, lbl + ':'])
    else:
        # 小计数循环: 后向分支(正是 BTB/取指重定向的典型场景)
        cnt = r.randrange(1, 7)
        lbl = 'Lloop%d' % uid
        old = EXCL
        EXCL = set([30])
        body = nl.join(emit_op(r) for _ in range(r.randrange(1, 3)))
        EXCL = old
        return nl.join(['    addiu $30, $0, %d' % cnt,
                        lbl + ':',
                        body,
                        '    addiu $30, $30, -1',
                        '    bne $30, $0, %s' % lbl,
                        '    nop'])


def gen(seed, n, branches=False):
    r = random.Random(seed)
    lines = [
        '    .set noreorder',
        '    .set noat',
        '    .set nomacro',
        '    .text',
        '    .globl __start',
        '__start:',
        '    lui $gp, 0x8040          # ExtRAM base',
    ]
    # 2~4 个寄存器初值, 让算术/除法有非零操作数
    for _ in range(r.randrange(2, 5)):
        g = rd(r)
        lines.append('    lui %s, %d' % (GPR[g], r.randrange(0, 0x10000)))
        lines.append('    ori %s, %s, %d' % (GPR[g], GPR[g], r.randrange(0, 0x10000)))
    br_p = 0.12 if branches else 0.0
    uid = 0
    for _ in range(n):
        if branches and r.random() < br_p:
            uid += 1
            lines.append(gen_branch(r, uid))
        else:
            lines.append(emit_op(r))
    lines += ['    jr $ra', '    nop', '']
    return '\n'.join(lines)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--n', type=int, default=120)
    ap.add_argument('--out', required=True)
    ap.add_argument('--branches', action='store_true', help='插入随机分支/小循环')
    a = ap.parse_args()
    with open(a.out, 'w', encoding='utf-8') as f:
        f.write(gen(a.seed, a.n, a.branches))


if __name__ == '__main__':
    main()
