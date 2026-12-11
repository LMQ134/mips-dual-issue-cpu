`timescale 1ns/1ps
// ============================================================
// user_verify_tb.v — 通用用户汇编程序 RTL 验证 tb
// 用法(由 gen_user_verify.py 自动调用):
//   iverilog -g2012 -o uverify.vvp -I src/soc \
//     -P user_verify_tb.OUT_BASE=<字节0xA0区字基址> -P user_verify_tb.NCMP=<N> \
//     -P user_verify_tb.MAXCYC=<周期上限> \
//     tb/user_verify_tb.v <全套 soc 源文件>
//   vvp uverify.vvp
// hex 装载(固定路径, 脚本生成):
//   base.hex     行N → base_mem[N]  (boot stub@0, 用户程序@0x40000=虚0x80100000)
//   ext.hex      行N → ext_mem[N]   (A@0x0=虚0x80400000, B@0x40000=虚0x80500000)
//   expected.hex 行N → exp_mem[N]   (期望输出, 对比 ext_mem[OUT_BASE+0..NCMP-1])
// 完成判定: 用户程序 jr $k0/jr $ra 返回后 CPU 在 0x80000010 自旋
//  (boot stub 的 b self), 连续 64 拍命中即完成; 超 MAXCYC 视为超时
// 但仍 dump/对比输出区 (程序可能已完成输出未返回)。
// ============================================================
module user_verify_tb;
  parameter       OUT_BASE = 32'h80000;   // 输出区字基址 (默认 0x80600000)
  parameter       NCMP     = 16;          // 对比字数
  parameter       MAXCYC   = 1000000;    // 周期上限 (模板级验证 1e6 拍足够)

  reg clk_50M = 0, clk_11M0592 = 0;
  always #10 clk_50M = ~clk_50M;
  always #45.35 clk_11M0592 = ~clk_11M0592;

  reg reset_btn = 1;
  reg [3:0] touch_btn = 0;
  reg [31:0] dip_sw = 0;
  wire [15:0] leds;
  wire [7:0] dpy0, dpy1;
  wire txd;
  reg rxd = 1'b1;

  wire [31:0] base_ram_data, ext_ram_data;
  wire [19:0] base_ram_addr, ext_ram_addr;
  wire [3:0] base_ram_be_n, ext_ram_be_n;
  wire base_ram_ce_n, base_ram_oe_n, base_ram_we_n;
  wire ext_ram_ce_n, ext_ram_oe_n, ext_ram_we_n;
  wire [22:0] flash_a;
  wire [15:0] flash_d;
  wire flash_rp_n, flash_vpen, flash_ce_n, flash_oe_n, flash_we_n, flash_byte_n;
  wire video_clk, video_hsync, video_vsync, video_de;
  wire [2:0] video_red, video_green;
  wire [1:0] video_blue;

  thinpad_top #(.SIM(1),
`ifdef NO_CACHE
    .CACHE_EN(0)
`else
    .CACHE_EN(1)
`endif
  ) u_top (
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
    .video_clk(video_clk), .video_hsync(video_hsync),
    .video_vsync(video_vsync), .video_de(video_de),
    .video_red(video_red), .video_green(video_green), .video_blue(video_blue)
  );

  // 简单 SRAM 模型 (索引 = 字地址: ext_mem[0x0]=A@0x80400000,
  //   ext_mem[0x40000]=B@0x80500000, ext_mem[0x80000]=C@0x80600000)
  reg [31:0] base_mem [0:1048575];
  reg [31:0] ext_mem  [0:1048575];
  reg [31:0] exp_mem  [0:1023];
  integer i;
  initial begin
    for (i = 0; i < 1048576; i = i + 1) begin
      base_mem[i] = 32'h0;
      ext_mem[i]  = 32'h0;
    end
    for (i = 0; i < 1024; i = i + 1) exp_mem[i] = 32'h0;
    $readmemh("build/sim/uverify/base.hex", base_mem, 0, 1048575);
    $readmemh("build/sim/uverify/ext.hex",  ext_mem,  0, 1048575);
    $readmemh("build/sim/uverify/expected.hex", exp_mem, 0, 1023);
    $display("loaded: boot@0, prog@0x40000(虚0x80100000), A@ext[0], B@ext[0x40000], out@ext[0x%h]", OUT_BASE);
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

  // PC 自旋检测: 程序返回后停在 boot 自旋 (0x80000010 <-> 0x80000014)
  reg [31:0] spin_cnt;
  integer cyc_cnt = 0;
  always @(posedge u_top.clk_sys) begin
    if (u_top.sys_rst) begin
      spin_cnt <= 0;
      cyc_cnt  <= 0;
    end else begin
      cyc_cnt = cyc_cnt + 1;
      if (u_top.cpu_pc >= 32'h80000010 && u_top.cpu_pc <= 32'h8000001c)
        spin_cnt <= spin_cnt + 1;   // b self 与其延迟槽交替, 窗口内都算
      else                          spin_cnt <= 0;
    end
  end

  integer k, fails;
  initial begin
    reset_btn = 1;
    #200;
    reset_btn = 0;
    $display("=== 用户程序执行开始 (纯 CPU RTL) ===");
    // 等待完成: 自旋 64 拍 或 超时
    fork
      begin : wait_spin
        while (spin_cnt < 64) #100;
      end
      begin : wait_timeout
        #(MAXCYC * 90.5);   // 11.0592MHz 每拍 90.4ns
      end
    join_any
    disable wait_spin;
    disable wait_timeout;
    #1000;
    $display("\n=== 结果 (周期=%0d, PC=%h) ===", cyc_cnt, u_top.cpu_pc);
    if (spin_cnt < 64)
      $display("!! TIMEOUT: 程序未返回自旋 (可能卡死/死循环), 仍对比输出区");
    $display("输出区 ext[0x%h .. +%0d]:", OUT_BASE, NCMP-1);
    fails = 0;
    for (k = 0; k < NCMP; k = k + 1) begin
      $display("  [%0d] out=%h  期望=%h  %s", k,
               ext_mem[OUT_BASE+k], exp_mem[k],
               (ext_mem[OUT_BASE+k] === exp_mem[k]) ? "" : "<<< 不符");
      if (ext_mem[OUT_BASE+k] !== exp_mem[k]) fails = fails + 1;
    end
    if (fails == 0 && spin_cnt >= 64)
      $display("\nPASS: 汇编程序在 CPU RTL 上运行正确 (输出全部匹配, 正常返回)");
    else if (fails == 0)
      $display("\nPASS(输出): 输出全部匹配, 但程序未正常返回 (见 TIMEOUT)");
    else
      $display("\nFAIL: %0d 个输出字不符", fails);
    $finish;
  end

  initial begin
    #(MAXCYC * 90.5 * 2 + 2000000);
    $display("!! 仿真被强制终止 (超时保护)");
    $finish;
  end
endmodule
