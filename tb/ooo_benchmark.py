"""Reproduce equal-input CORE2 integer-window A/B without shared test files.

Run from the MIPS root: python tb/ooo_benchmark.py [--mode both|inorder|ooo]
Requires WSL GNU MIPS binutils and Windows Icarus Verilog.
"""
import argparse
import contextlib
import csv
import os
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tb' / 'lsu_port'))
import run_test as runner


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--mode', choices=('both', 'inorder', 'ooo'), default='both')
    args = parser.parse_args()
    os.chdir(ROOT)
    evidence = ROOT / '.lint' / 'ooo'
    bench = evidence / 'perf' / 'user_verify_tb.v'
    bench.parent.mkdir(parents=True, exist_ok=True)
    bench.write_text((ROOT / 'tb' / 'user_verify_tb.v').read_text(encoding='utf8').replace(
        'Temp/uverify/', 'Temp/ooo_perf/'), encoding='utf8')
    runner.TMP = 'build/sim/ooo_perf'
    original = runner.run_sim
    runner.run_sim = lambda out, n, cycles: original(out, n, cycles,
        tb='../.lint/ooo/perf/user_verify_tb.v')
    results = []
    for mode in (('inorder', 'ooo') if args.mode == 'both' else (args.mode,)):
        log = evidence / ('matmul-' + mode + '-final.log')
        sys.argv = ['run_test', 'asm/lsu/matmul16.s', '--wsl-tools', '--core2', '--stat',
                    '--matmul', '16', '--ncmp', '256', '--maxcyc', '500000']
        if mode == 'inorder':
            sys.argv.append('--noooo')
        with log.open('w', encoding='utf8') as stream, contextlib.redirect_stdout(stream):
            runner.main()
        text = log.read_text(encoding='utf8')
        cycles = int(re.search(r'>>> CYCLES = (\d+)', text)[1])
        bypass = int(re.search(r'OOO_STAT bypass=(\d+)', text)[1])
        results.append({'mode': mode, 'cycles': cycles, 'bypass_cycles': bypass})
        print(mode, results[-1], flush=True)
    with (evidence / 'benchmark.csv').open('w', newline='', encoding='utf8') as stream:
        writer = csv.DictWriter(stream, fieldnames=['mode', 'cycles', 'bypass_cycles'])
        writer.writeheader()
        writer.writerows(results)


if __name__ == '__main__':
    main()
