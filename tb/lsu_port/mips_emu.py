# -*- coding: utf-8 -*-
"""mips_emu.py — 本核 ISA 子集的指令步进黄金模型

用途:
  - 给随机/定向程序生成"架构终态"(寄存器 + ExtRAM)期望值;
  - 后续可扩展成 commit-trace difftest 的参考模型。

约定:
  - 虚拟地址按本 SoC 的物理映射建模: addr & 0x1FFFFFFF,
    BaseRAM 0x00000000..0x003FFFFF, ExtRAM 0x00400000..0x007FFFFF;
  - 程序从 0x80100000 开始, 初始 k0=0x80100000, ra=0x80000010
    (与 boot stub 的 jalr k0 结果一致);
  - 执行到 PC == 0x80000010(自旋)停止, 此时即为架构终态。

支持的指令与本核 maindec/aludec/mdu 一致:
  add/addu/sub/subu/and/or/xor/nor/slt/sltu
  sll/srl/sra/sllv/srlv/srav
  addi/addiu/andi/ori/xori/slti/sltiu/lui
  lw/lb/lbu/lh/lhu/sw/sb/sh
  beq/bne/blez/bgtz/bltz/bgez/j/jal/jr/jalr
  mul(SPECIAL2) / div / divu / mfhi / mflo
"""
import struct

MASK = 0xFFFFFFFF
MEM_SIZE = 0x00800000  # 8 MiB physical
BASE_PROG_ADDR = 0x80100000
SPIN_PC = 0x80000010
RA_INIT = 0x80000010


def sext(v, bits):
    m = 1 << (bits - 1)
    return (v ^ m) - m


def s32(v):
    v &= MASK
    return v - 0x100000000 if v & 0x80000000 else v


class MipsEmu:
    def __init__(self, binary=None):
        self.mem = bytearray(MEM_SIZE)
        self.gr = [0] * 32
        self.hi = 0
        self.lo = 0
        self.pc = BASE_PROG_ADDR
        self.next_pc = BASE_PROG_ADDR + 4
        self.delay_tgt = None
        self.gr[26] = BASE_PROG_ADDR      # k0 = program entry
        self.gr[31] = RA_INIT             # ra = spin PC
        if binary:
            self.load_binary(binary, BASE_PROG_ADDR)

    def load_binary(self, data, vaddr):
        p = vaddr & 0x1FFFFFFF
        self.mem[p:p + len(data)] = data

    # ---------- physical memory ----------
    def _phys(self, addr):
        return addr & 0x1FFFFFFF

    def read8(self, addr):
        p = self._phys(addr)
        return self.mem[p] if p < MEM_SIZE else 0

    def read16(self, addr):
        return self.read8(addr) | (self.read8(addr + 1) << 8)

    def read32(self, addr):
        return (self.read8(addr) | (self.read8(addr + 1) << 8) |
                (self.read8(addr + 2) << 16) | (self.read8(addr + 3) << 24))

    def write8(self, addr, val):
        p = self._phys(addr)
        if p < MEM_SIZE:
            self.mem[p] = val & 0xFF

    def write16(self, addr, val):
        self.write8(addr, val)
        self.write8(addr + 1, val >> 8)

    def write32(self, addr, val):
        for i in range(4):
            self.write8(addr + i, val >> (8 * i))

    # ---------- helpers ----------
    def _set(self, rd, val):
        if rd:
            self.gr[rd] = val & MASK

    def _div(self, a, b, signed):
        a &= MASK
        b &= MASK
        if b == 0:
            self.lo = MASK
            self.hi = a
            return
        if signed:
            sa, sb = s32(a), s32(b)
            q = abs(sa) // abs(sb)
            r = abs(sa) % abs(sb)
            if (sa < 0) ^ (sb < 0):
                q = -q
            if sa < 0:
                r = -r
            self.lo = q & MASK
            self.hi = r & MASK
        else:
            self.lo = a // b
            self.hi = a % b

    # ---------- one instruction ----------
    def step(self):
        pc = self.pc
        insn = self.read32(pc)
        op = (insn >> 26) & 0x3F
        rs = (insn >> 21) & 0x1F
        rt = (insn >> 16) & 0x1F
        rd = (insn >> 11) & 0x1F
        sh = (insn >> 6) & 0x1F
        fn = insn & 0x3F
        imm = sext(insn & 0xFFFF, 16)
        uimm = insn & 0xFFFF
        vrs = self.gr[rs]
        vrt = self.gr[rt]
        # 延迟槽模型: next_pc 是下一条要执行的指令(通常是 pc+4 的延迟槽),
        # 普通指令执行完后, 再下一条是 pc+8; 分支/跳转则把 target 作为再下一条。
        #
        # 【BUGFIX】原来的实现只把"再下一条"设成 target, 但延迟槽自己又把它
        #   覆盖成 (pc_ds+8) —— 于是跳转后第一条指令执行完会跑到错误路径。
        #   现在用 delay_tgt 记住"延迟槽执行完之后该去的地方"。
        taken = 0
        if self.delay_tgt is not None:
            new_next = (self.delay_tgt + 4) & MASK
            self.delay_tgt = None
        else:
            new_next = (pc + 8) & MASK

        if op == 0x00:  # SPECIAL
            if fn == 0x20:
                self._set(rd, vrs + vrt)
            elif fn == 0x21:
                self._set(rd, vrs + vrt)
            elif fn == 0x22:
                self._set(rd, vrs - vrt)
            elif fn == 0x23:
                self._set(rd, vrs - vrt)
            elif fn == 0x24:
                self._set(rd, vrs & vrt)
            elif fn == 0x25:
                self._set(rd, vrs | vrt)
            elif fn == 0x26:
                self._set(rd, vrs ^ vrt)
            elif fn == 0x27:
                self._set(rd, ~(vrs | vrt))
            elif fn == 0x2A:
                self._set(rd, 1 if s32(vrs) < s32(vrt) else 0)
            elif fn == 0x2B:
                self._set(rd, 1 if vrs < vrt else 0)
            elif fn == 0x00:
                self._set(rd, vrt << sh)
            elif fn == 0x02:
                self._set(rd, vrt >> sh)
            elif fn == 0x03:
                self._set(rd, (s32(vrt) >> sh) & MASK)
            elif fn == 0x04:
                self._set(rd, vrt << (vrs & 0x1F))
            elif fn == 0x06:
                self._set(rd, vrt >> (vrs & 0x1F))
            elif fn == 0x07:
                self._set(rd, (s32(vrt) >> (vrs & 0x1F)) & MASK)
            elif fn == 0x08:  # jr
                new_next = vrs; taken = 1
            elif fn == 0x09:  # jalr
                self._set(rd, pc + 8)
                new_next = vrs; taken = 1
            elif fn == 0x10:  # mfhi
                self._set(rd, self.hi)
            elif fn == 0x12:  # mflo
                self._set(rd, self.lo)
            elif fn == 0x18:  # mult (本核当作 mul 写 rd)
                self._set(rd, vrs * vrt)
            elif fn == 0x1A:
                self._div(vrs, vrt, True)
            elif fn == 0x1B:
                self._div(vrs, vrt, False)
        elif op == 0x1C:  # SPECIAL2
            if fn == 0x02:  # mul
                self._set(rd, vrs * vrt)
        elif op == 0x08:
            self._set(rt, vrs + imm)
        elif op == 0x09:
            self._set(rt, vrs + imm)
        elif op == 0x0C:
            self._set(rt, vrs & uimm)
        elif op == 0x0D:
            self._set(rt, vrs | uimm)
        elif op == 0x0E:
            self._set(rt, vrs ^ uimm)
        elif op == 0x0A:
            self._set(rt, 1 if s32(vrs) < imm else 0)
        elif op == 0x0B:
            self._set(rt, 1 if vrs < (imm & MASK) else 0)
        elif op == 0x0F:
            self._set(rt, (uimm << 16) & MASK)
        elif op == 0x23:  # lw
            self._set(rt, self.read32(vrs + imm))
        elif op == 0x20:  # lb
            self._set(rt, sext(self.read8(vrs + imm), 8))
        elif op == 0x24:  # lbu
            self._set(rt, self.read8(vrs + imm))
        elif op == 0x21:  # lh
            self._set(rt, sext(self.read16(vrs + imm), 16))
        elif op == 0x25:  # lhu
            self._set(rt, self.read16(vrs + imm))
        elif op == 0x2B:
            self.write32(vrs + imm, vrt)
        elif op == 0x28:
            self.write8(vrs + imm, vrt)
        elif op == 0x29:
            self.write16(vrs + imm, vrt)
        elif op == 0x04:  # beq
            if vrs == vrt:
                new_next = (pc + 4 + (imm << 2)) & MASK; taken = 1
        elif op == 0x05:  # bne
            if vrs != vrt:
                new_next = (pc + 4 + (imm << 2)) & MASK; taken = 1
        elif op == 0x06:  # blez
            if s32(vrs) <= 0:
                new_next = (pc + 4 + (imm << 2)) & MASK; taken = 1
        elif op == 0x07:  # bgtz
            if s32(vrs) > 0:
                new_next = (pc + 4 + (imm << 2)) & MASK; taken = 1
        elif op == 0x01:  # regimm
            if rt == 0:  # bltz
                if s32(vrs) < 0:
                    new_next = (pc + 4 + (imm << 2)) & MASK; taken = 1
            elif rt == 1:  # bgez
                if s32(vrs) >= 0:
                    new_next = (pc + 4 + (imm << 2)) & MASK; taken = 1
        elif op == 0x02:  # j
            new_next = ((pc + 4) & 0xF0000000) | ((insn & 0x3FFFFFF) << 2); taken = 1
        elif op == 0x03:  # jal
            self._set(31, pc + 8)
            new_next = ((pc + 4) & 0xF0000000) | ((insn & 0x3FFFFFF) << 2); taken = 1

        self.gr[0] = 0
        if taken:
            self.delay_tgt = new_next      # 延迟槽之后跳到这里
        self.pc = self.next_pc
        self.next_pc = new_next

    def run(self, max_steps=200000):
        steps = 0
        while self.pc != SPIN_PC and steps < max_steps:
            self.step()
            steps += 1
        return steps

    # ---------- final state ----------
    def dump_regs(self):
        return {i: self.gr[i] & MASK for i in range(32)}

    def dump_ext(self, words=1024):
        """ExtRAM 物理基址 0x00400000 起的 words 个字"""
        base = 0x00400000
        return [self.read32(base + 4 * i) for i in range(words)]


if __name__ == '__main__':
    import sys
    binary = open(sys.argv[1], 'rb').read() if len(sys.argv) > 1 else None
    emu = MipsEmu(binary)
    n = emu.run()
    print('steps=%d pc=%08x' % (n, emu.pc))
    for i in range(1, 32):
        print('REG %02d %08x' % (i, emu.gr[i]))
    for i in range(16):
        print('MEM %04d %08x' % (i, emu.read32(0x00400000 + 4 * i)))
