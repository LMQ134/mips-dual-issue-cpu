`timescale 1ns / 1ps
`default_nettype none
// ============================================================
// datapath2.v —— 双发射 + 四项整数乱序发射窗口 (NO_OOO 恢复顺序发射)
//
//   slot0 (lane0): 全功能 —— ALU / load / store / 分支 / 跳转 / MDU
//   slot1 (lane1): 仅普通 ALU 类指令(无访存/无分支/无跳转/无 mul/div/mfhi)
//                  且与 slot0 无数据依赖、不写同一目标寄存器
//
//   取指: 16B 行内 64 位读 -> 4 项取指队列(FQ) -> D 级动态组对
//   重命名: D 级同拍分配 0~2 项(FLT), RAT 双写
//   流水: E/M/W 双 lane 锁步推进; W 级双写口 + 响应写口 = PRF 3 写口
//
//   分支在 D 级解析(仅 lane0), 保留 MIPS 延迟槽:
//     a) 延迟槽与分支同拍成对发射 -> 队列清空, PC 直接跳目标
//     b) 延迟槽在队列里          -> 只留该条, PC 直接跳目标
//     c) 延迟槽还没取来          -> PC 先去 pc+4 取到它, 下一拍再跳
//        (redirect_pending)
//
//   与单发射 datapath 的差异仅限"多一条 lane + 取指队列", 所有
//   重命名/唤醒/旁路语义保持一致。
// ============================================================
module datapath2(
    input  wire        clk, rst,

    // ===== 取指 (来自 I-Cache) =====
    input  wire [31:0] instr,          // pc 处指令
    input  wire [31:0] instr1,         // 同拍 pc+4 处指令
    input  wire        instr1_ok,      // instr1 有效
    output wire [31:0] pc_out,
    output wire [31:0] next_pc,
    output wire [31:0] instrd,         // D 级 lane0 指令(观测/兼容)
    output wire        fetch_stall,    // 取指未被接受(送 I-Cache pipeline_stall)

    input  wire        icache_miss,    // I-Cache 未命中(全局冻结)
    input  wire [31:0] mem_rdata,      // MMIO 读数据

    // ===== 解耦访存 (LSU) =====
    output wire        lsu_req_valid,
    output wire        lsu_req_we,
    output wire [31:0] lsu_req_addr,
    output wire [31:0] lsu_req_wdata,
    output wire [3:0]  lsu_req_be,
    input  wire        lsu_req_accept,
    input  wire        lsu_rsp_valid,
    input  wire [31:0] lsu_rsp_data,
    input  wire        lsu_rsp_ch,
    output wire        lsu_rspq_empty,
    input  wire        wb_busy_base,
    input  wire        wb_busy_ext,
    input  wire        icache_bus_active,

    output wire [3:0]  byte_sel_m,
    output wire        stalle,
    output wire        stallm,
    output wire        stalld,
    output wire        stallf,
    output wire        flushe,
    output wire        stall_noext
);

    // ==========================================================
    // 0. 取指队列 + 取指 PC
    // ==========================================================
    localparam FQ_D = 4;

    reg [31:0] fq_pc [0:FQ_D-1];
    reg [31:0] fq_in [0:FQ_D-1];
    reg [2:0]  fq_cnt;

    wire [1:0] issue_index;
    wire [31:0] fq0_pc = fq_pc[issue_index];
    wire [31:0] fq0_in = fq_in[issue_index];
    wire [2:0] second_index = {1'b0,issue_index} + 3'd1;
    wire [31:0] fq1_pc = fq_pc[second_index];
    wire [31:0] fq1_in = fq_in[second_index];

    reg  [31:0] pc_f;
    reg  [31:0] redirect_pc;
    reg         redirect_pending;

    // ---- 分支目标缓存 BTB: 8 项直接映射, "记录过的跳转预测为跳" ----
    //   目的: 消除循环回边每轮的取指气泡(跳转拍取不到目标指令)。
    //   预测在取指级做, 出错时仍由 D 级解析走原来的冲刷/重定向通路。
    localparam BTB_N = 8;
    reg [26:0] btb_tag [0:BTB_N-1];
    reg [31:0] btb_tgt [0:BTB_N-1];
    reg        btb_v   [0:BTB_N-1];
    reg        pred_valid;
    reg [31:0] pred_pc;
    reg        ds_pend;              // 预测跳转后还没取回延迟槽
    reg [31:0] ds_tgt;
    integer bi;

    assign pc_out = pc_f;

    // D 级发射/跳转决策 (下面各段产生, 此处先用 wire 声明)
    wire        d_issue0, d_issue1;
    wire        d_redirect;
    wire [31:0] d_pc0;
    wire [31:0] d_target;

    // ---- 队列次态(组合) ----
    reg [2:0]  fq_n;              // 队列条目数(Vivado 不允许块内声明)
    reg [31:0] tpc [0:FQ_D-1];
    reg [31:0] tin [0:FQ_D-1];
    reg [2:0]  tn;
    reg [2:0]  fq_cnt_n;
    reg [31:0] fq_pc_n [0:FQ_D-1];
    reg [31:0] fq_in_n [0:FQ_D-1];
    reg        fq_push1, fq_push2;

    wire [31:0] pc_f1 = pc_f + 32'd4;
    wire btb0_raw = btb_v[pc_f[4:2]] && (btb_tag[pc_f[4:2]] == pc_f[31:5]);
    wire btb1_raw = instr1_ok && btb_v[pc_f1[4:2]] && (btb_tag[pc_f1[4:2]] == pc_f1[31:5]);
`ifdef NOPRED
    wire btb0_hit = 1'b0;
    wire btb1_hit = 1'b0;
`else
    wire btb0_hit = btb0_raw && !ds_pend && !redirect_pending;
    wire btb1_hit = btb1_raw && !ds_pend && !redirect_pending;
`endif
    // 补取延迟槽那一拍只能取 1 条: 否则会把错误路径的 pc+8 一起压进队列
    wire push_second = instr1_ok && !redirect_pending && !ds_pend &&
                       (btb0_hit | ~btb1_hit);
    wire pred_jump = btb0_hit && fq_push1;
    wire ds_jump   = ds_pend && fq_push1;

    // 取指是否被接受
    wire fetch_valid  = ~icache_miss;
    wire fq_blk_pend  = redirect_pending && ((fq_cnt != 3'd0) || d_issue0);
    // 跳转拍取到的是错误路径指令, 不能压进队列
    wire fq_push_en   = fetch_valid && !fq_blk_pend && !d_redirect;

    integer kfq;
    always @(*) begin
        fq_n = 3'd0;
        for (kfq = 0; kfq < FQ_D; kfq = kfq + 1) begin
            tpc[kfq] = 32'd0;
            tin[kfq] = 32'd0;
        end
        // 1) 弹出本拍发射的项
        for (kfq = 0; kfq < FQ_D; kfq = kfq + 1) begin
            if (kfq < fq_cnt) begin
                if (!((kfq == issue_index && d_issue0) || (kfq == second_index && d_issue1))) begin
                    tpc[fq_n] = fq_pc[kfq];
                    tin[fq_n] = fq_in[kfq];
                    fq_n = fq_n + 1;
                end
            end
        end
        // 2) 分支/跳转: 只保留延迟槽(若有)
        if (d_redirect) begin
            if (fq_n > 3'd0 && tpc[0] == (d_pc0 + 32'd4)) fq_n = 3'd1;
            else                                        fq_n = 3'd0;
        end
        // 3) 压入本拍取到的 1~2 条
        fq_push1 = 1'b0;
        fq_push2 = 1'b0;
        if (fq_push_en && fq_n <= (FQ_D - 1)) begin
            tpc[fq_n] = pc_f;  tin[fq_n] = instr;  fq_n = fq_n + 1;  fq_push1 = 1'b1;
            if (push_second && fq_n <= (FQ_D - 1)) begin
                tpc[fq_n] = pc_f + 32'd4;  tin[fq_n] = instr1;  fq_n = fq_n + 1;  fq_push2 = 1'b1;
            end
        end
        fq_cnt_n = fq_n;
        for (kfq = 0; kfq < FQ_D; kfq = kfq + 1) begin
            fq_pc_n[kfq] = tpc[kfq];
            fq_in_n[kfq] = tin[kfq];
        end
    end

    // ---- 取指 PC 次态 ----
    // 分支: 延迟槽已在队列(或与分支同拍发射) -> 直接跳
    //       否则 -> 去 pc+4 取延迟槽, 挂起跳转
    // d_pc0 是队首(分支自己), 延迟槽在队列第 2 项
    wire ds_in_fq   = d_valid1;                   // pc+4 已在队列里
    wire ds_paired  = d_issue1;                   // 且与分支同拍发射
    wire ds_avail   = ds_in_fq;
    wire pend_done  = redirect_pending && d_issue0 && (fq_cnt <= 3'd1);

    wire [31:0] pc_f_adv = pc_f + (fq_push2 ? 32'd8 : 32'd4);

    // 注意: 只在真正压进队列(fq_push1)时才推进取指 PC —— 队列满时
    //   fq_push_en 仍为 1 但压入被跳过, 若照样 +4/+8 会丢指令。
    wire [31:0] pc_f_nxt = d_redirect   ? (ds_avail ? d_target : d_pc0 + 32'd4) :
                           pend_done    ? redirect_pc :
                           pred_jump    ? (fq_push2 ? btb_tgt[pc_f[4:2]] : pc_f1) :
                           ds_jump      ? ds_tgt :
                           fq_push1     ? pc_f_adv :
                                          pc_f;
    assign fetch_stall = ~fq_push1;
    assign next_pc = pc_f_nxt;

    wire        pend_set = d_redirect && !ds_avail;
    wire redirect_pending_nxt = pend_done ? 1'b0 : (pend_set ? 1'b1 : redirect_pending);
    wire [31:0] redirect_pc_nxt = pend_set ? d_target : redirect_pc;

    // ==========================================================
    // 1. D 级解码 + 重命名
    // ==========================================================
    wire        d_valid0 = (fq_cnt >= 3'd1);
    wire        d_valid1 = (second_index < fq_cnt) && (fq1_pc == fq0_pc + 32'd4) &&
                          ((issue_index == 0) || window_pair_safe);
    wire [31:0] instr_d0 = d_valid0 ? fq0_in : 32'd0;
    wire [31:0] instr_d1 = d_issue1 ? fq1_in : 32'd0;
    wire [31:0] pc_d0 = fq0_pc;
    wire [31:0] pc_d1 = fq1_pc;
    assign instrd = instr_d0;

    // ---- lane0 解码 ----
    wire [5:0] op_d0 = instr_d0[31:26], fn_d0 = instr_d0[5:0];
    wire [4:0] rs_d0 = instr_d0[25:21], rt_d0 = instr_d0[20:16];
    wire [4:0] shamt_d0 = instr_d0[10:6];

    wire is_special_d0  = (op_d0 == 6'b000000);
    wire is_special2_d0 = (op_d0 == 6'b011100);
    wire is_rtype_d0    = is_special_d0 | is_special2_d0;
    wire is_jr_only_d0  = is_special_d0 && (fn_d0 == 6'b001000);
    wire is_div_d0      = is_special_d0 && ((fn_d0==6'b011010)||(fn_d0==6'b011011));
    wire is_mf_d0       = is_special_d0 && ((fn_d0==6'b010000)||(fn_d0==6'b010010));
    wire is_imm_alu_d0  = (op_d0==6'b001000)||(op_d0==6'b001001)||(op_d0==6'b001100)||
                          (op_d0==6'b001101)||(op_d0==6'b001110)||(op_d0==6'b001010)||
                          (op_d0==6'b001011);
    wire is_ld_d0       = (op_d0==6'b100011)||(op_d0==6'b100000)||(op_d0==6'b100100)||
                          (op_d0==6'b100001)||(op_d0==6'b100101);
    wire is_store_d0    = (op_d0==6'b101011)||(op_d0==6'b101000)||(op_d0==6'b101001);
    wire is_branch_d0   = (op_d0==6'b000100)||(op_d0==6'b000101)||(op_d0==6'b000001)||
                          (op_d0==6'b000110)||(op_d0==6'b000111);
    wire is_jump_d0     = (op_d0==6'b000010)||(op_d0==6'b000011);
    wire is_mul_d0      = is_special2_d0 && (fn_d0==6'b000010);
    wire is_mfhi_d0     = is_special_d0  && (fn_d0==6'b010000);
    wire is_mflo_d0     = is_special_d0  && (fn_d0==6'b010010);
    wire is_jalr_d0     = is_special_d0  && (fn_d0==6'b001001);
    wire is_imm_shift_d0 = is_special_d0 && ((fn_d0==6'b000000)||(fn_d0==6'b000010)||(fn_d0==6'b000011));
    wire is_lbu_d0 = (op_d0==6'b100100);
    wire is_lb_d0  = (op_d0==6'b100000);
    wire is_sb_d0  = (op_d0==6'b101000);
    wire is_sh_d0  = (op_d0==6'b101001);
    wire is_lh_d0  = (op_d0==6'b100001);
    wire is_lhu_d0 = (op_d0==6'b100101);
    wire jal_d0    = (op_d0==6'b000011);
    wire uses_rs_d0 = (is_rtype_d0 && !is_mf_d0) | is_imm_alu_d0 | is_ld_d0 |
                      is_store_d0 | is_branch_d0;
    wire uses_rt_d0 = (is_rtype_d0 && !is_mf_d0) | is_store_d0 |
                      (op_d0==6'b000100) | (op_d0==6'b000101) | (op_d0==6'b000001);
    wire writes_d0  = (is_rtype_d0 && !is_jr_only_d0 && !is_div_d0) |
                      is_imm_alu_d0 | is_ld_d0 | (op_d0==6'b001111) | (op_d0==6'b000011);
    wire [4:0] dst_d0 = (op_d0==6'b000011) ? 5'd31 :
                        is_rtype_d0 ? fq0_in[15:11] : fq0_in[20:16];

    // ---- lane1 解码 ----
    wire [5:0] op_d1 = fq1_in[31:26], fn_d1 = fq1_in[5:0];
    wire [4:0] rs_d1 = fq1_in[25:21], rt_d1 = fq1_in[20:16];
    wire [4:0] shamt_d1 = fq1_in[10:6];

    wire is_special_d1  = (op_d1 == 6'b000000);
    wire is_special2_d1 = (op_d1 == 6'b011100);
    wire is_rtype_d1    = is_special_d1 | is_special2_d1;
    wire is_jr_only_d1  = is_special_d1 && (fn_d1 == 6'b001000);
    wire is_div_d1      = is_special_d1 && ((fn_d1==6'b011010)||(fn_d1==6'b011011));
    wire is_mf_d1       = is_special_d1 && ((fn_d1==6'b010000)||(fn_d1==6'b010010));
    wire is_imm_alu_d1  = (op_d1==6'b001000)||(op_d1==6'b001001)||(op_d1==6'b001100)||
                          (op_d1==6'b001101)||(op_d1==6'b001110)||(op_d1==6'b001010)||
                          (op_d1==6'b001011);
    wire is_ld_d1       = (op_d1==6'b100011)||(op_d1==6'b100000)||(op_d1==6'b100100)||
                          (op_d1==6'b100001)||(op_d1==6'b100101);
    wire is_store_d1    = (op_d1==6'b101011)||(op_d1==6'b101000)||(op_d1==6'b101001);
    wire is_branch_d1   = (op_d1==6'b000100)||(op_d1==6'b000101)||(op_d1==6'b000001)||
                          (op_d1==6'b000110)||(op_d1==6'b000111);
    wire is_jump_d1     = (op_d1==6'b000010)||(op_d1==6'b000011);
    wire is_mul_d1      = is_special2_d1 && (fn_d1==6'b000010);
    wire is_mfhi_d1     = is_special_d1  && (fn_d1==6'b010000);
    wire is_mflo_d1     = is_special_d1  && (fn_d1==6'b010010);
    wire is_imm_shift_d1 = is_special_d1 && ((fn_d1==6'b000000)||(fn_d1==6'b000010)||(fn_d1==6'b000011));
    wire uses_rs_d1 = (is_rtype_d1 && !is_mf_d1) | is_imm_alu_d1 | is_ld_d1 |
                      is_store_d1 | is_branch_d1;
    wire uses_rt_d1 = (is_rtype_d1 && !is_mf_d1) | is_store_d1 |
                      (op_d1==6'b000100) | (op_d1==6'b000101) | (op_d1==6'b000001);
    wire writes_d1  = (is_rtype_d1 && !is_jr_only_d1 && !is_div_d1) |
                      is_imm_alu_d1 | is_ld_d1 | (op_d1==6'b001111) | (op_d1==6'b000011);
    wire [4:0] dst_d1 = (op_d1==6'b000011) ? 5'd31 :
                        is_rtype_d1 ? fq1_in[15:11] : fq1_in[20:16];

    // ---- RAT + 物理寄存器空闲位图 ----
    //   原 16 项 FLT 环形分配器在双发射下 head/tail/计数三者极易失配,
    //   一旦把仍在用的 prd 交出去就会静默写坏架构寄存器。改用 48 位位图:
    //   分配 = 取最低两个空闲位并清位, 释放 = 置位。同一 prd 不可能被
    //   同时分配两次, 结构上消除重复分配这一类错误。
    (* ram_style = "registers" *) reg [5:0] RAT[0:31];
    reg [47:0] free_bm;
    integer ri;

    initial begin
        for (ri = 0; ri < 32; ri = ri + 1) RAT[ri] = ri[5:0];
        free_bm = 48'hFFFF_0000_0000;      // prd 32..47 空闲
    end

    wire [5:0] prs1_d0 = RAT[rs_d0];
    wire [5:0] prs2_d0 = RAT[rt_d0];
    wire [5:0] prs1_d1 = RAT[rs_d1];
    wire [5:0] prs2_d1 = RAT[rt_d1];

    // 本拍最低的两个空闲物理寄存器
    reg [5:0] a0, a1;
    reg       v0, v1;
    integer kbm;
    always @(*) begin
        a0 = 6'd0; v0 = 1'b0;
        for (kbm = 47; kbm >= 0; kbm = kbm - 1)
            if (free_bm[kbm]) begin a0 = kbm[5:0]; v0 = 1'b1; end
        a1 = 6'd0; v1 = 1'b0;
        for (kbm = 47; kbm >= 0; kbm = kbm - 1)
            if (free_bm[kbm] && !(v0 && (kbm[5:0] == a0)))
                begin a1 = kbm[5:0]; v1 = 1'b1; end
    end

    // want = 想写寄存器; need = 本拍真的要分配(已发射)。
    //   注意: 空闲判定只能用 want + d_issue0, 不能用 need1 —— 否则
    //   need1 → flt_ok1 → pair_ok_d → d_issue1 → need1 构成组合环。
    wire want0 = writes_d0 & (dst_d0 != 5'd0);
    wire want1 = writes_d1 & (dst_d1 != 5'd0);
    wire need0 = d_issue0 & want0;
    wire need1 = d_issue1 & want1;
    wire ren0  = need0;
    wire ren1  = need1;
    wire [5:0] alloc1     = need0 ? a1 : a0;
    wire [5:0] prd_d0     = need0 ? a0 : 6'd0;
    wire [5:0] prd_d1     = need1 ? alloc1 : 6'd0;
    // 只有真正发射(并已分配)的指令才携带 old_prd, 否则停顿时会被误当释放
    wire [5:0] old_prd_d0 = need0 ? RAT[dst_d0] : 6'd0;
    wire [5:0] old_prd_d1 = need1 ? RAT[dst_d1] : 6'd0;

    // store 数据依赖紧邻 load: 由 LSU 按标签回填, D 级不停
    // 【BUGFIX 2026-10-26】响应本拍到达时数据已可用, 不必挂标签
    wire store_tag_d0 = is_store_d0 & (prs2_d0 != 6'd0) &
                        memtorege0 & (prd_e0 == prs2_d0) & ~rsp_hit_b;
    wire store_tag_e0;
    wire store_tag_m0;

    // ---- 发射/配对 ----
    wire [47:0] busy_out;
    wire [5:0]  resp_rd, resp_old_prd, prd_w0, prd_w1;
    wire        resp_we;
    wire [31:0] resp_data;
    wire [47:0] busy_clear_mask = (resp_we && resp_rd != 6'd0) ?
                                  ~(48'b1 << resp_rd) : 48'hFFFFFFFFFFFF;
    wire [47:0] busy_d = busy_out & busy_clear_mask;

    wire [5:0] prd_e0, prd_e1, prd_m0, prd_m1, old_prd_w0, old_prd_w1;
    wire [5:0] old_prd_m0, old_prd_m1, old_prd_e0, old_prd_e1, prs2_m0;
    wire [31:0] alu_resultm0;

    // 前一拍(此刻在 E 级)的生产者只能是 lane0 的 load / mul
    wire        is_load_e0 = memtorege0;
    wire        is_mul_e0;

    // Age-ordered window selection precedes rename. No RAT update occurs for
    // an unissued entry, so WAR and WAW are checked against all older entries.
    wire [31:0] window_busy, window_branch_busy;
    genvar wr;
    generate for (wr=0; wr<32; wr=wr+1) begin: window_readiness
        assign window_busy[wr] = (wr != 0) &&
            (busy_d[RAT[wr]] || ((is_load_e0 || is_mul_e0) &&
                                  (prd_e0 != 0) && (RAT[wr] == prd_e0)));
        assign window_branch_busy[wr] = window_busy[wr] || ((wr != 0) &&
            (((prd_e0 != 0) && (RAT[wr] == prd_e0)) ||
             ((prd_e1 != 0) && (RAT[wr] == prd_e1))));
    end endgenerate
    wire [1:0] window_index;
    wire [3:0] window_bypass_safe;
    wire window_pair_safe = (second_index < 4) && window_bypass_safe[second_index];
    issue_window issue_select(
        .instructions({fq_in[3],fq_in[2],fq_in[1],fq_in[0]}), .count(fq_cnt),
        .source_busy(window_busy), .branch_busy(window_branch_busy), .select_index(window_index), .bypass_safe(window_bypass_safe)
    );
`ifdef NO_OOO
    assign issue_index = 2'd0;
`else
    assign issue_index = window_index;
`endif

    wire [5:0] prs2_e0;

    // The old destination must have completed before completion-time freeing
    // can be used safely (a late load must never target a recycled PRF slot).
    wire dst_busy0 = want0 && window_busy[dst_d0];
    wire dst_busy1 = want1 && window_busy[dst_d1];

    // lane0 自身冒险
    wire lwstall0  = is_load_e0 & (((prs1_d0 != 6'd0) && (prs1_d0 == prd_e0)) |
                   ((prs2_d0 != 6'd0) && (prs2_d0 == prd_e0) && ~store_tag_d0));
    wire mulstall0 = is_mul_e0 & (prd_e0 != 6'd0) &
                     ((prs1_d0 == prd_e0) | (prs2_d0 == prd_e0));
    wire src_busy0 = (uses_rs_d0 && (prs1_d0 != 6'd0) && busy_d[prs1_d0]) |
                     (uses_rt_d0 && (prs2_d0 != 6'd0) && busy_d[prs2_d0] & ~store_tag_d0);
    wire flt_ok0   = !want0 || v0;

    // lane1 配对条件
    wire slot1_simple = !(is_branch_d1 | is_jump_d1 | is_jr_only_d1 |
                          (is_special_d1 && (fn_d1 == 6'b001001)) |
                          is_ld_d1 | is_store_d1 | is_mul_d1 | is_div_d1 |
                          is_mfhi_d1 | is_mflo_d1);
    wire dep01    = (writes_d0 && (dst_d0 != 5'd0)) &&
                    ((uses_rs_d1 && (rs_d1 == dst_d0)) ||
                     (uses_rt_d1 && (rt_d1 == dst_d0)));
    wire same_dst = writes_d0 && writes_d1 && (dst_d0 != 5'd0) && (dst_d0 == dst_d1);
    wire lwstall1 = is_load_e0 & (((prs1_d1 != 6'd0) && (prs1_d1 == prd_e0)) |
                                  ((prs2_d1 != 6'd0) && (prs2_d1 == prd_e0)));
    wire mulstall1 = is_mul_e0 & (prd_e0 != 6'd0) &
                     ((prs1_d1 == prd_e0) | (prs2_d1 == prd_e0));
    // 配对时对 slot1 用**未清位**的忙表: 即使响应正好在本拍到达也不配对,
    //   让这条指令下一拍作为 slot0 从 PRF 取值 (响应已在上一沿写回)。
    //   否则 slot1 在 D 级可能取到旧值, 而 E 级又被更新的前递覆盖, 两拍不一致。
    wire src_busy1 = (uses_rs_d1 && (prs1_d1 != 6'd0) && busy_out[prs1_d1]) |
                     (uses_rt_d1 && (prs2_d1 != 6'd0) && busy_out[prs2_d1]);
    wire flt_ok1   = !want1 || ((want0 & d_issue0) ? v1 : v0);

`ifdef NOPAIR
    wire pair_ok_d = 1'b0;
`else
    wire pair_ok_d = d_valid1 && slot1_simple && !dep01 && !same_dst &&
                     !lwstall1 && !mulstall1 && !src_busy1 && !dst_busy1 && flt_ok1;
`endif

    // ==========================================================
    // 2. 寄存器堆 + D 级前递
    // ==========================================================
    wire [31:0] rf_rd1, rf_rd2, rf_rd3, rf_rd4;
    wire        regfile_we3;
    wire [5:0]  regfile_wa3;
    wire [31:0] regfile_wd3, wv_mux0, alu_result_w1;
    wire        regfile_we_b;
    wire [5:0]  regfile_wa_b;
    wire [31:0] regfile_wd_b;

    // 应答写口

    regfile2 regfile(
        .clk(clk),
        .we3(regfile_we3), .ra1(prs1_d0), .ra2(prs2_d0),
        .ra3(prs1_d1), .ra4(prs2_d1),
        .wa3(regfile_wa3), .wd3(regfile_wd3),
        .we_b(regfile_we_b), .wa_b(regfile_wa_b), .wd_b(regfile_wd_b),
        .we_r(resp_we), .wa_r(resp_rd), .wd_r(resp_data),
        .rd1(rf_rd1), .rd2(rf_rd2), .rd3(rf_rd3), .rd4(rf_rd4)
    );

    // 前递源
    wire [31:0] forward_data_m0;    // lane0 M 级写回值
    wire [31:0] alu_result_m1;      // lane1 M 级 ALU 结果
    wire [31:0] wd3;                // lane0 W 级写回值 (≡ wv_mux0)

    // 【BUGFIX 2026-10-25】M 级是 load 时, alu_resultm 是地址而不是数据,
    //   不能前递 (响应写回后 PRF 里已有数据, 走默认读口)。v1 同样修复。
    wire fwd_m0_ok = ~memtoregm0;

    // lane0 D 级源
    wire m0h1 = (prs1_d0 != 6'd0) && (prs1_d0 == prd_m0) && fwd_m0_ok;
    wire m1h1 = (prs1_d0 != 6'd0) && (prs1_d0 == prd_m1);
    wire w0h1 = (prs1_d0 != 6'd0) && (prs1_d0 == prd_w0);
    wire wh1  = (prs1_d0 != 6'd0) && (prs1_d0 == prd_w1);
    wire [31:0] rd1d0 = m0h1 ? forward_data_m0 :
                        m1h1 ? alu_result_m1   :
                        w0h1 ? wv_mux0         :
                        wh1  ? alu_result_w1   : rf_rd1;

    wire m0h2 = (prs2_d0 != 6'd0) && (prs2_d0 == prd_m0) && fwd_m0_ok;
    wire m1h2 = (prs2_d0 != 6'd0) && (prs2_d0 == prd_m1);
    wire w0h2 = (prs2_d0 != 6'd0) && (prs2_d0 == prd_w0);
    wire wh2  = (prs2_d0 != 6'd0) && (prs2_d0 == prd_w1);
    wire [31:0] rd2d0 = m0h2 ? forward_data_m0 :
                        m1h2 ? alu_result_m1   :
                        w0h2 ? wv_mux0         :
                        wh2  ? alu_result_w1   : rf_rd2;

    // lane1 D 级源
    wire m0h3 = (prs1_d1 != 6'd0) && (prs1_d1 == prd_m0) && fwd_m0_ok;
    wire m1h3 = (prs1_d1 != 6'd0) && (prs1_d1 == prd_m1);
    wire w0h3 = (prs1_d1 != 6'd0) && (prs1_d1 == prd_w0);
    wire wh3  = (prs1_d1 != 6'd0) && (prs1_d1 == prd_w1);
    wire [31:0] rd1d1 = m0h3 ? forward_data_m0 :
                        m1h3 ? alu_result_m1   :
                        w0h3 ? wv_mux0         :
                        wh3  ? alu_result_w1   : rf_rd3;

    wire m0h4 = (prs2_d1 != 6'd0) && (prs2_d1 == prd_m0) && fwd_m0_ok;
    wire m1h4 = (prs2_d1 != 6'd0) && (prs2_d1 == prd_m1);
    wire w0h4 = (prs2_d1 != 6'd0) && (prs2_d1 == prd_w0);
    wire wh4  = (prs2_d1 != 6'd0) && (prs2_d1 == prd_w1);
    wire [31:0] rd2d1 = m0h4 ? forward_data_m0 :
                        m1h4 ? alu_result_m1   :
                        w0h4 ? wv_mux0         :
                        wh4  ? alu_result_w1   : rf_rd4;

    // 响应同拍旁路(load 唤醒)
    wire rsp_hit_a = resp_we && (resp_rd == prs1_d0) && (prs1_d0 != 6'd0);
    wire rsp_hit_b = resp_we && (resp_rd == prs2_d0) && (prs2_d0 != 6'd0);
    wire rsp_hit_c = resp_we && (resp_rd == prs1_d1) && (prs1_d1 != 6'd0);
    wire rsp_hit_d = resp_we && (resp_rd == prs2_d1) && (prs2_d1 != 6'd0);
    wire [31:0] rd1d0_byp = rsp_hit_a ? resp_data : rd1d0;
    wire [31:0] rd2d0_byp = rsp_hit_b ? resp_data : rd2d0;
    wire [31:0] rd1d1_byp = rsp_hit_c ? resp_data : rd1d1;
    wire [31:0] rd2d1_byp = rsp_hit_d ? resp_data : rd2d1;

    // ==========================================================
    // 3. 分支解析 (D 级, 仅 lane0)
    // ==========================================================
    wire equald0 = (rd1d0_byp == rd2d0_byp);

    wire [31:0] imm_ext_d0, imm_sl2_d0, imm_ext_d1;
    signext se0(.a(instr_d0[15:0]), .sign_ext(sign_ext0), .y(imm_ext_d0));
    sl2 sl2_0(.a(imm_ext_d0), .y(imm_sl2_d0));
    signext se1(.a(fq1_in[15:0]), .sign_ext(sign_ext1), .y(imm_ext_d1));

    wire [31:0] pc_plus4d0 = pc_d0 + 32'd4;
    wire [31:0] pc_branch0 = pc_plus4d0 + imm_sl2_d0;
    wire [31:0] pc_jump0   = {pc_plus4d0[31:28], fq0_in[25:0], 2'b00};

    // 控制信号 (lane0 / lane1)
    wire pcsrc0, jump0, jr0, branch0;
    wire memtoregw0, memtorege0, memtoregm0, alusrc0, regdst0;
    wire regwritew0, regwritem0, memwritem0, regwritee0, memwritee0;
    wire [4:0] alucontrol0;
    wire jale0, jalw0, jalm0, mfhiw0, mflow0, mfhim0, mflom0;
    wire sign_ext0;

    wire memtoregw1, memtorege1, memtoregm1, alusrc1, regdst1;
    wire regwritew1, regwritem1, memwritem1, regwritee1, memwritee1;
    wire [4:0] alucontrol1;
    wire pcsrc1, jump1, jr1, branch1;
    wire jale1, jalw1, jalm1, mfhiw1, mflow1, mfhim1, mflom1;
    wire sign_ext1;

    assign d_issue0 = d_valid0 & ~stalld_all;
    assign d_issue1 = d_issue0 & pair_ok_d;
    assign d_pc0    = pc_d0;
    // 只有真正发射出去的分支/跳转才允许改 PC (停顿拍不能跳)。
    //   有 BTB 预测时: 预测对 -> 什么都不做(取指早已跳过去);
    //   预测错(猜跳实际不跳) -> 冲刷错误路径, 落到 pc+8。
    wire d_taken   = pcsrc0 | jump0 | jr0;
    wire pred_here = pred_valid && (pred_pc == d_pc0);
    wire d_mispred = d_issue0 & ~d_taken & pred_here;
    assign d_redirect = d_issue0 & ((d_taken & ~pred_here) | d_mispred);
    assign d_target = d_mispred ? (d_pc0 + 32'd8) :
                      jr0       ? rd1d0_byp :
                      jump0     ? pc_jump0  :
                                  pc_branch0;

    controller ctrl0(
        .op(instr_d0[31:26]), .funct(instr_d0[5:0]), .rs(rs_d0),
        .clka(clk), .rst(rst),
        .equald(equald0), .pcsrc(pcsrc0),
        .memtoregw(memtoregw0), .memtorege(memtorege0), .memtoregm(memtoregm0),
        .alusrce(alusrc0), .regdste(regdst0),
        .regwritew(regwritew0), .regwritem(regwritem0), .memwritem(memwritem0),
        .regwritee(regwritee0), .branch(branch0), .jump(jump0),
        .alucontrole(alucontrol0), .flushe(flushe),
        .stalle(stalle), .stalld(stalld), .stallm(stallm),
        .sign_ext(sign_ext0), .jale(jale0), .jalw(jalw0), .jalm(jalm0),
        .jr(jr0), .mfhiw(mfhiw0), .mflow(mflow0),
        .mfhim(mfhim0), .mflom(mflom0), .memwritee(memwritee0)
    );

    controller ctrl1(
        .op(instr_d1[31:26]), .funct(instr_d1[5:0]), .rs(rs_d1),
        .clka(clk), .rst(rst),
        .equald(1'b0), .pcsrc(pcsrc1),
        .memtoregw(memtoregw1), .memtorege(memtorege1), .memtoregm(memtoregm1),
        .alusrce(alusrc1), .regdste(regdst1),
        .regwritew(regwritew1), .regwritem(regwritem1), .memwritem(memwritem1),
        .regwritee(regwritee1), .branch(branch1), .jump(jump1),
        .alucontrole(alucontrol1), .flushe(flushe),
        .stalle(stalle), .stalld(stalld), .stallm(stallm),
        .sign_ext(sign_ext1), .jale(jale1), .jalw(jalw1), .jalm(jalm1),
        .jr(jr1), .mfhiw(mfhiw1), .mflow(mflow1),
        .mfhim(mfhim1), .mflom(mflom1), .memwritee(memwritee1)
    );

    // ==========================================================
    // 4. E 级
    // ==========================================================
    // ---- 前递选择 (E 级源 = 上拍 D 级源) ----
    wire [5:0] prs1_e1;

    wire [31:0] rd1e0, rd2e0, rd1e1, rd2e1, imm_extende0, imm_extende1;
    wire [31:0] pce0, pc_plus4e0;
    wire [5:0]  prs1_e0;
    wire [4:0]  shamte0, shamte1;
    wire        is_imm_shift_e0, is_imm_shift_e1;
    wire [5:0]  prs2_e1;

    wire e_m0_1 = (prs1_e0 != 6'd0) && (prs1_e0 == prd_m0);
    wire e_m1_1 = (prs1_e0 != 6'd0) && (prs1_e0 == prd_m1);
    wire e_w0_1 = (prs1_e0 != 6'd0) && (prs1_e0 == prd_w0);
    wire e_w1_1 = (prs1_e0 != 6'd0) && (prs1_e0 == prd_w1);
    wire [31:0] fwd_a0 = e_m0_1 ? forward_data_m0 :
                         e_m1_1 ? alu_result_m1   :
                         e_w0_1 ? wd3             :
                         e_w1_1 ? alu_result_w1   : rd1e0;

    wire e_m0_2 = (prs2_e0 != 6'd0) && (prs2_e0 == prd_m0);
    wire e_m1_2 = (prs2_e0 != 6'd0) && (prs2_e0 == prd_m1);
    wire e_w0_2 = (prs2_e0 != 6'd0) && (prs2_e0 == prd_w0);
    wire e_w1_2 = (prs2_e0 != 6'd0) && (prs2_e0 == prd_w1);
    wire [31:0] fwd_b0 = e_m0_2 ? forward_data_m0 :
                         e_m1_2 ? alu_result_m1   :
                         e_w0_2 ? wd3             :
                         e_w1_2 ? alu_result_w1   : rd2e0;

    wire e_m0_3 = (prs1_e1 != 6'd0) && (prs1_e1 == prd_m0);
    wire e_m1_3 = (prs1_e1 != 6'd0) && (prs1_e1 == prd_m1);
    wire e_w0_3 = (prs1_e1 != 6'd0) && (prs1_e1 == prd_w0);
    wire e_w1_3 = (prs1_e1 != 6'd0) && (prs1_e1 == prd_w1);
    wire [31:0] fwd_a1 = e_m0_3 ? forward_data_m0 :
                         e_m1_3 ? alu_result_m1   :
                         e_w0_3 ? wd3             :
                         e_w1_3 ? alu_result_w1   : rd1e1;

    wire e_m0_4 = (prs2_e1 != 6'd0) && (prs2_e1 == prd_m0);
    wire e_m1_4 = (prs2_e1 != 6'd0) && (prs2_e1 == prd_m1);
    wire e_w0_4 = (prs2_e1 != 6'd0) && (prs2_e1 == prd_w0);
    wire e_w1_4 = (prs2_e1 != 6'd0) && (prs2_e1 == prd_w1);
    wire [31:0] fwd_b1 = e_m0_4 ? forward_data_m0 :
                         e_m1_4 ? alu_result_m1   :
                         e_w0_4 ? wd3             :
                         e_w1_4 ? alu_result_w1   : rd2e1;

    // 【BUGFIX 2026-10-26】store 数据等响应时, 响应本拍才到 -> 直接用响应数据
    //   并撤销标签 (否则响应在 store 卡于 D/E 时已回写, 标签永远等不到)
    wire st_rsp_e0 = resp_we & store_tag_e0 & (prs2_e0 != 6'd0) & (resp_rd == prs2_e0);
    // 响应只来一拍, 而 store 可能在 E 级被冻结多拍 → 用粘滞标志记住"数据已到"
    reg        st_rsp_done;
    reg [31:0] st_rsp_data;
    always @(posedge clk) begin
        if (rst) st_rsp_done <= 1'b0;
        else if (st_rsp_e0) st_rsp_done <= 1'b1;
        else if (~stallm)   st_rsp_done <= 1'b0;    // E 级换指令
    end
    always @(posedge clk) if (st_rsp_e0) st_rsp_data <= resp_data;
    wire [31:0] fwd_b0_eff = st_rsp_e0   ? resp_data  :
                             st_rsp_done ? st_rsp_data : fwd_b0;

    wire [31:0] src_a0 = is_imm_shift_e0 ? {27'b0, shamte0} : fwd_a0;
    wire [31:0] src_b0 = alusrc0 ? imm_extende0 : fwd_b0;
    wire [31:0] src_a1 = is_imm_shift_e1 ? {27'b0, shamte1} : fwd_a1;
    wire [31:0] src_b1 = alusrc1 ? imm_extende1 : fwd_b1;

    wire [31:0] alu_result0, alu_result1;
    wire zero0, zero1;
    alu alu0(.a(src_a0), .b(src_b0), .f(alucontrol0), .y(alu_result0), .zero(zero0));
    alu alu1(.a(src_a1), .b(src_b1), .f(alucontrol1), .y(alu_result1), .zero(zero1));

    assign is_mul_e0  = (alucontrol0 == 5'b10000);
    wire is_mfhi_e0 = (alucontrol0 == 5'b10001);
    wire is_mflo_e0 = (alucontrol0 == 5'b10010);
    wire is_div_e0  = (alucontrol0 == 5'b10011);
    wire is_divu_e0 = (alucontrol0 == 5'b10100);

    wire mdu_op_en = is_mul_e0 | is_div_e0 | is_divu_e0;
    wire [3:0] mdu_op_code = is_mul_e0 ? 4'b0001 : (is_div_e0 ? 4'b0010 : 4'b0011);
    wire [31:0] mdu_result;
    wire mdu_busy;
    wire [31:0] mdu_hi, mdu_lo;

    wire [31:0] mdu_op_a = fwd_a0;
    wire [31:0] mdu_op_b = fwd_b0;

    mdu_fast mdu_inst(
        .clk(clk), .rst(rst),
        .op_en(mdu_op_en), .op_code(mdu_op_code),
        .op_a(mdu_op_a), .op_b(mdu_op_b),
        .busy(mdu_busy), .y(mdu_result),
        .hi_out(mdu_hi), .lo_out(mdu_lo)
    );

    wire [31:0] mfhi_m_val, mflo_m_val;
    flopenrc #(.WIDTH(32)) em_mfhi(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                   .d(mdu_hi), .q(mfhi_m_val));
    flopenrc #(.WIDTH(32)) em_mflo(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                   .d(mdu_lo), .q(mflo_m_val));

    // ==========================================================
    // 5. D->E 流水线寄存器
    // ==========================================================
    wire        is_sb_e0, is_sh_e0, is_lh_e0, is_lhu_e0, is_lbu_e0, is_lb_e0;
    wire        is_jalr_e0;

    flopenrc #(.WIDTH(32)) e_pc0  (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(pc_d0),       .q(pce0));
    flopenrc #(.WIDTH(32)) e_pc41 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(pc_plus4d0),  .q(pc_plus4e0));
    flopenrc #(.WIDTH(32)) e_rd10 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(rd1d0_byp),   .q(rd1e0));
    flopenrc #(.WIDTH(32)) e_rd20 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(rd2d0_byp),   .q(rd2e0));
    flopenrc #(.WIDTH(32)) e_imm0 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(imm_ext_d0),  .q(imm_extende0));
    flopenrc #(.WIDTH(5))  e_shm0 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(shamt_d0),    .q(shamte0));
    flopenrc #(.WIDTH(1))  e_shf0 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_imm_shift_d0), .q(is_imm_shift_e0));
    flopenrc #(.WIDTH(6))  e_prs10(.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(prs1_d0),     .q(prs1_e0));
    flopenrc #(.WIDTH(6))  e_prs20(.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(prs2_d0),     .q(prs2_e0));
    flopenrc #(.WIDTH(6))  e_prd0 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(prd_d0),      .q(prd_e0));
    flopenrc #(.WIDTH(6))  e_oldp0(.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(old_prd_d0),  .q(old_prd_e0));
    flopenrc #(.WIDTH(1))  e_sb0  (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_sb_d0),    .q(is_sb_e0));
    flopenrc #(.WIDTH(1))  e_sh0  (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_sh_d0),    .q(is_sh_e0));
    flopenrc #(.WIDTH(1))  e_lh0  (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_lh_d0),    .q(is_lh_e0));
    flopenrc #(.WIDTH(1))  e_lhu0 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_lhu_d0),   .q(is_lhu_e0));
    flopenrc #(.WIDTH(1))  e_lbu0 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_lbu_d0),   .q(is_lbu_e0));
    flopenrc #(.WIDTH(1))  e_lb0  (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_lb_d0),    .q(is_lb_e0));
    flopenrc #(.WIDTH(1))  e_jalr0(.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_jalr_d0),  .q(is_jalr_e0));

    // lane1 (仅 ALU)
    flopenrc #(.WIDTH(32)) e_rd11 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(rd1d1),       .q(rd1e1));
    flopenrc #(.WIDTH(32)) e_rd21 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(rd2d1),       .q(rd2e1));
    flopenrc #(.WIDTH(32)) e_imm1 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(imm_ext_d1),  .q(imm_extende1));
    flopenrc #(.WIDTH(5))  e_shm1 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(shamt_d1),    .q(shamte1));
    flopenrc #(.WIDTH(1))  e_shf1 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(is_imm_shift_d1), .q(is_imm_shift_e1));
    flopenrc #(.WIDTH(6))  e_prs11(.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(prs1_d1),     .q(prs1_e1));
    flopenrc #(.WIDTH(6))  e_prs21(.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(prs2_d1),     .q(prs2_e1));
    flopenrc #(.WIDTH(6))  e_prd1 (.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(prd_d1),      .q(prd_e1));
    flopenrc #(.WIDTH(6))  e_oldp1(.clk(clk), .rst(rst), .en(~stalld), .clear(flushe), .d(old_prd_d1),  .q(old_prd_e1));

    flopenrc #(.WIDTH(1)) d_stag0(.clk(clk), .rst(rst), .en(~stalld), .clear(flushe),
                                  .d(store_tag_d0), .q(store_tag_e0));

    // ==========================================================
    // 6. E 级 -> M 级
    // ==========================================================
    wire [31:0] pcm0;
    wire        is_sb_m0, is_sh_m0, is_lh_m0, is_lhu_m0, is_lbu_m0, is_lb_m0;
    wire        is_mul_m0;
    wire [31:0] rd2m_raw;
    wire [31:0] pc_return_m0;

    flopenrc #(.WIDTH(32)) m_pc0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(pce0), .q(pcm0));
    flopenrc #(.WIDTH(1))  m_sb0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_sb_e0),  .q(is_sb_m0));
    flopenrc #(.WIDTH(1))  m_sh0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_sh_e0),  .q(is_sh_m0));
    flopenrc #(.WIDTH(1))  m_lh0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lh_e0),  .q(is_lh_m0));
    flopenrc #(.WIDTH(1))  m_lhu0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lhu_e0), .q(is_lhu_m0));
    flopenrc #(.WIDTH(1))  m_lbu0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lbu_e0), .q(is_lbu_m0));
    flopenrc #(.WIDTH(1))  m_lb0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lb_e0),  .q(is_lb_m0));
    flopenrc #(.WIDTH(1))  m_mul0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_mul_e0), .q(is_mul_m0));
    flopenrc #(.WIDTH(6))  m_prd0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(prd_e0), .q(prd_m0));
    flopenrc #(.WIDTH(6))  m_old0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(old_prd_e0), .q(old_prd_m0));
    flopenrc #(.WIDTH(6))  m_prs20(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(prs2_e0), .q(prs2_m0));
    // 【BUGFIX】mul 的乘积在本级锁存(同 v1), 防背靠背 mul 覆盖
    flopenrc #(.WIDTH(32)) m_alu0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                  .d(is_mul_e0 ? mdu_result : alu_result0), .q(alu_resultm0));
    flopenrc #(.WIDTH(32)) m_pcr0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(pc_plus4e0 + 32'd4), .q(pc_return_m0));
    flopenrc #(.WIDTH(32)) m_wd0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(fwd_b0_eff), .q(rd2m_raw));
    flopenrc #(.WIDTH(1))  m_stg0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                  .d(store_tag_e0 & ~(st_rsp_e0 | st_rsp_done)), .q(store_tag_m0));

    // lane1: ALU 结果 + 标签
    flopenrc #(.WIDTH(32)) m_alu1(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(alu_result1), .q(alu_result_m1));
    flopenrc #(.WIDTH(6))  m_prd1(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(prd_e1), .q(prd_m1));
    flopenrc #(.WIDTH(6))  m_old1(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(old_prd_e1), .q(old_prd_m1));

    // ==========================================================
    // 7. M 级
    // ==========================================================
    // mul 的乘积已在 E→M 锁进 alu_resultm0 (见 m_alu0 的 d 端口)
    assign forward_data_m0 = mflom0 ? mflo_m_val :
                             mfhim0 ? mfhi_m_val :
                             jalm0  ? pc_return_m0 : alu_resultm0;

    wire [31:0] rd2m = is_sb_m0 ? {4{rd2m_raw[7:0]}} :
                       is_sh_m0 ? {2{rd2m_raw[15:0]}} :
                                  rd2m_raw;

    reg [3:0] byte_sel_reg;
    always @(*) begin
        if (is_sb_m0) begin
            case (alu_resultm0[1:0])
                2'b00: byte_sel_reg = 4'b0001;
                2'b01: byte_sel_reg = 4'b0010;
                2'b10: byte_sel_reg = 4'b0100;
                default: byte_sel_reg = 4'b1000;
            endcase
        end else if (is_sh_m0) begin
            if (alu_resultm0[1] == 1'b0) byte_sel_reg = 4'b0011;
            else                         byte_sel_reg = 4'b1100;
        end else begin
            byte_sel_reg = 4'b1111;
        end
    end
    assign byte_sel_m = byte_sel_reg;

    // ==========================================================
    // 8. M -> W 级
    // ==========================================================
    wire is_lb_w0, is_lh_w0, is_lhu_w0, is_lbu_w0;
    wire [31:0] pc_return_w0, alu_resultmw0, mem_rdataw0;

    flopenrc #(.WIDTH(1))  w_lb0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lb_m0),  .q(is_lb_w0));
    flopenrc #(.WIDTH(1))  w_lh0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lh_m0),  .q(is_lh_w0));
    flopenrc #(.WIDTH(1))  w_lhu0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lhu_m0), .q(is_lhu_w0));
    flopenrc #(.WIDTH(1))  w_lbu0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lbu_m0), .q(is_lbu_w0));
    flopenrc #(.WIDTH(32)) w_pc0 (.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(pc_return_m0), .q(pc_return_w0));

    wire [31:0] alu_resultm_mul0 = alu_resultm0;   // 乘积已在 E→M 锁存
    flopenrc #(.WIDTH(32)) w_alu0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(alu_resultm_mul0), .q(alu_resultmw0));
    flopenrc #(.WIDTH(6))  w_prd0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                  .d(memtoregm0 ? 6'd0 : prd_m0), .q(prd_w0));
    flopenrc #(.WIDTH(6))  w_old0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                  .d(memtoregm0 ? 6'd0 : old_prd_m0), .q(old_prd_w0));

    wire mem_rdata_has_x = (^mem_rdata) === 1'bx;
    wire [31:0] mem_rdata_safe = mem_rdata_has_x ? 32'h0 : mem_rdata;
    flopenrc #(.WIDTH(32)) w_rd0(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                 .d(mem_rdata_safe), .q(mem_rdataw0));

    wire [31:0] mfhi_w_val, mflo_w_val;
    flopenrc #(.WIDTH(32)) w_mfhi(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                  .d(mfhi_m_val), .q(mfhi_w_val));
    flopenrc #(.WIDTH(32)) w_mflo(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                  .d(mflo_m_val), .q(mflo_w_val));

    // lane1 -> W  (数据必须同样打一拍, 否则写回的是下一拍的 M 级结果)
    wire [31:0] alu_resultw1;
    flopenrc #(.WIDTH(32)) w_alu1(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0),
                                  .d(alu_result_m1), .q(alu_resultw1));
    flopenrc #(.WIDTH(6))  w_prd1(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(prd_m1), .q(prd_w1));
    flopenrc #(.WIDTH(6))  w_old1(.clk(clk), .rst(rst), .en(~stallm), .clear(1'b0), .d(old_prd_m1), .q(old_prd_w1));

    // ==========================================================
    // 9. W 级写回
    // ==========================================================
    reg [7:0] extracted_byte;
    always @(*) begin
        case (alu_resultmw0[1:0])
            2'b00: extracted_byte = mem_rdataw0[7:0];
            2'b01: extracted_byte = mem_rdataw0[15:8];
            2'b10: extracted_byte = mem_rdataw0[23:16];
            default: extracted_byte = mem_rdataw0[31:24];
        endcase
    end

    reg [15:0] extracted_halfword;
    always @(*) begin
        if (alu_resultmw0[1] == 1'b0) extracted_halfword = mem_rdataw0[15:0];
        else                          extracted_halfword = mem_rdataw0[31:16];
    end

    wire [31:0] wv_lbu = {24'b0, extracted_byte};
    wire [31:0] wv_lb  = {{24{extracted_byte[7]}}, extracted_byte};
    wire [31:0] wv_lhu = {16'b0, extracted_halfword};
    wire [31:0] wv_lh  = {{16{extracted_halfword[15]}}, extracted_halfword};

    wire wcase_jal = jalw0;
    wire wcase_alu = ~jalw0 & ~memtoregw0;
    wire wcase_ld  = ~jalw0 & memtoregw0 & ~(is_lbu_w0 | is_lb_w0 | is_lhu_w0 | is_lh_w0);
    wire wcase_lbu = ~jalw0 & memtoregw0 & is_lbu_w0;
    wire wcase_lb  = ~jalw0 & memtoregw0 & is_lb_w0;
    wire wcase_lhu = ~jalw0 & memtoregw0 & is_lhu_w0;
    wire wcase_lh  = ~jalw0 & memtoregw0 & is_lh_w0;

    assign wv_mux0 = mfhiw0 ? mfhi_w_val :
                     mflow0 ? mflo_w_val :
                     wcase_jal ? pc_return_w0 :
                     wcase_alu ? alu_resultmw0 :
                     wcase_ld  ? mem_rdataw0 :
                     wcase_lbu ? wv_lbu :
                     wcase_lb  ? wv_lb  :
                     wcase_lhu ? wv_lhu :
                                 wv_lh;

    assign wd3 = wv_mux0;

    wire [31:0] final_mem_data = is_lbu_w0 ? wv_lbu :
                                 is_lb_w0  ? wv_lb  :
                                 is_lhu_w0 ? wv_lhu :
                                 is_lh_w0  ? wv_lh  :
                                             mem_rdataw0;
    wire [31:0] wd3_tmp;
    mux2 #(.WIDTH(32)) mux_wd(.d0(alu_resultmw0), .d1(final_mem_data), .s(memtoregw0), .y(wd3_tmp));
    wire [31:0] wd3_full = mfhiw0 ? mfhi_w_val :
                           mflow0 ? mflo_w_val :
                           jalw0  ? pc_return_w0 : wd3_tmp;

    assign regfile_we3  = regwritew0 & ~memtoregw0 & (prd_w0 != 6'd0);
    assign regfile_wa3  = prd_w0;
    assign regfile_wd3  = wd3_full;

    assign regfile_we_b = regwritew1 & (prd_w1 != 6'd0);
    assign regfile_wa_b = prd_w1;
    assign regfile_wd_b = alu_result_w1;
    assign alu_result_w1 = alu_resultw1;

    // ---- RAT / FLT 更新 ----
    // 只有真正分配过物理寄存器(prd != 0)的指令才归还旧寄存器
    wire free_w0 = regwritew0 & ~memtoregw0 & (prd_w0 != 6'd0) & (old_prd_w0 != 6'd0);
    wire free_w1 = regwritew1 & (prd_w1 != 6'd0) & (old_prd_w1 != 6'd0);
    wire free_r  = resp_we & (resp_old_prd != 6'd0);
    wire free_w0_fire = free_w0 & ~stallm;
    wire free_w1_fire = free_w1 & ~stallm;
    always @(posedge clk) begin
        if (rst) begin
            for (ri = 0; ri < 32; ri = ri + 1) RAT[ri] <= ri[5:0];
            free_bm <= 48'hFFFF_0000_0000;
        end else begin
            if (ren0) RAT[dst_d0] <= prd_d0;
            if (ren1) RAT[dst_d1] <= prd_d1;
            // 先释放后分配: 同拍同一位时以"分配"为准, 不会把已发出的 prd 又置回空闲
            if (free_w0_fire && (old_prd_w0 != 6'd0)) free_bm[old_prd_w0] <= 1'b1;
            if (free_w1_fire && (old_prd_w1 != 6'd0)) free_bm[old_prd_w1] <= 1'b1;
            if (free_r      && (resp_old_prd != 6'd0)) free_bm[resp_old_prd] <= 1'b1;
            if (ren0) free_bm[prd_d0] <= 1'b0;
            if (ren1) free_bm[prd_d1] <= 1'b0;
        end
    end

    // ==========================================================
    // 10. 解耦访存 LSU + 忙位记分牌
    // ==========================================================
    wire issue_valid_m = memtoregm0 | memwritem0;
    wire [2:0] issue_ld_type = is_lb_m0 ? 3'd1 : is_lbu_m0 ? 3'd2 :
                               is_lh_m0 ? 3'd3 : is_lhu_m0 ? 3'd4 : 3'd0;
    wire [1:0] issue_st_size = is_sb_m0 ? 2'd1 : is_sh_m0 ? 2'd2 : 2'd0;
    wire       lsu_issue_stall;

    lsu lsu_inst(
        .clk(clk), .rst(rst),
        .issue_valid(issue_valid_m),
        .issue_we(memwritem0),
        .issue_addr(alu_resultm0),
        .issue_wdata(rd2m),
        .issue_be(byte_sel_m),
        .issue_rd(memwritem0 ? prs2_m0 : prd_m0),
        .issue_old_prd(old_prd_m0),
        .issue_ld_type(issue_ld_type),
        .issue_st_size(issue_st_size),
        .issue_store_tag(store_tag_m0),
        .m_advance(~stallm),
        .resp_we(resp_we), .resp_rd(resp_rd),
        .resp_old_prd(resp_old_prd), .resp_data(resp_data),
        .busy_out(busy_out),
        .sram_req_valid(lsu_req_valid), .sram_req_we(lsu_req_we),
        .sram_req_addr(lsu_req_addr), .sram_req_wdata(lsu_req_wdata),
        .sram_req_be(lsu_req_be),
        .sram_req_accept(lsu_req_accept),
        .sram_rsp_valid(lsu_rsp_valid), .sram_rsp_data(lsu_rsp_data),
        .sram_rsp_ch(lsu_rsp_ch),
        .rspq_empty(lsu_rspq_empty),
        .mmio_rdata(mem_rdata),
        .wb_busy_base(wb_busy_base), .wb_busy_ext(wb_busy_ext),
        .icache_bus_active(icache_bus_active),
        .issue_stall(lsu_issue_stall)
    );

    // ==========================================================
    // 11. 停顿
    // ==========================================================
    // 分支/jr 的操作数必须在本拍(D)就绪
    wire branch_use0 = branch0 & (uses_rs_d0 | uses_rt_d0);
    wire jr_use0     = jr0;
    wire br_stall_e0 = (branch_use0 | jr_use0) & (prd_e0 != 6'd0) &
                       ((prd_e0 == prs1_d0) | ((branch_use0) && (prd_e0 == prs2_d0)));
    wire br_stall_e1 = (branch_use0 | jr_use0) & (prd_e1 != 6'd0) &
                       ((prd_e1 == prs1_d0) | ((branch_use0) && (prd_e1 == prs2_d0)));

    wire internal_stall = lwstall0 | mulstall0 | br_stall_e0 | br_stall_e1 |
                          src_busy0 | dst_busy0 | flt_ok0_n;

    wire flt_ok0_n = !flt_ok0;

    wire stall_noext_int = mdu_busy | internal_stall | lsu_issue_stall;

    (* keep = "true", max_fanout = "16" *) wire stall_noext_node = stall_noext_int;
    assign stall_noext = stall_noext_node;

    (* keep = "true", max_fanout = "16" *) wire stallf_node = icache_miss | stall_noext_node;
    (* keep = "true", max_fanout = "16" *) wire stalld_node = icache_miss | stall_noext_node;
    assign stallf  = stallf_node;
    assign stalld  = stalld_node;
    wire stalld_all = stalld_node;

    wire stalle_int = icache_miss | stall_noext_node;
    wire stallm_int = icache_miss | mdu_busy | lsu_issue_stall;
    assign stalle = stalle_int;
    assign stallm = stallm_int;

    assign flushe = internal_stall & ~icache_miss & ~lsu_issue_stall;

`ifdef STORETRACE
    always @(posedge clk) if (!rst && (store_tag_e0 || memwritem0))
        $display("[%0t] ST:E tagE=%b prs2E=%0d storeM=%b rsp=%b/%0d st_rsp=%b capv=%b",
                 $time, store_tag_e0, prs2_e0, memwritem0, resp_we, resp_rd, st_rsp_e0, lsu_inst.st_cap_v);
    always @(posedge clk) if (!rst && d_issue0 && is_store_d0)
        $display("[%0t] ST:D prs2=%0d tag=%b mtE=%b prdE=%0d | Mtag=%b",
                 $time, prs2_d0, store_tag_d0, memtorege0, prd_e0, store_tag_m0);
`endif

`ifdef CPU_STAT
    // 双发射效率分解(仅仿真): 每拍到底浪费在哪
    integer c_cyc, c_iss0, c_iss1, c_empty, c_miss, c_mdu, c_lsu, c_haz;
    integer c_ooo_bypass, c_ooo_opportunity;
    initial begin c_ooo_bypass=0; c_ooo_opportunity=0; end
    always @(posedge clk) if (!rst) begin
        if (d_issue0 && issue_index != 0) c_ooo_bypass <= c_ooo_bypass + 1;
        if (window_index != 0) c_ooo_opportunity <= c_ooo_opportunity + 1;
    end
    final $display("OOO_STAT bypass=%0d candidate_cycles=%0d", c_ooo_bypass, c_ooo_opportunity);
    integer c_np_no2, c_np_mem, c_np_dep, c_np_busy, c_np_other;
    integer c_hz_busy, c_hz_lw, c_hz_mul, c_hz_br;
    initial begin
        c_cyc = 0; c_iss0 = 0; c_iss1 = 0; c_empty = 0; c_miss = 0;
        c_mdu = 0; c_lsu = 0; c_haz = 0;
        c_np_no2 = 0; c_np_mem = 0; c_np_dep = 0; c_np_busy = 0; c_np_other = 0;
        c_hz_busy = 0; c_hz_lw = 0; c_hz_mul = 0; c_hz_br = 0;
    end
    always @(posedge clk) begin
        if (!rst) begin
            c_cyc <= c_cyc + 1;
            if (d_issue0) c_iss0 <= c_iss0 + 1;
            if (d_issue1) c_iss1 <= c_iss1 + 1;
            if (!d_issue0) begin
                if (fq_cnt == 3'd0)          c_empty <= c_empty + 1;
                else if (icache_miss)        c_miss  <= c_miss  + 1;
                else if (mdu_busy)           c_mdu   <= c_mdu   + 1;
                else if (lsu_issue_stall)    c_lsu   <= c_lsu   + 1;
                else begin
                    c_haz <= c_haz + 1;
                    if (src_busy0)      c_hz_busy <= c_hz_busy + 1;
                    if (lwstall0)       c_hz_lw   <= c_hz_lw   + 1;
                    if (mulstall0)      c_hz_mul  <= c_hz_mul  + 1;
                    if (br_stall_e0 || br_stall_e1) c_hz_br <= c_hz_br + 1;
                end
            end else if (!d_issue1) begin
                if (!d_valid1)                         c_np_no2   <= c_np_no2   + 1;
                else if (!slot1_simple)                c_np_mem   <= c_np_mem   + 1;
                else if (dep01 || same_dst)            c_np_dep   <= c_np_dep   + 1;
                else if (lwstall1 || mulstall1 || src_busy1 || !flt_ok1)
                                                       c_np_busy  <= c_np_busy  + 1;
                else                                   c_np_other <= c_np_other + 1;
            end
        end
    end
    final $display("DUAL_STAT cyc=%0d issue0=%0d issue1=%0d (IPC=%0d.%02d) | nostall_empty=%0d icache_miss=%0d mdu=%0d lsu_issue=%0d dstage_haz=%0d | nopair: only1=%0d slot1_mem=%0d dep=%0d busy=%0d other=%0d",
        c_cyc, c_iss0, c_iss1, (c_iss0+c_iss1)/c_cyc, ((c_iss0+c_iss1)*100/c_cyc)%100,
        c_empty, c_miss, c_mdu, c_lsu, c_haz,
        c_np_no2, c_np_mem, c_np_dep, c_np_busy, c_np_other);
    final $display("DUAL_HAZ busy(load_wait)=%0d lwstall=%0d mulstall=%0d branch=%0d", c_hz_busy, c_hz_lw, c_hz_mul, c_hz_br);
`endif

    // synthesis translate_off
    always @(posedge clk) if (!rst) begin
        if (free_w0_fire && busy_d[old_prd_w0]) $fatal(1, "freed pending load destination");
        if (free_w1_fire && busy_d[old_prd_w1]) $fatal(1, "freed pending load destination lane1");
        if (fq_cnt > FQ_D) $fatal(1, "FQ overflow");
        if (d_issue0 && issue_index >= fq_cnt) $fatal(1, "invalid issue slot");
        if (d_issue1 && second_index >= fq_cnt) $fatal(1, "invalid second issue slot");
        if (d_issue1 && issue_index != 0 && !window_pair_safe) $fatal(1, "unsafe bypass pair");
    end
    // synthesis translate_on

    // ==========================================================
    // 12. 流水线寄存器本体
    // ==========================================================
    integer krst;
    // ---- 预测状态 / BTB 维护 ----
    //   预测登记: 压入预测分支那一拍; 注销: 该分支在 D 级发射、或发生任何重定向
    wire btb_upd = d_issue0 & d_taken & ~jr0;          // jr 目标动态, 不记录
    wire btb_inv = d_issue0 & ~d_taken & pred_here;    // 猜跳但没跳 -> 作废该条

    always @(posedge clk) begin
        if (rst) begin
            pred_valid <= 1'b0;
            pred_pc    <= 32'd0;
            ds_pend    <= 1'b0;
            ds_tgt     <= 32'd0;
            for (bi = 0; bi < BTB_N; bi = bi + 1) btb_v[bi] <= 1'b0;
        end else begin
            // 预测记录
            if (d_redirect) begin
                pred_valid <= 1'b0;
            end else if (pred_jump) begin
                pred_valid <= 1'b1;
                pred_pc    <= pc_f;
            end else if (d_issue0 && pred_valid && (pred_pc == d_pc0)) begin
                pred_valid <= 1'b0;
            end
            // 延迟槽补取(字 3 边界时预测跳转要先取回延迟槽)
            if (d_redirect) begin
                ds_pend <= 1'b0;
            end else if (pred_jump && !fq_push2) begin
                ds_pend <= 1'b1;
                ds_tgt  <= btb_tgt[pc_f[4:2]];
            end else if (ds_jump) begin
                ds_pend <= 1'b0;
            end
            // BTB 写入/作废
            if (btb_upd) begin
                btb_v[d_pc0[4:2]]   <= 1'b1;
                btb_tag[d_pc0[4:2]] <= d_pc0[31:5];
                btb_tgt[d_pc0[4:2]] <= d_target;
            end else if (btb_inv) begin
                btb_v[pred_pc[4:2]] <= 1'b0;
            end
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            pc_f             <= 32'h8000_0000;
            redirect_pc      <= 32'h8000_0000;
            redirect_pending <= 1'b0;
            fq_cnt           <= 3'd0;
            for (krst = 0; krst < FQ_D; krst = krst + 1) begin
                fq_pc[krst] <= 32'd0;
                fq_in[krst] <= 32'd0;
            end
        end else begin
            pc_f             <= pc_f_nxt;
            redirect_pc      <= redirect_pc_nxt;
            redirect_pending <= redirect_pending_nxt;
            fq_cnt           <= fq_cnt_n;
            for (krst = 0; krst < FQ_D; krst = krst + 1) begin
                fq_pc[krst] <= fq_pc_n[krst];
                fq_in[krst] <= fq_in_n[krst];
            end
        end
    end

endmodule
`default_nettype wire
