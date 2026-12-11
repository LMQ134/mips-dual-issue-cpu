// ============================================================
// Xilinx 原语与 IP 的 Verilator Lint Stub
// Vivado 综合时自动忽略（synthesis translate_off 保护）
// ============================================================

// synthesis translate_off
`ifndef SYNTHESIS

// ---- MMCM 时钟管理 ----
module MMCME2_BASE #(
    parameter BANDWIDTH          = "OPTIMIZED",
    parameter real CLKFBOUT_MULT_F  = 5.0,
    parameter real CLKIN1_PERIOD    = 0.0,
    parameter real CLKOUT0_DIVIDE_F = 1.0,
    parameter DIVCLK_DIVIDE      = 1
) (
    input  wire CLKIN1,
    input  wire CLKFBIN,
    input  wire RST,
    input  wire PWRDWN,
    output wire CLKFBOUT,
    output wire CLKOUT0,
    output wire LOCKED
);
endmodule

// ---- 全局时钟缓冲 ----
module BUFG (
    input  wire I,
    output wire O
);
    assign O = I;
endmodule

`endif
// synthesis translate_on
