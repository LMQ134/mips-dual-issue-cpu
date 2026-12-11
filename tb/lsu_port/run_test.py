# -*- coding: utf-8 -*-
"""run_test.py — LSU 移植用的独立验证/性能测试驱动

用法(在 MIPS 工程根目录):
    python tb/lsu_port/run_test.py asm/lsu/stream.s --stream-src 256 --maxcyc 200000
    python tb/lsu_port/run_test.py asm/lsu/matrix.s --ain 1..N --binb ... --exp ...
    python tb/lsu_port/run_test.py asm/lsu/smoke.s --ain ... --exp ...

流程: 汇编 -> base.hex/ext.hex/expected.hex -> iverilog 编译全套 SoC -> vvp
输出: 周期数 + PASS/FAIL; 用于对照移植前后的 cycles/word、cycles/MAC。
"""
import sys, os, glob, re, subprocess, argparse, tempfile
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..'))
TOOL = os.environ.get('MIPS_TOOLCHAIN_DIR', '')
TMP  = r'build/sim\uverify'

BOOT = [0x3f1a8010, 0x275a0000, 0x0340f809, 0x00000000, 0x1000ffff, 0x00000000]
PROG_ROW = 0x40000     # 0x80100000
BASESRC_ROW = 0x80000  # 0x80200000
EXT_A_ROW = 0x0        # 0x80400000
EXT_B_ROW = 0x40000    # 0x80500000
EXT_C_ROW = 0x80000    # 0x80600000
MEM_WORDS = 0x100000
ITERS = [0]
NOCACHE = [False]
STAT = [False]
CORE2 = [False]
NOPAIR = [False]
NOOOO = [False]


def tool(name):
    return os.path.join(TOOL, 'mips-mti-elf-' + name)


WSL_TOOLS = [False]


def compile_asm(sfile, outdir):
    if WSL_TOOLS[0]:
        from gnu_asm import compile_wsl
        return compile_wsl(sfile, outdir)
    os.makedirs(outdir, exist_ok=True)
    obj = os.path.join(outdir, 'user.o')
    elf = os.path.join(outdir, 'user.elf')
    binf = os.path.join(outdir, 'user.bin')
    subprocess.check_call([tool('gcc'), '-mips32r2', '-mno-abicalls', '-mno-shared',
                           '-EL', '-nostdlib', '-nostdinc', '-x', 'assembler-with-cpp',
                           '-c', '-o', obj, sfile],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.check_call([tool('ld'), '-nostdlib', '-EL', '-static',
                           '-Ttext', '0x80100000', '-o', elf, obj],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.check_call([tool('objcopy'), '-j', '.text', '-O', 'binary', elf, binf],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return binf


def parse_range(s):
    """'1..256' -> [1..256]; '1,2,3' -> [1,2,3]"""
    if not s:
        return []
    if '..' in s:
        a, b = s.split('..')
        step = 1 if int(b) >= int(a) else -1
        return list(range(int(a), int(b) + step, step))
    return [int(x, 0) for x in s.split(',') if x.strip()]


def gen_hexes(binf, src_values, ain, binb, exp, use_stream_src):
    prog = open(binf, 'rb').read()
    prog_w = [int.from_bytes(prog[i:i+4], 'little') for i in range(0, len(prog), 4)]

    base = [0] * MEM_WORDS
    for i, w in enumerate(BOOT):
        base[i] = w
    for i, w in enumerate(prog_w):
        base[PROG_ROW + i] = w
    if use_stream_src:
        for i, v in enumerate(src_values):
            base[BASESRC_ROW + i] = v & 0xFFFFFFFF

    with open(os.path.join(TMP, 'base.hex'), 'w') as f:
        f.write(''.join('%08x\n' % w for w in base))

    ext = [0] * MEM_WORDS
    for i, v in enumerate(ain):
        ext[EXT_A_ROW + i] = v & 0xFFFFFFFF
    for i, v in enumerate(binb):
        ext[EXT_B_ROW + i] = v & 0xFFFFFFFF
    with open(os.path.join(TMP, 'ext.hex'), 'w') as f:
        f.write(''.join('%08x\n' % w for w in ext))

    expf = os.path.join(TMP, 'expected.hex')
    with open(expf, 'w') as f:
        for i in range(1024):
            v = exp[i] if i < len(exp) else 0
            f.write('%08x\n' % (v & 0xFFFFFFFF))
    return len(prog_w)


def soc_sources():
    srcs = sorted(glob.glob(os.path.join(ROOT, 'src', 'soc', '*.v')))
    srcs += sorted(glob.glob(os.path.join(ROOT, 'src', 'soc', 'xilinx_ip', '**', '*.v'), recursive=True))
    return srcs


def run_sim(outbase, ncmp, maxcyc, tb='user_verify_tb.v'):
    vvp = os.path.join(TMP, 'sim.vvp')
    tbpath = os.path.join(ROOT, 'tb', tb)
    cmd = ['iverilog', '-g2012', '-o', vvp, '-I', os.path.join(ROOT, 'src', 'soc')]
    if NOOOO[0]:
        cmd += ['-DNO_OOO']
    if NOCACHE[0]:
        cmd += ['-DNO_CACHE']
    if STAT[0]:
        cmd += ['-DCACHE_STAT', '-DCPU_STAT']
    if CORE2[0]:
        cmd += ['-DCORE2']
    if NOPAIR[0]:
        cmd += ['-DNOPAIR']
    pfx = os.path.basename(tb)[:-2] + '.'
    cmd += ['-P%sOUT_BASE=%d' % (pfx, outbase),
            '-P%sNCMP=%d' % (pfx, ncmp),
            '-P%sMAXCYC=%d' % (pfx, maxcyc)]
    cmd += [tbpath] + soc_sources()
    subprocess.check_call(cmd)
    p = subprocess.run(['vvp', vvp], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, errors='replace')
    out = p.stdout
    print(out)
    m = re.search(r'=\s*(\d+),\s*PC=', out)
    if m:
        print('>>> CYCLES = %s' % m.group(1))
        if ITERS[0]:
            print('>>> CYCLES/ITER = %.2f' % (int(m.group(1)) / ITERS[0]))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('sfile')
    ap.add_argument('--stream-src', type=int, default=0,
                    help='在 BaseRAM 0x80200000 预填 N 个字 (0x10000000+i)')
    ap.add_argument('--ain', default='')
    ap.add_argument('--binb', default='')
    ap.add_argument('--exp', default='')
    ap.add_argument('--mul-exp', action='store_true', help='expected[i]=ain[i]*binb[i]')
    ap.add_argument('--matmul', type=int, default=0,
                    help='生成 NxN 矩阵乘的 A/B 输入与 C=A@B 期望(行主序)')
    ap.add_argument('--iters', type=int, default=0, help='循环次数, 用于打印 cycles/iter')
    ap.add_argument('--outbase', type=lambda x: int(x, 0), default=EXT_C_ROW)
    ap.add_argument('--ncmp', type=int, default=0)
    ap.add_argument('--maxcyc', type=int, default=500000)
    ap.add_argument('--nocache', action='store_true', help='关闭 Ext cache(CACHE_EN=0)做 A/B 对照')
    ap.add_argument('--stat', action='store_true', help='编译时打开 -DCACHE_STAT, 打印 cache 命中统计')
    ap.add_argument('--core2', action='store_true', help='用双发射核 mips2 (CORE2)')
    ap.add_argument('--nopair', action='store_true', help='双发射核关闭同拍配对(单发射对照)')
    ap.add_argument('--no-run', action='store_true')
    ap.add_argument('--noooo', action='store_true', help='关闭整数乱序窗口做对照')
    ap.add_argument('--wsl-tools', action='store_true', help='用 WSL GNU as/ld/objcopy 汇编纯汇编测试')
    a = ap.parse_args()
    WSL_TOOLS[0] = a.wsl_tools
    NOCACHE[0] = a.nocache
    STAT[0] = a.stat
    CORE2[0] = a.core2
    NOPAIR[0] = a.nopair
    NOOOO[0] = a.noooo

    os.makedirs(TMP, exist_ok=True)
    binf = compile_asm(a.sfile, TMP)
    srcv = [0x10000000 + i for i in range(a.stream_src)]
    ain, binb, exp = parse_range(a.ain), parse_range(a.binb), parse_range(a.exp)
    if a.mul_exp:
        exp = [x * y for x, y in zip(ain, binb)]
    if a.matmul:
        N = a.matmul
        A = [[(r * 7 + c * 3 + 1) % 16 for c in range(N)] for r in range(N)]
        B = [[(r * 5 + c * 2 + 3) % 16 for c in range(N)] for r in range(N)]
        ain = [A[r][c] for r in range(N) for c in range(N)]
        binb = [B[r][c] for r in range(N) for c in range(N)]
        exp = [sum(A[r][k] * B[k][c] for k in range(N))
               for r in range(N) for c in range(N)]
        a.ncmp = N * N
        a.iters = N * N * N
    ITERS[0] = a.iters
    n_inst = gen_hexes(binf, srcv, ain, binb, exp, a.stream_src > 0)
    ncmp = a.ncmp if a.ncmp else (len(exp) if exp else 16)
    print('program: %d insts, stream-src=%d, ncmp=%d, outbase=0x%x' %
          (n_inst, a.stream_src, ncmp, a.outbase))
    if not a.no_run:
        output = run_sim(a.outbase, ncmp, a.maxcyc)
        if not re.search(r'(?m)^PASS:', output) or 'TIMEOUT' in output:
            raise SystemExit('Simulation failed or did not return normally')


if __name__ == '__main__':
    main()
