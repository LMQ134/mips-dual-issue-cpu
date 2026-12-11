`timescale 1ns / 1ps
// ============================================================
// mips2.v —— 双发射核顶层 (与 mips 同接口 + 第二条取指)
//   * 译码/控制在 datapath2 内部(lane0/lane1 各一套 controller)
//   * fetch_stall: 取指未被接受, 接 I-Cache 的 pipeline_stall
// ============================================================
module mips2(
    input  wire        clk,
    input  wire        rst,

    // 指令访存接口
    output wire [31:0] pc_out,
    output wire [31:0] next_pc,
    input  wire [31:0] instr_in,
    input  wire [31:0] instr1_in,
    input  wire        pair_ok_in,
    output wire        fetch_stall,

    // 解耦访存总线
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

    // MMIO / 外部状态
    input  wire [31:0] mem_rdata,
    input  wire        wb_busy_base,
    input  wire        wb_busy_ext,
    input  wire        icache_bus_active,

    input  wire        icache_miss_stall,

    output wire        total_cpu_stall,
    output wire        stall_noext
);

    wire stallf_w, stalle_w, stalld_w, stallm_w, flushe_w;
    wire [31:0] instrd_w;

    assign total_cpu_stall = stallf_w | stalle_w | stalld_w | stallm_w;

    datapath2 datapath(
        .clk(clk),
        .rst(rst),
        .instr(instr_in),
        .instr1(instr1_in),
        .instr1_ok(pair_ok_in),
        .pc_out(pc_out),
        .next_pc(next_pc),
        .instrd(instrd_w),
        .fetch_stall(fetch_stall),
        .icache_miss(icache_miss_stall),
        .mem_rdata(mem_rdata),
        .lsu_req_valid(lsu_req_valid),
        .lsu_req_we(lsu_req_we),
        .lsu_req_addr(lsu_req_addr),
        .lsu_req_wdata(lsu_req_wdata),
        .lsu_req_be(lsu_req_be),
        .lsu_req_accept(lsu_req_accept),
        .lsu_rsp_valid(lsu_rsp_valid),
        .lsu_rsp_data(lsu_rsp_data),
        .lsu_rsp_ch(lsu_rsp_ch),
        .lsu_rspq_empty(lsu_rspq_empty),
        .wb_busy_base(wb_busy_base),
        .wb_busy_ext(wb_busy_ext),
        .icache_bus_active(icache_bus_active),
        .byte_sel_m(),
        .stalle(stalle_w),
        .stallm(stallm_w),
        .stalld(stalld_w),
        .stallf(stallf_w),
        .flushe(flushe_w),
        .stall_noext(stall_noext)
    );

endmodule
