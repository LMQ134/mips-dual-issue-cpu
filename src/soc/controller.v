`timescale 1ns / 1ps

module controller(
    input wire [5:0] op, funct,
    input wire clka, rst,
    input wire [4:0] rs,          
    input wire equald, flushe,
    input wire stallm, stalld,

    output wire alusrce, regdste, regwritew, regwritem, memwritem, memtoregw, memtorege, pcsrc, jump,
    output wire regwritee, branch, memtoregm, sign_ext,
    output wire jale, jalm, jalw,

    output wire jr,
    output wire [4:0] alucontrole,
    output wire memwritee,      // 【load-store转发】E 级存储标志
    output wire mfhiw, mflow,   // 【除法】mfhi/mflo 标志 (W 级, 写回选择)
    output wire mfhim, mflom,   // 【除法】mfhi/mflo 标志 (M 级, 前递数据选择)
    input wire stalle
    // 🔪 这里已经删除了所有 mdu_busy, exc_req, 异常输出 等多余端口
);

    wire [3:0] aluop;
    wire [4:0] alucontrol;
    wire alusrc, regdst;
    wire jald, bne;
    wire regwrite_md;
    // 【除法】mfhi/mflo 标志流水线中间信号
    wire mfhid, mflod;

    wire jalr_d = (op == 6'b000000) && (funct == 6'b001001);
    wire is_jr   = (op == 6'b000000) && (funct == 6'b001000);
    wire is_jalr = (op == 6'b000000) && (funct == 6'b001001);

    // 【除法】div/divu 不写回通用寄存器 (结果在 HI/LO);
    //   mfhi/mflo 是 R 型写 rd, 标志沿流水线传到 W 级选写回数据
    //   注意: 必须限定 op==000000 (R 型), 否则 I 型指令的立即数低 6 位
    //   会误判 funct (如 lui a3,0x10 的立即数 0x10 == mfhi 的 funct)
    wire is_div  = (op == 6'b000000) && ((funct == 6'b011010) || (funct == 6'b011011));
    wire is_mfhi = (op == 6'b000000) && (funct == 6'b010000);
    wire is_mflo = (op == 6'b000000) && (funct == 6'b010010);

    assign jr = is_jr | is_jalr;
    wire jal_d_final = jald | is_jalr;

    // 写使能判定 (去除了所有异常和协处理器的限制; div 不写回)
    wire regwrite = regwrite_md & (~is_jr) & (~is_div);
    wire memtoreg, memwrite;
    wire memwrite_d = memwrite;

    // 主控制器
    maindec maindec(
        .op(op),
        .memtoreg(memtoreg),
        .memwrite(memwrite),
        .branch(branch),
        .alusrc(alusrc),
        .regdst(regdst),
        .regwrite(regwrite_md), 
        .jump(jump),
        .aluop(aluop),
        .sign_ext(sign_ext),
        .jal(jald),
        .bne(bne)
    );

    // ALU 控制器
    aludec aludec(
        .funct(funct),
        .aluop(aluop),
        .alucontrol(alucontrol)
    );

    assign pcsrc = branch & (bne ^ equald);

    // ==========================================
    // 流水线段间寄存器传导
    // ==========================================

    // D -> E 阶段寄存器：去除了 exc_req 冲刷
    flopenrc #(.WIDTH(13)) r1d(
        .clk(clka),
        .rst(rst),
        .en(~stalle),
        .clear(flushe),
        .d({regdst, alusrc, regwrite, memwrite_d, memtoreg, alucontrol, jal_d_final, is_mfhi, is_mflo}),
        .q({regdste, alusrce, regwritee, memwritee, memtorege, alucontrole, jale, mfhid, mflod})
    );

    // E -> M 阶段寄存器：去除了 exc_req 冲刷
    flopenrc #(.WIDTH(6)) r1e(
        .clk(clka),
        .rst(rst),
        .en(~stallm),
        .clear(1'b0),
        .d({regwritee, memtorege, memwritee, jale, mfhid, mflod}),
        .q({regwritem, memtoregm, memwritem, jalm, mfhim, mflom})
    );

    // M -> W 阶段寄存器
    flopenrc #(.WIDTH(5)) r1w(
        .clk(clka),
        .rst(rst),
        .en(~stallm),
        .clear(1'b0),
        .d({regwritem, memtoregm, jalm, mfhim, mflom}),
        .q({regwritew, memtoregw, jalw, mfhiw, mflow})
    );

endmodule