`timescale 1ns / 1ps


module signext(
	input wire[15:0] a,
	input wire sign_ext,
	output wire[31:0] y
    );

// 如果 sign_ext 为 1，则复制符号位 a[15]；否则补 0
    assign y = sign_ext ? {{16{a[15]}}, a} : {16'b0, a};
	

endmodule
