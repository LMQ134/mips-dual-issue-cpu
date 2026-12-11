`timescale 1ns / 1ps

module alu(
    input  wire [31:0] a,
    input  wire [31:0] b,
    input  wire [4:0]  f,       // ALU 控制码 (alucontrol)
    
    output wire [31:0] y,       // 计算结果
    output wire        zero     // 零标志位
);

    // ==========================================
    // 1. 算术运算 (加法/减法复用同一个加法器结构)
    // ==========================================
    wire is_sub = (f == 5'b00110) | (f == 5'b00111) | (f == 5'b01110); // sub / slt / sltu 都需要做减法
    wire [31:0] b_mux = is_sub ? (~b + 1'b1) : b;
    wire [31:0] add_sub_res = a + b_mux;

    // SLT 逻辑优化：判断 a < b。
    // 如果符号相同，看减法结果的最高位；如果符号不同，看 a 的符号位
    wire a_sign = a[31];
    wire b_sign = b[31];
    wire res_sign = add_sub_res[31];
    wire slt_res = (a_sign == b_sign) ? res_sign : a_sign;

    // 【BUGFIX 2026-08-20】无符号比较 sltu: 符号不同时看 b 的符号位
    //   (有符号看 a: a<0<b → 真; 无符号看 b: a[31]=0,b[31]=1 → 真)。
    //   原版 alucontrol=01110 (sltu) 无 case 分支 → default=0 → sltu 恒假!
    //   gcc -O2 循环优化为递减+bne 恰好绕开, 手写汇编 isqrt 立即暴露。
    wire sltu_res = (a_sign == b_sign) ? res_sign : b_sign;

    // ==========================================
    // 2. 逻辑运算 (完全并行)
    // ==========================================
    wire [31:0] and_res = a & b;
    wire [31:0] or_res  = a | b;
    wire [31:0] xor_res = a ^ b;
    wire [31:0] nor_res = ~(a | b);
    wire [31:0] lui_res = {b[15:0], 16'b0};

    // ==========================================
    // 3. 移位运算 (完全并行)
    // ==========================================
    // 注意：移位器的逻辑深度仅次于乘法器，此处保持独立
    wire [4:0] shamt = a[4:0];
    wire [31:0] sll_res = b << shamt;
    wire [31:0] srl_res = b >> shamt;
    wire [31:0] sra_res = $signed(b) >>> shamt;

    // ==========================================
    // 4. 结果选择 (单级 MUX 扁平化)
    // ==========================================
    reg [31:0] y_reg;
    always @(*) begin
        case(f)
            5'b00010: y_reg = add_sub_res;       // add
            5'b00110: y_reg = add_sub_res;       // sub
            5'b00111: y_reg = {31'd0, slt_res};  // slt
            5'b01110: y_reg = {31'd0, sltu_res}; // sltu (无符号)

            5'b00000: y_reg = and_res;           // and
            5'b00001: y_reg = or_res;            // or
            5'b00011: y_reg = xor_res;           // xor
            5'b00101: y_reg = nor_res;           // nor
            5'b00100: y_reg = lui_res;           // lui

            5'b01000, 5'b01011: y_reg = sll_res; // sll
            5'b01001, 5'b01100: y_reg = srl_res; // srl
            5'b01010, 5'b01101: y_reg = sra_res; // sra
            
            default:  y_reg = 32'd0;
        endcase
    end

    assign y = y_reg;
    assign zero = (y_reg == 32'd0);

endmodule