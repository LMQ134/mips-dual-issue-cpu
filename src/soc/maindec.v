`timescale 1ns / 1ps

module maindec(
	input wire [5:0] op,

	output wire memtoreg, memwrite, jump,
	output wire branch, alusrc, bne,
	output wire regdst, regwrite, sign_ext, jal,
	output wire [3:0] aluop
);

	reg [13:0] controls;
	assign {regwrite, regdst, alusrc, branch, memwrite, memtoreg, jump, aluop, sign_ext, jal, bne} = controls;

	always @(*) begin
		case(op)
			6'b010000: controls <= 14'b00000000000000; // COP0
			6'b000000: controls <= 14'b11000000010000; // R-TYPE (aluop=0010)
			6'b100011: controls <= 14'b10100100000100; // LW
			6'b100001: controls <= 14'b10100100000100; // LH
			6'b100101: controls <= 14'b10100100000100; // LHU
			6'b101011: controls <= 14'b00101000000100; // SW
			6'b101000: controls <= 14'b00101000000100; // SB
			6'b101001: controls <= 14'b00101000000100; // SH
			6'b000100: controls <= 14'b00010000001100; // BEQ
			6'b001001: controls <= 14'b10100000000100; // ADDIU 
			6'b000101: controls <= 14'b00010000001101; // BNE
			6'b001000: controls <= 14'b10100000000100; // ADDI
			6'b000010: controls <= 14'b00000110000000; // J
			6'b100000: controls <= 14'b10100100000100; // LB 
			6'b001101: controls <= 14'b10100000011000; // ORI 
			6'b001100: controls <= 14'b10100000101000; // ANDI
			6'b001110: controls <= 14'b10100000110000; // XORI
			6'b000011: controls <= 14'b10000010000010; // JAL
			6'b001111: controls <= 14'b10100000100000; // LUI
			6'b100100: controls <= 14'b10100100000100; // LBU
			6'b011100: controls <= 14'b11000001001000; // MUL (SPECIAL2)
			
			// 👇 追加 C3 与 C2 随机池的核心 Opcode
			// SPECIAL2 (用于 MUL 指令，写寄存器 rd，分配独立 aluop=1001)
			6'b011100: controls <= 14'b11000001001000; 
			// BGTZ (大于0跳转)
			6'b000111: controls <= 14'b00010000001100; 
			// BLEZ (小于等于0跳转)
			6'b000110: controls <= 14'b00010000001100; 
			// REGIMM (包含 BGEZ 和 BLTZ)
			6'b000001: controls <= 14'b00010000001100;
			
			// === I 型比较指令 ===
			// SLTI (aluop=0111，符号扩展)
			6'b001010: controls <= 14'b10100000111100; 
			// SLTIU (aluop=1000，符号扩展，无符号比较)
			6'b001011: controls <= 14'b10100001000100; 

			default:   controls <= 14'b00000000000000;
		endcase
	end

endmodule