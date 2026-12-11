# -*- coding: utf-8 -*-
"""gen_user_verify.py — 任意汇编程序在自己的 CPU RTL 上跑真实验证

用法(在 D:\\desktop\\MIPS 目录):
    python tb/gen_user_verify.py <user.s路径> [选项]

选项:
    --count N       把程序里的 COUNT 常量 (li $t2, 0x40000) 换成 N 再编译
                    (程序必须用 cheatsheet 1.2.1 模板的 $t2 计数约定!
                     gcc 生成的 user-sample.s 不用 --count, 直接全量跑)
    --ain 1,2,3     A 输入值列表 (写入虚 0x80400000, ext行0)
    --binb 4,9,...  B 输入值列表 (写入虚 0x80500000, ext行0x40000)
    --exp 1,2,3     期望输出列表 (对比虚 0x80600000, ext行0x80000;
                    数量 = 对比字数 NCMP, 不给则只 dump 不判定)
    --outbase NUM   输出区字基址 (默认 0x80000 = 0x80600000)
    --maxcyc NUM    周期上限 (默认 30000000)
    --no-run        只生成 hex 不跑仿真

流程: 模板替换 COUNT → 工具链编译 → base.hex/ext.hex/expected.hex
      → iverilog 编译 tb → vvp 执行, 检查 ext 输出区 vs 期望。
依据: 数据布局与 9 个 asm_algo 测试一致 (ext[0]=A, ext[0x40000]=B,
      ext[0x80000]=C), 程序装载 0x80100000 (base.hex 字 0x40000)。
"""
import sys, os, re, subprocess, argparse
try:
    sys.stdout.reconfigure(encoding='utf-8')
    sys.stderr.reconfigure(encoding='utf-8')
except Exception:
    pass

TOOL = os.environ.get('MIPS_TOOLCHAIN_DIR', '')
TMP  = r'build/sim\uverify'
ROOT = os.path.dirname(os.path.abspath(__file__)) + r'\..'   # MIPS 工程根
BOOT = [0x3f1a8010, 0x275a0000, 0x0340f809, 0x00000000, 0x1000ffff, 0x00000000]
PROG_ROW  = 0x40000    # base.hex 行 = 虚 0x80100000
EXT_A_ROW = 0x0        # 虚 0x80400000
EXT_B_ROW = 0x40000    # 虚 0x80500000
EXT_C_ROW = 0x80000    # 虚 0x80600000
MEM_WORDS = 0x100000   # 1M 字

SOC_SRC = ['src/soc/thinpad_top.v', 'src/soc/mips.v', 'src/soc/datapath.v',
           'src/soc/controller.v', 'src/soc/hazard.v', 'src/soc/regfile.v',
           'src/soc/icache.v', 'src/soc/xilinx_ip/blk_mem_gen_0/blk_mem_gen_0.v',
           'src/soc/mdu.v', 'src/soc/alu.v', 'src/soc/maindec.v', 'src/soc/aludec.v',
           'src/soc/pc.v', 'src/soc/flopenrc.v', 'src/soc/mux2.v', 'src/soc/mux3.v',
           'src/soc/sl2.v', 'src/soc/adder.v', 'src/soc/signext.v',
           'src/soc/sram_controller.v', 'src/soc/clock_gen.v',
           'src/soc/uart_tx.v', 'src/soc/uart_rx.v',
           'src/soc/xilinx_primitives_stubs.v']


def tool(name):
    return os.path.join(TOOL, 'mips-mti-elf-' + name)


def prep_source(s_path, count):
    with open(s_path, encoding='utf-8') as f:
        t = f.read()
    if count is not None:
        new, n = re.subn(r'(li\s+\$t2\s*,\s*)(0x[0-9a-fA-F]+|\d+)',
                         lambda m: m.group(1) + str(count), t)
        if n == 0:
            print('!! --count 未找到 "li $t2, ..." 计数常量, 请确认程序用模板的 $t2 约定')
            sys.exit(1)
        t = new
        print('COUNT -> %d (%d 处替换)' % (count, n))
    return t


def compile_asm(t, outdir):
    s = os.path.join(outdir, 'user.s')
    with open(s, 'w', encoding='utf-8') as f:
        f.write(t)
    subprocess.check_call([tool('gcc'), '-mips32r2', '-mno-abicalls', '-mno-shared',
                           '-EL', '-nostdlib', '-nostdinc', '-x', 'assembler-with-cpp',
                           '-c', '-o', os.path.join(outdir, 'user.o'), s],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.check_call([tool('ld'), '-nostdlib', '-EL', '-static',
                           '-Ttext', '0x80100000', '-o', os.path.join(outdir, 'user.elf'),
                           os.path.join(outdir, 'user.o')],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    binpath = os.path.join(outdir, 'user.bin')
    subprocess.check_call([tool('objcopy'), '-j', '.text', '-O', 'binary',
                           os.path.join(outdir, 'user.elf'), binpath],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return binpath


def write_hexes(binpath, ain, apair, exp, outdir):
    prog = open(binpath, 'rb').read()
    prog_w = [int.from_bytes(prog[i:i+4], 'little') for i in range(0, len(prog), 4)]
    with open(os.path.join(outdir, 'base.hex'), 'w') as f:
        def row(v):
            f.write('%08x\n' % (v & 0xFFFFFFFF))
        for w in BOOT:
            row(w)
        for _ in range(6, PROG_ROW):
            row(0)
        for w in prog_w:
            row(w)
        for _ in range(PROG_ROW + len(prog_w), MEM_WORDS):
            row(0)
    with open(os.path.join(outdir, 'ext.hex'), 'w') as f:
        rows = {}
        for i, v in enumerate(ain or []):
            rows[EXT_A_ROW + i] = v
        for i, v in enumerate(apair or []):
            rows[EXT_B_ROW + i] = v
        for i in range(MEM_WORDS):
            f.write('%08x\n' % (rows.get(i, 0) & 0xFFFFFFFF))
    with open(os.path.join(outdir, 'expected.hex'), 'w') as f:
        for i in range(1024):
            v = (exp[i] & 0xFFFFFFFF) if i < len(exp or []) else 0
            f.write('%08x\n' % v)
    return len(exp or [])


def run_sim(outbase, ncmp, maxcyc):
    vvp = os.path.join(TMP, 'uverify.vvp')
    cmd = ['iverilog', '-g2012', '-o', vvp, '-I', os.path.join(ROOT, 'src', 'soc')]
    pfx = 'user_verify_tb.'
    cmd += ['-P%sOUT_BASE=%d' % (pfx, outbase),
            '-P%sNCMP=%d' % (pfx, ncmp),
            '-P%sMAXCYC=%d' % (pfx, maxcyc)]
    cmd += [os.path.join(os.path.dirname(os.path.abspath(__file__)), 'user_verify_tb.v')]
    cmd += [os.path.join(ROOT, p.replace('/', os.sep)) for p in SOC_SRC]
    subprocess.check_call(cmd)
    subprocess.call(['vvp', vvp])


def main():
    ap = argparse.ArgumentParser(description='汇编程序 CPU RTL 真实验证')
    ap.add_argument('sfile', help='user.s 路径')
    ap.add_argument('--count', type=int, default=None, help='替换 li $t2 的 COUNT')
    ap.add_argument('--ain', default='', help='A 输入 CSV (虚 0x80400000)')
    ap.add_argument('--binb', default='', help='B 输入 CSV (虚 0x80500000)')
    ap.add_argument('--exp', default='', help='期望输出 CSV (虚 0x80600000)')
    ap.add_argument('--outbase', type=lambda x: int(x, 0), default=EXT_C_ROW)
    ap.add_argument('--maxcyc', type=int, default=1000000)
    ap.add_argument('--no-run', action='store_true')
    a = ap.parse_args()

    def csv(s):
        return [int(x, 0) for x in s.split(',') if x.strip()] or None

    ain, binb, exp = csv(a.ain), csv(a.binb), csv(a.exp)
    if (ain and binb and exp and len(ain) != len(binb)):
        print('!! --ain 与 --binb 数量不一致 (%d vs %d)' % (len(ain), len(binb)))
        sys.exit(1)
    os.makedirs(TMP, exist_ok=True)
    t = prep_source(a.sfile, a.count)
    binpath = compile_asm(t, TMP)
    ncmp = write_hexes(binpath, ain, binb, exp, TMP)
    if exp:
        ncmp = len(exp)
    print('hex 生成完毕: %s' % TMP)
    print('  程序 %d 条指令 (0x80000000+字%d), 对比 %d 字 @ext[0x%x]' %
          (os.path.getsize(binpath) // 4, PROG_ROW, ncmp, a.outbase))
    if not a.no_run:
        run_sim(a.outbase, ncmp, a.maxcyc)


if __name__ == '__main__':
    main()
