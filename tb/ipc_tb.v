`timescale 1ns/1ps
// ============================================================
// IPC 微基准 testbench — 测当前五级流水 CPU 的真实 IPC
// 加载 gen_ipc_hex.py 生成的 hex (boot stub + 微基准程序)
// 统计: 总周期 / 执行指令数 → IPC
// 三个基准:
//   a: 纯寄存器循环 (无访存) → IPC 上限 (~1.0)
//   b: 带访存循环 (lw/sw/mul) → 实际 IPC (访存停顿影响)
//   c: 纯分支循环 → 分支停顿影响
// 用法: 改 $readmemh 路径和迭代次数
// ============================================================
module ipc_tb;
  reg clk_50M = 0, clk_11M0592 = 0;
  always #10 clk_50M = ~clk_50M;         // 50MHz
  always #45.35 clk_11M0592 = ~clk_11M0592;  // 11.0592MHz (SIM clk_sys)

  reg reset_btn = 1;
  reg [3:0] touch_btn = 0;
  reg [31:0] dip_sw = 0;
  wire [15:0] leds;
  wire [7:0] dpy0, dpy1;
  wire txd; reg rxd = 1'b1;
  wire [31:0] base_ram_data, ext_ram_data;
  wire [19:0] base_ram_addr, ext_ram_addr;
  wire [3:0] base_ram_be_n, ext_ram_be_n;
  wire base_ram_ce_n, base_ram_oe_n, base_ram_we_n;
  wire ext_ram_ce_n, ext_ram_oe_n, ext_ram_we_n;
  wire [22:0] flash_a; wire [15:0] flash_d;
  wire flash_rp_n, flash_vpen, flash_ce_n, flash_oe_n, flash_we_n, flash_byte_n;
  wire video_clk, video_hsync, video_vsync, video_de;
  wire [2:0] video_red, video_green; wire [1:0] video_blue;

  thinpad_top #(.SIM(1)) u_top (
    .clk_50M(clk_50M), .clk_11M0592(clk_11M0592),
    .clock_btn(1'b0), .reset_btn(reset_btn),
    .touch_btn(touch_btn), .dip_sw(dip_sw),
    .leds(leds), .dpy0(dpy0), .dpy1(dpy1),
    .base_ram_data(base_ram_data), .base_ram_addr(base_ram_addr),
    .base_ram_be_n(base_ram_be_n), .base_ram_ce_n(base_ram_ce_n),
    .base_ram_oe_n(base_ram_oe_n), .base_ram_we_n(base_ram_we_n),
    .ext_ram_data(ext_ram_data), .ext_ram_addr(ext_ram_addr),
    .ext_ram_be_n(ext_ram_be_n), .ext_ram_ce_n(ext_ram_ce_n),
    .ext_ram_oe_n(ext_ram_oe_n), .ext_ram_we_n(ext_ram_we_n),
    .txd(txd), .rxd(rxd),
    .flash_a(flash_a), .flash_d(flash_d),
    .flash_rp_n(flash_rp_n), .flash_vpen(flash_vpen),
    .flash_ce_n(flash_ce_n), .flash_oe_n(flash_oe_n),
    .flash_we_n(flash_we_n), .flash_byte_n(flash_byte_n),
    .video_clk(video_clk), .video_hsync(video_hsync), .video_vsync(video_vsync),
    .video_de(video_de), .video_red(video_red), .video_green(video_green),
    .video_blue(video_blue)
  );

  reg [31:0] base_mem [0:1048575];
  reg [31:0] ext_mem  [0:1048575];
  integer i;
  initial begin
    for (i = 0; i < 1048576; i = i + 1) begin
      base_mem[i] = 32'h0;
      ext_mem[i]  = 32'h0;
    end
    $readmemh("build/sim/ipc_d.hex", base_mem, 0, 1048575);
    // 预填 ExtRAM 数据 (物理 0x00400000 = 字 0x100000), bench b 读取
    for (i = 0; i < 20000; i = i + 1)
      ext_mem[32'h100000 + i] = 32'h00000007;
  end

  assign base_ram_data = (!base_ram_ce_n && !base_ram_oe_n && base_ram_we_n) ? base_mem[base_ram_addr] : 32'bz;
  assign ext_ram_data  = (!ext_ram_ce_n && !ext_ram_oe_n && ext_ram_we_n) ? ext_mem[ext_ram_addr] : 32'bz;
  always @* begin
    if (!base_ram_ce_n && !base_ram_we_n) begin
      if (!base_ram_be_n[0]) base_mem[base_ram_addr][ 7:0] = base_ram_data[ 7:0];
      if (!base_ram_be_n[1]) base_mem[base_ram_addr][15:8] = base_ram_data[15:8];
      if (!base_ram_be_n[2]) base_mem[base_ram_addr][23:16]= base_ram_data[23:16];
      if (!base_ram_be_n[3]) base_mem[base_ram_addr][31:24]= base_ram_data[31:24];
    end
    if (!ext_ram_ce_n && !ext_ram_we_n) begin
      if (!ext_ram_be_n[0]) ext_mem[ext_ram_addr][ 7:0] = ext_ram_data[ 7:0];
      if (!ext_ram_be_n[1]) ext_mem[ext_ram_addr][15:8] = ext_ram_data[15:8];
      if (!ext_ram_be_n[2]) ext_mem[ext_ram_addr][23:16]= ext_ram_data[23:16];
      if (!ext_ram_be_n[3]) ext_mem[ext_ram_addr][31:24]= ext_ram_data[31:24];
    end
  end

  // 统计: 用 total_cpu_stall 精确计数指令数
  //   total_cpu_stall==0 的周期 = 一条指令推进 (IPC 计数)
  integer cyc_cnt = 0;
  integer instr_cnt = 0;
  always @(posedge u_top.clk_sys) begin
    if (!u_top.sys_rst) begin
      cyc_cnt = cyc_cnt + 1;
      if (!u_top.mips_internal_stall) instr_cnt = instr_cnt + 1;
      // 若 PC 回到自旋区 (0x80000010), 说明程序跑完
      if (u_top.cpu_pc == 32'h80000010 && cyc_cnt > 10) begin
        $display("\n=== 结果 ===");
        $display("总周期 = %0d", cyc_cnt);
        $display("执行指令数 = %0d (total_cpu_stall==0 计数)", instr_cnt);
        $display("IPC = %0d / %0d = %.4f", instr_cnt, cyc_cnt, instr_cnt * 1.0 / cyc_cnt);
        $finish;
      end
    end
  end

  initial begin
    reset_btn = 1; #200; reset_btn = 0;
    $display("=== IPC 微基准开始 (bench d: lw+无关指令) ===");
    #10000000;  // 10M cycles @11MHz ≈ 0.9s 超时兜底
    $display("超时: cyc=%0d pc=%h", cyc_cnt, u_top.cpu_pc);
    $finish;
  end

endmodule
