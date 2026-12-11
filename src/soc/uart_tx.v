`timescale 1ns / 1ps

module uart_tx #(
    parameter CLK_FREQ = 50_000_000, // 系统时钟 (50MHz)
    parameter BAUD_RATE = 9600       // ✅ 从 115200 改为 9600
)(
    input wire clk,
    input wire rst,
    
    // CPU 接口
    input wire [7:0] data_in,        // 要发送的 8 位字符 (如 ASCII 码)
    input wire write_en,             // 发送使能信号 (当写串口地址时拉高 1 拍)
    output wire tx_ready,            // 串口状态：1 表示空闲可发，0 表示正在发送
    
    // 物理引脚
    output reg tx                    // 连接到 FPGA 板子上的 TXD 引脚
);

    // 计算发送一个 bit 需要的时钟周期数 (50M / 115200 ≈ 434)
    localparam BAUD_DIV = CLK_FREQ / BAUD_RATE;

    // 状态机定义
    localparam IDLE  = 2'b00; // 空闲
    localparam START = 2'b01; // 发送起始位 (0)
    localparam DATA  = 2'b10; // 发送数据位 (8位)
    localparam STOP  = 2'b11; // 发送停止位 (1)

    reg [1:0] state;
    reg [15:0] baud_cnt; // 波特率计数器
    reg [2:0] bit_cnt;   // 数据位计数器 (0-7)
    reg [7:0] shift_reg; // 移位寄存器，用于把 8 位数据一位位挤出去

    // 只有在 IDLE 状态下才允许接收新的 CPU 写入
    assign tx_ready = (state == IDLE);

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            state     <= IDLE;
            tx        <= 1'b1; // 空闲时总线保持高电平
            baud_cnt  <= 16'd0;
            bit_cnt   <= 3'd0;
            shift_reg <= 8'd0;
        end else begin
            case (state)
                IDLE: begin
                    tx <= 1'b1;
                    if (write_en) begin
                        shift_reg <= data_in; // 锁存 CPU 写入的字符
                        state     <= START;
                        baud_cnt  <= 16'd0;
                    end
                end
                
                START: begin
                    tx <= 1'b0; // 拉低电平，产生起始位
                    if (baud_cnt == BAUD_DIV - 1) begin
                        baud_cnt <= 16'd0;
                        state    <= DATA;
                        bit_cnt  <= 3'd0;
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end
                
                DATA: begin
                    tx <= shift_reg[0]; // 从最低位 (LSB) 开始发送
                    if (baud_cnt == BAUD_DIV - 1) begin
                        baud_cnt  <= 16'd0;
                        shift_reg <= {1'b0, shift_reg[7:1]}; // 右移一位
                        if (bit_cnt == 3'd7) begin
                            state <= STOP; // 8 位发完了，进入停止位
                        end else begin
                            bit_cnt <= bit_cnt + 1'b1;
                        end
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end
                
                STOP: begin
                    tx <= 1'b1; // 拉高电平，产生停止位
                    if (baud_cnt == BAUD_DIV - 1) begin
                        baud_cnt <= 16'd0;
                        state    <= IDLE; // 发送结束，回到空闲
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end
            endcase
        end
    end


// synthesis translate_off
// 调试用：已关闭，改用 testbench 引脚采样
// always @(posedge clk) begin
//     if (write_en) begin
//         $write("%c", data_in);
//         $fflush();
//     end
// end
// synthesis translate_on

endmodule