`timescale 1ns/1ps
module ooo_core_tb #(parameter REUSE=0);
    reg clk=0, rst=1;
    always #5 clk=~clk;
    wire [31:0] pc,next_pc,instrd;
    reg [31:0] rom[0:63];
    wire req, we, empty;
    wire [31:0] addr,wdata;
    wire [3:0] be;
    reg rsp=0;
    reg [1:0] responses=0;
    integer cycle=0, bypass=0, stores=0;
    wire accept=(cycle>=30);
    datapath2 dut(
        .clk(clk),.rst(rst),.instr(rom[pc[7:2]]),.instr1(rom[pc[7:2]+1]),.instr1_ok(1'b1),
        .pc_out(pc),.next_pc(next_pc),.instrd(instrd),.fetch_stall(),.icache_miss(1'b0),
        .mem_rdata(32'b0),.lsu_req_valid(req),.lsu_req_we(we),.lsu_req_addr(addr),
        .lsu_req_wdata(wdata),.lsu_req_be(be),.lsu_req_accept(accept),
        .lsu_rsp_valid(responses[1]),.lsu_rsp_data(32'd40),.lsu_rsp_ch(1'b1),.lsu_rspq_empty(empty),
        .wb_busy_base(1'b0),.wb_busy_ext(1'b0),.icache_bus_active(1'b0),
        .byte_sel_m(),.stalle(),.stallm(),.stalld(),.stallf(),.flushe(),.stall_noext()
    );
    integer i;
    initial begin
        for(i=0;i<64;i=i+1) rom[i]=0;
        rom[0]=32'h3c018040; // lui r1,8040
        rom[1]=32'h8c220000; // lw r2,0(r1)
        rom[2]=32'h00401821; // addu r3,r2,zero -- blocked head
        rom[3]=32'h24040007; // addiu r4,zero,7 -- independent
        rom[4]=32'h2405000b; // addiu r5,zero,11 -- independent
        rom[5]=32'h00643021; // addu r6,r3,r4
        rom[6]=32'hac260004; // sw r6,4(r1)
        rom[7]=32'h08000007; // j 8000001c
        if(REUSE) begin
            rom[2]=32'h8c270000; // second pending load -> r7
            rom[3]=32'h00e01821; // blocked reader of r7
            rom[4]=32'h24020007; // overwrite r2 while older load is pending
            rom[5]=32'h2404000b;
            rom[6]=32'h2405000d;
            rom[7]=32'h24060011;
            for(i=9;i<=14;i=i+1) rom[i-1]={6'h09,5'd0,i[4:0],16'd19};
            rom[14]=32'h00434021;
            rom[15]=32'hac280004;
            rom[16]=32'h08000010;
            rom[17]=0;
        end
        #22 rst=0;
    end
    always @(posedge clk) begin
        if(rst) begin cycle<=0; responses<=0; end
        else begin
            cycle<=cycle+1;
            responses<={responses[0],req && !we && accept};
            if(dut.d_issue0 && dut.issue_index!=0) begin
                bypass<=bypass+1;
                $display("BYPASS cycle=%0d pc=%h older_pc=%h",cycle,dut.d_pc0,dut.fq_pc[0]);
            end
            if(req && we && accept) begin
                if(addr!==32'h80400004 || wdata!==47 || be!==4'hf)
                    $fatal(1,"bad store addr=%h data=%h be=%h",addr,wdata,be);
                stores<=stores+1;
            end
            if(cycle==90) begin
                if(stores!=1) $fatal(1,"expected exactly one store, got %0d",stores);
                if(!REUSE && (dut.regfile.rf[dut.RAT[4]]!==7 || dut.regfile.rf[dut.RAT[5]]!==11))
                    $fatal(1,"independent pair result lost");
`ifdef NO_OOO
                if(bypass!=0) $fatal(1,"NO_OOO bypassed");
`else
                if(bypass<1) $fatal(1,"no actual out-of-order issue observed");
`endif
                if(REUSE && (dut.regfile.rf[dut.RAT[2]]!==7 ||
                    dut.regfile.rf[dut.RAT[4]]!==11 || dut.regfile.rf[dut.RAT[5]]!==13 ||
                    dut.regfile.rf[dut.RAT[6]]!==17)) $fatal(1,"pending-load PRF reuse corrupted result");
                if(REUSE) for(i=9;i<=14;i=i+1)
                    if(dut.regfile.rf[dut.RAT[i]]!==19) $fatal(1,"late load overwrote r%0d",i);
                $display("PASS ooo_core: bypass=%0d stores=%0d cycles=%0d",bypass,stores,cycle);
                $finish;
            end
        end
    end
endmodule
