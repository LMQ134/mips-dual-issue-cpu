# SoC 仿真验证说明

本目录的 tb 用于验证 CPU 在真实用户程序下的行为。**2026-08 起为合规版本**:已移除 stream_dma / matrix_engine(竞赛规则禁止用 DMA、专用状态机、测试程序识别电路替代处理器执行测试工作负载),STREAM/MATRIX 由 CPU 纯软件执行。

## 文件

| 文件 | 用途 |
|------|------|
| `stream_direct_tb.v` | **主验证**(全量 SoC):CPU 直连执行 STREAM 拷贝循环,纯软件 load/store 完成拷贝(PASS) |
| `full_sim_tb.v` | 完整 SoC + UART 协议(boot → 写程序 → 'G'),验证 monitor 正常 |
| `gen_stream_hex.py` | 生成 BaseRAM hex(boot stub jalr → 0x80001000 STREAM 程序,4 字小循环) |
| `gen_ipc_hex.py` | 生成 IPC 测试 hex |
| `ipc_tb.v` | IPC 测试 tb |

## 运行 stream_direct_tb.v(主验证)

```bash
# 1. 生成 base.hex
python tb/gen_stream_hex.py

# 2. 编译(iverilog,需列全 SoC 源文件)
iverilog -g2012 -o /tmp/stream_direct.vvp -I src/soc \
  tb/stream_direct_tb.v src/soc/thinpad_top.v src/soc/mips.v src/soc/datapath.v \
  src/soc/controller.v src/soc/hazard.v src/soc/regfile.v src/soc/icache.v \
  src/soc/xilinx_ip/blk_mem_gen_0/blk_mem_gen_0.v src/soc/mdu.v src/soc/alu.v \
  src/soc/maindec.v src/soc/aludec.v src/soc/pc.v src/soc/flopenrc.v src/soc/mux2.v \
  src/soc/mux3.v src/soc/sl2.v src/soc/adder.v src/soc/signext.v src/soc/sram_controller.v \
  src/soc/clock_gen.v src/soc/uart_tx.v src/soc/uart_rx.v \
  src/soc/xilinx_primitives_stubs.v

# 3. 运行
vvp /tmp/stream_direct.vvp
```

期望输出末尾:
```
ExtRAM[0..3] = 11111111 22222222 33333333 44444444 (期望 11111111 22222222 33333333 44444444)
PASS: STREAM 纯软件拷贝正确 (CPU load/store 执行)
```

## 内存布局

```
虚地址          物理地址          字地址      内容
0x80000000      0x00000000       0           boot stub (jr → 0x80001000)
0x80001000      0x00001000       0x400       STREAM 用户程序 (12 条)
0x80100000      0x00100000       0x40000     源数据 (tb 预填 4 字)
0x80400000      0x00400000       0x400000    目标 (ExtRAM, 拷贝结果)
```

## 关键验证点(历史教训)

1. **base.hex 放字 0**:CPU 从 0x80000000 启动,boot stub 必须在 SRAM 字 0(对应物理 0)。曾误放 0x40000 导致 CPU 顺序执行 nop 跑飞。
2. **SIM 模式慢**:`thinpad_top #(.SIM(1))` 用 11.0592MHz,大规模拷贝在仿真里极慢。stream_direct_tb 用 4 字小循环验证逻辑,不跑真实规模。
3. **iverilog task 语法**:不支持 ANSI task 端口,需用模块级变量 + 无参 task(见 full_sim_tb)。
4. **合规边界**:任何新硬件必须由 CPU 执行测试程序对应指令完成;不得监视/识别测试程序特征后接管。
