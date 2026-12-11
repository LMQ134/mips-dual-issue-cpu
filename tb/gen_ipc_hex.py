# ============================================================
# 生成 IPC 微基准 hex (纯汇编, 只用 CPU 支持的指令)
# 目的: 量化当前五级流水 CPU 的真实 IPC
#   A. 纯寄存器循环 (无访存): 测 IPC 上限 (理想~1.0)
#   B. 带访存循环 (lw/sw, 模拟 MATRIX/STREAM): 测实际 IPC (访存停顿影响)
#   C. 带分支循环: 测分支停顿影响
# 加载: 与 gen_stream_hex.py 相同链路 (boot stub → 用户程序 → 数据区)
# ============================================================
import sys

# CPU 支持的指令 (手写机器码, opcode 为 6 位, 对照 maindec.v/aludec.v):
#   lui   0x0F rt imm          (maindec: 6'b001111)
#   addiu 0x09 rt rs imm       (maindec: 6'b001001)
#   addu  funct 0x21           (aludec:  6'b100001)
#   subu  funct 0x23           (aludec:  6'b100011)
#   slt   funct 0x2A           (aludec:  6'b101010)
#   beq   0x04 rs rt off       (maindec: 6'b000100)
#   bne   0x05 rs rt off       (maindec: 6'b000101)
#   jr    funct 0x08           (controller: 6'b001000)
#   mul   SPECIAL2 0x1C funct 0x02   (maindec: 6'b011100, aludec funct 6'b000010)
#   lw    0x23 rt off(rs)      (maindec: 6'b100011)
#   sw    0x2B rt off(rs)      (maindec: 6'b101011)
#   sltiu 0x0B rt rs imm       (maindec: 6'b001011)

def encode_r(op, rs, rt, rd, shamt, funct):
    return (op << 26) | (rs << 21) | (rt << 16) | (rd << 11) | (shamt << 6) | funct

def lui(rt, imm):  return (0x0F << 26) | (rt << 16) | (imm & 0xFFFF)
def addiu(rt, rs, imm): return (0x09 << 26) | (rs << 21) | (rt << 16) | (imm & 0xFFFF)
def addu(rd, rs, rt): return encode_r(0, rs, rt, rd, 0, 0x21)
def subu(rd, rs, rt): return encode_r(0, rs, rt, rd, 0, 0x23)
def slt(rd, rs, rt):  return encode_r(0, rs, rt, rd, 0, 0x2A)
def sltiu(rt, rs, imm): return (0x0B << 26) | (rs << 21) | (rt << 16) | (imm & 0xFFFF)
def beq(rs, rt, off): return (0x04 << 26) | (rs << 21) | (rt << 16) | (off & 0xFFFF)
def bne(rs, rt, off): return (0x05 << 26) | (rs << 21) | (rt << 16) | (off & 0xFFFF)
def jr(rs):  return encode_r(0, rs, 0, 0, 0, 0x08)
def mul(rd, rs, rt): return (0x1C << 26) | (rs << 21) | (rt << 16) | (rd << 11) | (0 << 6) | 0x02
def lw(rt, off, rs): return (0x23 << 26) | (rs << 21) | (rt << 16) | (off & 0xFFFF)
def sw(rt, off, rs): return (0x2B << 26) | (rs << 21) | (rt << 16) | (off & 0xFFFF)
def nop(): return 0

# 程序放 @ 虚 0x80001000 (字 0x400), 栈放 0x80700000 (字 0x3C0000)
BASE = 0x80001000

def build_bench_a(iterations):
    """纯寄存器循环: 10条算术指令 + bne, 无访存, 测 IPC 上限"""
    prog = []
    # 初始化
    prog.append(lui(8, 0))       # t0 = 0 (计数器)
    prog.append(lui(9, iterations >> 16))  # t1 = iterations
    prog.append(addiu(9, 9, iterations & 0xFFFF))
    prog.append(addiu(10, 0, 1)) # t2 = 1
    # loop:
    loop_off = len(prog)
    prog.append(addu(11, 11, 10))   # t3 += t2
    prog.append(addu(12, 12, 11))   # t4 += t3
    prog.append(addu(13, 13, 12))   # t5 += t4
    prog.append(addu(14, 14, 13))   # t6 += t5
    prog.append(addu(15, 15, 14))   # t7 += t6
    prog.append(subu(16, 16, 10))   # t8 -= t2
    prog.append(addiu(8, 8, 1))     # t0++
    # bne t0,t1,loop (延迟槽 nop)
    off = loop_off - (len(prog) + 1)
    prog.append(bne(8, 9, off))
    prog.append(nop())
    # done: jr ra
    prog.append(jr(31))
    prog.append(nop())
    return prog

def build_bench_b(iterations):
    """带访存循环: lw/sw + 算术, 模拟 MATRIX 内层 (2lw+mul), 测实际 IPC"""
    prog = []
    # 数据区地址: 虚 0x80400000 (ExtRAM), 物理 0x00400000
    prog.append(lui(8, 0))       # t0 = 0 (计数器)
    prog.append(lui(9, iterations >> 16))
    prog.append(addiu(9, 9, iterations & 0xFFFF))
    prog.append(lui(16, 0x8040)) # t8 = 数据基址 0x80400000
    prog.append(addiu(10, 0, 1)) # t2 = 1
    # loop:
    loop_off = len(prog)
    prog.append(lw(11, 0, 16))   # t3 = mem[t8]     (读 A)
    prog.append(lw(12, 4, 16))   # t4 = mem[t8+4]   (读 B)
    prog.append(mul(13, 11, 12)) # t5 = t3*t4
    prog.append(addu(13, 13, 10))# t5 += t2
    prog.append(sw(13, 8, 16))   # mem[t8+8] = t5   (写 C)
    prog.append(addiu(16, 16, 12)) # t8 += 12 (下一组)
    prog.append(addiu(8, 8, 1))  # t0++
    off = loop_off - (len(prog) + 1)
    prog.append(bne(8, 9, off))
    prog.append(nop())
    prog.append(jr(31))
    prog.append(nop())
    return prog

def build_bench_c(iterations):
    """纯分支循环: bne 密集, 测分支停顿"""
    prog = []
    prog.append(lui(8, 0))
    prog.append(lui(9, iterations >> 16))
    prog.append(addiu(9, 9, iterations & 0xFFFF))
    prog.append(addiu(10, 0, 1))
    # loop:
    loop_off = len(prog)
    prog.append(addu(11, 11, 10))
    prog.append(addiu(8, 8, 1))
    off = loop_off - (len(prog) + 1)
    prog.append(bne(8, 9, off))
    prog.append(nop())
    prog.append(jr(31))
    prog.append(nop())
    return prog

def build_bench_d(iterations):
    """访存去耦基准: lw 后跟不依赖它的 addiu×2, 测 sram_stall 浪费的拍数
    模拟 MATRIX 的 lw1→(无关指令)→lw2: 第一条 lw 等内存时, 后面的
    addiu 本可继续发射, 但当前全流水冻结浪费掉了。"""
    prog = []
    prog.append(lui(8, 0))       # t0 = 0 (计数器)
    prog.append(lui(9, iterations >> 16))
    prog.append(addiu(9, 9, iterations & 0xFFFF))
    prog.append(lui(16, 0x8040)) # t8 = 数据基址
    prog.append(addiu(10, 0, 1)) # t2 = 1
    # loop:
    loop_off = len(prog)
    prog.append(lw(11, 0, 16))   # t3 = mem[t8]     (读, 触发 sram_stall)
    prog.append(addiu(12, 12, 1)) # t4++   ← 不依赖 t3, 本可继续发射
    prog.append(addiu(13, 13, 1)) # t5++   ← 不依赖 t3, 本可继续发射
    prog.append(addu(14, 11, 12)) # t6 = t3+t4  ← 依赖 t3 (load-use)
    prog.append(addiu(16, 16, 4)) # t8 += 4
    prog.append(addiu(8, 8, 1))   # t0++
    off = loop_off - (len(prog) + 1)
    prog.append(bne(8, 9, off))
    prog.append(nop())
    prog.append(jr(31))
    prog.append(nop())
    return prog

# ============================================================
# 组装成 hex (boot stub + prog + 数据)
# ============================================================
def gen(output, bench, iterations):
    boot = [0x3c1a8000, 0x275a1000, 0x0340f809, 0x00000000,
            0x1000ffff, 0x00000000]  # jalr k0 → 0x80001000, ra=自旋
    prog = build_bench_a(iterations) if bench == 'a' else \
           build_bench_b(iterations) if bench == 'b' else \
           build_bench_c(iterations) if bench == 'c' else \
           build_bench_d(iterations)
    with open(output, 'w') as f:
        for w in boot:
            f.write("%08x\n" % w)
        for i in range(len(boot), 0x400):   # boot 占 len(boot) 条, 从此填充到程序区
            f.write("00000000\n")
        for w in prog:
            f.write("%08x\n" % w)
        # 填充到 0x3C0000 (栈区前), 数据放 ExtRAM 由 tb 预填
        for i in range(0x400 + len(prog), 0x3C0000):
            f.write("00000000\n")
    print("hex written: %s (bench=%s, iterations=%d, prog=%d instrs)" % (output, bench, iterations, len(prog)))

if __name__ == "__main__":
    # 用法: python gen_ipc_hex.py <a|b|c> <iterations> [output]
    bench = sys.argv[1] if len(sys.argv) > 1 else 'a'
    iters = int(sys.argv[2]) if len(sys.argv) > 2 else 10000
    out = sys.argv[3] if len(sys.argv) > 3 else r"build/sim/ipc_%s.hex" % bench
    gen(out, bench, iters)
