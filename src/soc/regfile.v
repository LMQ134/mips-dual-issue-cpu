`timescale 1ns / 1ps

// ============================================================
// 48 项物理寄存器堆 (PRF) —— 配合 RAT/FLT 重命名
//   - 2 读口 (prs1/prs2), 2 写口 (W 级 prd / 解耦访存响应 prd)
//   - 物理 0 恒为 0 (RAT[0]=0, 写口永不写 0)
//   - 每个 prd 在生命周期内只写一次, 两个写口不会撞同一 prd
// ============================================================
module regfile(
    input  wire        clk,
    input  wire        we3,
    input  wire [5:0]  ra1, ra2, wa3,
    input  wire [31:0] wd3,
    input  wire        we_r,
    input  wire [5:0]  wa_r,
    input  wire [31:0] wd_r,
    output wire [31:0] rd1, rd2
);
    (* ram_style = "distributed" *) reg [31:0] rf[0:63];

    integer i;
    initial begin
        for (i = 0; i < 64; i = i + 1)
            rf[i] = 32'b0;
    end

    always @(posedge clk) begin
        if (we3 && wa3 != 6'b0)
            rf[wa3] <= wd3;
        if (we_r && wa_r != 6'b0)
            rf[wa_r] <= wd_r;
    end

    assign rd1 = (ra1 == 6'b0) ? 32'b0 : rf[ra1];
    assign rd2 = (ra2 == 6'b0) ? 32'b0 : rf[ra2];

endmodule
