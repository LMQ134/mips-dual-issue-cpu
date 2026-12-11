`timescale 1ns/1ps
// ============================================================
// 全量 SoC 仿真 tb: 真实 stream.bin 装载 + UART 协议
// 流程: 复位 → boot stub → monitor 打印 → 平台写用户程序(12条)
//       → 'G' 运行 STREAM → 等待 0x07 结果
// 目的: 复现真机"读回超时/CPU 卡死", 验证 DMA 是否误接管
// ============================================================
module full_sim_tb;
  // 时钟
  reg clk_50M = 0, clk_11M0592 = 0;
  always #10 clk_50M = ~clk_50M;         // 50MHz
  always #45.35 clk_11M0592 = ~clk_11M0592;  // 11.0592MHz

  reg reset_btn = 1;
  reg [3:0] touch_btn = 0;
  reg [31:0] dip_sw = 0;
  wire [15:0] leds;
  wire [7:0] dpy0, dpy1;
  wire txd;
  reg rxd = 1'b1;

  // SRAM 三态总线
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

  // DUT (SIM 模式: clk_sys = clk_11M0592)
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

  // 简单 SRAM 模型 (32位, 字地址映射 = sram_addr[19:0] 直接)
  // 加载 base.hex: 地址 0x40000 起是 stream.bin (虚 0x80000000 物理 0x00100000)
  reg [31:0] base_mem [0:1048575];
  reg [31:0] ext_mem  [0:1048575];
  integer i;
  initial begin
    for (i = 0; i < 1048576; i = i + 1) begin
      base_mem[i] = 32'h0;
      ext_mem[i]  = 32'h0;
    end
    $readmemh("build/sim/base.hex", base_mem, 0, 1048575);
    $display("BaseRAM loaded, sample[0x40000]=%h", base_mem[32'h40000]);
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

  // ============================================================
  // UART: SIM 模式 clk_sys = clk_11M0592, 9600 baud
  // bit_period = 11.0592M/9600 ≈ 1152 cycles ≈ 104.2us
  // ============================================================
  integer bit_period = 1152;

  // ---- 接收 monitor 的 txd (发送到 tb 的 rxd? 不, txd 是 monitor 输出) ----
  // 这里 monitor 输出在 txd, tb 需要接收解析
  reg [7:0] uart_rx_buf;
  reg uart_rx_valid = 0;
  reg txd_sync0, txd_sync1;
  integer bit_timer = 0;
  integer rx_state = 0;
  integer rx_cnt = 0;
  reg [7:0] rx_shift;
  integer rx_wait = 0;

  always @(posedge clk_11M0592) begin
    txd_sync0 <= txd;
    txd_sync1 <= txd_sync0;
    uart_rx_valid <= 0;   // 默认每拍清零 (非阻塞: 监控块下拍看到)
    case (rx_state)
      0: begin  // 等待起始位
        if (!txd_sync1 && txd_sync0) begin
          rx_state = 1;
          rx_wait = bit_period + bit_period/2;
          rx_cnt = 0;
        end
      end
      1: begin  // 采数据
        if (rx_wait <= 0) begin
          if (rx_cnt == 0) begin
            // 起始位中点, 忽略
            rx_wait = bit_period;
            rx_cnt = 1;
          end else if (rx_cnt <= 8) begin
            rx_shift[rx_cnt-1] = txd_sync1;
            rx_wait = bit_period;
            if (rx_cnt == 8) begin
              // 第8位采完 → 停止位
              rx_state = 2;
              rx_wait = bit_period/2;
            end else begin
              rx_cnt = rx_cnt + 1;
            end
          end
        end else begin
          rx_wait = rx_wait - 1;
        end
      end
      2: begin  // 停止位
        if (rx_wait <= 0) begin
          uart_rx_buf  <= rx_shift;
          uart_rx_valid <= 1;
          rx_state = 0;
        end else begin
          rx_wait = rx_wait - 1;
        end
      end
      default: rx_state = 0;
    endcase
  end

  // ---- 发送 (驱动 rxd 给 monitor) ----
  reg [7:0] tx_byte;
  task uart_send;
    integer k;
    begin
      rxd = 1'b0;  // start
      #(bit_period*2);
      for (k = 0; k < 8; k = k + 1) begin
        rxd = tx_byte[k];
        #(bit_period*2);
      end
      rxd = 1'b1;  // stop
      #(bit_period*2);
    end
  endtask

  // 协议状态
  reg got_result = 0;
  reg [7:0] last_tx;
  integer tx_count = 0;

  // 监控 UART 输出
  always @(posedge clk_11M0592) begin
    if (uart_rx_valid) begin
      last_tx = uart_rx_buf;
      tx_count = tx_count + 1;
      if (uart_rx_buf == 8'h07) got_result = 1;
      $write("%c", uart_rx_buf);
      $fflush();
    end
  end

  // 监控 PC 和 DMA 状态
  reg [31:0] pc_watch;
  integer cyc_cnt = 0;
  always @(posedge u_top.clk_sys) begin
    if (!u_top.sys_rst) begin
      pc_watch = u_top.cpu_pc;
      cyc_cnt = cyc_cnt + 1;
      if (cyc_cnt % 100000 == 0)
        $display("  [%0d cyc] PC=%h uart_tx(st=%0d ready=%b)", cyc_cnt, pc_watch, u_top.u_uart_tx.state, u_top.tx_ready);
    end
  end

  initial begin
    // 波形
    $dumpfile("build/sim/full_sim.vcd");
    $dumpvars(0, full_sim_tb);
    // 复位
    reset_btn = 1;
    #200;
    reset_btn = 0;
    // 等待 boot + monitor 打印 (SIM 模式 11.0592MHz, 慢)
    $display("\n=== 等待 monitor boot ===");
    // 等待 boot 横幅完全打印 (monitor 打 ~30 字符), 超时保护
    fork
      wait(tx_count >= 34);
      #300000000;  // 30M cycles @11MHz ≈ 2.7s (超时)
    join_any;
    disable fork;
    #2000000;
    $display("\n=== boot 阶段结束, tx_count=%0d ===", tx_count);
    // 平台协议: 'A' + addr(4B) + 长度(4B) + 数据... 按 trace 模式
    // 真实协议: 每字 'A'+addr+len+4字节数据
    // 用户程序 12 条指令 (48字节) 从 trace 解码:
    // 0x80100000 起, 但真机是 monitor 的 D 命令 (先 A 写, 再 D 读回)
    // 简化: 直接写用户程序
    // 用户程序 (12条, 真实STREAM循环):
    send_user_program();
    $display("\n=== 用户程序写入完成 ===");
    // 等 monitor 响应 (校验)
    #1000000;
    // 发送 'G' 运行
    $display("\n=== 发送 'G' 运行 STREAM ===");
    tx_byte = 8'h47; uart_send;  // 'G'
    tx_byte = 8'h80; uart_send;
    tx_byte = 8'h10; uart_send;
    tx_byte = 8'h00; uart_send;
    tx_byte = 8'h00; uart_send;
    // 等待结果 (0x07) 或超时
    #50000000;
    if (got_result) $display("\nPASS: STREAM 返回 0x07");
    else            $display("\nFAIL: 未收到 0x07 (超时)");
    $display("PC=%h", u_top.cpu_pc);
    $finish;
  end

  task send_user_program;
    integer j;
    reg [31:0] prog[0:11];
    begin
      // 真实 STREAM 用户程序 (12条, 装载 0x80100000):
      prog[0]  = 32'h3c108010;  // lui a0,0x8010
      prog[1]  = 32'h3c118040;  // lui a1,0x8040
      prog[2]  = 32'h3c060030;  // lui a2,0x0030
      prog[3]  = 32'h00863021;  // addu a2,a0,a2
      prog[4]  = 32'h10860005;  // beq a0,a2,exit
      prog[5]  = 32'h24a50004;  // addiu a1,a1,4
      prog[6]  = 32'h8c820000;  // lw v0,0(a0)
      prog[7]  = 32'haca2fffc;  // sw v0,-4(a1)
      prog[8]  = 32'h1000fffb;  // b loop
      prog[9]  = 32'h24840004;  // addiu a0,a0,4
      prog[10] = 32'h03e00008;  // jr ra
      prog[11] = 32'h00000000;  // nop
      // 发送协议 (每字): 'A' + addr(小端4B) + 长度(4B) + 数据(4B)
      for (j = 0; j < 12; j = j + 1) begin
        tx_byte = 8'h41; uart_send;  // 'A'
        tx_byte = 8'h00; uart_send;
        tx_byte = 8'h00; uart_send;
        tx_byte = 8'h10; uart_send;
        tx_byte = 8'h80; uart_send;  // addr 0x80100000 (小端)
        tx_byte = 8'h04; uart_send;
        tx_byte = 8'h00; uart_send;
        tx_byte = 8'h00; uart_send;
        tx_byte = 8'h00; uart_send;  // len 4
        tx_byte = prog[j][7:0];  uart_send;
        tx_byte = prog[j][15:8]; uart_send;
        tx_byte = prog[j][23:16]; uart_send;
        tx_byte = prog[j][31:24]; uart_send;
      end
    end
  endtask

endmodule
