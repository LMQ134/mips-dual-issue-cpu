`timescale 1ns/1ps
// difftest_tb.v — 随机程序终态 difftest: 跑完程序后 dump 寄存器堆 + ExtRAM
// 与 mips_emu.py 的架构终态逐项比对。
module difftest_tb;
  parameter MAXCYC = 200000;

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
    .video_clk(video_clk), .video_hsync(video_hsync),
    .video_vsync(video_vsync), .video_de(video_de),
    .video_red(video_red), .video_green(video_green), .video_blue(video_blue)
  );

  reg [31:0] base_mem [0:1048575];
  reg [31:0] ext_mem  [0:1048575];
  integer i;
  initial begin
    for (i = 0; i < 1048576; i = i + 1) begin
      base_mem[i] = 32'h0;
      ext_mem[i]  = 32'h0;
    end
    $readmemh("build/sim/uverify/base.hex", base_mem, 0, 1048575);
    $readmemh("build/sim/uverify/ext.hex",  ext_mem,  0, 1048575);
  end

  assign base_ram_data = (!base_ram_ce_n && !base_ram_oe_n && base_ram_we_n) ? base_mem[base_ram_addr] : 32'bz;
  assign ext_ram_data  = (!ext_ram_ce_n && !ext_ram_oe_n && ext_ram_we_n) ? ext_mem[ext_ram_addr] : 32'bz;

  // 时钟沿采样写(非阻塞), 与异步 SRAM 的实际时序一致;
  // 避免 always @* + 阻塞写与 DUT 读在同一时间步竞争。
  always @(posedge u_top.clk_sys) begin
    if (base_ram_ce_n === 1'b0 && base_ram_we_n === 1'b0) begin
      if (!base_ram_be_n[0]) base_mem[base_ram_addr][ 7:0] <= base_ram_data[ 7:0];
      if (!base_ram_be_n[1]) base_mem[base_ram_addr][15:8] <= base_ram_data[15:8];
      if (!base_ram_be_n[2]) base_mem[base_ram_addr][23:16]<= base_ram_data[23:16];
      if (!base_ram_be_n[3]) base_mem[base_ram_addr][31:24]<= base_ram_data[31:24];
    end
    if (ext_ram_ce_n === 1'b0 && ext_ram_we_n === 1'b0) begin
      if (!ext_ram_be_n[0]) ext_mem[ext_ram_addr][ 7:0] <= ext_ram_data[ 7:0];
      if (!ext_ram_be_n[1]) ext_mem[ext_ram_addr][15:8] <= ext_ram_data[15:8];
      if (!ext_ram_be_n[2]) ext_mem[ext_ram_addr][23:16]<= ext_ram_data[23:16];
      if (!ext_ram_be_n[3]) ext_mem[ext_ram_addr][31:24]<= ext_ram_data[31:24];
    end
  end

  integer cyc = 0;
  reg [31:0] spin = 0;
  initial begin
    reset_btn = 1;
    #200;
    reset_btn = 0;
  end

  always @(posedge u_top.clk_sys) begin
    if (!u_top.sys_rst) begin
      cyc = cyc + 1;
      if (u_top.cpu_pc >= 32'h80000010 && u_top.cpu_pc <= 32'h8000001c) spin = spin + 1;
      else spin = 0;
      // 等 store 队列/写缓冲排空后再 dump (随机程序可能留有在途 store)
      if (spin >= 256) begin
        $display("DIFF_BEGIN cycles=%0d", cyc);
        // 直接 dump 物理寄存器堆 + RAT, 由 Python 做 arch -> prd 映射,
        // 避免 Verilog 嵌套层次索引 rf[RAT[i]] 在 Icarus 下的不确定性。
        for (i = 0; i < 48; i = i + 1)
          $display("PRF %0d %08x", i,
                   u_top.u_mips.datapath.regfile.rf[i]);
        for (i = 0; i < 32; i = i + 1)
          $display("RAT %0d %0d", i,
                   u_top.u_mips.datapath.RAT[i]);
        for (i = 0; i < 1024; i = i + 1)
          $display("MEM %0d %08x", i, ext_mem[i]);
        $display("DIFF_END");
        $finish;
      end
      if (cyc >= MAXCYC) begin
        $display("DIFF_TIMEOUT cycles=%0d pc=%h", cyc, u_top.cpu_pc);
        $finish;
      end
    end
  end
endmodule
