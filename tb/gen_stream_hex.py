# ============================================================
# 生成 BaseRAM hex (供 stream_direct_tb.v 全量仿真用)
# 布局:
#   字 0      : boot stub (lui k0,0x8000; addiu k0,k0,0x1000; jr k0)
#               → 跳 0x80001000 (STREAM 用户程序开头)
#   字 0x400  : STREAM 用户程序 (虚 0x80001000, 12 条指令)
#   字 0x40000: 源数据 (虚 0x80100000, tb 内预填, 此脚本留空)
#
# 用法: python gen_stream_hex.py [输出路径]
# 默认输出: build/sim/base.hex
#
# 说明: stream_direct_tb.v 用 $readmemh 加载此 hex, 并在 tb 内
# 预填源数据 (物理 0x00100000 = 字 0x40000), CPU 复位后:
#   boot stub → jr k0 → 0x80001000 → 执行 STREAM 循环
#   (lw BaseRAM 源 → sw ExtRAM 目标), 验证 DMA 不误触发 + 拷贝正确
# ============================================================
import sys

def gen(output):
    # boot stub (6 条): lui k0,0x8000; addiu k0,k0,0x1000; jalr k0; nop; b spin; nop
    #   jalr k0  → ra=PC+8=0x80000010(自旋), 跳 0x80001000 (STREAM 用户程序)
    #   STREAM 结尾 jr $ra → 0x80000010 自旋 (tb 检测完成, 不重启)
    boot = [0x3c1a8000, 0x275a1000, 0x0340f809, 0x00000000,
            0x1000ffff, 0x00000000]

    # STREAM 用户程序 @ 虚 0x80001000 (字 0x400):
    #   lui a0,0x8010        → 源 = 虚 0x80100000 (物理 0x00100000)
    #   lui a1,0x8040        → 目标 = 虚 0x80400000 (物理 0x00400000)
    #   lui a2,0x8010; addiu a2,a2,0x10 → end = 0x80100010 (拷贝 4 字, 仿真用)
    #   beq a0,a2,exit / addiu a1,4 / lw / sw / b / addiu a0,4 / jr ra
    # 注意: 真机 STREAM 是 lui a2,0x0030; addu a2,a0,a2 (3MB), 此脚本用小量供仿真
    prog = [
        0x3c048010, 0x3c058040, 0x3c068010, 0x24c60010,  # lui a0,a1,a2; addiu a2,+0x10
        0x10860005, 0x24a50004, 0x8c820000, 0xaca2fffc,  # beq; addiu a1; lw; sw
        0x1000fffb, 0x24840004, 0x03e00008, 0x00000000,  # b; addiu a0; jr; nop
    ]

    with open(output, 'w') as f:
        for w in boot:
            f.write("%08x\n" % w)
        for i in range(6, 0x400):
            f.write("00000000\n")
        for w in prog:
            f.write("%08x\n" % w)
        # 填充到 0x40000 (源数据区, tb 内预填, 此处全 0)
        for i in range(0x400 + len(prog), 0x40000):
            f.write("00000000\n")
    print("base.hex written: %s" % output)
    print("  boot@字0, STREAM程序@字0x400 (虚0x80001000), 源数据@字0x40000 (tb预填)")

if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else r"build/sim/base.hex"
    gen(out)
