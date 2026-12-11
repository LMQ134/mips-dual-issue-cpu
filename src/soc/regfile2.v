`timescale 1ns / 1ps

// ============================================================
// 48 项物理寄存器堆 (PRF) —— 双发射版本
//   - 4 读口: lane0 (prs1/prs2) + lane1 (prs1/prs2)
//   - 3 写口: lane0 W / lane1 W / 解耦访存响应
//   - 物理 0 恒为 0 (RAT[0]=0, 写口永不写 0)
//   - 每个 prd 生命周期内只写一次, 三个写口不会撞同一 prd
//   注: 3 写口超出分布式 RAM 能力 (LUTRAM 每块只有 1 个写口),
//       故用触发器数组; 48x32 = 1536 FF, 对 XC7A100T 可接受。
// ============================================================
module regfile2(
    input  wire        clk,
    input  wire        we3,
    input  wire [5:0]  ra1, ra2, ra3, ra4,
    input  wire [5:0]  wa3,
    input  wire [31:0] wd3,
    input  wire        we_b,
    input  wire [5:0]  wa_b,
    input  wire [31:0] wd_b,
    input  wire        we_r,
    input  wire [5:0]  wa_r,
    input  wire [31:0] wd_r,
    output wire [31:0] rd1, rd2, rd3, rd4
);
    (* ram_style = "registers" *) reg [31:0] rf[0:63];

    integer i;
    initial begin
        for (i = 0; i < 64; i = i + 1)
            rf[i] = 32'b0;
    end

    always @(posedge clk) begin
        if (we3 && wa3 != 6'b0)
            rf[wa3] <= wd3;
        if (we_b && wa_b != 6'b0)
            rf[wa_b] <= wd_b;
        if (we_r && wa_r != 6'b0)
            rf[wa_r] <= wd_r;
    end

    assign rd1 = (ra1 == 6'b0) ? 32'b0 : rf[ra1];
    assign rd2 = (ra2 == 6'b0) ? 32'b0 : rf[ra2];
    assign rd3 = (ra3 == 6'b0) ? 32'b0 : rf[ra3];
    assign rd4 = (ra4 == 6'b0) ? 32'b0 : rf[ra4];

endmodule
