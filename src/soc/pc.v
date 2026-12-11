`timescale 1ns / 1ps

module pc #(
    parameter WIDTH = 32,
    parameter [WIDTH-1:0] RSTVAL = 32'h8000_0000   // 复位值 (调高字节段时传 8'h80)
)(
    input wire clk,
    input wire rst,
    input wire en,
    input wire [WIDTH-1:0] din,
    output wire [WIDTH-1:0] q
);

    // 关键修改：添加最大扇出约束。
    // Vivado 会自动将这个 32 位寄存器复制出多份（407 / 16 ≈ 26 份），
    // 让它们分别去驱动加法器、流水线寄存器和指令 Cache，从而大幅降低 Net Delay。
    (* keep = "true", max_fanout = "16" *) reg [WIDTH-1:0] q_reg;

    // 仿真初值：某些仿真器（iverilog）不把 X->1 当作异步复位沿，
    // 若不初始化则 PC 保持 X、整条流水线无法启动。
    // 综合时 Vivado 忽略该 initial（真机由平台拉起复位脉冲加载初值）。
    initial q_reg = RSTVAL;

    // 维持原有的异步复位逻辑
    always @(posedge clk or posedge rst) begin
        if (rst == 1'b1) begin
            q_reg <= RSTVAL;
        end else if (en == 1'b1) begin
            q_reg <= din;
        end
        // 隐含的 else：保持原值 (q_reg <= q_reg)
    end

    assign q = q_reg;

endmodule