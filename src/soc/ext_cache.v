`timescale 1ns / 1ps
// ============================================================
// ext_cache.v —— ExtRAM 读缓存(16KiB, 词粒度, 直接映射, 写通)
//
// 机制参考(公开设计): skyhgzsh/loongsoncup2026 的 EXT_CACHE
//   —— 投机读: tag 不在 SRAM 请求路径上, load 先发 SRAM, 一拍后
//      查表; 命中则把还在控制器 hold 里的请求撤回(cancel), 用缓存
//      数据响应; miss 则让 SRAM 响应照常回来并回填。
//   本文件按本核的 LSU/控制器接口重写, 不是原样移植。
//
// 地址划分(Ext 物理 0x00400000..0x007FFFFF, 4 个 1MiB 区):
//   index = {waddr[19], waddr[18], waddr[9:0]}   (12 位, 4096 词)
//   tag   = waddr[17:10]                          (8 位 + valid)
//   waddr = paddr[21:2]
//   效果: 0x804/0x805/0x806/0x807 各占 1/4, 矩阵 A/B/C 互不冲突;
//   16x16 的 B 矩阵(1KiB)可整块常驻。
//
// 时序(load 在 T 被控制器接受):
//   T   : 锁存地址, 启动 tag/data BRAM 读
//   T+1 : tag/data 有效, 命中 -> cancel 拉高(控制器在 rd_active 撤销)
//   T+2 : 命中 -> cache_rsp_valid; miss -> SRAM 响应回来并回填
//   命中与 miss 的响应都在 T+2, LSU 的响应预期不用改。
// ============================================================
module ext_cache(
    input  wire        clk,
    input  wire        rst,

    // LSU 请求总线观察(来自顶层; 已被 I-Cache 优先仲裁)
    input  wire        lsu_req_valid,
    input  wire        lsu_req_we,
    input  wire [31:0] lsu_req_addr,
    input  wire        lsu_req_accept,   // 控制器接受本拍请求

    // Ext SRAM 的数据响应(miss 路径)
    input  wire        ext_rsp_valid,
    input  wire [31:0] ext_rsp_data,

    // 响应标签队列为空(本次 load 是队首)才允许 T+1 早期响应
    input  wire        rspq_empty,

    // 缓存响应(送 LSU 早期响应口)
    output wire        cache_rsp_valid,
    output wire [31:0] cache_rsp_data,

    // 撤销 Ext 控制器的投机读
    output wire        cache_cancel
);
    localparam WORDS = 4096;
    localparam IDX_W = 12;
    localparam TAG_W = 8;

    function is_ext;
        input [31:0] a;
        reg [28:0] p;
        begin
            p = a[28:0];
            is_ext = (p >= 29'h00400000) && (p <= 29'h007FFFFF);
        end
    endfunction

    wire [31:0] paddr = {3'b000, lsu_req_addr[28:0]};
    wire [19:0] waddr = paddr[21:2];
    wire [IDX_W-1:0] req_idx = {waddr[19], waddr[18], waddr[9:0]};
    wire [TAG_W-1:0] req_tag = waddr[17:10];

    reg [31:0]    dmem [0:WORDS-1];
    reg [TAG_W:0] tmem [0:WORDS-1];

    reg [IDX_W-1:0] ld_idx_q;
    reg [TAG_W-1:0] ld_tag_q;
    reg             ld_pending_q;

    reg [TAG_W:0] tag_q;
    reg [31:0]    data_q;
    reg           hit_q;
    reg           rq_empty_q;

    reg             st_valid_d1, st_valid_d2;
    reg [IDX_W-1:0] st_idx_d1, st_idx_d2;

    wire acc_load  = lsu_req_accept & ~lsu_req_we & is_ext(lsu_req_addr);
    wire acc_store = lsu_req_accept &  lsu_req_we & is_ext(lsu_req_addr);
    wire [IDX_W-1:0] st_idx = req_idx;

    wire fill_alias = (st_valid_d1 && (st_idx_d1 == ld_idx_q)) ||
                      (st_valid_d2 && (st_idx_d2 == ld_idx_q)) ||
                      (acc_store && (st_idx == ld_idx_q));
    wire fill_en = ext_rsp_valid & ld_pending_q & ~hit_q & ~acc_store & ~fill_alias;

    wire hit_comb = ld_pending_q && tag_q[TAG_W] &&
                    (tag_q[TAG_W-1:0] == ld_tag_q);
    wire early_ok = hit_comb & rq_empty_q;

    assign cache_cancel    = early_ok;
    assign cache_rsp_valid = early_ok;
    assign cache_rsp_data  = data_q;

    integer ci;
    initial begin
        for (ci = 0; ci < WORDS; ci = ci + 1) begin
            dmem[ci] = 32'b0;
            tmem[ci] = {(TAG_W+1){1'b0}};
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            ld_pending_q <= 1'b0;
            hit_q        <= 1'b0;
            rq_empty_q   <= 1'b0;
            st_valid_d1  <= 1'b0;
            st_valid_d2  <= 1'b0;
        end else begin
            // 接受 load: 锁存标签/索引, 启动 BRAM 读
            if (acc_load) begin
                ld_idx_q     <= req_idx;
                ld_tag_q     <= req_tag;
                ld_pending_q <= 1'b1;
                rq_empty_q   <= rspq_empty;
                tag_q        <= tmem[req_idx];
                data_q       <= dmem[req_idx];
            end else if (hit_q || ext_rsp_valid) begin
                ld_pending_q <= 1'b0;
            end

            hit_q <= hit_comb;

            // miss 回填(命中时控制器已撤销, ext_rsp_valid 不会来)
            if (fill_en) begin
                tmem[ld_idx_q] <= {1'b1, ld_tag_q};
                dmem[ld_idx_q] <= ext_rsp_data;
            end

            // store 写通: 直接失效该行
            if (acc_store) tmem[st_idx] <= {(TAG_W+1){1'b0}};

            // 最近两拍 store 索引, 防止在途回填写回 store 前的旧值
            st_valid_d1 <= acc_store;
            st_idx_d1   <= st_idx;
            st_valid_d2 <= st_valid_d1;
            st_idx_d2   <= st_idx_d1;
        end
    end

`ifdef CACHE_STAT
    integer st_load, st_early, st_miss, st_nonempty;
    initial begin st_load = 0; st_early = 0; st_miss = 0; st_nonempty = 0; end
    always @(posedge clk) begin
        if (!rst) begin
            if (acc_load) st_load    <= st_load + 1;
            if (acc_load && !rspq_empty) st_nonempty <= st_nonempty + 1;
            if (early_ok) st_early   <= st_early + 1;
            if (ext_rsp_valid && ld_pending_q && !hit_comb) st_miss <= st_miss + 1;
        end
    end
    final $display("CACHE_STAT load=%0d nonempty=%0d early=%0d miss=%0d",
                   st_load, st_nonempty, st_early, st_miss);
`endif

endmodule
