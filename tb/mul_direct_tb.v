`timescale 1ns/1ps
// ============================================================
// MUL 直连验证 tb — CPU 复位后执行 mul 测试程序
// 源: BaseRAM 虚 0x80100000 预填 0x11111111/0x22222222/0x33333333
// 目标: ExtRAM 虚 0x80400000, 检查 3 个乘法结果
// 覆盖: 乘法1(隔2条用) 乘法2(紧邻用, mulstall) 乘法3(隔1条)
// 期望: ext[0]=0x0ECA8642 ext[1]=0x2C5F92C6 ext[2]=0xC28F5C29
// ============================================================
module mul_direct_tb;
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
    $readmemh("build/sim/mul_base.hex", base_mem, 0, 1048575);
    // 预填源数据: 物理 0x00100000 (虚 0x80100000) = 字 0x40000
    base_mem[32'h40000] = 32'h11111111;
    base_mem[32'h40001] = 32'h22222222;
    base_mem[32'h40002] = 32'h33333333;
    base_mem[32'h40003] = 32'h44444444;
    $display("base_mem[0]=%h [0x400]=%h [0x401]=%h", base_mem[0], base_mem[32'h400], base_mem[32'h401]);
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

  // 监视 mdu 内部信号 (mulstall 路径调试)
  reg [31:0] pc_watch;
  integer cyc_cnt = 0;
  always @(posedge u_top.clk_sys) begin
    if (!u_top.sys_rst) begin
      cyc_cnt = cyc_cnt + 1;
      pc_watch = u_top.cpu_pc;
      // 乘法指令执行窗口打印
      if (u_top.u_mips.datapath.is_mul_e || u_top.u_mips.datapath.is_mul_m)
        $display("  [%0d] PC=%h instr=%h mul_e=%b mul_m=%b a_lat=%h b_lat=%h y=%h stalle=%b stalld=%b flushe=%b",
          cyc_cnt, pc_watch, u_top.cpu_instr,
          u_top.u_mips.datapath.is_mul_e,
          u_top.u_mips.datapath.is_mul_m,
          u_top.u_mips.datapath.mdu_inst.a_lat,
          u_top.u_mips.datapath.mdu_inst.b_lat,
          u_top.u_mips.datapath.mdu_result,
          u_top.u_mips.stalle_wire, u_top.u_mips.stalld_wire, u_top.u_mips.flushe);
      // 重填期间打印 refill 数据通路 (全信号)
      if (cyc_cnt >= 76 && cyc_cnt <= 95)
        $display("  [%0d] PC=%h instr=%h istate=%d mrd=%h refill=%h rsd=%0d rtd=%0d rde=%0d aluc=%0d stalle=%b stalld=%b flushe=%b mule=%b mulm=%b",
          cyc_cnt, pc_watch, u_top.cpu_instr,
          u_top.u_icache.state, u_top.sram_ctrl_rdata,
          u_top.u_icache.refill_buffer,
          u_top.u_mips.datapath.rsd, u_top.u_mips.datapath.rtd, u_top.u_mips.datapath.rde,
          u_top.u_mips.datapath.alucontrol,
          u_top.u_mips.stalle_wire, u_top.u_mips.stalld_wire, u_top.u_mips.flushe,
          u_top.u_mips.datapath.is_mul_e, u_top.u_mips.datapath.is_mul_m);
    end
  end

  initial begin
    reset_btn = 1;
    #200;
    reset_btn = 0;
    $display("=== MUL 直连执行开始 ===");
    #20000000;  // 20ms @11MHz ≈ 22 万拍
    $display("\n=== 结果 ===");
    $display("ext[0]=%h (期望 0ECA8642 = 0x11111111*0x22222222)", ext_mem[0]);
    $display("ext[1]=%h (期望 2C5F92C6 = 0x22222222*0x33333333)", ext_mem[1]);
    $display("ext[2]=%h (期望 C28F5C29 = 0x33333333*0x33333333)", ext_mem[2]);
    if (ext_mem[0]==32'h0ECA8642 && ext_mem[1]==32'h2C5F92C6 && ext_mem[2]==32'hC28F5C29)
      $display("\nPASS: 乘法结果全部正确 (含 mulstall 紧邻路径)");
    else
      $display("\nFAIL: 乘法结果错误");
    $finish;
  end

endmodule
