`timescale 1ns/1ps
// debug2_tb.v — 双发射核观测 — 单步观察 PC / 总线, 用于 LSU 移植调试
module debug2_tb;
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
  integer n_alloc = 0, n_free = 0, n_wreg = 0, n_hold = 0;
  integer j = 0;
  reg live = 0;
  reg [47:0] aq = 48'h00000000FFFFFFFF;  // 复位时 32 个架构寄存器映射到 prd 0..31
  always @(posedge u_top.clk_sys) if (!u_top.sys_rst) begin
    n_wreg = n_wreg + u_top.u_mips.datapath.regwritew0 + u_top.u_mips.datapath.regwritew1;
    if (u_top.u_mips.datapath.regwritew0 && u_top.u_mips.datapath.stallm) n_hold = n_hold + 1;
    if (u_top.u_mips.datapath.ren0 && u_top.u_mips.datapath.prd_d0 != 0) begin
      if (aq[u_top.u_mips.datapath.prd_d0]) $display("!! DOUBLE ALLOC %0d c%0d dst=%0d old=%0d", u_top.u_mips.datapath.prd_d0, cyc, u_top.u_mips.datapath.dst_d0, u_top.u_mips.datapath.old_prd_d0);
      aq[u_top.u_mips.datapath.prd_d0] <= 1'b1;
    end
    if (u_top.u_mips.datapath.ren1 && u_top.u_mips.datapath.prd_d1 != 0) begin
      if (aq[u_top.u_mips.datapath.prd_d1]) $display("!! DOUBLE ALLOC %0d c%0d", u_top.u_mips.datapath.prd_d1, cyc);
      aq[u_top.u_mips.datapath.prd_d1] <= 1'b1;
    end
    if (u_top.u_mips.datapath.free_w0_fire && u_top.u_mips.datapath.old_prd_w0 != 0) begin
      live = 0;
      for (j = 0; j < 32; j = j + 1)
        if (u_top.u_mips.datapath.RAT[j] == u_top.u_mips.datapath.old_prd_w0) live = 1;
      if (live) $display("!! FREE LIVE w0 prd=%0d c%0d", u_top.u_mips.datapath.old_prd_w0, cyc);
      if (!aq[u_top.u_mips.datapath.old_prd_w0]) $display("!! BAD FREE w0 prd=%0d c%0d", u_top.u_mips.datapath.old_prd_w0, cyc);
      aq[u_top.u_mips.datapath.old_prd_w0] <= 1'b0;
    end
    if (u_top.u_mips.datapath.free_w1_fire && u_top.u_mips.datapath.old_prd_w1 != 0) begin
      if (!aq[u_top.u_mips.datapath.old_prd_w1]) $display("!! BAD FREE w1 prd=%0d c%0d", u_top.u_mips.datapath.old_prd_w1, cyc);
      aq[u_top.u_mips.datapath.old_prd_w1] <= 1'b0;
    end
    if (u_top.u_mips.datapath.free_r && u_top.u_mips.datapath.resp_old_prd != 0) begin
      if (!aq[u_top.u_mips.datapath.resp_old_prd]) $display("!! BAD FREE rsp prd=%0d c%0d", u_top.u_mips.datapath.resp_old_prd, cyc);
      aq[u_top.u_mips.datapath.resp_old_prd] <= 1'b0;
    end
  end
  always @(posedge u_top.clk_sys) if (!u_top.sys_rst) begin
    n_alloc = n_alloc + u_top.u_mips.datapath.ren0 + u_top.u_mips.datapath.ren1;
    n_free  = n_free + u_top.u_mips.datapath.free_w0_fire
                     + u_top.u_mips.datapath.free_w1_fire
                     + u_top.u_mips.datapath.free_r;
  end
  reg [31:0] pc_prev = 0;
  reg [31:0] spin = 0;
  initial begin
    reset_btn = 1;
    #200;
    reset_btn = 0;
  end
  initial begin
    reset_btn = 1;
    #200;
    reset_btn = 0;
  end

  always @(posedge u_top.clk_sys) begin
    if (!u_top.sys_rst) begin
      cyc = cyc + 1;
      if (0)
        $display("  pc=%h fq=%0d head=%h pend=%b", u_top.cpu_pc,
          u_top.u_mips.datapath.fq_cnt, u_top.u_mips.datapath.fq_pc[0], u_top.u_mips.datapath.redirect_pending);
      if (0)
        $display("  c%0d st=%b sl=%b busy=%h lsu: lq=%0d sq=%0d rq=%0d acc=%b rsp=%b | lconf=%b sconf=%b pl=%b ps=%b | iv=%b iw=%b ird=%0d prdm0=%0d prdm2=%0d",
          cyc, u_top.u_mips.datapath.stalld, u_top.u_mips.datapath.stallm,
          u_top.u_mips.datapath.busy_out,
          u_top.u_mips.datapath.lsu_inst.lq_count, u_top.u_mips.datapath.lsu_inst.sq_count,
          u_top.u_mips.datapath.lsu_inst.rq_count, u_top.u_mips.datapath.lsu_req_accept,
          u_top.u_mips.datapath.lsu_rsp_valid,
          u_top.u_mips.datapath.lsu_inst.lconf, u_top.u_mips.datapath.lsu_inst.sconf,
          u_top.u_mips.datapath.lsu_inst.present_load, u_top.u_mips.datapath.lsu_inst.present_store,
          u_top.u_mips.datapath.lsu_inst.issue_valid, u_top.u_mips.datapath.lsu_inst.issue_we,
          u_top.u_mips.datapath.lsu_inst.issue_rd,
          u_top.u_mips.datapath.prd_m0, u_top.u_mips.datapath.prs2_m0);
      if (u_top.u_mips.datapath.d_issue0 && u_top.u_mips.datapath.fq_pc[0] == 32'h8010002c)
        $display("ADD c%0d prs1=%0d val=%h prs2=%0d | m0=%0d/%h m1=%0d w0=%0d/%h w1=%0d",
          cyc, u_top.u_mips.datapath.prs1_d0, u_top.u_mips.datapath.rd1d0_byp,
          u_top.u_mips.datapath.prs2_d0,
          u_top.u_mips.datapath.prd_m0, u_top.u_mips.datapath.forward_data_m0,
          u_top.u_mips.datapath.prd_m1,
          u_top.u_mips.datapath.prd_w0, u_top.u_mips.datapath.wv_mux0,
          u_top.u_mips.datapath.prd_w1);
      if (u_top.u_mips.datapath.d_issue0 && u_top.u_mips.datapath.fq_pc[0] == 32'h80100030)
        $display("  BNE c%0d t2prs=%0d val=%h RAT10=%0d", cyc,
          u_top.u_mips.datapath.prs1_d0, u_top.u_mips.datapath.rd1d0_byp,
          u_top.u_mips.datapath.RAT[10]);
      if (u_top.u_mips.datapath.d_issue0 && u_top.u_mips.datapath.fq_pc[0] == 32'h8010001c)
        $display("  ADDIU c%0d dst=%0d ren=%b prd=%0d old=%0d RAT10=%0d", cyc,
          u_top.u_mips.datapath.dst_d0, u_top.u_mips.datapath.ren0,
          u_top.u_mips.datapath.prd_d0, u_top.u_mips.datapath.old_prd_d0,
          u_top.u_mips.datapath.RAT[10]);
      if (u_top.u_mips.datapath.d_issue0 &&
          (u_top.u_mips.datapath.fq_pc[0] == 32'h8010031c ||
           (u_top.u_mips.datapath.d_issue1 && u_top.u_mips.datapath.fq_pc[1] == 32'h8010031c))) // XTRACE
        $display("  X c%0d lane=%0d | L0 prs1=%0d v1=%h prs2=%0d v2=%h | L1 prs1=%0d w1=%h prs2=%0d w2=%h | busy=%h m0=%0d/%h ld=%b rsp=%b/%0d",
          cyc, (u_top.u_mips.datapath.fq_pc[0] == 32'h8010031c) ? 0 : 1,
          u_top.u_mips.datapath.prs1_d0, u_top.u_mips.datapath.rd1d0_byp,
          u_top.u_mips.datapath.prs2_d0, u_top.u_mips.datapath.rd2d0_byp,
          u_top.u_mips.datapath.prs1_d1, u_top.u_mips.datapath.rd1d1_byp,
          u_top.u_mips.datapath.prs2_d1, u_top.u_mips.datapath.rd2d1_byp,
          u_top.u_mips.datapath.busy_out,
          u_top.u_mips.datapath.prd_m0, u_top.u_mips.datapath.alu_resultm0,
          u_top.u_mips.datapath.memtoregm0,
          u_top.u_mips.datapath.resp_we, u_top.u_mips.datapath.resp_rd);
      if (u_top.u_mips.datapath.ren0) $display("R %0d %h", u_top.u_mips.datapath.prd_d0, u_top.u_mips.datapath.fq_pc[0]); // RTRACE
      if (u_top.u_mips.datapath.ren1) $display("R %0d %h", u_top.u_mips.datapath.prd_d1, u_top.u_mips.datapath.fq_pc[1]); // RTRACE
      if (u_top.u_mips.datapath.regfile_we3) $display("W %0d %h", u_top.u_mips.datapath.prd_w0, u_top.u_mips.datapath.regfile_wd3); // RTRACE
      if (u_top.u_mips.datapath.regfile_we_b) $display("W %0d %h", u_top.u_mips.datapath.prd_w1, u_top.u_mips.datapath.regfile_wd_b); // RTRACE
      if (u_top.u_mips.datapath.resp_we) $display("W %0d %h", u_top.u_mips.datapath.resp_rd, u_top.u_mips.datapath.resp_data); // RTRACE
      if (u_top.u_mips.datapath.d_issue0 && !u_top.sys_rst) begin
        $display("I %h", u_top.u_mips.datapath.fq_pc[0]);   // I_TRACE2
        if (u_top.u_mips.datapath.d_issue1)
          $display("I %h", u_top.u_mips.datapath.fq_pc[1]);
      end
      if (u_top.u_mips.datapath.d_issue0 && !u_top.sys_rst)
        $display("[%0d] D %h: %h %s | %h: %h %s", cyc,
          u_top.u_mips.datapath.fq_pc[0], u_top.u_mips.datapath.fq_in[0],
          (u_top.u_mips.datapath.d_issue1 &&
           u_top.u_mips.datapath.fq_pc[1] == u_top.u_mips.datapath.fq_pc[0]+4) ? "PAIR" : "",
          u_top.u_mips.datapath.fq_pc[1], u_top.u_mips.datapath.fq_in[1],
          (u_top.u_mips.datapath.d_issue1) ? "<<slot1" : "");
      if (u_top.cpu_pc >= 32'h80000010 && u_top.cpu_pc <= 32'h8000001c) spin = spin + 1;
      else spin = 0;
      if (spin >= 64) begin
        $display("RETURNED at cycle %0d", cyc);
        $finish;
      end
      if (cyc >= MAXCYC) begin
        $display("TIMEOUT at %0d", cyc);
        $finish;
      end
    end
  end

endmodule
