# 32-bit Pipelined MIPS Processor & Two-Wide Issue Extension

Verilog RTL, FPGA timing-closure scripts, assembly microbenchmarks, and a Python golden ISA differential verification suite for a **32-bit MIPS processor and minimal SoC** (originally built for the 2026 NSCSCC / Loongson Cup CPU Design Competition, National Excellence Award, then extended with register renaming, decoupled LSU, two-wide in-order issue, and BTB).

![Overall architecture of the extended two-wide MIPS processor](docs/figures/overall-architecture.png)

## Highlights

- **Single-Issue FPGA Baseline (Timing-Closed):** Five-stage 47-instruction MIPS32 subset with precise exceptions, CP0, two-way set-associative I-Cache (32 sets, 128-bit lines, bypass buffer), single-cycle DSP48 multiply, and UART SoC.
  - Pushed clock frequency from **75 MHz to 117 MHz (+56%, +0.16 ns WNS, 1.16 CPI)** via FF-based parallel I-Cache tag comparison (`12–13 → ~8` logic levels), shared branch comparators, stall-tree flattening, and `max_fanout` replication.
  - Maintained a separate **100 MHz competition build with ≥1 ns timing slack** after hardware testing exposed intermittent hangs at `+0.107 ns` WNS.
- **Decoupled Load-Store Unit (`src/soc/lsu.v`):** Overlaps 3-cycle off-chip asynchronous SRAM loads with independent instructions via a register-busy scoreboard, request queue, response FIFO, and store-to-load forwarding, cutting STREAM from 9.1 to **6–7 cycles/word** and MATRIX from 15.4 to **9–10 cycles/MAC**.
- **Register Renaming & Two-Wide In-Order Issue (`src/soc/mips2.v`, `datapath2.v`, `regfile2.v`):**
  - 32-entry RAT, 48-bit free bitmap, and **48×32-bit shared PRF** (4 read ports / 3 write ports).
  - 4-entry fetch queue with dynamic pairing (Lane 0: full ISA; Lane 1: independent simple ALU), load fast path, and 8-entry direct-mapped BTB with D-stage resolution and MIPS delay-slot preservation.
- **Differential Verification (`tb/lsu_port/`):** Python ISA reference emulator (`mips_emu.py`), random 150-instruction program generator (`gen_random.py`), and end-state checker (`difftest.py`) comparing all 48 physical registers, rename map, and first 1,024 words of memory (**10/10** random seeds in two-wide mode, **6/6** in single-issue mode, catching **21 RTL bugs and 5 testbench bugs**).

## Two-Wide vs. Single-Issue Cycle Comparison (Same RTL)

| Benchmark | Single issue | Two-wide issue | Cycle reduction |
|---|---:|---:|---:|
| STREAM — copy 256 words | 8.54 cycles/word | **5.64 cycles/word** | **33.9%** |
| MATRIX — 256 element products | 17.59 cycles/element | **14.69 cycles/element** | **16.5%** |
| 16×16 matrix multiply (4,096 MACs) | 17.22 cycles/MAC | **13.03 cycles/MAC** | **24.3%** |
| Pointer chase (8 dependent loads) | 7,030 cycles | **6,576 cycles** | **6.5%** |
| Pure-ALU counted loop | 1,147 cycles | **919 cycles** | **19.9%** |

![Microbenchmark cycle progression across architectural extensions](docs/figures/benchmark-progression.png)

> Note: The table and chart above report simulation cycle counts on the extended core; post-P&R timing closure has been completed on the single-issue core (117 MHz) and remains future work for the two-wide extension.

## Repository Layout

```text
src/soc/          # Single-issue (mips.v, datapath.v) and two-wide (mips2.v, datapath2.v) RTL, I-Cache, LSU, MDU, UART
tb/               # Direct SoC testbenches and benchmark runners (Icarus Verilog / Verilator)
tb/lsu_port/      # Python ISA golden model (mips_emu.py), random generator (gen_random.py), differential tester (difftest.py)
asm/lsu/          # Assembly microbenchmarks (stream, matrix, matmul16, ptrchase, loop, smoke)
constraints/      # FPGA pin and clock constraints (thinpad_top.xdc)
scripts/          # Vivado Tcl build/implementation flow, timing parser (check_timing.py), HDL linter (lint_hdl.py)
docs/figures/     # Architecture, I-Cache timing closure, LSU, renaming, dual-issue, BTB, and benchmark figures
```

## Running Differential Verification

Requirements: `iverilog` / `vvp`, Python 3, and a `mips-mti-elf-` toolchain (set `MIPS_TOOLCHAIN_DIR` to the toolchain `bin` directory):

```bash
export MIPS_TOOLCHAIN_DIR=/path/to/mips-mti-elf/bin
python tb/lsu_port/difftest.py --n 10 --insns 150
```

## Author

Mingquan Li — Undergraduate in Microelectronics Science and Engineering, Lanzhou University ([lmq134.github.io](https://lmq134.github.io/)).
