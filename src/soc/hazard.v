`timescale 1ns / 1ps

// ============================================================
// hazard.v —— 重命名后的冒险/前递(按物理寄存器 prd 比较)
//   - RAT/PRF 在 datapath; 这里只做标签比较与停顿生成
//   - 没有 WAW: 每条指令写唯一 prd
//   - store 的 rt 若由紧邻 load 回填, 不停 D, 由 LSU 按 prs 标签回填
// ============================================================
module hazard(
    input wire clka, rst,

    input wire [5:0] prs1d, prs2d,   // D 级源 prs
    input wire [5:0] prs1e, prs2e,   // E 级源 prs
    input wire [5:0] prde,           // E 级 prd
    input wire [5:0] prdm,           // M 级 prd
    input wire [5:0] prdw,           // W 级 prd

    input wire branchd, jrd,
    input wire is_store_d,
    input wire is_load_like_e, is_load_like_m,
    input wire is_mul_e,
    input wire mdu_busy,
    input wire icache_miss,
    input wire busy_stall_d,
    input wire lsu_issue_stall,
    input wire waw_stall,

    output wire stallm,
    output wire [1:0] forwardae, forwardbe,
    output wire [1:0] forwardad, forwardbd,
    output wire stallf, stalld, flushe, stalle,
    output wire pc_en_early,
    output wire stall_noext
);

    // 1. 前递: 源 prs == M/W 的 prd
    // 【BUGFIX 2026-10-25】M 级是 load 时不能前递: M 级的 alu_result 是**地址**,
    //   数据要等响应写回。原实现只要 prd 相同就前递, 在"响应已到但流水线冻结、
    //   load 还卡在 M 级"的场景下会把地址喂给消费者 (随机回归 seed 820 复现)。
    //   load 的数据在响应写回后已在 PRF 里, 走默认读口即可。
    wire fwd_m_ok = ~is_load_like_m;
    assign forwardae = (prs1e != 6'd0) & (prs1e == prdm) ? 2'b10 :
                       (prs1e != 6'd0) & (prs1e == prdw) ? 2'b01 : 2'b00;
    assign forwardbe = (prs2e != 6'd0) & (prs2e == prdm) ? 2'b10 :
                       (prs2e != 6'd0) & (prs2e == prdw) ? 2'b01 : 2'b00;

    assign forwardad = (prs1d != 6'd0) & (prs1d == prdm) & fwd_m_ok ? 2'b10 :
                       (prs1d != 6'd0) & (prs1d == prdw) ? 2'b01 : 2'b00;
    assign forwardbd = (prs2d != 6'd0) & (prs2d == prdm) & fwd_m_ok ? 2'b10 :
                       (prs2d != 6'd0) & (prs2d == prdw) ? 2'b01 : 2'b00;

    // 2. 停顿探测
    // store 数据依赖紧邻 load: 不停 D, LSU 按 prs 标签回填;
    // store 基址(rs) 依赖 load 时仍要停。
    wire store_ld_forward = is_load_like_e & is_store_d & (prs2d != 6'd0) &
                            (prs2d == prde) & (prs1d != prde);
    wire lwstall = is_load_like_e & (
        ((prs1d != 6'd0) & (prs1d == prde)) |
        ((prs2d != 6'd0) & (prs2d == prde) & ~store_ld_forward));

    wire mulstall = is_mul_e & (prde != 6'd0) & (
        (prs1d == prde) | (prs2d == prde));

    wire branch_stall_ex  = branchd & (prde != 6'd0) &
                            ((prde == prs1d) | (prde == prs2d));
    wire branch_stall_mem = branchd & is_load_like_m & (prdm != 6'd0) &
                            ((prdm == prs1d) | (prdm == prs2d));

    wire jr_stall_ex  = jrd & (prde != 6'd0) & (prde == prs1d);
    wire jr_stall_mem = jrd & is_load_like_m & (prdm != 6'd0) & (prdm == prs1d);

    wire branch_jr_stall = branch_stall_ex | branch_stall_mem |
                           jr_stall_ex | jr_stall_mem;

    // 3. 停顿信号
    wire internal_stall = lwstall | branch_jr_stall | mulstall | busy_stall_d;

    (* keep = "true", max_fanout = "16" *) wire stall_noext_node =
        mdu_busy | internal_stall | waw_stall | lsu_issue_stall;
    assign stall_noext = stall_noext_node;

    (* keep = "true", max_fanout = "16" *) wire stallf_node = icache_miss | stall_noext_node;
    (* keep = "true", max_fanout = "16" *) wire stalld_node = icache_miss | stall_noext_node;

    assign stallf = stallf_node;
    assign stalld = stalld_node;

    (* keep = "true", max_fanout = "16" *) wire pc_en_early_node = ~stall_noext_node;
    assign pc_en_early = pc_en_early_node;

    (* max_fanout = "16" *) wire stalle_int = icache_miss | stall_noext_node;
    (* max_fanout = "16" *) wire stallm_int = icache_miss | mdu_busy |
                                              waw_stall | lsu_issue_stall;

    assign stalle = stalle_int;
    assign stallm = stallm_int;

    assign flushe = internal_stall & ~icache_miss & ~waw_stall & ~lsu_issue_stall;

`ifdef CPU_STAT
    integer s_lw, s_br, s_mul, s_busy, s_issue, s_mdu, s_waw, s_nostall;
    initial begin
        s_lw = 0; s_br = 0; s_mul = 0; s_busy = 0; s_issue = 0;
        s_mdu = 0; s_waw = 0; s_nostall = 0;
    end
    always @(posedge clka) begin
        if (!rst) begin
            if (lwstall)           s_lw     <= s_lw + 1;
            if (branch_jr_stall)   s_br     <= s_br + 1;
            if (mulstall)          s_mul    <= s_mul + 1;
            if (busy_stall_d)      s_busy   <= s_busy + 1;
            if (lsu_issue_stall)   s_issue  <= s_issue + 1;
            if (mdu_busy)          s_mdu    <= s_mdu + 1;
            if (waw_stall)         s_waw    <= s_waw + 1;
            if (!stall_noext_node && !icache_miss) s_nostall <= s_nostall + 1;
        end
    end
    final $display("HAZ_STAT lw=%0d branch=%0d mul=%0d busy_d=%0d lsu_issue=%0d mdu=%0d waw=%0d free=%0d",
                   s_lw, s_br, s_mul, s_busy, s_issue, s_mdu, s_waw, s_nostall);
`endif

endmodule
