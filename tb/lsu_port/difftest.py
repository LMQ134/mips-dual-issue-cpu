# -*- coding: utf-8 -*-
"""difftest.py — 随机程序终态 difftest(黄金模型 vs RTL)

用法(在 MIPS 工程根目录):
    python tb/lsu_port/difftest.py --n 50 --insns 120
    python tb/lsu_port/difftest.py --n 20 --seed 100 --keep

流程:
  1. gen_random.py 生成随机汇编;
  2. 工具链编译到 0x80100000;
  3. mips_emu.py 执行, 得到期望寄存器堆/ExtRAM;
  4. difftest_tb.v 在 RTL 上执行, dump 终态;
  5. 逐项比对, 首个不一致即报错并保留现场。
"""
import sys, os, re, glob, subprocess, argparse, tempfile, shutil
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except Exception:
    pass

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, '..', '..'))
TOOL = os.environ.get('MIPS_TOOLCHAIN_DIR', '')
TMP_ROOT = r"build/sim"
TMP  = r'build/sim\difftest'
UVER = TMP_ROOT + r"\uverify"   # 必须与 difftest_tb.v 里的路径一致; 勿与 run_test 并发跑
BOOT = [0x3f1a8010, 0x275a0000, 0x0340f809, 0x00000000, 0x1000ffff, 0x00000000]
PROG_ROW = 0x40000

sys.path.insert(0, HERE)
from mips_emu import MipsEmu

LAST = {'prf': {}, 'rat': {}}
BRANCHES = [False]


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


def write_hexes(binf):
    prog = open(binf, 'rb').read()
    words = [int.from_bytes(prog[i:i + 4], 'little') for i in range(0, len(prog), 4)]
    os.makedirs(UVER, exist_ok=True)
    with open(os.path.join(UVER, 'base.hex'), 'w') as f:
        for w in BOOT:
            f.write('%08x\n' % (w & 0xFFFFFFFF))
        for _ in range(6, PROG_ROW):
            f.write('00000000\n')
        for w in words:
            f.write('%08x\n' % (w & 0xFFFFFFFF))
    with open(os.path.join(UVER, 'ext.hex'), 'w') as f:
        for _ in range(16):
            f.write('00000000\n')


def build_sim(maxcyc, core2=False, nofastload=False, nopred=False, nopair=False, noooo=False):
    vvp = os.path.join(TMP, 'difftest.vvp')
    cmd = ['iverilog', '-g2012']
    if noooo:
        cmd += ['-DNO_OOO']
    if core2:
        cmd += ['-DCORE2']
    if nofastload:
        cmd += ['-DNO_FASTLOAD']
    if nopred:
        cmd += ['-DNOPRED']
    if nopair:
        cmd += ['-DNOPAIR']
    cmd += ['-o', vvp, '-I', os.path.join(ROOT, 'src', 'soc'),
            '-Pdifftest_tb.MAXCYC=%d' % maxcyc,
            os.path.join(ROOT, 'tb', 'lsu_port', 'difftest_tb.v')]
    cmd += sorted(glob.glob(os.path.join(ROOT, 'src', 'soc', '*.v')))
    cmd += sorted(glob.glob(os.path.join(ROOT, 'src', 'soc', 'xilinx_ip', '**', '*.v'),
                              recursive=True))
    subprocess.check_call(cmd)
    return vvp


def parse_dump(out):
    prf, rat, mem = {}, {}, {}
    begins = [m.start() for m in re.finditer(r'DIFF_BEGIN', out)]
    if not begins:
        return None, None, None
    cycles = None
    m = re.search(r'DIFF_BEGIN cycles=(\d+)', out)
    if m:
        cycles = int(m.group(1))
    for line in out[begins[-1]:].splitlines():
        p = line.split()
        if len(p) == 3 and p[0] == 'PRF':
            prf[int(p[1])] = int(p[2], 16)
        elif len(p) == 3 and p[0] == 'RAT':
            rat[int(p[1])] = int(p[2])
        elif len(p) == 3 and p[0] == 'MEM':
            mem[int(p[1])] = int(p[2], 16)
    regs = {}
    for i in range(1, 32):
        if i in rat:
            regs[i] = prf.get(rat[i], 0)
    LAST['prf'] = prf
    LAST['rat'] = rat
    return regs, mem, cycles


def run_test(seed, insns, maxcyc, keep, vvp):
    d = os.path.join(TMP, 't%04d' % seed)
    if os.path.isdir(d):
        shutil.rmtree(d)
    os.makedirs(d)
    asm = os.path.join(d, 'rand.s')
    gen_args = [sys.executable, os.path.join(HERE, 'gen_random.py')]
    if BRANCHES[0]:
        gen_args.append('--branches')
    subprocess.check_call(gen_args + [
                           '--seed', str(seed), '--n', str(insns), '--out', asm])
    binf = compile_asm(asm, d)
    write_hexes(binf)

    emu = MipsEmu(open(binf, 'rb').read())
    emu.run()
    exp_regs = emu.dump_regs()
    exp_mem = emu.dump_ext(1024)

    p = subprocess.run(['vvp', vvp], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, errors='replace')
    out = p.stdout
    got_regs, got_mem, cycles = parse_dump(out)
    if got_regs is None:
        if 'DIFF_TIMEOUT' in out:
            print('[seed %4d] FAIL: RTL timeout' % seed)
        else:
            print('[seed %4d] FAIL: no dump' % seed)
        if not keep:
            shutil.rmtree(d, ignore_errors=True)
        return False, cycles

    for i in range(1, 32):
        if (exp_regs[i] & 0xFFFFFFFF) != (got_regs.get(i, 0) & 0xFFFFFFFF):
            prd = LAST['rat'].get(i, -1)
            print('[seed %4d] FAIL: REG %d emu=%08x rtl=%08x prd=%s prf=%08x (cycles=%s)' %
                  (seed, i, exp_regs[i], got_regs.get(i, 0), prd,
                   LAST['prf'].get(prd, 0), cycles))
            if not keep:
                shutil.rmtree(d, ignore_errors=True)
            return False, cycles
    for i in range(1024):
        if (exp_mem[i] & 0xFFFFFFFF) != (got_mem.get(i, 0) & 0xFFFFFFFF):
            print('[seed %4d] FAIL: MEM[%d] emu=%08x rtl=%08x (cycles=%s)' %
                  (seed, i, exp_mem[i], got_mem.get(i, 0), cycles))
            if not keep:
                shutil.rmtree(d, ignore_errors=True)
            return False, cycles

    if not keep:
        shutil.rmtree(d, ignore_errors=True)
    return True, cycles


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--n', type=int, default=30, help='测试个数')
    ap.add_argument('--seed', type=int, default=1, help='起始种子')
    ap.add_argument('--insns', type=int, default=120, help='每个程序随机指令数')
    ap.add_argument('--maxcyc', type=int, default=200000)
    ap.add_argument('--keep', action='store_true', help='保留失败现场')
    ap.add_argument('--core2', action='store_true', help='用双发射核 mips2')
    ap.add_argument('--nofastload', action='store_true', help='关闭 load 快路径')
    ap.add_argument('--branches', action='store_true', help='随机程序里插入分支/小循环')
    ap.add_argument('--nopred', action='store_true', help='关闭 BTB 预测')
    ap.add_argument('--nopair', action='store_true', help='关闭同拍配对')
    ap.add_argument('--noooo', action='store_true', help='关闭整数乱序窗口做对照')
    ap.add_argument('--wsl-tools', action='store_true', help='用 WSL GNU as/ld/objcopy 汇编纯汇编测试')
    a = ap.parse_args()
    WSL_TOOLS[0] = a.wsl_tools

    os.makedirs(TMP, exist_ok=True)
    BRANCHES[0] = a.branches
    vvp = build_sim(a.maxcyc, a.core2, a.nofastload, a.nopred, a.nopair, a.noooo)
    ok = 0
    for k in range(a.n):
        seed = a.seed + k
        good, cycles = run_test(seed, a.insns, a.maxcyc, a.keep, vvp)
        if good:
            ok += 1
            print('[seed %4d] PASS (cycles=%s)' % (seed, cycles))
    print('\n==== difftest: %d/%d passed ====' % (ok, a.n))
    return 0 if ok == a.n else 1


if __name__ == '__main__':
    sys.exit(main())
