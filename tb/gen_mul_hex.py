# ============================================================
# 生成 BaseRAM hex (供 mul_direct_tb.v 仿真用)
# 程序 = mul 测试 (汇编器确认的机器码):
#   lui a0,0x8010; lui a1,0x8040
#   lw t0,0(a0); lw t1,4(a0); lw t2,8(a0)
#   mul t3,t0,t1          # 乘法1 (隔2条用)
#   lw t4,12(a0)
#   sw t3,0(a1)           # ext[0]
#   mul t5,t1,t2          # 乘法2 (紧邻用, mulstall)
#   addiu t5,t5,0
#   sw t5,4(a1)           # ext[1]
#   mul t6,t2,t2          # 乘法3 (隔1条)
#   sw t6,8(a1)           # ext[2]
#   jr ra; nop
# ============================================================
import sys

def gen(output):
    boot = [0x3c1a8000, 0x275a1000, 0x0340f809, 0x00000000,
            0x1000ffff, 0x00000000]

    prog = [
        0x3c048010, 0x3c058040,           # lui a0,a1
        0x8c880000, 0x8c890004, 0x8c8a0008,  # lw t0,t1,t2
        0x71095802,                       # mul t3,t0,t1
        0x8c8c000c,                       # lw t4,12(a0)
        0xacab0000,                       # sw t3,0(a1)
        0x712a6802,                       # mul t5,t1,t2
        0x25ad0000,                       # addiu t5,t5,0
        0xacad0004,                       # sw t5,4(a1)
        0x714a7002,                       # mul t6,t2,t2
        0xacae0008,                       # sw t6,8(a1)
        0x03e00008, 0x00000000,           # jr ra; nop
    ]

    with open(output, 'w') as f:
        for w in boot:
            f.write("%08x\n" % w)
        for i in range(6, 0x400):
            f.write("00000000\n")
        for w in prog:
            f.write("%08x\n" % w)
        for i in range(0x400 + len(prog), 0x40000):
            f.write("00000000\n")
    print("mul base.hex written: %s (%d instrs)" % (output, len(prog)))

if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else r"build/sim/mul_base.hex"
    gen(out)
