`timescale 1ns / 1ps

module uart_rx #(
    parameter CLK_FREQ = 50_000_000, // 系统时钟 (50MHz)
    parameter BAUD_RATE = 9600       // ✅ 从 115200 改为 9600
)(
    input  wire       clk,
    input  wire       rst,
    input  wire       rx,          // 物理 RXD 接收引脚
    input  wire       read_en,     // CPU 读取串口数据使能 (当访存读取 0xBF000000 时拉高一拍)
    
    output reg  [7:0] rx_data,     // 接收到的 8 位字符数据
    output reg        rx_ready     // 接收数据有效状态位 (1: 有新数据可读，CPU读取后自动清零)
);

    // 计算波特率分频系数
    localparam BAUD_DIV = CLK_FREQ / BAUD_RATE;
    localparam HALF_DIV = BAUD_DIV / 2;

    // 状态机定义
    localparam IDLE  = 2'b00;
    localparam START = 2'b01;
    localparam DATA  = 2'b10;
    localparam STOP  = 2'b11;

    reg [1:0]  state;
    reg [15:0] baud_cnt;
    reg [2:0]  bit_cnt;
    reg [7:0]  shift_reg;

    // =======================================================
    // 消除亚稳态的双拍同步器 (极其关键的 FPGA 异步信号处理规范)
    // =======================================================
    reg rx_sync1, rx_sync2;
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            rx_sync1 <= 1'b1;
            rx_sync2 <= 1'b1;
        end else begin
            rx_sync1 <= rx;
            rx_sync2 <= rx_sync1;
        end
    end

    // =======================================================
    // 核心接收状态机
    // =======================================================
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            state     <= IDLE;
            baud_cnt  <= 16'd0;
            bit_cnt   <= 3'd0;
            shift_reg <= 8'd0;
            rx_data   <= 8'd0;
            rx_ready  <= 1'b0;
        end else begin
            // 握手机制：当 CPU 读取接收数据寄存器时，自动清零“数据就绪”标志
            if (read_en) begin
                rx_ready <= 1'b0;
            end

            case (state)
                IDLE: begin
                    baud_cnt <= 16'd0;
                    bit_cnt  <= 3'd0;
                    // 检测到起始位的下降沿
                    if (rx_sync2 == 1'b0) begin
                        state <= START;
                    end
                end

                START: begin
                    // 延时半个波特率周期，定位到起始位的正中间进行核对
                    if (baud_cnt == HALF_DIV - 1) begin
                        baud_cnt <= 16'd0;
                        // 再次确认采样点处仍然是低电平 (完美过滤瞬态毛刺噪声)
                        if (rx_sync2 == 1'b0) begin
                            state <= DATA;
                        end else begin
                            state <= IDLE;
                        end
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end

                DATA: begin
                    // 每次延时一个完整的波特率周期，保证在数据位的中点进行采样
                    if (baud_cnt == BAUD_DIV - 1) begin
                        baud_cnt  <= 16'd0;
                        // 采样当前位并移入最高位 (标准 UART 为 LSB 优先发送，因此向右挤压)
                        shift_reg <= {rx_sync2, shift_reg[7:1]};
                        
                        if (bit_cnt == 3'd7) begin
                            state <= STOP;
                        end else begin
                            bit_cnt <= bit_cnt + 1'b1;
                        end
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end

                STOP: begin
                    // 延时等待停止位结束
                    if (baud_cnt == BAUD_DIV - 1) begin
                        baud_cnt <= 16'd0;
                        state    <= IDLE;
                        // 锁存最终的 8 位完整数据，并向 CPU 发出就绪通知
                        rx_data  <= shift_reg;
                        rx_ready <= 1'b1; 
                    end else begin
                        baud_cnt <= baud_cnt + 1'b1;
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule