`timescale 1ns / 1ps
// ============================================================
// lsu.v — 五级顺序核的解耦访存子系统
//
// 机制参考(公开设计): skyhgzsh/loongsoncup2026 (final) 的 LSU
//   —— 请求进队列 / 响应异步返回 / store 数据等生产者广播 /
//      同址检查。本文件是按本核(MIPS32 五级顺序、架构寄存器号、
//      独立 Base/Ext SRAM 控制器)重写的实现, 不是原样移植。
//
// 结构:
//   load 请求队列 ×4  : M 级 1 拍移交, 队列向 SRAM 连续投递
//   store 队列   ×4   : 写数据可由响应总线回填(紧邻 lw->sw),
//                       带同址检查(store->load 必须等待/不超车)
//   response tag ×4   : 按接受顺序记录 {rd, 类型, 地址低位},
//                       响应回来时格式化并广播
//   busy 记分牌 32 位 : 消费者在 D 级等, WAW 在 W 级兜底
//   MMIO 保守通道     : UART 先排空所有 store 再执行(1 拍)
//
// 关键约定:
//   * SRAM 控制器在 accept 拍锁存读地址(sram_controller 已改),
//     因此请求总线下一拍即可投递下一条 —— 这是吞吐的前提。
//   * 每个 SRAM 通道同一时刻最多 1 个在途读; 响应延迟固定 2 拍,
//     用每通道 2 位移位寄存器精确预测响应对应哪一拍。
//   * 所有 load(含 MMIO) 的 W 级写回归零, 统一走响应写口。
// ============================================================
module lsu #(
    parameter LQ_DEPTH = 4,   // load 请求队列
    parameter SQ_DEPTH = 4,   // store 队列
    parameter RQ_DEPTH = 4    // 响应标签队列
)(
    input  wire        clk,
    input  wire        rst,

    // ---------- M 级发射 ----------
    input  wire        issue_valid,      // M 级是 load/store
    input  wire        issue_we,         // 1 = store
    input  wire [31:0] issue_addr,
    input  wire [31:0] issue_wdata,      // store 数据(sb/sh 已复制)
    input  wire [3:0]  issue_be,
    input  wire [5:0]  issue_rd,         // load 目的 prd / store 数据源 prs
    input  wire [5:0]  issue_old_prd,    // load 的 old_prd (响应时归还 FLT)
    input  wire [2:0]  issue_ld_type,    // 0 lw 1 lb 2 lbu 3 lh 4 lhu
    input  wire [1:0]  issue_st_size,    // 0 sw 1 sb 2 sh
    input  wire        issue_store_tag,  // store 数据未就绪(等响应回填)
    input  wire        m_advance,        // M 级指令本拍离开 (~stallm)

    // ---------- 响应写回(寄存器堆第二写口 + store 回填) ----------
    output wire        resp_we,
    output wire [5:0]  resp_rd,
    output wire [5:0]  resp_old_prd,     // 响应写回时归还的 old_prd
    output wire [31:0] resp_data,
    output wire [47:0] busy_out,         // 含同拍置位(供 D 级冒险判定)

    // ---------- SRAM 请求总线(送到顶层与 I-Cache 仲裁) ----------
    output wire        sram_req_valid,
    output wire        sram_req_we,
    output wire [31:0] sram_req_addr,
    output wire [31:0] sram_req_wdata,
    output wire [3:0]  sram_req_be,
    input  wire        sram_req_accept,  // 控制器本拍接受
    input  wire        sram_rsp_valid,   // 控制器 rd_hold2 (或 cache 早期命中)
    input  wire [31:0] sram_rsp_data,
    input  wire        sram_rsp_ch,      // 0=Base 1=Ext
    output wire        rspq_empty,       // 响应标签队列为空(供 cache 判定能否早期响应)

    // ---------- MMIO / 外部状态 ----------
    input  wire [31:0] mmio_rdata,       // 顶层 UART 读 mux
    input  wire        wb_busy_base,
    input  wire        wb_busy_ext,
    input  wire        icache_bus_active,

    // ---------- 停顿 ----------
    output wire        issue_stall       // 队列满 / MMIO 未就绪
);

    // ============================================================
    // 0. 工具函数
    // ============================================================
    function is_ext_addr;
        input [31:0] a;
        reg [28:0] p;
        begin
            p = a[28:0];
            is_ext_addr = (p >= 29'h00400000) && (p <= 29'h007FFFFF);
        end
    endfunction

    function is_mmio_addr;
        input [31:0] a;
        reg [28:0] p;
        begin
            p = a[28:0];
            is_mmio_addr = (p == 29'h1FD003F8) || (p == 29'h1FD003FC);
        end
    endfunction

    // 读数据格式化: 从原始字按类型/低位取字节或半字
    function [31:0] ld_fmt;
        input [31:0] raw;
        input [2:0]  typ;
        input [1:0]  low;
        reg [7:0]  b;
        reg [15:0] h;
        begin
            case (low)
                2'd0: b = raw[7:0];
                2'd1: b = raw[15:8];
                2'd2: b = raw[23:16];
                default: b = raw[31:24];
            endcase
            h = low[1] ? raw[31:16] : raw[15:0];
            case (typ)
                3'd1: ld_fmt = {{24{b[7]}}, b};      // lb
                3'd2: ld_fmt = {24'b0, b};           // lbu
                3'd3: ld_fmt = {{16{h[15]}}, h};     // lh
                3'd4: ld_fmt = {16'b0, h};           // lhu
                default: ld_fmt = raw;               // lw
            endcase
        end
    endfunction

    // store 数据格式化: 按宽度复制到各字节道
    function [31:0] st_fmt;
        input [31:0] v;
        input [1:0]  sz;
        begin
            case (sz)
                2'd1: st_fmt = {4{v[7:0]}};          // sb
                2'd2: st_fmt = {2{v[15:0]}};         // sh
                default: st_fmt = v;                 // sw
            endcase
        end
    endfunction

    // 16 位序号比较: a 比 b 老(差值回绕安全)
    function seq_lt;
        input [15:0] a;
        input [15:0] b;
        reg [15:0] d;
        begin
            d = a - b;
            seq_lt = d[15];
        end
    endfunction

    // ============================================================
    // 1. 状态
    // ============================================================
    reg [47:0] busy_q;
    reg        issue_done_q;

    // load 请求队列(0 为队首)
    reg        lqv [0:LQ_DEPTH-1];
    reg [31:0] lqa [0:LQ_DEPTH-1];
    reg [5:0]  lqr [0:LQ_DEPTH-1];
    reg [5:0]  lqo [0:LQ_DEPTH-1];
    reg [2:0]  lqt [0:LQ_DEPTH-1];
    reg [15:0] lqs [0:LQ_DEPTH-1];

    // store 队列
    reg        sqv [0:SQ_DEPTH-1];
    reg [31:0] sqa [0:SQ_DEPTH-1];
    reg [31:0] sqd [0:SQ_DEPTH-1];
    reg [3:0]  sqb [0:SQ_DEPTH-1];
    reg [1:0]  sqz [0:SQ_DEPTH-1];
    reg [5:0]  sqr [0:SQ_DEPTH-1];
    reg        squ [0:SQ_DEPTH-1];
    reg [15:0] sqs [0:SQ_DEPTH-1];

    // 响应标签队列
    reg        rqv [0:RQ_DEPTH-1];
    reg [5:0]  rqr [0:RQ_DEPTH-1];
    reg [5:0]  rqo [0:RQ_DEPTH-1];
    reg [2:0]  rqt [0:RQ_DEPTH-1];
    reg [1:0]  rql [0:RQ_DEPTH-1];
    reg        rqe [0:RQ_DEPTH-1];   // 该 load 接受时队列为空 -> 允许 T+1 早期响应

    // 每通道响应预期: bit0=本拍, bit1=下一拍
    reg [1:0]  exp_sr [0:1];

    // store 排空跟踪(写缓冲 2 拍)
    reg        drv [0:1];
    reg [31:0] dra [0:1];
    reg [1:0]  drc [0:1];

    reg [15:0] seq_q;

    // MMIO 响应挂起
    reg        mrv;
    reg [5:0]  mrr;
    reg [5:0]  mrold;
    reg [31:0] mrd;

    // ============================================================
    // 2. 计数与队首
    // ============================================================
    integer i;
    reg [2:0] lq_count, sq_count, rq_count;
    always @(*) begin
        lq_count = 3'd0;
        sq_count = 3'd0;
        rq_count = 3'd0;
        for (i = 0; i < LQ_DEPTH; i = i + 1)
            lq_count = lq_count + (lqv[i] ? 3'd1 : 3'd0);
        for (i = 0; i < SQ_DEPTH; i = i + 1)
            sq_count = sq_count + (sqv[i] ? 3'd1 : 3'd0);
        for (i = 0; i < RQ_DEPTH; i = i + 1)
            rq_count = rq_count + (rqv[i] ? 3'd1 : 3'd0);
    end

    wire lq_head = lqv[0];
    wire sq_head = sqv[0];

    // ============================================================
    // 3. 发射判定
    // ============================================================
    wire issue_is_load  = issue_valid & ~issue_we;
    wire issue_is_store = issue_valid &  issue_we;
    wire issue_is_mmio  = is_mmio_addr(issue_addr);

    wire [31:0] ext_bit_dummy = 32'b0; // 占位(避免综合器误删)

    // load 队首被更老的 store 挡同址 / store 队列队首被更老的 load 挡
    reg lconf, sconf;
    always @(*) begin
        lconf = 1'b0;
        for (i = 0; i < SQ_DEPTH; i = i + 1) begin
            if (sqv[i] && seq_lt(sqs[i], lqs[0]) &&
                (sqa[i][28:2] == lqa[0][28:2]))
                lconf = 1'b1;
        end
        if (drv[0] && (dra[0][28:2] == lqa[0][28:2])) lconf = 1'b1;
        if (drv[1] && (dra[1][28:2] == lqa[0][28:2])) lconf = 1'b1;

        sconf = 1'b0;
        for (i = 0; i < LQ_DEPTH; i = i + 1) begin
            if (lqv[i] && seq_lt(lqs[i], sqs[0]) &&
                (lqa[i][28:2] == sqa[0][28:2]))
                sconf = 1'b1;
        end
    end

    // 快路径: store 数据已就绪 + 队列为空 + 没有同址的老 load 在队列里
    reg fast_conflict;
    always @(*) begin
        fast_conflict = 1'b0;
        for (i = 0; i < LQ_DEPTH; i = i + 1) begin
            if (lqv[i] && (lqa[i][28:2] == issue_addr[28:2]))
                fast_conflict = 1'b1;
        end
    end
    wire fast_store;   // 定义在 present_load 之后

    // 【BUGFIX 2026-10-26】store 数据标签的"响应已经过去"窗口:
    //   `lw rX; sw rX` 相邻时 store 打 tag 等响应; 若 store 在 M 级被总线
    //   卡住多拍, 而 load 的响应在这期间已经回来, 队列就会一直等一个不会再
    //   来的同号响应 (首次拷贝写进旧值)。这里在 M 级就把匹配的响应数据接住。
    reg [31:0] st_cap_data;
    reg        st_cap_v;
    wire st_wait_m = issue_valid & issue_we & issue_store_tag;
    wire st_cap_hit = st_wait_m & rsp_wr & (rsp_wr_rd == issue_rd);

    // 响应标签队列能否再收一项
    wire rsp_exp_this = sram_rsp_ch ? exp_sr[1][0] : exp_sr[0][0];
    wire sram_pop = sram_rsp_valid & rqv[0] & (rsp_exp_this | rqe[0]);
    wire rsp_pop = sram_pop;
    assign rspq_empty = (rq_count == 3'd0);
    wire rq_space = (rq_count < RQ_DEPTH) || rsp_pop;

    // 队首可投递; 两边都就绪时按程序序 (seq) 先老后新 ——
    // 同轮 load 先于 store 拿到共享通道, 缩短 consumer 等待。
    wire load_ready  = lq_head & ~lconf & rq_space;
    wire store_ready = sq_head & ~squ[0] & ~sconf;
    wire choose_store = store_ready &
                        (~load_ready | seq_lt(sqs[0], lqs[0]));
    wire present_load  = load_ready & ~choose_store;
    wire present_store = choose_store;

    // 发射(含 MMIO 与 one-shot 保护)
    wire lq_space = (lq_count < LQ_DEPTH) || load_pop;
    wire sq_space = (sq_count < SQ_DEPTH) || store_pop;
    wire issue_space = issue_is_load ? lq_space : sq_space;

    wire mmio_ready = (sq_count == 3'd0) & ~wb_busy_base & ~wb_busy_ext;
    wire mmio_ok = mmio_ready & ~mrv & ~icache_bus_active;

    wire issue_fire = issue_valid & ~issue_done_q &
                      (issue_is_mmio ? mmio_ok : issue_space);
    wire mmio_go = issue_fire & issue_is_mmio;
    wire issue_push = issue_fire & ~issue_is_mmio;

    // load 快路径: 队列空时本拍直接上总线, 省掉"进 LQ 再下一拍投递"的一拍
    //   约束: 不能越过更老的同址 store / 当前无空闲响应项 / 总线被 I-Cache 占用
    reg fast_lconf;
    always @(*) begin
        fast_lconf = 1'b0;
        for (i = 0; i < SQ_DEPTH; i = i + 1)
            if (sqv[i] && (sqa[i][28:2] == issue_addr[28:2])) fast_lconf = 1'b1;
        if (drv[0] && (dra[0][28:2] == issue_addr[28:2])) fast_lconf = 1'b1;
        if (drv[1] && (dra[1][28:2] == issue_addr[28:2])) fast_lconf = 1'b1;
    end

    // store 快路径(类似 RFU 直送): 数据就绪 + 队列空 + 无同址老 load
    assign fast_store = issue_push & issue_is_store & ~issue_store_tag &
                        (sq_count == 3'd0) & ~present_load & ~fast_conflict &
                        ~icache_bus_active;

`ifdef NO_FASTLOAD
    wire fast_load = 1'b0;
`else
    wire fast_load = issue_push & issue_is_load & (lq_count == 3'd0) &
                     ~issue_is_mmio & rq_space & ~fast_lconf &
                     ~icache_bus_active & ~present_store;
`endif

    wire accept_q = sram_req_accept & ~mmio_go;
    wire fast_load_accept = fast_load & accept_q;
    wire load_pop  = present_load  & accept_q;
    wire store_pop = present_store & accept_q;
    wire fast_accept = fast_store & accept_q;

    assign issue_stall = issue_valid & ~issue_done_q & ~issue_fire;

    // 总线输出: MMIO > 快路径 store > 队列请求
    assign sram_req_valid = mmio_go | fast_store | fast_load | present_load | present_store;
    assign sram_req_we    = mmio_go ? issue_we : (fast_store | present_store);
    assign sram_req_addr  = mmio_go ? issue_addr :
                            fast_store ? issue_addr :
                            fast_load  ? issue_addr :
                            (present_store ? sqa[0] : lqa[0]);
    assign sram_req_wdata = mmio_go ? issue_wdata :
                            fast_store ? issue_wdata : sqd[0];
    assign sram_req_be    = mmio_go ? issue_be :
                            fast_store ? issue_be :
                            (present_store ? sqb[0] : 4'b1111);

    // ============================================================
    // 4. 响应写回 / 忙位
    // ============================================================
    wire [31:0] sram_fmt  = ld_fmt(sram_rsp_data,  rqt[0], rql[0]);
    wire mmio_resp_write = mrv & ~rsp_pop;
    wire rsp_wr = rsp_pop | mmio_resp_write;
    wire [5:0]  rsp_wr_rd   = rsp_pop ? rqr[0] : mrr;
    wire [5:0]  rsp_wr_old  = rsp_pop ? rqo[0] : mrold;
    wire [31:0] rsp_wr_data = sram_pop ? sram_fmt : mrd;

    assign resp_we       = rsp_wr;
    assign resp_rd       = rsp_wr_rd;
    assign resp_old_prd  = rsp_wr_old;
    assign resp_data     = rsp_wr_data;

    wire set_bit = issue_fire & issue_is_load & (issue_rd != 6'd0);
    wire [47:0] set_vec = set_bit ? (48'b1 << issue_rd) : 48'b0;
    wire [47:0] clr_vec = (rsp_wr & (rsp_wr_rd != 6'd0)) ?
                          (48'b1 << rsp_wr_rd) : 48'b0;
    assign busy_out = busy_q | set_vec;

    always @(posedge clk) begin
        if (rst) begin
            st_cap_data <= 32'd0;
            st_cap_v    <= 1'b0;
        end else if (st_cap_hit) begin
            st_cap_data <= rsp_wr_data;
            st_cap_v    <= 1'b1;
        end else if (issue_push && issue_is_store) begin
            st_cap_v    <= 1'b0;
        end
    end

    always @(posedge clk) begin
        if (rst) busy_q <= 48'b0;
        else busy_q <= (busy_q | set_vec) & ~(clr_vec & ~set_vec);
    end

    // ============================================================
    // 5. issue_done: 同一 M 级指令只发射一次(外部停顿时可保持)
    // ============================================================
    always @(posedge clk) begin
        if (rst) issue_done_q <= 1'b0;
        else if (issue_fire) issue_done_q <= ~m_advance;
        else if (m_advance) issue_done_q <= 1'b0;
    end

    // ============================================================
    // 6. load 队列
    // ============================================================
    reg        lqv_n [0:LQ_DEPTH-1];
    reg [31:0] lqa_n [0:LQ_DEPTH-1];
    reg [5:0]  lqr_n [0:LQ_DEPTH-1];
    reg [5:0]  lqo_n [0:LQ_DEPTH-1];
    reg [2:0]  lqt_n [0:LQ_DEPTH-1];
    reg [15:0] lqs_n [0:LQ_DEPTH-1];
    integer    lq_push_idx;

    always @(*) begin
        for (i = 0; i < LQ_DEPTH; i = i + 1) begin
            lqv_n[i] = lqv[i]; lqa_n[i] = lqa[i];
            lqr_n[i] = lqr[i]; lqo_n[i] = lqo[i];
            lqt_n[i] = lqt[i]; lqs_n[i] = lqs[i];
        end
        if (load_pop) begin
            for (i = 0; i < LQ_DEPTH-1; i = i + 1) begin
                lqv_n[i] = lqv[i+1]; lqa_n[i] = lqa[i+1];
                lqr_n[i] = lqr[i+1]; lqo_n[i] = lqo[i+1];
                lqt_n[i] = lqt[i+1]; lqs_n[i] = lqs[i+1];
            end
            lqv_n[LQ_DEPTH-1] = 1'b0;
        end
        if (issue_push && issue_is_load && !fast_load_accept) begin
            lq_push_idx = lq_count - (load_pop ? 3'd1 : 3'd0);
            lqv_n[lq_push_idx] = 1'b1;
            lqa_n[lq_push_idx] = issue_addr;
            lqr_n[lq_push_idx] = issue_rd;
            lqo_n[lq_push_idx] = issue_old_prd;
            lqt_n[lq_push_idx] = issue_ld_type;
            lqs_n[lq_push_idx] = seq_q;
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            for (i = 0; i < LQ_DEPTH; i = i + 1) lqv[i] <= 1'b0;
        end else begin
            for (i = 0; i < LQ_DEPTH; i = i + 1) begin
                lqv[i] <= lqv_n[i]; lqa[i] <= lqa_n[i];
                lqr[i] <= lqr_n[i]; lqo[i] <= lqo_n[i];
                lqt[i] <= lqt_n[i]; lqs[i] <= lqs_n[i];
            end
        end
    end

    // ============================================================
    // 7. store 队列(含响应回填与同址检查)
    // ============================================================
    reg        sqv_n [0:SQ_DEPTH-1];
    reg [31:0] sqa_n [0:SQ_DEPTH-1];
    reg [31:0] sqd_n [0:SQ_DEPTH-1];
    reg [3:0]  sqb_n [0:SQ_DEPTH-1];
    reg [1:0]  sqz_n [0:SQ_DEPTH-1];
    reg [5:0]  sqr_n [0:SQ_DEPTH-1];
    reg        squ_n [0:SQ_DEPTH-1];
    reg [15:0] sqs_n [0:SQ_DEPTH-1];
    integer    sq_push_idx;

    always @(*) begin
        for (i = 0; i < SQ_DEPTH; i = i + 1) begin
            sqv_n[i] = sqv[i]; sqa_n[i] = sqa[i]; sqd_n[i] = sqd[i];
            sqb_n[i] = sqb[i]; sqz_n[i] = sqz[i]; sqr_n[i] = sqr[i];
            squ_n[i] = squ[i]; sqs_n[i] = sqs[i];
        end
        if (store_pop) begin
            for (i = 0; i < SQ_DEPTH-1; i = i + 1) begin
                sqv_n[i] = sqv[i+1]; sqa_n[i] = sqa[i+1]; sqd_n[i] = sqd[i+1];
                sqb_n[i] = sqb[i+1]; sqz_n[i] = sqz[i+1]; sqr_n[i] = sqr[i+1];
                squ_n[i] = squ[i+1]; sqs_n[i] = sqs[i+1];
            end
            sqv_n[SQ_DEPTH-1] = 1'b0;
        end
        // 响应回填: 所有等待该 rd 的 store
        if (rsp_wr) begin
            for (i = 0; i < SQ_DEPTH; i = i + 1) begin
                if (sqv_n[i] && squ_n[i] && (sqr_n[i] == rsp_wr_rd)) begin
                    sqd_n[i] = st_fmt(rsp_wr_data, sqz_n[i]);
                    squ_n[i] = 1'b0;
                end
            end
        end
        if (issue_push && issue_is_store && !fast_accept) begin
            sq_push_idx = sq_count - (store_pop ? 3'd1 : 3'd0);
            sqv_n[sq_push_idx] = 1'b1;
            sqa_n[sq_push_idx] = issue_addr;
            sqb_n[sq_push_idx] = issue_be;
            sqz_n[sq_push_idx] = issue_st_size;
            sqr_n[sq_push_idx] = issue_rd;
            sqs_n[sq_push_idx] = seq_q;
            if (issue_store_tag && st_cap_v) begin
                sqd_n[sq_push_idx] = st_fmt(st_cap_data, issue_st_size);
                squ_n[sq_push_idx] = 1'b0;
            end else if (issue_store_tag && rsp_wr && (rsp_wr_rd == issue_rd)) begin
                sqd_n[sq_push_idx] = st_fmt(rsp_wr_data, issue_st_size);
                squ_n[sq_push_idx] = 1'b0;
            end else begin
                sqd_n[sq_push_idx] = issue_wdata;
                squ_n[sq_push_idx] = issue_store_tag;
            end
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            for (i = 0; i < SQ_DEPTH; i = i + 1) sqv[i] <= 1'b0;
        end else begin
            for (i = 0; i < SQ_DEPTH; i = i + 1) begin
                sqv[i] <= sqv_n[i]; sqa[i] <= sqa_n[i]; sqd[i] <= sqd_n[i];
                sqb[i] <= sqb_n[i]; sqz[i] <= sqz_n[i]; sqr[i] <= sqr_n[i];
                squ[i] <= squ_n[i]; sqs[i] <= sqs_n[i];
            end
        end
    end

    // ============================================================
    // 8. 响应标签队列
    // ============================================================
    reg        rqv_n [0:RQ_DEPTH-1];
    reg [5:0]  rqr_n [0:RQ_DEPTH-1];
    reg [5:0]  rqo_n [0:RQ_DEPTH-1];
    reg [2:0]  rqt_n [0:RQ_DEPTH-1];
    reg [1:0]  rql_n [0:RQ_DEPTH-1];
    reg        rqe_n [0:RQ_DEPTH-1];
    integer    rq_push_idx;

    always @(*) begin
        for (i = 0; i < RQ_DEPTH; i = i + 1) begin
            rqv_n[i] = rqv[i]; rqr_n[i] = rqr[i]; rqo_n[i] = rqo[i];
            rqt_n[i] = rqt[i]; rql_n[i] = rql[i]; rqe_n[i] = rqe[i];
        end
        if (rsp_pop) begin
            for (i = 0; i < RQ_DEPTH-1; i = i + 1) begin
                rqv_n[i] = rqv[i+1]; rqr_n[i] = rqr[i+1]; rqo_n[i] = rqo[i+1];
                rqt_n[i] = rqt[i+1]; rql_n[i] = rql[i+1]; rqe_n[i] = rqe[i+1];
            end
            rqv_n[RQ_DEPTH-1] = 1'b0;
        end
        if (load_pop || fast_load_accept) begin
            rq_push_idx = rq_count - (rsp_pop ? 3'd1 : 3'd0);
            rqv_n[rq_push_idx] = 1'b1;
            rqr_n[rq_push_idx] = load_pop ? lqr[0] : issue_rd;
            rqo_n[rq_push_idx] = load_pop ? lqo[0] : issue_old_prd;
            rqt_n[rq_push_idx] = load_pop ? lqt[0] : issue_ld_type;
            rql_n[rq_push_idx] = load_pop ? lqa[0][1:0] : issue_addr[1:0];
            // 接受时队列(扣除同拍响应)为空 -> 该 load 是队首, 允许 T+1 早期响应
            rqe_n[rq_push_idx] = (rq_count == (rsp_pop ? 3'd1 : 3'd0));
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            for (i = 0; i < RQ_DEPTH; i = i + 1) rqv[i] <= 1'b0;
        end else begin
            for (i = 0; i < RQ_DEPTH; i = i + 1) begin
                rqv[i] <= rqv_n[i]; rqr[i] <= rqr_n[i]; rqo[i] <= rqo_n[i];
                rqt[i] <= rqt_n[i]; rql[i] <= rql_n[i]; rqe[i] <= rqe_n[i];
            end
        end
    end

    // ============================================================
    // 9. 每通道响应预期(2 拍移位, 精确对齐 rd_hold2)
    // ============================================================
    always @(posedge clk) begin
        if (rst) begin
            exp_sr[0] <= 2'b00;
            exp_sr[1] <= 2'b00;
        end else begin
            exp_sr[0] <= {1'b0, exp_sr[0][1]};
            exp_sr[1] <= {1'b0, exp_sr[1][1]};
            if (load_pop || fast_load_accept) begin
                if (is_ext_addr(load_pop ? lqa[0] : issue_addr)) exp_sr[1][1] <= 1'b1;
                else                                             exp_sr[0][1] <= 1'b1;
            end
            // 早期命中已在本拍响应(exp bit0 尚未置位), 撤销 T+2 的 SRAM 响应预期
            if (sram_pop && ~rsp_exp_this) exp_sr[1] <= 2'b00;
        end
    end

    // ============================================================
    // 10. store 排空地址跟踪(2 拍写缓冲)
    // ============================================================
    always @(posedge clk) begin
        if (rst) begin
            drv[0] <= 1'b0; drv[1] <= 1'b0;
            drc[0] <= 2'd0; drc[1] <= 2'd0;
        end else begin
            if (store_pop || fast_accept) begin
                if (is_ext_addr(fast_accept ? issue_addr : sqa[0])) begin
                    drv[1] <= 1'b1;
                    dra[1] <= fast_accept ? issue_addr : sqa[0];
                    drc[1] <= 2'd2;
                end else begin
                    drv[0] <= 1'b1;
                    dra[0] <= fast_accept ? issue_addr : sqa[0];
                    drc[0] <= 2'd2;
                end
            end
            if (drv[0]) begin
                if (drc[0] == 2'd2) drc[0] <= 2'd1;
                else begin drv[0] <= 1'b0; drc[0] <= 2'd0; end
            end
            if (drv[1]) begin
                if (drc[1] == 2'd2) drc[1] <= 2'd1;
                else begin drv[1] <= 1'b0; drc[1] <= 2'd0; end
            end
        end
    end

    // ============================================================
    // 11. 序号与轮转优先级
    // ============================================================
    always @(posedge clk) begin
        if (rst) seq_q <= 16'd0;
        else if (issue_push) seq_q <= seq_q + 16'd1;
    end

    // ============================================================
    // 12. MMIO 响应寄存器
    // ============================================================
    always @(posedge clk) begin
        if (rst) begin
            mrv <= 1'b0; mrr <= 6'd0; mrold <= 6'd0; mrd <= 32'd0;
        end else if (mmio_go && !issue_we) begin
            mrv <= 1'b1;
            mrr <= issue_rd;
            mrold <= issue_old_prd;
            mrd <= ld_fmt(mmio_rdata, issue_ld_type, issue_addr[1:0]);
        end else if (mmio_resp_write) begin
            mrv <= 1'b0;
        end
    end


`ifdef LSU_TRACE
    always @(posedge clk) if (!rst) begin
        if (issue_push) $display("[%0t] ISSUE st=%b addr=%h rd=%0d stag=%b wd=%h",
             $time, issue_is_store, issue_addr, issue_rd, issue_store_tag, issue_wdata);
        if (fast_load_accept) $display("[%0t]   FASTLD addr=%h rd=%0d", $time, issue_addr, issue_rd);
        if (fast_accept)      $display("[%0t]   FASTST addr=%h", $time, issue_addr);
        if (load_pop)         $display("[%0t]   LDPOP  addr=%h rd=%0d", $time, lqa[0], lqr[0]);
        if (store_pop)        $display("[%0t]   STPOP  addr=%h", $time, sqa[0]);
        if (rsp_wr)           $display("[%0t]   RSP    rd=%0d data=%h", $time, rsp_wr_rd, rsp_wr_data);
        if (st_wait_m)        $display("[%0t]   STWAIT rd=%0d rsp=%b/%0d", $time, issue_rd, rsp_wr, rsp_wr_rd);
        if (st_cap_hit)       $display("[%0t]   STCAP  rd=%0d data=%h", $time, issue_rd, rsp_wr_data);
        if (issue_push && issue_is_store) $display("[%0t]   STPUSH capv=%b wd=%h", $time, st_cap_v, issue_wdata);
    end
`endif
endmodule
