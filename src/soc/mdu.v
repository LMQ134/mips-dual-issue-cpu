`timescale 1ns / 1ps

// ============================================================
// mdu_fast — 流水化 32×32 乘法器 + 多周期除法器 (div/divu)
// 乘法: E 级锁存输入, M 级组合乘法 (use_dsp), 结果 W 级写回
// 除法: E 级启动 32 轮恢复余数除法状态机 (每拍 1 轮),
//       busy 期间流水线全冻结 (hazard: stalle/stallm 含 mdu_busy),
//       div 指令停在 E 级, 完成后写入 HI/LO 寄存器,
//       mfhi/mflo 指令在 W 级把 HI/LO 写回通用寄存器。
// 指令: mul / div(有符号) / divu(无符号) / mfhi / mflo
// 除零: 商 = 0xFFFFFFFF, 余 = 被除数 (MIPS 未定义, 防御性一致)
// 时序: 状态机每拍仅 1 轮移位+比较+减 (3~4 级 LUT), 不进关键路径
// ============================================================
module mdu_fast(
    input  wire        clk,
    input  wire        rst,
    input  wire        op_en,
    input  wire [3:0]  op_code,
    input  wire [31:0] op_a,
    input  wire [31:0] op_b,
    output wire        busy,
    output wire [31:0] y,
    output wire [31:0] hi_out,   // HI 寄存器 (mfhi 读)
    output wire [31:0] lo_out    // LO 寄存器 (mflo 读)
);

    localparam MDU_MUL  = 4'b0001;
    localparam MDU_DIV  = 4'b0010;
    localparam MDU_DIVU = 4'b0011;

    reg [31:0] a_lat, b_lat;

    // 【时序修复 2026-08-20】乘法寄存器化: 原 a_lat*b_lat 在 M 级组合,
    //   y 直接连组合乘积, 且 M 级前递 (forward_data_m 的 is_mul_m 分支)
    //   把它接到所有前递消费端 → 组合路径穿越写回/前递直达 icache
    //   BRAM 地址 (CI WNS -1.724ns @111.11MHz, 13 级逻辑)。
    //   现在 E 级末锁存乘积 (mul_result_reg, DSP48E1 输出寄存器吸收),
    //   M 级起 y/前递/写回全部是寄存器路径。对外语义不变
    //   (结果仍 W 级写回; mulstall 1 拍仍够: 紧邻指令在 M 级拿寄存器值)。
    (* use_dsp = "yes" *) reg [31:0] mul_result_reg;
    always @(posedge clk) begin
        if (rst) begin
            mul_result_reg <= 32'd0;
        end else if (op_en && !div_run &&
                     (op_code == MDU_MUL || op_code == MDU_DIV || op_code == MDU_DIVU)) begin
            mul_result_reg <= op_a * op_b;   // E 级组合乘法 → DSP 输出寄存器
        end
    end

    // E 级末 (E->M 边沿) 锁存除法输入 (busy 期间不再更新)
    always @(posedge clk) begin
        if (rst) begin
            a_lat <= 32'd0;
            b_lat <= 32'd0;
        end else if (op_en && !div_run &&
                     (op_code == MDU_MUL || op_code == MDU_DIV || op_code == MDU_DIVU)) begin
            a_lat <= op_a;
            b_lat <= op_b;
        end
    end

    // 【BUGFIX 2026-08-19】op_code 锁存到 M 级 (op_code_m):
    //   原版 op_code 是常量 4'b0001; 除法引入动态 op_code 后, M 级时 E 级
    //   已是下一条指令 (op_code≠MUL), y 的 mux 会选 0 → mul 结果全丢
    //   (MATRIX/CRYPTONIGHT 真机全错)。现把 op_code 在 E->M 锁存,
    //   y 在 M 级用 op_code_m 选择, 功能与 y 恒输出 mul_result 等价,
    //   但保留 mux 结构 (布局接近原版, 避免 CI 时序恶化 WNS -0.160)。
    reg [3:0] op_code_m;
    always @(posedge clk) begin
        if (rst) op_code_m <= 4'b0;
        else if (op_en && !div_run &&
                 (op_code == MDU_MUL || op_code == MDU_DIV || op_code == MDU_DIVU))
            op_code_m <= op_code;
    end

    // ==========================================================
    // 除法状态机: 恢复余数除法, 每拍 1 轮, 共 32 轮
    //   不变式: 每轮后 rem < div_b, 商逐位移入 quot
    // ==========================================================
    reg        div_run;          // 状态机运行中
    reg        div_req;          // 本指令已启动过除法 (防 E 级冻结期间重复启动)
    reg        div_just_done;    // 【BUGFIX】完成后的过渡拍: 解冻后 E 级才离开 divu
    reg [4:0]  div_cnt;          // 剩余轮数 31..0
    reg [31:0] rem, quot;        // 余数/商 工作寄存器
    reg [31:0] div_a, div_b;     // 取绝对值后的被除数/除数
    reg        div_neg_a, div_neg_b;   // 有符号除法符号标志
    reg        div_signed;
    reg [31:0] hi_reg, lo_reg;   // HI/LO 寄存器 (mfhi/mflo 读)

    // 启动: E 级 div/divu 且本指令尚未启动过
    wire div_start = op_en && (op_code == MDU_DIV || op_code == MDU_DIVU) && !div_run && !div_req;
    // busy 提前到启动拍生效 (让 div 指令停稳在 E 级)
    assign busy = div_start | div_run;

    // 本轮新值 (组合): rem_ext = rem 左移 1 位并入被除数最高位 (33 位)
    wire [32:0] rem_ext = {rem, div_a[31]};
    wire [32:0] b_ext   = {1'b0, div_b};
    wire        qbit    = (rem_ext >= b_ext);
    wire [32:0] diff    = rem_ext - b_ext;
    wire [31:0] rem_new = qbit ? diff[31:0] : rem_ext[31:0];
    wire [31:0] quot_new = {quot[30:0], qbit};

    always @(posedge clk) begin
        if (rst) begin
            div_run    <= 1'b0;
            div_req    <= 1'b0;
            div_just_done <= 1'b0;
            div_cnt    <= 5'd0;
            rem        <= 32'd0;
            quot       <= 32'd0;
            div_a      <= 32'd0;
            div_b      <= 32'd0;
            div_neg_a  <= 1'b0;
            div_neg_b  <= 1'b0;
            div_signed <= 1'b0;
            hi_reg     <= 32'd0;
            lo_reg     <= 32'd0;
        end else if (div_start) begin
            // ---- 启动: 取绝对值 + 除零检查 ----
            div_req    <= 1'b1;
            div_just_done <= 1'b0;
            div_signed <= (op_code == MDU_DIV);
            if (op_code == MDU_DIV) begin
                div_neg_a <= op_a[31];
                div_neg_b <= op_b[31];
                div_a     <= op_a[31] ? (~op_a + 32'd1) : op_a;
                div_b     <= op_b[31] ? (~op_b + 32'd1) : op_b;
            end else begin
                div_neg_a <= 1'b0;
                div_neg_b <= 1'b0;
                div_a     <= op_a;
                div_b     <= op_b;
            end
            if (op_b == 32'd0) begin   // 除零: 商 0xFFFFFFFF, 余 = 被除数
                div_run <= 1'b0;
                lo_reg  <= 32'hFFFFFFFF;
                hi_reg  <= op_a;
            end else begin
                div_run <= 1'b1;
                div_cnt <= 5'd31;
                rem     <= 32'd0;
                quot    <= 32'd0;
            end
        end else if (div_run) begin
            // ---- 每拍 1 轮 ----
            div_a <= div_a << 1;
            if (div_cnt == 5'd0) begin
                // 第 32 轮 + 完成: 符号调整, 写 HI/LO
                // 【BUGFIX 2026-08-20】连续 divu 修复: 完成拍保持 div_req=1
                //   (防下一拍 E 级残留 divu 重复启动), 置 div_just_done;
                //   下一拍 busy=0 解冻 (E 级 divu 流出到 M), 再清 div_req。
                //   原版 div_req 残留到 "E 级非 div 指令" 才清, 连续两条 divu
                //   (isprime 试除循环) 时第二条的 div_start 被抑制 → 不启动,
                //   mfhi 读到旧余数。 (直接完成拍清 0 会导致残留 divu 重启动死循环)
                div_run    <= 1'b0;
                div_req    <= 1'b1;
                div_just_done <= 1'b1;
                if (div_signed) begin
                    lo_reg <= (div_neg_a ^ div_neg_b) ? (~quot_new + 32'd1) : quot_new;
                    hi_reg <= div_neg_a ? (~rem_new + 32'd1) : rem_new;
                end else begin
                    lo_reg <= quot_new;
                    hi_reg <= rem_new;
                end
            end else begin
                rem     <= rem_new;
                quot    <= quot_new;
                div_cnt <= div_cnt - 1;
            end
        end else if (div_just_done) begin
            // 过渡拍: E 级 divu 已流出, 现在可安全清 div_req (下一条 divu 正常启动)
            div_just_done <= 1'b0;
            div_req       <= 1'b0;
        end else if (op_en) begin
            // E 级指令已不是 div/divu → 清除启动标志
            div_req <= 1'b0;
        end
    end

    // 不阻塞流水线 (MUL-use 停顿由 hazard 的 mulstall 处理; 除法由 busy 冻结)
    //
    // 【BUGFIX 2026-10-25】乘积不能只留一个"最新值"寄存器:
    //   流水线冻结时 (icache 重填 / lsu_issue_stall), 卡在 M 级的 mul 会一直
    //   读 mul_result_reg, 而此时 E 级的**下一条 mul** 每拍都在重写它 →
    //   背靠背两条独立 mul 时, 第一条的结果被第二条覆盖 (mul2.s 可复现)。
    //   改为组合输出本拍 E 级的乘积, 由数据通路的 E→M 寄存器吸收
    //   (Vivado 会把 DSP 输出寄存器就近推断到这个沿上, 时序与原来等价)。
    assign y       = (op_code == MDU_MUL) ? (op_a * op_b) : 32'd0;
    assign hi_out  = hi_reg;
    assign lo_out  = lo_reg;

endmodule
