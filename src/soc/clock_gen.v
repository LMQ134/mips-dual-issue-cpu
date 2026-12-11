`timescale 1ns / 1ps

module clock_gen #(
    parameter SIM = 0  // 1=仿真直通, 0=FPGA MMCM
)(
    input  wire clk_50M,
    input  wire clk_11M0592,
    input  wire rst,
    output wire clk_sys,
    output wire locked
);

    generate
        if (SIM) begin : sim_mode
            // 仿真：11.0592MHz 直通
            assign clk_sys = clk_11M0592;
            assign locked  = ~rst;
        end else begin : fpga_mode
            wire clk_fb_unbuf;
            wire clk_fb;
            wire clk_sys_unbuf;

            // 50MHz → VCO=1000MHz(×20) → /9.0 = 111.111MHz
            // 【除法指令降频】加 div/divu 状态机后 117.65MHz WNS -0.392
            //   (族B: PC→hit→stall→w1 CE, 布线主导 6.56ns/8.70ns)。
            //   9.000 = 111.11MHz 放宽 0.5ns → WNS ≈ +0.1~0.5。
            //   频率代价 5.6%, 换来硬件除法 (取模类题提速 5 倍), 净收益大。
            //   UART 波特率分频依赖 SYS_FREQ (thinpad_top), 必须同步改!
            // 【保险版降频 2026-08-22】9.000ns 下 WNS 仅 +0.084 (余量 84ps),
            //   换板/温度/seed 风险大 → 决赛保险版降到 10.000 = 100.000MHz:
            //   余量 ≥1ns, 频率代价 -10% (Matrix ~501ms / Crypto ~289ms)。
            MMCME2_BASE #(
                .BANDWIDTH("OPTIMIZED"),
                .CLKFBOUT_MULT_F(20.0),    ///倍频系数
                .CLKIN1_PERIOD(20.000),
                .CLKOUT0_DIVIDE_F(10.000),  ///频率改这里，分频系数
                .DIVCLK_DIVIDE(1)
            ) mmcm_inst (
                .CLKIN1   (clk_50M),
                .CLKFBIN  (clk_fb),         // 接入经过 BUFG 缓冲后的反馈时钟
                .CLKFBOUT (clk_fb_unbuf),   // 输出未缓冲的反馈时钟
                .CLKOUT0  (clk_sys_unbuf),
                .LOCKED   (locked),
                .PWRDWN   (1'b0),
                .RST      (rst)
            );

            // 系统时钟全局缓冲
            BUFG bufg_sys (
                .I (clk_sys_unbuf),
                .O (clk_sys)
            );

            // 【新增优化】反馈时钟全局缓冲，提升 MMCM 相位对齐精度与抗抖动能力
            BUFG bufg_fb (
                .I (clk_fb_unbuf),
                .O (clk_fb)
            );
        end
    endgenerate

endmodule