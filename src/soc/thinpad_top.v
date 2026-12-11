`timescale 1ns / 1ps
`default_nettype none

module thinpad_top #(
    parameter SIM = 0,
    parameter CACHE_EN = 1
)(
    input wire clk_50M,           
    input wire clk_11M0592,       

    input wire clock_btn,         
    input wire reset_btn,         

    input  wire[3:0]  touch_btn,  
    input  wire[31:0] dip_sw,     
 
    output wire[15:0] leds,       
    output wire[7:0]  dpy0,       
    output wire[7:0]  dpy1,       

    // BaseRAM信号
    inout  wire[31:0] base_ram_data,  
    output wire[19:0] base_ram_addr, 
    output wire[3:0]  base_ram_be_n,  
    output wire       base_ram_ce_n,       
    output wire       base_ram_oe_n,       
    output wire       base_ram_we_n,       

    // ExtRAM信号
    inout  wire[31:0] ext_ram_data,  
    output wire[19:0] ext_ram_addr, 
    output wire[3:0]  ext_ram_be_n,  
    output wire       ext_ram_ce_n,       
    output wire       ext_ram_oe_n,       
    output wire       ext_ram_we_n,       

    // 直连串口信号
    output wire txd,  
    input  wire rxd,  

    // Flash存储器信号
    output wire [22:0]flash_a,      
    inout  wire [15:0]flash_d,      
    output wire flash_rp_n,         
    output wire flash_vpen,         
    output wire flash_ce_n,         
    output wire flash_oe_n,         
    output wire flash_we_n,         
    output wire flash_byte_n,       

    // 图像输出信号
    output wire video_clk,          
    output wire video_hsync,        
    output wire video_vsync,      
    output wire video_de,           
    output wire[2:0] video_red,     
    output wire[2:0] video_green,   
    output wire[1:0] video_blue     
);

    // ==========================================================
    // 时钟与复位生成
    // ==========================================================
    wire clk_sys;
    wire locked;

    clock_gen #(.SIM(SIM)) u_clock_gen (
        .clk_50M(clk_50M),
        .clk_11M0592(clk_11M0592),
        .rst(reset_btn),
        .clk_sys(clk_sys),
        .locked(locked)
    );

    wire sys_rst = ~locked;

    // ==========================================================
    // CPU 例化
    // ==========================================================
    wire [31:0] cpu_pc;
    wire [31:0] cpu_next_pc;
    wire [31:0] cpu_instr;
    wire [31:0] cpu_instr1;
    wire        cpu_pair_ok;
    wire        mips_fetch_stall;

`ifdef CACHE_STAT
    initial $display("TOP: CACHE_EN=%0d", CACHE_EN);
`endif

    // ===== 解耦访存 LSU 总线 =====
    wire        lsu_req_valid, lsu_req_we;
    wire [31:0] lsu_req_addr, lsu_req_wdata;
    wire [3:0]  lsu_req_be;
    wire        lsu_req_accept;
    wire        lsu_rsp_valid;
    wire [31:0] lsu_rsp_data;
    wire        lsu_rsp_ch;
    wire        lsu_rspq_empty;
    wire [31:0] mmio_rdata;

    // 独立解耦的 Stall 信号
    wire icache_miss_stall;
    wire mips_internal_stall;
    wire mips_stall_noext;   // 【时序根治】mips 输出的无 icache 回环停顿

    // 分离外部阻塞与内部反馈 (已拆分直送, 见 mips 实例注释)

    // 【时序根治】icache stall buffer 触发信号: 与 hit 无关的停顿并集
    //   (mips 输出 stall_noext = 数据访存/MDU/内部冒险停顿)。
    //   原 pipeline_stall = total_cpu_stall 含 hit→cache_stall→sram_stall→stallf
    //   回环, 构成 PC→hit→stall→is_stalled_reg 关键路径 (CI WNS -0.288)。
    //   hit=1 时 cache_stall 恒 0, 该回环对 stall buffer 逻辑等价于不存在,
    //   故改用无 icache miss 项的停顿并集, 物理上切断长链。

`ifdef CORE2
    mips2 u_mips(
        .clk(clk_sys),
        .rst(sys_rst),

        .pc_out(cpu_pc),
        .next_pc(cpu_next_pc),
        .instr_in(cpu_instr),
        .instr1_in(cpu_instr1),
        .pair_ok_in(cpu_pair_ok),
        .fetch_stall(mips_fetch_stall),

        .lsu_req_valid(lsu_req_valid),
        .lsu_req_we(lsu_req_we),
        .lsu_req_addr(lsu_req_addr),
        .lsu_req_wdata(lsu_req_wdata),
        .lsu_req_be(lsu_req_be),
        .lsu_req_accept(lsu_req_accept),
        .lsu_rsp_valid(lsu_rsp_valid),
        .lsu_rsp_data(lsu_rsp_data),
        .lsu_rsp_ch(lsu_rsp_ch),
        .lsu_rspq_empty(lsu_rspq_empty),

        .mem_rdata(mmio_rdata),
        .wb_busy_base(base_wb_busy),
        .wb_busy_ext(ext_wb_busy),
        .icache_bus_active(icache_mem_en),

        .icache_miss_stall(icache_miss_stall),
        .total_cpu_stall(mips_internal_stall),
        .stall_noext(mips_stall_noext)
    );
`else
    mips u_mips(
        .clk(clk_sys),
        .rst(sys_rst),

        .pc_out(cpu_pc),
        .next_pc(cpu_next_pc),
        .instr_in(cpu_instr),

        // 解耦访存请求总线 (与 I-Cache 在下方仲裁)
        .lsu_req_valid(lsu_req_valid),
        .lsu_req_we(lsu_req_we),
        .lsu_req_addr(lsu_req_addr),
        .lsu_req_wdata(lsu_req_wdata),
        .lsu_req_be(lsu_req_be),
        .lsu_req_accept(lsu_req_accept),
        .lsu_rsp_valid(lsu_rsp_valid),
        .lsu_rsp_data(lsu_rsp_data),
        .lsu_rsp_ch(lsu_rsp_ch),
        .lsu_rspq_empty(lsu_rspq_empty),

        // MMIO / 写缓冲状态
        .mem_rdata(mmio_rdata),
        .wb_busy_base(base_wb_busy),
        .wb_busy_ext(ext_wb_busy),
        .icache_bus_active(icache_mem_en),

        .icache_miss_stall(icache_miss_stall),
        .total_cpu_stall(mips_internal_stall),
        .stall_noext(mips_stall_noext)
    );
`endif

    // ==========================================================
    // I-Cache 例化
    // ==========================================================
    wire        icache_mem_en;
    wire        icache_mem_we;
    wire [31:0] icache_mem_addr;
    wire [31:0] icache_mem_wdata;
    wire [3:0]  icache_mem_byte_sel;
    wire [31:0] icache_mem_rdata;
    wire        icache_stall_req;

    icache u_icache (
        .clk(clk_sys),
        .rst(sys_rst),
        .cpu_pc(cpu_pc),
        .next_pc(cpu_next_pc),
`ifdef CORE2
        // 双发射: 取指 PC 由取指队列驱动, next_pc 恒等于下一拍呈现的 PC,
        //   I-Cache 的 BRAM 预取地址总是对齐, stall buffer 无需启用。
        .pipeline_stall(1'b0),
`else
        // 【时序根治】使用无 hit 回环的停顿信号 (mips stall_noext, 见顶部注释)
        .pipeline_stall(mips_stall_noext), 
`endif
        .cpu_instr(cpu_instr),
        .cpu_instr1(cpu_instr1),
        .pair_ok(cpu_pair_ok),
        .cache_stall(icache_miss_stall),
        
        .mem_en(icache_mem_en),
        .mem_we(icache_mem_we),
        .mem_addr(icache_mem_addr),
        .mem_wdata(icache_mem_wdata),
        .byte_sel(icache_mem_byte_sel),
        .mem_rdata(icache_mem_rdata),
        .stall_req(icache_stall_req),
        .refill_valid(icache_refill_valid)
    );

    // ==========================================================
    // 内存总线与串口仲裁
    // ==========================================================
    wire [31:0] mem_wdata;
    wire [31:0] mem_addr;
    wire [3:0]  mem_byte_sel;
    wire        mem_we;
    wire        mem_en;

    // ==========================================================
    // 解耦 LSU 与 I-Cache 共享请求总线: I-Cache 绝对优先
    //   LSU 请求未被接受时在队列里等待, 下一拍继续投递。
    // ==========================================================
    assign mem_addr     = icache_mem_en ? icache_mem_addr     : lsu_req_addr;
    assign mem_we       = icache_mem_en ? icache_mem_we       : lsu_req_we;
    assign mem_wdata    = icache_mem_en ? icache_mem_wdata    : lsu_req_wdata;
    assign mem_byte_sel = icache_mem_en ? icache_mem_byte_sel : lsu_req_be;
    assign mem_en       = icache_mem_en | lsu_req_valid;

    assign icache_mem_rdata = sram_ctrl_rdata;

    // UART MMIO 读数据 (按总线地址译码; LSU 在 MMIO 拍采样)
    wire [31:0] paddr = {3'b000, mem_addr[28:0]};
    assign mmio_rdata = (paddr == 32'h1FD003FC) ? {30'b0, uart_rx_ready, tx_ready} :
                        (paddr == 32'h1FD003F8) ? {24'b0, uart_rx_data} : 32'b0;

    // ==========================================================
    // 串口 MMIO 地址判定与逻辑
    // ==========================================================
    // 使用物理地址 paddr (定义见上一节) 进行对比
    wire is_uart_stat = (paddr == 32'h1FD003FC) & mem_en & ~icache_mem_en;
    wire is_uart_data = (paddr == 32'h1FD003F8) & mem_en & ~icache_mem_en;
    
    wire uart_we_valid = is_uart_data & mem_we;

    wire tx_ready;
    wire [7:0] uart_rx_data;
    wire uart_rx_ready;
    
    wire internal_txd;

    // 【117.65MHz 真机修复】UART 波特率分频的时钟假设必须 = 实际 clk_sys 频率。
    //   原硬编码 100_000_000 (100MHz 时代), 117.65MHz 下实际波特率
    //   117.65M/10416 = 11294 (比 9600 快 17.65%) → 评测接收位漂移 →
    //   boot banner 乱码 → WaitBoot timeout (真机 0 分, 特征: 部分字节
    //   正确、部分最高位置 1)。⚠️ 改 clock_gen 频率时必须同步改这里。
    //   【保险版 2026-08-22】clock_gen 降 100MHz → SYS_FREQ=100_000_000。
    localparam SYS_FREQ = SIM ? 11_059_200 : 100_000_000;

    uart_tx #(
        .CLK_FREQ( SYS_FREQ )
    ) u_uart_tx (
        .clk(clk_sys), .rst(sys_rst),
        .data_in(mem_wdata[7:0]), .write_en(uart_we_valid), .tx_ready(tx_ready),
        .tx(internal_txd)
    );

    // UART 接收端读脉冲边沿检测
    reg uart_read_r;
    always @(posedge clk_sys or posedge sys_rst) begin
        if (sys_rst) begin
            uart_read_r <= 1'b0;
        end else begin
            uart_read_r <= is_uart_data && !mem_we;
        end
    end
    
    wire read_uart_data_pulse = (is_uart_data && !mem_we) && !uart_read_r;

    uart_rx #(
        .CLK_FREQ( SYS_FREQ )
    ) u_uart_rx (
        .clk(clk_sys), .rst(sys_rst),
        .rx(rxd), .read_en(read_uart_data_pulse),
        .rx_data(uart_rx_data), .rx_ready(uart_rx_ready)
    );

    wire [19:0] MUTE_LIMIT = SIM ? 20'd16 : 20'd1000;
    reg [19:0] mute_cnt;

    always @(posedge clk_sys or posedge sys_rst) begin
        if(sys_rst) mute_cnt <= 20'd0;
        else if(mute_cnt < MUTE_LIMIT) mute_cnt <= mute_cnt + 1'b1;
    end
    assign txd = (mute_cnt < MUTE_LIMIT) ? 1'b1 : internal_txd;

    // ==========================================================
    // SRAM 控制器信号判定 (已修复)
    // ==========================================================
    wire is_ext_ram = (paddr >= 32'h00400000 && paddr <= 32'h007FFFFF);
    
    // 提前声明 sram_ctrl_en 供后续门控使用
    wire sram_ctrl_en = mem_en & ~(is_uart_stat | is_uart_data); 

    // 【核心修复1】严格利用 sram_ctrl_en 门控写使能，防止写穿透
    wire sram_ctrl_we = sram_ctrl_en ? mem_we : 1'b0;

    // 【核心修复2】剥离虚拟地址高位，传入纯净的物理地址 paddr
    wire [31:0] sram_ctrl_addr = (is_uart_stat | is_uart_data) ? 32'h0 : paddr;

    wire [3:0]  sram_ctrl_be   = (is_uart_stat | is_uart_data) ? 4'b0 : mem_byte_sel;

    wire [31:0] sram_ctrl_rdata;

    // MMIO(UART) 排空义务已上移到 LSU: MMIO 访问前等 store 队列空 + 写缓冲空。
    // mem_rdata 已拆分为 mmio_rdata (UART) / 各控制器响应数据 (LSU)

    // ==========================================================
    // 双路 SRAM 控制器例化
    // ==========================================================
    wire base_en = sram_ctrl_en & ~is_ext_ram;
    wire ext_en  = sram_ctrl_en & is_ext_ram;

    wire [31:0] base_rdata, ext_rdata;
    wire base_stall, ext_stall;

    // ==========================================================
    // 【时序根治】icache 重填停顿定义 (在此处: base_stall/ext_stall 已声明)
    //   原 icache_stall_req 经 mem_addr 总线 mux (含 alu_resultm→MMIO/ExtRAM
    //   地址判定, 13 级逻辑) 进入 finish_refill→tag/valid/lru 写使能,
    //   构成 m1→tag_0/CE 关键路径族。重填期间总线归 icache 独占, 停顿只取决于
    //   重填自身地址对应的 SRAM 控制器 (miss_addr 寄存器 + req_word_offset
    //   状态位, 仅 3~4 级逻辑)。
    // ==========================================================
    wire [31:0] icache_paddr  = {3'b000, icache_mem_addr[28:0]};
    wire        icache_is_ext = (icache_paddr >= 32'h00400000) && (icache_paddr <= 32'h007FFFFF);
    wire        icache_refill_valid;
    assign icache_stall_req = icache_mem_en ? (icache_is_ext ? ext_stall : base_stall) : 1'b0;
    // 重填字响应有效: 控制器在 accept 拍锁存了"这次读属于 I-Cache"
    assign icache_refill_valid = icache_is_ext ? (ext_rsp_valid & ext_rsp_is_icache)
                                               : (base_rsp_valid & base_rsp_is_icache);
    wire base_wb_busy, ext_wb_busy;
    wire base_req_accept, ext_req_accept;
    wire base_rsp_valid, ext_rsp_valid;
    wire base_rsp_is_icache, ext_rsp_is_icache;

    // LSU 请求接受 / 响应合并
    //   接受: 只有 LSU 的请求被总线选中时才有效 (I-Cache 优先)
    //   响应: 控制器标记这次读的主人; Ext 命中由 ext_cache 直接响应
    wire base_rsp_data_ok = base_rsp_valid & ~base_rsp_is_icache;
    wire ext_rsp_data_ok  = ext_rsp_valid  & ~ext_rsp_is_icache;
    wire        cache_rsp_valid;
    wire [31:0] cache_rsp_data;
    wire        cache_cancel;
    wire        cache_on = CACHE_EN;
    assign lsu_req_accept = (base_req_accept | ext_req_accept) & ~icache_mem_en;
    assign lsu_rsp_valid  = base_rsp_data_ok | ext_rsp_data_ok |
                            (cache_on & cache_rsp_valid);
    assign lsu_rsp_ch     = ext_rsp_data_ok | (cache_on & cache_rsp_valid);
    assign lsu_rsp_data   = (cache_on & cache_rsp_valid) ? cache_rsp_data :
                            ext_rsp_data_ok             ? ext_rdata     :
                                                          base_rdata;

    // Ext 数据缓存: 投机读 + 命中撤销; 只有 Ext 的 LSU 数据访问经过它
    ext_cache u_ext_cache (
        .clk(clk_sys),
        .rst(sys_rst),
        .lsu_req_valid(lsu_req_valid),
        .lsu_req_we(lsu_req_we),
        .lsu_req_addr(lsu_req_addr),
        .lsu_req_accept(lsu_req_accept),
        .ext_rsp_valid(ext_rsp_data_ok),
        .ext_rsp_data(ext_rdata),
        .rspq_empty(lsu_rspq_empty),
        .cache_rsp_valid(cache_rsp_valid),
        .cache_rsp_data(cache_rsp_data),
        .cache_cancel(cache_cancel)
    );

    // ExtRAM 控制器输出经中间 wire 直连物理引脚
    wire [19:0] ext_ctrl_addr;
    wire        ext_ctrl_ce_n, ext_ctrl_oe_n, ext_ctrl_we_n;
    wire [3:0]  ext_ctrl_be_n;

    sram_controller #( .ADDR_WIDTH(20) ) base_ram_ctrl (
        .clk(clk_sys),              .rst(sys_rst),
        .mem_en(base_en),           .mem_we(sram_ctrl_we),
        .mem_addr(sram_ctrl_addr),  .mem_wdata(mem_wdata),
        .byte_sel(sram_ctrl_be),
        .mem_rdata(base_rdata),     .stall_req(base_stall),
        .wb_busy(base_wb_busy),

        .sram_addr(base_ram_addr),  .sram_data(base_ram_data),
        .sram_ce_n(base_ram_ce_n),  .sram_oe_n(base_ram_oe_n),
        .sram_we_n(base_ram_we_n),  .sram_be_n(base_ram_be_n),
        .req_accept(base_req_accept),
        .rsp_valid(base_rsp_valid),
        .req_is_icache(icache_mem_en),
        .rsp_is_icache(base_rsp_is_icache),
        .cancel(1'b0)
    );

    sram_controller #( .ADDR_WIDTH(20) ) ext_ram_ctrl (
        .clk(clk_sys),              .rst(sys_rst),
        .mem_en(ext_en),            .mem_we(sram_ctrl_we),
        .mem_addr(sram_ctrl_addr),  .mem_wdata(mem_wdata),
        .byte_sel(sram_ctrl_be),
        .mem_rdata(ext_rdata),      .stall_req(ext_stall),
        .wb_busy(ext_wb_busy),

        .sram_addr(ext_ctrl_addr),  .sram_data(ext_ram_data),
        .sram_ce_n(ext_ctrl_ce_n),  .sram_oe_n(ext_ctrl_oe_n),
        .sram_we_n(ext_ctrl_we_n),  .sram_be_n(ext_ctrl_be_n),
        .req_accept(ext_req_accept),
        .rsp_valid(ext_rsp_valid),
        .req_is_icache(icache_mem_en),
        .rsp_is_icache(ext_rsp_is_icache),
        .cancel(cache_on ? cache_cancel : 1'b0)
    );

    // ExtRAM 物理引脚直连控制器
    assign ext_ram_addr = ext_ctrl_addr;
    assign ext_ram_ce_n = ext_ctrl_ce_n;
    assign ext_ram_oe_n = ext_ctrl_oe_n;
    assign ext_ram_we_n = ext_ctrl_we_n;
    assign ext_ram_be_n = ext_ctrl_be_n;

    assign sram_ctrl_rdata = is_ext_ram ? ext_rdata : base_rdata;

    // ==========================================================
    // 未使用的端口与调试指示灯屏蔽
    // ==========================================================
    assign flash_ce_n   = 1'b1;
    assign flash_oe_n   = 1'b1;
    assign flash_we_n   = 1'b1;
    assign flash_rp_n   = 1'b1;
    assign flash_vpen   = 1'b1;
    assign flash_byte_n = 1'b1;
    
    assign video_clk    = 1'b0;
    assign video_hsync  = 1'b0;
    assign video_vsync  = 1'b0;
    assign video_de     = 1'b0;
    assign video_red    = 3'b0;
    assign video_green  = 3'b0;
    assign video_blue   = 2'b0;

endmodule
`default_nettype wire