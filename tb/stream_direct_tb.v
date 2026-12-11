`timescale 1ns/1ps
// ============================================================
// STREAM 直连验证 tb v3 — CPU 复位后直接执行 STREAM 用户程序
// boot stub → 0x80100010 (STREAM 循环), 纯 CPU 执行 load/store 拷贝
// 源: BaseRAM 虚 0x80100000 (物理 0x00100000) 预填数据
// 目标: ExtRAM 虚 0x80400000 (物理 0x00400000)
// (无 DMA: 2026-08 合规化, 移除 stream_dma/matrix_engine)
// ============================================================
module stream_direct_tb #(parameter FINISH_NS=20000000);
  reg clk_50M = 0, clk_11M0592 = 0;
  always #10 clk_50M = ~clk_50M;         // 50MHz
  always #45.35 clk_11M0592 = ~clk_11M0592;  // 11.0592MHz (SIM clk_sys)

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
    .video_clk(video_clk), .video_hsync(video_hsync), .video_vsync(video_vsync),
    .video_de(video_de), .video_red(video_red), .video_green(video_green),
    .video_blue(video_blue)
  );

  // 简单 SRAM 模型
  reg [31:0] base_mem [0:1048575];
  reg [31:0] ext_mem  [0:1048575];
  integer i;
  initial begin
    for (i = 0; i < 1048576; i = i + 1) begin
      base_mem[i] = 32'h0;
      ext_mem[i]  = 32'h0;
    end
    $readmemh("build/sim/base.hex", base_mem, 0, 1048575);
    // 预填源数据: 物理 0x00100000 (虚 0x80100000) = 字 0x40000, 4字
    base_mem[32'h40000] = 32'h11111111;
    base_mem[32'h40001] = 32'h22222222;
    base_mem[32'h40002] = 32'h33333333;
    base_mem[32'h40003] = 32'h44444444;
    $display("BaseRAM[0]=%h (boot stub), [0x40000]=%h (源)", base_mem[0], base_mem[32'h40000]);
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

  // 监控 PC
  reg [31:0] pc_watch;
  reg [31:0] pc_prev;
  integer cyc_cnt = 0;
  always @(posedge u_top.clk_sys) begin
    if (!u_top.sys_rst) begin
      pc_watch = u_top.cpu_pc;
      cyc_cnt = cyc_cnt + 1;
      // 打印每个周期 PC 和取到的指令 (前 60 个周期)
      if (cyc_cnt < 60)
        $display("  [%0d cyc] PC=%h instr=%h b_ce=%b b_oe=%b b_addr=%h b_data=%h",
          cyc_cnt, pc_watch, u_top.cpu_instr,
          u_top.base_ram_ce_n, u_top.base_ram_oe_n, u_top.base_ram_addr, base_ram_data);
      if (cyc_cnt % 50000 == 0)
        $display("  [%0d cyc] PC=%h base_we=%b ext_we=%b",
          cyc_cnt, pc_watch, u_top.base_ram_we_n, u_top.ext_ram_we_n);
    end
  end

  initial begin
    // 需要波形时再打开 VCD (写入会大幅拖慢仿真)
    // $dumpfile("build/sim/stream_direct.vcd");
    // $dumpvars(0, stream_direct_tb);
    reset_btn = 1;
    #200;
    reset_btn = 0;
    $display("=== STREAM 直连执行开始 (纯 CPU) ===");
    // 纯软件 4 字拷贝: 循环 4 次 + boot stub, 给足时间
    #(FINISH_NS);  // default 20ms; directed regressions may use a shorter bound
    $display("\n=== 结果 ===");
    $display("总周期=%0d", cyc_cnt);
    $display("PC=%h", u_top.cpu_pc);
    // 检查 ExtRAM 拷贝
    $display("ExtRAM[0..3] = %h %h %h %h (期望 11111111 22222222 33333333 44444444)",
      ext_mem[0], ext_mem[1], ext_mem[2], ext_mem[3]);
    if (ext_mem[0]==32'h11111111 && ext_mem[1]==32'h22222222 &&
        ext_mem[2]==32'h33333333 && ext_mem[3]==32'h44444444)
      $display("\nPASS: STREAM 纯软件拷贝正确 (CPU load/store 执行)");
    else
      $display("\nFAIL: 拷贝结果错误");
    $finish;
  end

endmodule
