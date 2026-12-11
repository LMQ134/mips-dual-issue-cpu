`timescale 1ns / 1ps

module mips (
    input  wire        clk,
    input  wire        rst,

    // 指令访存接口
    output wire [31:0] pc_out,
    output wire [31:0] next_pc,
    input  wire [31:0] instr_in,

    // ===== 解耦访存: LSU 请求总线 (送顶层与 I-Cache 仲裁) =====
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

    // MMIO (UART) 读数据 / 外部状态
    input  wire [31:0] mem_rdata,
    input  wire        wb_busy_base,
    input  wire        wb_busy_ext,
    input  wire        icache_bus_active,

    // 暂停信号 (icache miss 直达)
    input  wire        icache_miss_stall,

    // 供 Testbench 监控 / I-Cache stall buffer
    output wire        total_cpu_stall,
    output wire        stall_noext
);

    wire stallf_wire;
    wire stalle_wire;
    wire stalld_wire;
    wire stallm;

    wire sign_ext;
    wire memtoregw, memtorege, memtoregm, pcsrc, alusrc, regdst, regwritew, regwritem, memwritem, regwritee;
    wire [4:0] alucontrol;
    wire jump;
    wire flushe;
    wire branchd;
    wire equald;
    wire jale, jalw, jalm;
    wire jr;
    wire memwrite_m;
    wire memwritee;
    wire [3:0] byte_sel_m;
    wire mfhiw, mflow;
    wire mfhim, mflom;

    wire [31:0] instr_d;

    assign total_cpu_stall = stallf_wire | stalle_wire | stalld_wire | stallm;

`ifdef CPU_STAT
    // 停顿来源分解(仅仿真): 各类停顿分别计数, 可多次重叠
    integer c_cyc, c_any, c_f, c_d, c_e, c_m, c_ic, c_nofetch;
    initial begin
        c_cyc = 0; c_any = 0; c_f = 0; c_d = 0; c_e = 0; c_m = 0;
        c_ic = 0; c_nofetch = 0;
    end
    always @(posedge clk) begin
        if (!rst) begin
            c_cyc <= c_cyc + 1;
            if (total_cpu_stall) c_any <= c_any + 1;
            if (stallf_wire) c_f <= c_f + 1;
            if (stalld_wire) c_d <= c_d + 1;
            if (stalle_wire) c_e <= c_e + 1;
            if (stallm)      c_m <= c_m + 1;
            if (icache_miss_stall) c_ic <= c_ic + 1;
            if (!icache_miss_stall && !total_cpu_stall) c_nofetch <= c_nofetch + 1;
        end
    end
    final $display("CPU_STAT cyc=%0d stall_any=%0d stallf=%0d stalld=%0d stalle=%0d stallm=%0d icache_miss=%0d nostall=%0d",
                   c_cyc, c_any, c_f, c_d, c_e, c_m, c_ic, c_nofetch);
`endif

    datapath datapath(
        .clka(clk),
        .rst(rst),
        .instr(instr_in),
        .instrd(instr_d),
        .mem_rdata(mem_rdata),
        .pc_out(pc_out),
        .next_pc(next_pc),
        .pcsrc(pcsrc),
        .memtoregw(memtoregw),
        .memtorege(memtorege),
        .memtoregm(memtoregm),
        .alusrc(alusrc),
        .regdst(regdst),
        .regwritew(regwritew),
        .regwritem(regwritem),
        .memwritem(memwrite_m),
        .regwritee(regwritee),
        .jump(jump),
        .branchd(branchd),
        .equald(equald),
        .alucontrol(alucontrol),
        .flushe(flushe),
        .stallf(stallf_wire),
        .stalle(stalle_wire),
        .stalld(stalld_wire),
        .jale(jale),
        .jalw(jalw),
        .jalm(jalm),
        .jr(jr),
        .mfhiw(mfhiw),
        .mflow(mflow),
        .mfhim(mfhim),
        .mflom(mflom),
        .sign_ext(sign_ext),
        .byte_sel_m(byte_sel_m),
        .memwritee(memwritee),
        .icache_miss(icache_miss_stall),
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
        .stallm(stallm),
        .stall_noext(stall_noext)
    );

    controller controller(
        .op(instr_d[31:26]),
        .funct(instr_d[5:0]),
        .rs(instr_d[25:21]),
        .clka(clk),
        .rst(rst),
        .equald(equald),
        .pcsrc(pcsrc),
        .memtoregw(memtoregw),
        .memtorege(memtorege),
        .memtoregm(memtoregm),
        .alusrce(alusrc),
        .regdste(regdst),
        .regwritew(regwritew),
        .stalle(stalle_wire),
        .stalld(stalld_wire),
        .regwritem(regwritem),
        .memwritem(memwrite_m),
        .regwritee(regwritee),
        .branch(branchd),
        .jump(jump),
        .alucontrole(alucontrol),
        .flushe(flushe),
        .stallm(stallm),
        .sign_ext(sign_ext),
        .jale(jale),
        .jalw(jalw),
        .jalm(jalm),
        .jr(jr),
        .mfhiw(mfhiw),
        .mflow(mflow),
        .mfhim(mfhim),
        .mflom(mflom),
        .memwritee(memwritee)
    );

endmodule
