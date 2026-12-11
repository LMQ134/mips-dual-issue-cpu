`timescale 1ns / 1ps

module sram_controller#(
    parameter ADDR_WIDTH = 20
)(
    input  wire                  clk,
    input  wire                  rst,

    // CPU 侧接口 (连接 Datapath / ICache)
    input  wire                  mem_en,
    input  wire                  mem_we,
    input  wire [31:0]           mem_addr,
    input  wire [31:0]           mem_wdata,
    input  wire [3:0]            byte_sel,
    output wire [31:0]           mem_rdata,
    output wire                  stall_req,
    output wire                  wb_busy,
    output wire                  req_accept,   // 新请求被接收的拍 (1 拍脉冲, MATRIX 识别器采样用)
    output wire                  rsp_valid,    // 读数据有效拍 (rd_hold2, 供解耦 LSU 采样)
    input  wire                  req_is_icache,// 本拍接受的读请求是否来自 I-Cache
    output wire                  rsp_is_icache,// 本次读响应的主人 (0=LSU 数据, 1=I-Cache 重填)
    input  wire                  cancel,       // Ext cache 命中: 撤销本次投机读

    // SRAM 侧物理接口 (连接 FPGA 引脚)
    output wire [ADDR_WIDTH-1:0] sram_addr,
    inout  wire [31:0]           sram_data,
    output wire                  sram_ce_n,
    output wire                  sram_oe_n,
    output wire                  sram_we_n,
    output wire [3:0]            sram_be_n
);

    // ==========================================
    // 1. 写缓冲寄存器 (Write Buffer)
    // ==========================================
    reg [31:0] wb_addr;
    reg [31:0] wb_wdata;
    reg [3:0]  wb_be;
    reg [31:0] rd_addr_q;   // 【解耦 LSU】accept 拍锁存读地址: 请求总线下一拍可投递下一条
    reg        rd_is_icache_q; // accept 拍锁存: 这次读是 I-Cache 重填还是 LSU 数据

    reg wb_active;
    reg wb_hold;   // 【新增】写入保持状态
    reg rd_active; // 读第 1 拍 (数据稳定中)
    reg rd_hold2;  // 【时序根治】读第 2 拍 (数据有效, 锁存拍):
                   //   原读 2 拍 (地址出→下拍锁存 = 20ns 窗) 对异步 SRAM 真机链路
                   //   (tAA 10ns + pad ~5-15ns ≈ 15-25ns) 处于边缘, 真机随机读错
                   //   (boot 乱码 / 装载 0x48 / 随机 0-50 分全源于此)。
                   //   3 拍读 = 30ns 窗,
                   //   余量 5ns+, 根治读毛刺。DMA/icache/CPU 均以 stall_req
                   //   同步锁存, 全自适应。

    // 仿真初值：与复位逻辑保持一致，避免仿真器初值 X 传播
    initial begin
        wb_active = 1'b0;
        wb_hold   = 1'b0;
        rd_active = 1'b0;
        rd_hold2  = 1'b0;
    end

    wire is_read_req  = mem_en & ~mem_we;
    wire is_write_req = mem_en & mem_we;

    // 新请求被接收的拍: 空闲态 (无写缓冲排空/无读进行中) 且来了请求
    assign req_accept = (is_read_req | is_write_req) & ~(wb_active | wb_hold | rd_active | rd_hold2);

    // ==========================================
    // 2. 状态机更新 (修复毛刺问题，使用 3 拍安全写入)
    // ==========================================
    always @(posedge clk) begin
        if (rst) begin
            wb_active <= 1'b0;
            wb_hold   <= 1'b0;
            rd_active <= 1'b0;
            rd_hold2  <= 1'b0;
        end else begin
            if (wb_hold) begin
                wb_hold <= 1'b0;       // 第 3 拍：Hold 结束，释放总线
            end else if (wb_active) begin
                wb_active <= 1'b0;
                wb_hold   <= 1'b1;     // 第 2 拍：进入 Hold 状态
            end else if (rd_hold2) begin
                rd_hold2 <= 1'b0;      // 读完成拍
            end else if (rd_active) begin
                if (cancel) begin
                    // Ext cache 命中: 撤销投机读, 不产生响应
                    rd_active <= 1'b0;
                    rd_hold2  <= 1'b0;
                end else begin
                    rd_active <= 1'b0;
                    rd_hold2  <= 1'b1; // 数据稳定第 2 拍 (30ns 窗锁存拍)
                end
            end else begin
                // 第 1 拍：空闲时锁存 CPU 请求
                if (is_write_req) begin
                    wb_addr   <= mem_addr;
                    wb_wdata  <= mem_wdata;
                    wb_be     <= byte_sel;
                    wb_active <= 1'b1; // 触发稳定写脉冲
                end else if (is_read_req) begin
                    rd_addr_q <= mem_addr;   // accept 拍锁存, 之后请求总线可换
                    rd_is_icache_q <= req_is_icache;
                    rd_active <= 1'b1;
                end
            end
        end
    end

    // ==========================================
    // 3. 核心阻塞逻辑 (CPU Stall)
    // R1：写缓冲——存储"接受即放行"，仅在排空中/读请求首拍阻塞。
    //  - 写请求且缓冲空闲：1 拍锁存进 wb_*，不阻塞，CPU 立即继续；
    //    控制器随后在 wb_active/wb_hold 期间后台排空 SRAM 写。
    //  - 排空中（wb_active|wb_hold）：新到的读/写都必须等待，保证
    //    写后读顺序与缓冲满时的正确性（无需地址比对）。
    //  - 读请求 3 拍（30ns 异步 SRAM 窗）：
    //      cycle0 请求+出地址 阻塞 (stall=1)
    //      cycle1 数据稳定中 阻塞 (stall=1)
    //      cycle2 数据有效    放行 (stall=0, 请求方此拍锁存 mem_rdata)
    // ==========================================
    assign stall_req =
        (wb_active | wb_hold) ? 1'b1 :                      // 排空中：阻塞一切新请求
        (is_read_req && !rd_active && !rd_hold2) ? 1'b1 :   // 读 cycle0：出地址
        (rd_active) ? 1'b1 :                                // 读 cycle1：数据稳定中
        (rd_hold2) ? 1'b0 :                                 // 读 cycle2：数据有效 (锁存拍)
        1'b0;                                               // 写请求空闲接收：不阻塞

    assign wb_busy = wb_active | wb_hold;
    assign rsp_valid = rd_hold2;
    assign rsp_is_icache = rd_hold2 & rd_is_icache_q;

    // ==========================================
    // 4. 物理引脚时序映射 (全面寄存器化保护)
    // ==========================================
    
    // 地址和数据在 active 和 hold 期间都严格使用寄存器输出，杜绝组合逻辑毛刺
    // 地址: 写缓冲 / 读地址锁存 / 当前请求 三级选择
    assign sram_addr = (wb_active | wb_hold) ? wb_addr[ADDR_WIDTH+1 : 2] :
                       (rd_active | rd_hold2)  ? rd_addr_q[ADDR_WIDTH+1 : 2] :
                                                  mem_addr[ADDR_WIDTH+1 : 2];
    
    // 仅在明确的写周期驱动数据总线
    assign sram_data = (wb_active | wb_hold) ? wb_wdata : 32'bz; 
    assign mem_rdata = sram_data;

    // 【核心修复】：写使能仅在稳定的 wb_active 期间拉低，避开任何 CPU 端的毛刺
    assign sram_we_n = ~wb_active; 
    
    // 芯片使能与读使能：避开组合逻辑打架 (读使能覆盖 3 拍: 请求/稳定/锁存)
    assign sram_ce_n = ~(mem_en | wb_active | wb_hold | rd_active | rd_hold2);
    assign sram_oe_n = ~( (is_read_req && !wb_active && !wb_hold && !rd_active && !rd_hold2) |
                          rd_active | rd_hold2 );
    
    // 字节掩码
    assign sram_be_n = (wb_active | wb_hold) ? ~wb_be : mem_en ? ~byte_sel : 4'b1111;

endmodule