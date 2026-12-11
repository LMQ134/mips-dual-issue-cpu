`timescale 1ns / 1ps

module datapath(
    input wire clka, rst,
    input wire [31:0] instr, mem_rdata,
    output wire [31:0] pc_out, alu_resultm, rd2m,
    output wire [31:0] next_pc, 
    output wire [31:0] instrd,
    input wire pcsrc,
    input wire memtoregw, memtorege, memtoregm, alusrc, regdst, regwritew, regwritem, memwritem, jump,
    input wire regwritee, branchd,
    input wire sign_ext,
    input wire jale, jalw, jalm, jr,
    input wire mfhiw, mflow,    // 【除法】mfhi/mflo 写回选择 (W 级)
    input wire mfhim, mflom,    // 【除法】mfhi/mflo M 级标志 (前递数据选择)
    input wire [4:0] alucontrol,
    input wire memwritee,       // 【load-store转发】E 级存储标志
    input wire icache_miss,     // 【时序根治】icache miss 直达 (不经 ext_stall 回环)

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

    output wire [3:0] byte_sel_m,
    output wire stalle,
    output wire stallm,
    output wire stalld,
    output wire equald,      // 【时序根治】展开式相等判定 (并行比较+末级选择)
    output wire flushe,
    output wire stallf,   // <---- 【新增这一行】
    output wire stall_noext   // 【时序根治】不含 sram_stall 的停顿, 供 icache stall buffer

    // ===== 非加速器版本: 纯 CPU 执行 (已移除 STREAM DMA / MATRIX 引擎接口) =====
);

    // ==========================================
    // 1. F 阶段 (Instruction Fetch)
    // ==========================================
    wire [31:0] pc_plus4;
    wire [31:0] pc_next1, pc_next2, pc_next3;
    wire [31:0] pc_branch, pc_jump;
    wire [31:0] rd1d;

    // 【时序关键修复】next_pc 去掉 stallf mux: 无条件 = pc_next3。
    //   stall 期间 icache 的 stall buffer 已捕获当前指令, BRAM 输出无人使用;
    //   预取 pc_next3 让 hit→stall 链彻底离开 BRAM 地址关键路径
    //   (原路径 tag→hit→stallf→next_pc→BRAM地址 WNS -0.235ns),
    //   且解冻后下一行数据正好就绪 (消除解冻气泡)。
    assign next_pc = pc_next3;

    // 【117.65MHz WNS 收尾】PC en 两级结构: en_pc_x = pc_en_early & ~icache_miss
    //   (原 ~stallf = ~(icache_miss|noext|mdu|internal), 晚到 icache_miss 需经
    //   stallf OR + 反相 2 级)。pc_en_early 与 hit 无关提前就绪, ~icache_miss
    //   只 1 级 AND, 4 份 keep 各就近驱动 1/4 PC 副本 CE (WNS -0.051 收尾)。
    //   pc_en_early 由内部 hazard 例化输出驱动 (hazard 端口)。
    wire pc_en_early;

    (* keep = "true" *) wire en_pc_0 = pc_en_early & ~icache_miss;
    (* keep = "true" *) wire en_pc_1 = pc_en_early & ~icache_miss;
    (* keep = "true" *) wire en_pc_2 = pc_en_early & ~icache_miss;
    (* keep = "true" *) wire en_pc_3 = pc_en_early & ~icache_miss;

    pc #(.WIDTH(8), .RSTVAL(8'h00)) pc_inst_lo0(.clk(clka), .rst(rst), .en(en_pc_0), .din(pc_next3[7:0]),   .q(pc_out[7:0]));
    pc #(.WIDTH(8), .RSTVAL(8'h00)) pc_inst_lo1(.clk(clka), .rst(rst), .en(en_pc_1), .din(pc_next3[15:8]),  .q(pc_out[15:8]));
    pc #(.WIDTH(8), .RSTVAL(8'h00)) pc_inst_hi0(.clk(clka), .rst(rst), .en(en_pc_2), .din(pc_next3[23:16]), .q(pc_out[23:16]));
    pc #(.WIDTH(8), .RSTVAL(8'h80)) pc_inst_hi1(.clk(clka), .rst(rst), .en(en_pc_3), .din(pc_next3[31:24]), .q(pc_out[31:24]));

    adder pc_plus4_adder(
        .a(pc_out),
        .b(32'd4),
        .y(pc_plus4)
    );

    // ==========================================
    // F-D 流水线寄存器
    // ==========================================
    wire [31:0] pc_plus4d, pcd;

    flopenrc #(.WIDTH(32)) f_pc_reg(
        .clk(clka), .rst(rst), .en(~stalld), .clear(1'b0),
        .d(pc_out), .q(pcd)
    );

    (* max_fanout = "10" *) reg [31:0] instrd_reg;
    always @(posedge clka) begin
        if (rst) begin
            instrd_reg <= 32'b0;
        end else if (~stalld) begin
            instrd_reg <= instr;
        end
    end
    assign instrd = instrd_reg;

    flopenrc #(.WIDTH(32)) f2(
        .clk(clka), .rst(rst), .en(~stalld), .clear(1'b0),
        .d(pc_plus4), .q(pc_plus4d)
    );

    // ==========================================
    // 2. D 阶段 (Instruction Decode)
    // ==========================================
    wire [5:0] op_d    = instrd[31:26];
    wire [5:0] funct_d = instrd[5:0];
    wire [4:0] rsd     = instrd[25:21];
    wire [4:0] rtd     = instrd[20:16];
    wire [4:0] shamtd  = instrd[10:6];

    wire is_jalr_d_local = (op_d == 6'b000000) && (funct_d == 6'b001001);
    wire is_imm_shift_d = (op_d == 6'b000000) && (funct_d == 6'b000000 || funct_d == 6'b000010 || funct_d == 6'b000011);
    
    wire is_lbu_d = (op_d == 6'b100100);
    wire is_lb_d  = (op_d == 6'b100000);
    wire is_sb_d  = (op_d == 6'b101000);
    wire is_sh_d  = (op_d == 6'b101001);
    wire is_lh_d  = (op_d == 6'b100001);
    wire is_lhu_d = (op_d == 6'b100101);
    // 【load-store转发】D 级存储指令标志 (SW/SB/SH)
    wire is_store_d = (op_d == 6'b101011) | (op_d == 6'b101000) | (op_d == 6'b101001);

    wire [31:0] rd1, rd2, wd3;
    wire [31:0] forward_data_m;
    wire [1:0] forwardad, forwardbd;
    wire [31:0] rd2d;

    // ==========================================
    // 2.5 D 级译码(rename 用) + RAT/FLT
    // ==========================================
    wire is_special_d  = (op_d == 6'b000000);
    wire is_special2_d = (op_d == 6'b011100);   // SPECIAL2: mul 写 rd
    wire is_rtype_d   = is_special_d | is_special2_d;
    wire is_jr_only_d = is_special_d && (funct_d == 6'b001000);
    wire is_div_d     = is_special_d && ((funct_d == 6'b011010) || (funct_d == 6'b011011));
    wire is_mf_d      = is_special_d && ((funct_d == 6'b010000) || (funct_d == 6'b010010));
    wire is_imm_alu_d = (op_d==6'b001000)||(op_d==6'b001001)||(op_d==6'b001100)||
                        (op_d==6'b001101)||(op_d==6'b001110)||(op_d==6'b001010)||
                        (op_d==6'b001011);
    wire is_ld_d      = (op_d==6'b100011)||(op_d==6'b100000)||(op_d==6'b100100)||
                        (op_d==6'b100001)||(op_d==6'b100101);
    wire is_branch_d  = (op_d==6'b000100)||(op_d==6'b000101)||(op_d==6'b000001)||
                        (op_d==6'b000110)||(op_d==6'b000111);
    wire uses_rs_d = (is_rtype_d && !is_mf_d) | is_imm_alu_d | is_ld_d |
                     is_store_d | is_branch_d;
    wire uses_rt_d = (is_rtype_d && !is_mf_d) | is_store_d |
                     (op_d==6'b000100) | (op_d==6'b000101) | (op_d==6'b000001);
    wire writes_d  = (is_rtype_d && !is_jr_only_d && !is_div_d) |
                     is_imm_alu_d | is_ld_d | (op_d==6'b001111) | (op_d==6'b000011);
    wire [4:0] dst_d = (op_d==6'b000011) ? 5'd31 :
                       is_rtype_d ? instrd[15:11] : instrd[20:16];

    // RAT: 架构 -> 物理; FLT: 16 项自由表(48 物理 - 32 架构)
    (* ram_style = "distributed" *) reg [5:0] RAT[0:31];
    (* ram_style = "distributed" *) reg [5:0] FLT[0:15];
    reg [4:0] flt_head, flt_tail;
    reg [5:0] flt_count;
    integer ri;
    initial begin
        for (ri = 0; ri < 32; ri = ri + 1) RAT[ri] = ri[5:0];
        for (ri = 0; ri < 16; ri = ri + 1) FLT[ri] = 6'd32 + ri[5:0];
        flt_head = 5'd0; flt_tail = 5'd0; flt_count = 6'd16;
    end

    wire [5:0] prs1_d = RAT[rsd];
    wire [5:0] prs2_d = RAT[rtd];
    wire flt_empty = (flt_count == 6'd0);
    wire ren_d = writes_d & (dst_d != 5'd0) & ~flt_empty;
    wire [5:0] prd_d = ren_d ? FLT[flt_head] : 6'd0;
    wire [5:0] old_prd_d = (writes_d & (dst_d != 5'd0)) ? RAT[dst_d] : 6'd0;

    wire free_w = regwritew & ~memtoregw & (old_prd_w != 6'd0);
    wire free_r = resp_we & (resp_old_prd != 6'd0);
    // rename / free 必须每条指令只 fire 一次:
    //   D 级指令在停顿时保持多拍 -> 用 ~stalld (D->E 使能) 门控;
    //   W 级指令在停顿时保持多拍 -> 用 ~stallm (M->W 使能) 门控。
    wire ren_fire = ren_d & ~stalld;
    wire free_w_fire = free_w & ~stallm;
    wire [5:0] flt_push_cnt = {5'b0, free_w_fire} + {5'b0, free_r};
    wire [5:0] flt_count_nxt = flt_count + flt_push_cnt - {5'b0, ren_fire};
    wire [4:0] flt_head_p1 = (flt_head == 5'd15) ? 5'd0 : flt_head + 5'd1;
    wire [4:0] flt_tail_p1 = (flt_tail == 5'd15) ? 5'd0 : flt_tail + 5'd1;
    wire [4:0] flt_tail_p2 = (flt_tail_p1 == 5'd15) ? 5'd0 : flt_tail_p1 + 5'd1;
    wire [4:0] flt_tail_nxt = free_w_fire ? (free_r ? flt_tail_p2 : flt_tail_p1) :
                              (free_r ? flt_tail_p1 : flt_tail);

    always @(posedge clka) begin
        if (rst) begin
            for (ri = 0; ri < 32; ri = ri + 1) RAT[ri] <= ri[5:0];
            for (ri = 0; ri < 16; ri = ri + 1) FLT[ri] <= 6'd32 + ri[5:0];
            flt_head <= 5'd0;
            flt_tail <= 5'd0;
            flt_count <= 6'd16;
        end else begin
            if (ren_fire) RAT[dst_d] <= prd_d;
            if (free_w_fire) FLT[flt_tail] <= old_prd_w;
            if (free_r) FLT[free_w_fire ? flt_tail_p1 : flt_tail] <= resp_old_prd;
            flt_head <= ren_fire ? flt_head_p1 : flt_head;
            flt_tail <= flt_tail_nxt;
            flt_count <= flt_count_nxt;
        end
    end

    // 非加速器版本: 写回数据/地址直通 CPU 信号
    // 【重命名】RAT/FLT/PRF 的流水线标签
    wire [5:0] prs1_e, prs2_e, prd_e, old_prd_e;
    wire [5:0] prd_m, old_prd_m, prs2_m;
    wire [5:0] prd_w, old_prd_w;
    // 【解耦访存】响应写回总线 / 忙位 / 停顿
    wire        resp_we;
    wire [5:0]  resp_rd;
    wire [5:0]  resp_old_prd;
    wire [31:0] resp_data;
    wire [47:0] busy_out;
    wire        lsu_issue_stall;
    wire        waw_stall;
    wire [31:0] mfhi_w_val, mflo_w_val;   // 【BUGFIX】W 级锁存的 HI/LO

    // W 级写口: load 一律不写(统一走响应口)
    wire        regfile_we3  = regwritew & ~memtoregw & (prd_w != 6'd0);
    wire [5:0]  regfile_wa3  = prd_w;
    wire [31:0] regfile_wd3  = wd3;

    regfile regfile(
        .clk(clka),
        .we3(regfile_we3), // 注意：如存在功耗要求，顶层需加入 ~stallm 屏蔽
        .ra1(prs1_d),
        .ra2(prs2_d),
        .wa3(regfile_wa3),
        .wd3(regfile_wd3),
        // 响应写口: 解耦 load 的数据异步写回
        .we_r(resp_we),
        .wa_r(resp_rd),
        .wd_r(resp_data),
        // 【时序根治】读侧前推已移除: W 级前推由 rd1d/rd2d mux 与展开式
        //   分支比较 (wv_* 候选) 完整覆盖, 见 regfile.v 注释
        .rd1(rd1),
        .rd2(rd2)
    );

    // 【125MHz r2-3】W 级前递数据用 wv_mux (≡ wd3, 无写回 mux 链) 直取
    mux3 #(.WIDTH(32)) mux_instd1(.d0(rd1), .d1(wv_mux), .d2(forward_data_m), .s(forwardad), .y(rd1d));
    mux3 #(.WIDTH(32)) mux_instd2(.d0(rd2), .d1(wv_mux), .d2(forward_data_m), .s(forwardbd), .y(rd2d));

    // 【解耦访存·响应唤醒】响应写回同拍把数据旁路进 D 级操作数,
    //   消费者不必再多等 1 拍(寄存器堆在时钟沿才更新)。
    wire resp_hit_a = resp_we & (resp_rd == prs1_d) & (prs1_d != 6'd0);
    wire resp_hit_b = resp_we & (resp_rd == prs2_d) & (prs2_d != 6'd0);
    wire [31:0] rd1d_byp = resp_hit_a ? resp_data : rd1d;
    wire [31:0] rd2d_byp = resp_hit_b ? resp_data : rd2d;

    // ==========================================
    // 【时序根治】分支相等判定 (equald) 展开为并行比较 + 末级选择:
    //   原 `equald = (rd1d == rd2d)` 中 rd1d/rd2d 是"前递选择 mux + 数据"的
    //   串行链: instrd→forwardbd 比较→rd2d mux→32位比较→pcsrc→pc_next3,
    //   且 W 级前递值 wd3 需先经写回 mux 链 (字节提取→类型→memtoregw→jalw,
    //   4 级 LUT) 才进比较器 —— 本地/CI 关键路径族 (13 级, 本地 WNS +0.23)。
    //   本实现把 W 级写回值展开为 7 个候选值 (均直接来自 W 级寄存器),
    //   全部 32/16/8 位比较并行从原始数据开始, 写回类型选择 (jalw/memtoregw/
    //   lbu/lb/lhu/lh/字节地址) 与前递选择 (forwardad/forwardbd) 只做末级 mux,
    //   语义完全等价: rd1d == rd2d ⇔ 按 (前递,写回) 组合选中的候选比较成立。
    // ==========================================

    // ---- W 级写回候选值 (无写回 mux 链, 直接来自 W 级寄存器) ----
    wire [31:0] wv_alu = alu_resultmw;                       // 非访存: ALU 结果
    wire [31:0] wv_ld  = mem_rdataw;                         // lw: 原字
    wire [31:0] wv_lbu = {24'b0, extracted_byte};            // lbu
    wire [31:0] wv_lb  = {{24{extracted_byte[7]}}, extracted_byte}; // lb
    wire [31:0] wv_lhu = {16'b0, extracted_halfword};        // lhu
    wire [31:0] wv_lh  = {{16{extracted_halfword[15]}}, extracted_halfword}; // lh
    wire [31:0] wv_jal = pc_return_w;                        // jal/jalr 返回地址

    // ---- 写回类型选择 (W 级寄存器, 提前就绪) ----
    wire wcase_jal = jalw;
    wire wcase_alu = ~jalw & ~memtoregw;
    wire wcase_ld  = ~jalw & memtoregw & ~(is_lbu_w | is_lb_w | is_lhu_w | is_lh_w);
    wire wcase_lbu = ~jalw & memtoregw & is_lbu_w;
    wire wcase_lb  = ~jalw & memtoregw & is_lb_w;
    wire wcase_lhu = ~jalw & memtoregw & is_lhu_w;
    wire wcase_lh  = ~jalw & memtoregw & is_lh_w;
    // 【除法】mfhi/mflo: W 级把 HI/LO 写回通用寄存器 (优先级最高, 与 wcase_alu 互斥由 mux 次序保证)

    // ---- X == wd3 (X 为任意操作数): 候选 7 选1 mux 提前 + 单次比较 ----
    // 【125MHz r2-3】原 7 个并行 32 位比较器 + OR 树 (比较 3 级 + OR 2 级 =
    //   5 级) 在 CI 最差路径 instrd→regfile→equald→pc_next3→BRAM 上。
    //   wcase_* 互斥且全覆盖 (jalw|~jalw ≡ 1), 故 OR 合并等价于
    //   按 wcase 选择候选后再比较: wv_mux (数据/选择均 W 级寄存器, 提前
    //   就绪) + 单个比较器 = 3 级, 省 2 级。wv_mux 亦 ≡ wd3 (展开意义),
    //   同时供 rd1d/rd2d 前递使用 (省 wd3 的写回 mux 链 1 级)。
    // 【125MHz r2-7】回退 r2-6 的 keep 拆分: keep 阻止综合器融合 wv_mux
    //   与比较器, 产生多级 wv_cmp_inferred mux, 并把 wcase (W 级控制,
    //   r1w) 拉成最差路径起点 (r2-6 WNS -0.818 vs r2-5 -0.520)。
    //   恢复单一 wv_mux (无 keep), 让综合器自由融合。
    wire [31:0] wv_mux = mfhiw ? mfhi_w_val :
                         mflow ? mflo_w_val :
                         wcase_jal ? wv_jal :
                         wcase_alu ? wv_alu :
                         wcase_ld  ? wv_ld  :
                         wcase_lbu ? wv_lbu :
                         wcase_lb  ? wv_lb  :
                         wcase_lhu ? wv_lhu :
                                     wv_lh;

    // 【重命名】源操作数已按 prs 前递, 直接比较最终值
    assign equald = (rd1d_byp == rd2d_byp);
    
    wire rd1_is_ltz = rd1d_byp[31];
    wire rd1_is_ez  = (rd1d_byp == 32'b0);

    wire is_beq  = (op_d == 6'b000100);
    wire is_bne  = (op_d == 6'b000101);
    wire is_bgtz = (op_d == 6'b000111);
    wire is_blez = (op_d == 6'b000110);
    wire is_bgez = (op_d == 6'b000001 && rtd == 5'b00001);
    wire is_bltz = (op_d == 6'b000001 && rtd == 5'b00000);

    wire pcsrc_final = (is_beq  & equald) |
                       (is_bne  & ~equald) |
                       (is_bgtz & ~rd1_is_ltz & ~rd1_is_ez) |
                       (is_blez & (rd1_is_ltz | rd1_is_ez)) |
                       (is_bgez & ~rd1_is_ltz) |
                       (is_bltz & rd1_is_ltz);

    wire [31:0] imm_extend;
    signext signext(
        .a(instrd[15:0]),
        .sign_ext(sign_ext),
        .y(imm_extend)
    );

    wire [31:0] imm_sl2;
    sl2 sl2_1(
        .a(imm_extend),
        .y(imm_sl2)
    );

    adder adder_inst2(.a(imm_sl2), .b(pc_plus4d), .y(pc_branch));
    assign pc_jump = {pc_plus4d[31:28], instrd[25:0], 2'b00};

    // 【125MHz r2-7】回退 r2-6 的显式两级 mux: 与 wv 拆分一同回退到
    //   r2-5 的确定状态 (WNS -0.520)。r2-6 两改动叠加无法隔离效果,
    //   整体恶化 (-0.818), 保守回退全部。
    assign pc_next3 = jr          ? rd1d :
                      jump        ? pc_jump :
                      pcsrc_final ? pc_branch :
                                    pc_plus4;

    // ==========================================
    // D-E 流水线寄存器
    // ==========================================
    wire [31:0] pce, pc_plus4e, rd1e, rd2e, imm_extende;
    wire [4:0] rse, rte, rde, shamte;
    wire is_jalr_e, is_imm_shift_e;
    wire is_sb_e, is_sh_e, is_lh_e, is_lhu_e, is_lbu_e, is_lb_e;

    flopenrc #(.WIDTH(32)) d_pc_reg (.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(pcd), .q(pce));
    flopenrc #(.WIDTH(1))  d_jalr_reg(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(is_jalr_d_local), .q(is_jalr_e));
    flopenrc #(.WIDTH(1))  d_imm_shift(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(is_imm_shift_d), .q(is_imm_shift_e));
    flopenrc #(.WIDTH(5))  d_shamt   (.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(shamtd), .q(shamte));
    flopenrc #(.WIDTH(1)) d_sb (.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(is_sb_d), .q(is_sb_e));
    flopenrc #(.WIDTH(1)) d_sh (.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(is_sh_d), .q(is_sh_e));
    flopenrc #(.WIDTH(1)) d_lh (.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(is_lh_d), .q(is_lh_e));
    flopenrc #(.WIDTH(1)) d_lhu(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(is_lhu_d), .q(is_lhu_e));
    flopenrc #(.WIDTH(1)) d_lbu(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(is_lbu_d), .q(is_lbu_e));
    flopenrc #(.WIDTH(1)) d_lb (.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(is_lb_d), .q(is_lb_e));

    flopenrc #(.WIDTH(32)) d1(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(rd1d_byp), .q(rd1e));
    flopenrc #(.WIDTH(32)) d2(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(rd2d_byp), .q(rd2e));
    flopenrc #(.WIDTH(32)) d3(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(imm_extend), .q(imm_extende));
    flopenrc #(.WIDTH(5))  d4(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(rtd), .q(rte));
    flopenrc #(.WIDTH(5))  d5(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(instrd[15:11]), .q(rde));
    flopenrc #(.WIDTH(32)) d6(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(pc_plus4d), .q(pc_plus4e));
    flopenrc #(.WIDTH(5))  d7(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(rsd), .q(rse));

    // 【重命名】D->E 携带 prs/prd/old_prd
    flopenrc #(.WIDTH(6)) d_prs1(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(prs1_d), .q(prs1_e));
    flopenrc #(.WIDTH(6)) d_prs2(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(prs2_d), .q(prs2_e));
    flopenrc #(.WIDTH(6)) d_prd (.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(prd_d), .q(prd_e));
    flopenrc #(.WIDTH(6)) d_oldp(.clk(clka), .rst(rst), .en(~stalld), .clear(flushe), .d(old_prd_d), .q(old_prd_e));

    // ==========================================
    // 3. E 阶段 (Execute)
    // ==========================================
    wire [1:0] forwardae, forwardbe;
    
    wire [31:0] final_srcae;
    assign final_srcae = is_imm_shift_e       ? {27'b0, shamte} :
                         (forwardae == 2'b10) ? forward_data_m :
                         (forwardae == 2'b01) ? wd3 :
                                                rd1e;


    // 【解耦访存】store 数据不再从 M 级 mem_rdata 直取（load 已解耦），
    // 紧邻 lw->sw 由 LSU store 队列按 rd 标签等响应回填。
    // 【BUGFIX 2026-10-26】store 数据在等 load 响应 (store_tag), 若响应本拍才到,
    //   直接用响应数据并撤销标签; 否则若该 load 的响应在 store 还卡在 D/E 时
    //   就已回写, 标签会永远等一个不会再来的响应 (store 写进旧值)。
    wire st_rsp_e = resp_we & store_tag_e & (prs2_e != 6'd0) & (resp_rd == prs2_e);
    reg        st_rsp_done;
    reg [31:0] st_rsp_data;
    always @(posedge clka) begin
        if (rst) st_rsp_done <= 1'b0;
        else if (st_rsp_e) st_rsp_done <= 1'b1;
        else if (~stallm)  st_rsp_done <= 1'b0;     // E 级换指令
    end
    always @(posedge clka) if (st_rsp_e) st_rsp_data <= resp_data;
    wire [31:0] writedatae_raw = (forwardbe == 2'b10) ? forward_data_m :
                                 (forwardbe == 2'b01) ? wd3 :
                                                        rd2e;
    wire [31:0] writedatae = st_rsp_e    ? resp_data    :
                             st_rsp_done ? st_rsp_data  : writedatae_raw;

    wire [31:0] alu_srcB;
    assign alu_srcB = alusrc ? imm_extende : writedatae;

    // 【重命名】store 数据标签: 紧邻 load 的 store, E 级读到的源是旧值 ->
    //   按 prs2 标签等 LSU 响应回填。
    // 【BUGFIX 2026-10-26】响应正好在本拍到达时数据已可用, 不必再挂标签
    wire store_tag_d = is_store_d & (prs2_d != 6'd0) &
                       memtorege & (prd_e == prs2_d) & ~resp_hit_b;
    wire store_tag_e, store_tag_m;
    flopenrc #(.WIDTH(1)) d_stag(
        .clk(clka), .rst(rst), .en(~stalld), .clear(flushe),
        .d(store_tag_d), .q(store_tag_e));
    flopenrc #(.WIDTH(1)) m_stag(
        .clk(clka), .rst(rst), .en(~stallm), .clear(1'b0),
        .d(store_tag_e & ~(st_rsp_e | st_rsp_done)), .q(store_tag_m));

    wire [31:0] alu_result;
    wire zero;
    alu alu(
        .a(final_srcae), .b(alu_srcB), .f(alucontrol),
        .y(alu_result), .zero(zero)
    );

    wire is_mul_e  = (alucontrol == 5'b10000);
    wire is_mfhi_e = (alucontrol == 5'b10001);
    wire is_mflo_e = (alucontrol == 5'b10010);
    wire is_div_e  = (alucontrol == 5'b10011);
    wire is_divu_e = (alucontrol == 5'b10100);
    // 【除法】E 级 mdu 使能: mul 组合乘法 + div/divu 多周期状态机
    wire mdu_op_en = is_mul_e | is_div_e | is_divu_e;
    wire [3:0] mdu_op_code = is_mul_e ? 4'b0001 : (is_div_e ? 4'b0010 : 4'b0011);
    wire [31:0] mdu_result;
    wire mdu_busy;
    wire [31:0] mdu_hi, mdu_lo;   // HI/LO 寄存器 (mfhi/mflo 读)

    // 【时序修复 2026-08-22】mdu 专用操作数通路 (CI WNS -0.376 @9ns):
    //   mul/div/divu 均为 R 型指令 (alusrc=0, 非 imm 移位, 非 store),
    //   原接 final_srcae/alu_srcB, 其组合链含 is_imm_shift 分支与
    //   store_data_from_mem 判定 (rte[2] → 4~5 级比较/mux → DSP48),
    //   构成最差路径。专用 3:1 mux 去掉这些对 mul/div/divu 不可能
    //   命中的分支, 取值与原链完全相同 (功能等价), LUT 级数少 2~3 级。
    wire [31:0] mdu_op_a = (forwardae == 2'b10) ? forward_data_m :
                           (forwardae == 2'b01) ? wd3 : rd1e;
    wire [31:0] mdu_op_b = (forwardbe == 2'b10) ? forward_data_m :
                           (forwardbe == 2'b01) ? wd3 : rd2e;

    mdu_fast mdu_inst(
        .clk(clka),
        .rst(rst),
        .op_en(mdu_op_en),
        .op_code(mdu_op_code),
        .op_a(mdu_op_a),
        .op_b(mdu_op_b),
        .busy(mdu_busy),
        .y(mdu_result),
        .hi_out(mdu_hi),
        .lo_out(mdu_lo)
    );

    // 【BUGFIX 随机回归】mfhi/mflo 的 HI/LO 必须在流水线边界锁存。
    //   原实现 W 级直接读实时 mdu_hi/lo: 若后面一条 div 在 W 级冻结期间
    //   完成并改写 LO, 被冻结的 mflo 会把新 LO 重新写回 rd
    //   (随机回归 seed 7: mflo $26 先写 0x220c9999, 随后被写成 0)。
    wire [31:0] mfhi_m_val, mflo_m_val;
    flopenrc #(.WIDTH(32)) em_mfhi(
        .clk(clka), .rst(rst), .en(~stallm), .clear(1'b0),
        .d(mdu_hi), .q(mfhi_m_val));
    flopenrc #(.WIDTH(32)) em_mflo(
        .clk(clka), .rst(rst), .en(~stallm), .clear(1'b0),
        .d(mdu_lo), .q(mflo_m_val));

    wire [31:0] ex_result;
    // MUL 结果不在 E 级计算（避免乘法器进入 E 级关键路径），
    // 由 mdu 在 M 级锁存输入后组合产生，M-W 级写回。
    assign ex_result = alu_result;

    // ==========================================
    // E-M 流水线寄存器
    // ==========================================
    wire [31:0] pcm, pc_return_m;
    wire zerom;
    wire is_sb_m, is_sh_m, is_lh_m, is_lhu_m, is_lbu_m, is_lb_m;
    wire is_mul_m;
    wire [31:0] rd2m_raw;


    flopenrc #(.WIDTH(32)) m_pc_reg (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(pce), .q(pcm));
    
    flopenrc #(.WIDTH(1)) m_sb (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_sb_e), .q(is_sb_m));
    flopenrc #(.WIDTH(1)) m_sh (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_sh_e), .q(is_sh_m));
    flopenrc #(.WIDTH(1)) m_lh (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lh_e), .q(is_lh_m));
    flopenrc #(.WIDTH(1)) m_lhu(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lhu_e), .q(is_lhu_m));
    flopenrc #(.WIDTH(1)) m_lbu(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lbu_e), .q(is_lbu_m));
    flopenrc #(.WIDTH(1)) m_lb (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lb_e), .q(is_lb_m));
    // MUL 标记贯穿到 M 级，用于在写回路径上覆盖 M 级组合乘法结果
    flopenrc #(.WIDTH(1)) m_mul(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_mul_e), .q(is_mul_m));

    // 【重命名】E->M 携带 prd/old_prd + store 数据源 prs2
    flopenrc #(.WIDTH(6)) m_prd (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(prd_e), .q(prd_m));
    flopenrc #(.WIDTH(6)) m_oldp(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(old_prd_e), .q(old_prd_m));
    flopenrc #(.WIDTH(6)) m_prs2(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(prs2_e), .q(prs2_m));
// 在 E 阶段就计算好 JAL 需要的返回地址 (当前指令 PC + 8，即 pc_plus4e + 4)
    
    wire [31:0] pc_plus8_e = pc_plus4e + 32'd4;
    flopenrc #(.WIDTH(32)) m_pc(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(pc_plus8_e), .q(pc_return_m));
    
    // 【BUGFIX 2026-10-25】mul 的乘积在本级锁存, 避免 MDU 单一结果寄存器被
    //   下一条 mul 覆盖(背靠背 mul 会算错)
    flopenrc #(.WIDTH(32)) m1(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0),
                              .d(is_mul_e ? mdu_result : ex_result), .q(alu_resultm));
    flopenrc #(.WIDTH(1))  m2(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(zero), .q(zerom));
    flopenrc #(.WIDTH(32)) m3(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(writedatae), .q(rd2m_raw));

    // ==========================================
    // 4. M 阶段 (Memory)
    // ==========================================
// pc_return_m 已经是提前算好的 PC+8 了，直接使用，砍掉加法器
    // 【除法】M 级前递: mfhi/mflo 在 M 级时, 前递数据取 HI/LO
    // 【BUGFIX 2026-08-20】mul 在 M 级时前递 mdu_result: 原版前递 alu_resultm
    //   (mul 不走 ALU, 该值为垃圾) → mul 结果被紧邻指令(热循环无 cache 延迟)
    //   从 M 级前递时拿到错误值 (isqrt 试位法全保留 0xFFFF, 真机同错)。
    //   与 W 级写回 alu_resultm_mul 的覆盖逻辑保持一致。
    // mul 的乘积已在 E→M 锁进 alu_resultm (见 m1 的 d 端口), 这里不再特判
    assign forward_data_m = mflom ? mflo_m_val :
                            mfhim ? mfhi_m_val :
                            jalm  ? pc_return_m : alu_resultm;

    assign rd2m = is_sb_m ? {4{rd2m_raw[7:0]}} :
                  is_sh_m ? {2{rd2m_raw[15:0]}} :
                            rd2m_raw;

    reg [3:0] byte_sel_reg;
    always @(*) begin
        if (is_sb_m) begin
            case(alu_resultm[1:0])
                2'b00: byte_sel_reg = 4'b0001;
                2'b01: byte_sel_reg = 4'b0010;
                2'b10: byte_sel_reg = 4'b0100;
                2'b11: byte_sel_reg = 4'b1000;
            endcase
        end else if (is_sh_m) begin
            if (alu_resultm[1] == 1'b0) byte_sel_reg = 4'b0011;
            else                        byte_sel_reg = 4'b1100;
        end else begin
            byte_sel_reg = 4'b1111;
        end
    end
    assign byte_sel_m = byte_sel_reg;

    // ==========================================
    // M-W 流水线寄存器
    // ==========================================
    wire is_lb_w, is_lh_w, is_lhu_w, is_lbu_w;
    wire [31:0] pc_return_w, alu_resultmw, mem_rdataw;

    flopenrc #(.WIDTH(1)) w_lb (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lb_m), .q(is_lb_w));
    flopenrc #(.WIDTH(1)) w_lh (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lh_m), .q(is_lh_w));
    flopenrc #(.WIDTH(1)) w_lhu(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lhu_m), .q(is_lhu_w));
    flopenrc #(.WIDTH(1)) w_lbu(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(is_lbu_m), .q(is_lbu_w));

    flopenrc #(.WIDTH(32)) w_pc      (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(pc_return_m), .q(pc_return_w));
    // M 级 MUL：写回路径用 mdu 组合乘法结果覆盖 E-M 的 ALU 结果
    wire [31:0] alu_resultm_mul = alu_resultm;   // 乘积已在 E→M 锁存
    flopenrc #(.WIDTH(32)) w2        (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(alu_resultm_mul), .q(alu_resultmw));
    // 【重命名】M->W 携带 prd/old_prd; load 的 W 写回已抑制(走响应口),
    //   因此 load 在 W 级不广播 prd, 避免消费者从 W 前递拿到无效 wd3。
    flopenrc #(.WIDTH(6)) w_prd (.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(memtoregm ? 6'd0 : prd_m), .q(prd_w));
    flopenrc #(.WIDTH(6)) w_oldp(.clk(clka), .rst(rst), .en(~stallm), .clear(1'b0), .d(memtoregm ? 6'd0 : old_prd_m), .q(old_prd_w));
    
// 【修复】：恢复 M-W 级的数据打拍锁存。
    // 外部异步总线必须在 M 阶段结束时锁存数据，供 W 阶段稳定写回。
    wire mem_rdata_has_x = (^mem_rdata) === 1'bx;
    wire [31:0] mem_rdata_safe = mem_rdata_has_x ? 32'h0 : mem_rdata;
    
    flopenrc #(.WIDTH(32)) w1(
        .clk(clka),
        .rst(rst),
        .en(~stallm),
        .clear(1'b0),
        .d(mem_rdata_safe),
        .q(mem_rdataw)
    );

    // 【BUGFIX】把 E→M 锁存的 HI/LO 再带到 W 级, 避免 W 级冻结期间被后续 div 改写
    flopenrc #(.WIDTH(32)) w_mfhi(
        .clk(clka), .rst(rst), .en(~stallm), .clear(1'b0),
        .d(mfhi_m_val), .q(mfhi_w_val));
    flopenrc #(.WIDTH(32)) w_mflo(
        .clk(clka), .rst(rst), .en(~stallm), .clear(1'b0),
        .d(mflo_m_val), .q(mflo_w_val));

    // ==========================================
    // 5. W 阶段 (Write Back)
    // ==========================================
    reg [7:0] extracted_byte;
    always @(*) begin
        case(alu_resultmw[1:0])
            2'b00: extracted_byte = mem_rdataw[7:0];
            2'b01: extracted_byte = mem_rdataw[15:8];
            2'b10: extracted_byte = mem_rdataw[23:16];
            2'b11: extracted_byte = mem_rdataw[31:24];
        endcase
    end

    reg [15:0] extracted_halfword;
    always @(*) begin
        case(alu_resultmw[1])
            1'b0: extracted_halfword = mem_rdataw[15:0];
            1'b1: extracted_halfword = mem_rdataw[31:16];
        endcase
    end

    wire [31:0] lbu_data = {24'b0, extracted_byte};
    wire [31:0] lb_data  = {{24{extracted_byte[7]}}, extracted_byte};
    wire [31:0] lhu_data = {16'b0, extracted_halfword};
    wire [31:0] lh_data  = {{16{extracted_halfword[15]}}, extracted_halfword};
    
    wire [31:0] final_mem_data = is_lbu_w ? lbu_data :
                                 is_lb_w  ? lb_data  :
                                 is_lhu_w ? lhu_data :
                                 is_lh_w  ? lh_data  :
                                            mem_rdataw;
                                            
    wire [31:0] wd3_tmp;
    mux2 #(.WIDTH(32)) mux_inst2(.d0(alu_resultmw), .d1(final_mem_data), .s(memtoregw), .y(wd3_tmp));

// 同理，直接使用流水线传下来的结果，砍掉加法器
// 【除法】mfhi/mflo 写回 HI/LO (优先级最高, 与 jalw 互斥)
    assign wd3 = mfhiw ? mfhi_w_val :
                 mflow ? mflo_w_val :
                 jalw  ? pc_return_w : wd3_tmp;

    // ==========================================
    // 5.5 解耦访存: LSU + 忙位记分牌
    // ==========================================
    wire issue_valid_m = memtoregm | memwritem;
    wire [2:0] issue_ld_type = is_lb_m ? 3'd1 : is_lbu_m ? 3'd2 :
                               is_lh_m ? 3'd3 : is_lhu_m ? 3'd4 : 3'd0;
    wire [1:0] issue_st_size = is_sb_m ? 2'd1 : is_sh_m ? 2'd2 : 2'd0;

    lsu lsu_inst(
        .clk(clka), .rst(rst),
        .issue_valid(issue_valid_m),
        .issue_we(memwritem),
        .issue_addr(alu_resultm),
        .issue_wdata(rd2m),
        .issue_be(byte_sel_m),
        .issue_rd(memwritem ? prs2_m : prd_m),
        .issue_old_prd(old_prd_m),
        .issue_ld_type(issue_ld_type),
        .issue_st_size(issue_st_size),
        .issue_store_tag(store_tag_m),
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

    // D 级源忙位检查(按 prs); 重命名后无 WAW
    wire [47:0] busy_clear_mask = (resp_we & (resp_rd != 6'd0)) ?
                                  ~(48'b1 << resp_rd) : 48'hFFFFFFFFFFFF;
    wire [47:0] busy_d = busy_out & busy_clear_mask;
    wire src_busy = (uses_rs_d & (prs1_d != 6'd0) & busy_d[prs1_d]) |
                    (uses_rt_d & (prs2_d != 6'd0) & busy_d[prs2_d] & ~store_tag_d);
    wire busy_stall_d = src_busy | flt_empty;

    assign waw_stall = 1'b0;

    // ==========================================
    // 6. 冲突处理 (Hazard Unit)
    // ==========================================
    hazard hazard(
        .clka(clka),
        .rst(rst),
        .prs1d(prs1_d), .prs2d(prs2_d),
        .prs1e(prs1_e), .prs2e(prs2_e),
        .prde(prd_e), .prdm(prd_m), .prdw(prd_w),
        .branchd(branchd),
        .jrd(jr),
        .is_store_d(is_store_d),
        .is_load_like_e(memtorege),
        .is_load_like_m(memtoregm),
        .is_mul_e(is_mul_e),
        .mdu_busy(mdu_busy),
        .icache_miss(icache_miss),
        .busy_stall_d(busy_stall_d),
        .lsu_issue_stall(lsu_issue_stall),
        .waw_stall(waw_stall),
        .forwardae(forwardae),
        .forwardbe(forwardbe),
        .forwardad(forwardad),
        .forwardbd(forwardbd),
        .stallf(stallf),
        .stalld(stalld),
        .flushe(flushe),
        .stalle(stalle),
        .stallm(stallm),
        .pc_en_early(pc_en_early),
        .stall_noext(stall_noext)
    );

endmodule