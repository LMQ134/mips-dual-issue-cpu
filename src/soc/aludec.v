`timescale 1ns / 1ps

module aludec(
	input wire [5:0] funct, 
	input wire [3:0] aluop,
	output reg [4:0] alucontrol
);

	always @(*) begin
		case (aluop)
			4'b0000: alucontrol = 5'b00010; // add 
			4'b0001: alucontrol = 5'b00110; // sub 
			4'b0011: alucontrol = 5'b00001; // OR  
			4'b0100: alucontrol = 5'b00100; // lui 
			4'b0101: alucontrol = 5'b00000; // AND 
			4'b0110: alucontrol = 5'b00011; // XOR 
			
			4'b0111: alucontrol = 5'b00111; // slt  
			4'b1000: alucontrol = 5'b01110; // sltu 
			
			4'b1001: alucontrol = 5'b10000; // mul  
			
			default: case (funct)
				// --- 算术指令 ---
				6'b100000: alucontrol = 5'b00010; // add
				6'b100001: alucontrol = 5'b00010; // addu 
				6'b100010: alucontrol = 5'b00110; // sub
				6'b100011: alucontrol = 5'b00110; // subu
				
				// --- 逻辑指令 ---
				6'b100100: alucontrol = 5'b00000; // and
				6'b100101: alucontrol = 5'b00001; // or
				6'b100110: alucontrol = 5'b00011; // xor
				6'b100111: alucontrol = 5'b00101; // nor
				
				// --- 比较指令 ---
				6'b101010: alucontrol = 5'b00111; // slt  
				6'b101011: alucontrol = 5'b01110; // sltu 
                
				// --- 移位指令 ---
				6'b000000: alucontrol = 5'b01000; // sll  
				6'b000010: alucontrol = 5'b01001; // srl  
				6'b000011: alucontrol = 5'b01010; // sra  
				
				6'b000100: alucontrol = 5'b01011; // sllv 
				6'b000110: alucontrol = 5'b01100; // srlv 
				6'b000111: alucontrol = 5'b01101; // srav 
				
				// --- 乘除法与 HILO 协处理器操作 ---
				6'b011000: alucontrol = 5'b10000; // mult
				6'b011010: alucontrol = 5'b10011; // div  (有符号除法)
				6'b011011: alucontrol = 5'b10100; // divu (无符号除法)
				6'b010000: alucontrol = 5'b10001; // mfhi (HI → rd)
				6'b010010: alucontrol = 5'b10010; // mflo (LO → rd)
				
				default:   alucontrol = 5'b00000;
			endcase
		endcase
	end

endmodule