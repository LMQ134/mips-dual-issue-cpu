`timescale 1ns/1ps
// debug_tb.v — 单步观察 PC / 总线, 用于 LSU 移植调试
module debug_tb;
  parameter MAXCYC = 5000;

  reg clk_50M = 0, clk_11M0592 = 0;
  always #10 clk_50M = ~clk_50M;
  always #45.35 clk_11M0592 = ~clk_11M0592;

  reg reset_btn = 1;
  reg [3:0] touch_btn = 0;
  reg [31:0] dip_sw = 0;
  wire [15:0] leds;
  wire [7:0] dpy0, dpy1;
  wire txd;
  reg rxd = 1'b1;

  wire [31:0] base_ram_data, ext_ram_data;
  wire [19:0] base_ram_addr, ext_ram_addr;
  wire [3:0] base_ram_be_n, ext_ram_be_n;
  wire base_ram_ce_n, base_ram_oe_n, base_ram_we_n;
  wire ext_ram_ce_n, ext_ram_oe_n, ext_ram_we_n;
  wire [22:0] flash_a;
  wire [15:0] flash_d;
  wire flash_rp_n, flash_vpen, flash_ce_n, flash_oe_n, flash_we_n, flash_byte_n;
  wire video_clk, video_hsync, video_vsync, video_de;
  wire [2:0] video_red, video_green;
  wire [1:0] video_blue;

  thinpad_top #(.SIM(1)) u_top (
    .clk_50M(clk_50M), .clk_11M0592(clk_11M0592),
    .clock_btn(1'b0), .reset_btn(reset_btn),
    .touch_btn(touch_btn), .dip_sw(dip_sw),
    .leds(leds), .dpy0(dpy0), .dpy1(dpy1),
    .base_ram_data(base_ram_data), .base_ram_addr(base_ram_addr),
    .base_ram_be_n(base_ram_be_n), .base_ram_ce_n(base_ram_ce_n),
    .base_ram_oe_n(base_ram_oe_n), .base_ram_we_n(base_ram_we_n),
    .ext_ram_data(ext_ram_data), .ext_ram_addr(ext_ram_addr),
    .ext_ram_be_n(ext_ram_be_n), .ext_ram_ce_n(ext_ram_ce_n),
    .ext_ram_oe_n(ext_ram_oe_n), .ext_ram_we_n(ext_ram_we_n),
    .txd(txd), .rxd(rxd),
    .flash_a(flash_a), .flash_d(flash_d),
    .flash_rp_n(flash_rp_n), .flash_vpen(flash_vpen),
    .flash_ce_n(flash_ce_n), .flash_oe_n(flash_oe_n),
    .flash_we_n(flash_we_n), .flash_byte_n(flash_byte_n),
    .video_clk(video_clk), .video_hsync(video_hsync),
    .video_vsync(video_vsync), .video_de(video_de),
    .video_red(video_red), .video_green(video_green), .video_blue(video_blue)
  );

  reg [31:0] base_mem [0:1048575];
  reg [31:0] ext_mem  [0:1048575];
  integer i;
  initial begin
    for (i = 0; i < 1048576; i = i + 1) begin
      base_mem[i] = 32'h0;
      ext_mem[i]  = 32'h0;
    end
    $readmemh("build/sim/uverify/base.hex", base_mem, 0, 1048575);
    $readmemh("build/sim/uverify/ext.hex",  ext_mem,  0, 1048575);
  end

  assign base_ram_data = (!base_ram_ce_n && !base_ram_oe_n && base_ram_we_n) ? base_mem[base_ram_addr] : 32'bz;
  assign ext_ram_data  = (!ext_ram_ce_n && !ext_ram_oe_n && ext_ram_we_n) ? ext_mem[ext_ram_addr] : 32'bz;

  always @* begin
    if (!base_ram_ce_n && !base_ram_we_n) begin
      if (!base_ram_be_n[0]) base_mem[base_ram_addr][ 7:0] = base_ram_data[ 7:0];
      if (!base_ram_be_n[1]) base_mem[base_ram_addr][15:8] = base_ram_data[15:8];
      if (!base_ram_be_n[2]) base_mem[base_ram_addr][23:16]= base_ram_data[23:16];
      if (!base_ram_be_n[3]) base_mem[base_ram_addr][31:24]= base_ram_data[31:24];
    end
    if (!ext_ram_ce_n && !ext_ram_we_n) begin
      if (!ext_ram_be_n[0]) ext_mem[ext_ram_addr][ 7:0] = ext_ram_data[ 7:0];
      if (!ext_ram_be_n[1]) ext_mem[ext_ram_addr][15:8] = ext_ram_data[15:8];
      if (!ext_ram_be_n[2]) ext_mem[ext_ram_addr][23:16]= ext_ram_data[23:16];
      if (!ext_ram_be_n[3]) ext_mem[ext_ram_addr][31:24]= ext_ram_data[31:24];
    end
  end

  integer cyc = 0;
  reg [31:0] pc_prev = 0;
  reg [31:0] spin = 0;
  initial begin
    reset_btn = 1;
    #200;
    reset_btn = 0;
  end

  always @(posedge u_top.clk_sys) begin
    if (!u_top.sys_rst) begin
      cyc = cyc + 1;
      if (u_top.cpu_pc != pc_prev) begin
        $display("[%0d] PC=%h instr=%h b_ce=%b b_we=%b b_oe=%b b_addr=%h b_data=%h | e_ce=%b e_we=%b e_addr=%h e_data=%h",
          cyc, u_top.cpu_pc, u_top.cpu_instr,
          u_top.base_ram_ce_n, u_top.base_ram_we_n, u_top.base_ram_oe_n,
          u_top.base_ram_addr, base_ram_data,
          u_top.ext_ram_ce_n, u_top.ext_ram_we_n, u_top.ext_ram_addr, ext_ram_data);
        pc_prev = u_top.cpu_pc;
      end
      if (u_top.cpu_pc >= 32'h80000010 && u_top.cpu_pc <= 32'h80000014) spin = spin + 1;
      else spin = 0;
      if (spin >= 64) begin
        $display("RETURNED at cycle %0d", cyc);
        $finish;
      end
      if (u_top.u_mips.datapath.stalld === 1'b0 && u_top.icache_miss_stall === 1'b0)
        $display("I %h", u_top.u_mips.datapath.pcd);   // I_TRACE
      if (u_top.u_mips.datapath.is_mul_m || u_top.u_mips.datapath.is_mul_e)
        $display("  MULc%0d e=%b m=%b prd_e=%0d prd_m=%0d prd_w=%0d mdu=%h aluw=%h we3=%b wa3=%0d wd3=%h",
          cyc, u_top.u_mips.datapath.is_mul_e, u_top.u_mips.datapath.is_mul_m,
          u_top.u_mips.datapath.prd_e, u_top.u_mips.datapath.prd_m,
          u_top.u_mips.datapath.prd_w, u_top.u_mips.datapath.mdu_result,
          u_top.u_mips.datapath.alu_resultmw,
          u_top.u_mips.datapath.regfile_we3, u_top.u_mips.datapath.regfile_wa3,
          u_top.u_mips.datapath.regfile_wd3);
      if (cyc >= 120 && cyc <= 180)
        $display("   LSU busy=%h lq=%0d sq=%0d rq=%0d exp=%b/%b ilv=%b iacc=%b lpop=%b spop=%b rspv=%b rpop=%b istall=%b stallm=%b bstall=%b waw=%b",
          u_top.u_mips.datapath.busy_out,
          u_top.u_mips.datapath.lsu_inst.lq_count,
          u_top.u_mips.datapath.lsu_inst.sq_count,
          u_top.u_mips.datapath.lsu_inst.rq_count,
          u_top.u_mips.datapath.lsu_inst.exp_sr[0],
          u_top.u_mips.datapath.lsu_inst.exp_sr[1],
          u_top.u_mips.datapath.lsu_inst.sram_req_valid,
          u_top.u_mips.datapath.lsu_inst.sram_req_accept,
          u_top.u_mips.datapath.lsu_inst.load_pop,
          u_top.u_mips.datapath.lsu_inst.store_pop,
          u_top.u_mips.datapath.lsu_inst.sram_rsp_valid,
          u_top.u_mips.datapath.lsu_inst.rsp_pop,
          u_top.u_mips.datapath.lsu_issue_stall,
          u_top.u_mips.datapath.stallm,
          u_top.u_mips.datapath.busy_stall_d,
          u_top.u_mips.datapath.waw_stall);
      if (cyc >= 268 && cyc <= 282)
        $display("   SQ ial=%b ia=%h iw=%h alu=%h rd2m=%h | req v=%b we=%b a=%h wd=%h | sq0 v=%b a=%h d=%h u=%b",
          u_top.u_mips.datapath.lsu_inst.issue_valid,
          u_top.u_mips.datapath.lsu_inst.issue_addr,
          u_top.u_mips.datapath.lsu_inst.issue_wdata,
          u_top.u_mips.datapath.alu_resultm,
          u_top.u_mips.datapath.rd2m,
          u_top.u_mips.datapath.lsu_inst.sram_req_valid,
          u_top.u_mips.datapath.lsu_inst.sram_req_we,
          u_top.u_mips.datapath.lsu_inst.sram_req_addr,
          u_top.u_mips.datapath.lsu_inst.sram_req_wdata,
          u_top.u_mips.datapath.lsu_inst.sqv[0],
          u_top.u_mips.datapath.lsu_inst.sqa[0],
          u_top.u_mips.datapath.lsu_inst.sqd[0],
          u_top.u_mips.datapath.lsu_inst.squ[0]);
      if (cyc >= 264 && cyc <= 272)
        $display("   EX rd1e=%h rd2e=%h rte=%0d w2r=%0d fbe=%b fbm=%h wde=%h rd2mraw=%h mdu=%h ismulm=%b rwm=%b",
          u_top.u_mips.datapath.rd1e,
          u_top.u_mips.datapath.rd2e,
          u_top.u_mips.datapath.rte,
          u_top.u_mips.datapath.prd_e,
          u_top.u_mips.datapath.forwardbe,
          u_top.u_mips.datapath.forward_data_m,
          u_top.u_mips.datapath.writedatae,
          u_top.u_mips.datapath.rd2m_raw,
          u_top.u_mips.datapath.mdu_result,
          u_top.u_mips.datapath.is_mul_m,
          u_top.u_mips.datapath.regwritem);
      if (u_top.u_mips.datapath.is_mul_e)
        $display("   MUL-E cyc=%0d a=%h b=%h rd1e=%h rd2e=%h op_en=%b",
          cyc,
          u_top.u_mips.datapath.mdu_op_a,
          u_top.u_mips.datapath.mdu_op_b,
          u_top.u_mips.datapath.rd1e,
          u_top.u_mips.datapath.rd2e,
          u_top.u_mips.datapath.mdu_op_en);
      if (cyc >= 48 && cyc <= 62)
        $display("   D=%h op=%h rs=%0d rt=%0d bstall=%b src=%b dst=%b busy=%h st=%b%b%b%b tagd=%b",
          u_top.u_mips.datapath.instrd,
          u_top.u_mips.datapath.op_d,
          u_top.u_mips.datapath.rsd,
          u_top.u_mips.datapath.rtd,
          u_top.u_mips.datapath.busy_stall_d,
          u_top.u_mips.datapath.src_busy,
          u_top.u_mips.datapath.flt_empty,
          u_top.u_mips.datapath.busy_out,
          u_top.u_mips.datapath.stallf,
          u_top.u_mips.datapath.stalld,
          u_top.u_mips.datapath.stalle,
          u_top.u_mips.datapath.stallm,
          u_top.u_mips.datapath.store_tag_d);
      if (cyc >= 54 && cyc <= 70)
        $display("   BR D=%h bd=%b eq=%b fad=%b fbd=%b rd1d=%h rd2d=%h fdm=%h pcnext=%h",
          u_top.u_mips.datapath.instrd,
          u_top.u_mips.datapath.branchd,
          u_top.u_mips.datapath.equald,
          u_top.u_mips.datapath.forwardad,
          u_top.u_mips.datapath.forwardbd,
          u_top.u_mips.datapath.rd1d,
          u_top.u_mips.datapath.rd2d,
          u_top.u_mips.datapath.forward_data_m,
          u_top.u_mips.datapath.pc_next3);
      if (u_top.u_mips.datapath.pce >= 32'h80100210 &&
          u_top.u_mips.datapath.pce <= 32'h80100224)
        $display("   DIVDBG pce=%h op_en=%b code=%h run=%b req=%b just=%b cnt=%0d a=%h b=%h lo=%h hi=%h isdivu=%b",
          u_top.u_mips.datapath.pce,
          u_top.u_mips.datapath.mdu_inst.op_en,
          u_top.u_mips.datapath.mdu_inst.op_code,
          u_top.u_mips.datapath.mdu_inst.div_run,
          u_top.u_mips.datapath.mdu_inst.div_req,
          u_top.u_mips.datapath.mdu_inst.div_just_done,
          u_top.u_mips.datapath.mdu_inst.div_cnt,
          u_top.u_mips.datapath.mdu_inst.a_lat,
          u_top.u_mips.datapath.mdu_inst.b_lat,
          u_top.u_mips.datapath.mdu_inst.lo_reg,
          u_top.u_mips.datapath.mdu_inst.hi_reg,
          u_top.u_mips.datapath.is_divu_e);
      if (u_top.u_mips.datapath.mflow || u_top.u_mips.datapath.mfhiw)
        $display("   MFW mflow=%b mfhiw=%b wd3=%h regwritew=%b w2r=%0d lo=%h hi=%h | busy26=%b resp_we=%b resp_rd=%0d resp_data=%h we3=%b waw=%b rf26=%h",
          u_top.u_mips.datapath.mflow,
          u_top.u_mips.datapath.mfhiw,
          u_top.u_mips.datapath.wd3,
          u_top.u_mips.datapath.regwritew,
          u_top.u_mips.datapath.prd_w,
          u_top.u_mips.datapath.mdu_inst.lo_reg,
          u_top.u_mips.datapath.mdu_inst.hi_reg,
          u_top.u_mips.datapath.busy_out[26],
          u_top.u_mips.datapath.resp_we,
          u_top.u_mips.datapath.resp_rd,
          u_top.u_mips.datapath.resp_data,
          u_top.u_mips.datapath.regfile_we3,
          u_top.u_mips.datapath.waw_stall,
          u_top.u_mips.datapath.regfile.rf[26]);
      if (cyc >= 20 && cyc <= 90)
        $display("   RN pc=%h D=%h prs1=%0d prs2=%0d prd=%0d old=%0d fh=%0d ft=%0d fc=%0d | E=%0d M=%0d W=%0d resp=%b/%0d/%h",
          u_top.u_mips.datapath.pcd,
          u_top.u_mips.datapath.instrd,
          u_top.u_mips.datapath.prs1_d,
          u_top.u_mips.datapath.prs2_d,
          u_top.u_mips.datapath.prd_d,
          u_top.u_mips.datapath.old_prd_d,
          u_top.u_mips.datapath.flt_head,
          u_top.u_mips.datapath.flt_tail,
          u_top.u_mips.datapath.flt_count,
          u_top.u_mips.datapath.prd_e,
          u_top.u_mips.datapath.prd_m,
          u_top.u_mips.datapath.prd_w,
          u_top.u_mips.datapath.resp_we,
          u_top.u_mips.datapath.resp_rd,
          u_top.u_mips.datapath.resp_data);
      if (cyc >= MAXCYC) begin
        $display("STOP at MAXCYC=%0d, PC=%h", MAXCYC, u_top.cpu_pc);
        $finish;
      end
    end
  end
endmodule
