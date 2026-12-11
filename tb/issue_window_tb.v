`timescale 1ns/1ps
module issue_window_tb;
    reg [31:0] ins[0:3];
    reg [31:0] busy=0, branch_busy=0;
    reg [2:0] count=4;
    wire [1:0] selected;
    wire [3:0] safe;
    issue_window dut(.instructions({ins[3],ins[2],ins[1],ins[0]}),.count(count),
        .source_busy(busy),.branch_busy(branch_busy),.select_index(selected),.bypass_safe(safe));
    function [31:0] addiu(input [4:0] d,s,input [15:0] imm);
        addiu={6'h09,s,d,imm};
    endfunction
    task check(input [1:0] expected);
        begin #2; if(selected!==expected) $fatal(1,"selected=%d expected=%d",selected,expected); end
    endtask
    initial begin
        ins[0]=addiu(3,2,1); ins[1]=addiu(4,0,7);
        ins[2]=addiu(5,0,8); ins[3]=0;
        check(0); // oldest ready
        busy=1<<2; check(1); // independent instruction bypasses blocked head
        if(!safe[1] || !safe[2]) $fatal(1,"independent pair not eligible");
        ins[1]=addiu(6,0,7); busy=(1<<2)|(1<<6); check(2); // pending destination cannot recycle
        busy=1<<2;
        ins[1]=addiu(4,3,1); check(2); // RAW against unissued head
        ins[1]=addiu(2,0,7); check(2); // WAR against unissued head
        ins[1]=addiu(3,0,7); check(2); // WAW against unissued head
        ins[1]=32'h8c040000; check(2); // younger load cannot bypass
        ins[1]=32'hac040000; check(2); // younger store cannot bypass
        ins[1]=32'h10000002; check(0); // cannot cross an unresolved branch
        ins[1]=32'h0044001b; check(0); // HI/LO barrier
        ins[1]=addiu(4,0,7); count=1; check(0); // invalid slots ignored
        count=0; check(0);
        count=4; busy=(1<<2)|(1<<4); ins[1]=addiu(6,4,7); check(2);
        busy=0; check(0); // wakeup restores oldest-first
        ins[0]=32'h70431802; busy=1<<2; check(1); // pass waiting MUL, preserve its GPR RAW
        ins[1]=addiu(4,3,1); check(2); // MUL destination is still a dependency
        busy=0;
        ins[0]=32'h10400002; branch_busy=1<<2; check(0); // branch stays at head
        $display("PASS issue_window: readiness, age, RAW/WAR/WAW, barriers, empty");
        $finish;
    end
endmodule
