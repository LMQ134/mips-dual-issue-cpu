`timescale 1ns / 1ps
`default_nettype none
// Four age-ordered, unrenamed instructions. Only simple integer operations may
// bypass the head. Architectural RAW/WAR/WAW checks preserve rename-at-issue.
module issue_window (
    input wire [127:0] instructions,
    input wire [2:0] count,
    input wire [31:0] source_busy,
    input wire [31:0] branch_busy,
    output reg [1:0] select_index,
    output reg [3:0] bypass_safe
);
    reg [31:0] reads [0:3];
    reg [31:0] writes [0:3];
    reg simple [0:3];
    reg fence [0:3];
    reg control [0:3];
    reg [31:0] ins, rmask, wmask, older_reads, older_writes;
    reg [5:0] op, fn;
    reg older_fence, chosen, head_blocked;
    integer i;
    always @* begin
        for (i=0; i<4; i=i+1) begin
            ins = instructions[i*32 +: 32]; op=ins[31:26]; fn=ins[5:0];
            rmask=0; wmask=0; simple[i]=0; fence[i]=0; control[i]=0;
            case (op)
                6'h00: case (fn)
                    6'h00,6'h02,6'h03: begin
                        rmask=32'b1<<ins[20:16]; wmask=32'b1<<ins[15:11]; simple[i]=1;
                    end
                    6'h04,6'h06,6'h07,6'h20,6'h21,6'h22,6'h23,
                    6'h24,6'h25,6'h26,6'h27,6'h2a,6'h2b: begin
                        rmask=(32'b1<<ins[25:21]) | (32'b1<<ins[20:16]);
                        wmask=32'b1<<ins[15:11]; simple[i]=1;
                    end
                    6'h08,6'h09: begin
                        rmask=32'b1<<ins[25:21]; control[i]=1; fence[i]=1;
                        if(fn==6'h09) wmask=32'b1<<ins[15:11];
                    end
                    // HI/LO and unrecognised SPECIAL operations are barriers.
                    default: fence[i]=1;
                endcase
                6'h08,6'h09,6'h0a,6'h0b,6'h0c,6'h0d,6'h0e: begin
                    rmask=32'b1<<ins[25:21]; wmask=32'b1<<ins[20:16]; simple[i]=1;
                end
                6'h0f: begin wmask=32'b1<<ins[20:16]; simple[i]=1; end
                6'h1c: begin
                    if(fn==6'h02) begin // MUL is a GPR producer, not a HI/LO barrier
                        rmask=(32'b1<<ins[25:21]) | (32'b1<<ins[20:16]);
                        wmask=32'b1<<ins[15:11];
                    end else fence[i]=1;
                end
                6'h20,6'h21,6'h23,6'h24,6'h25: begin
                    rmask=32'b1<<ins[25:21]; wmask=32'b1<<ins[20:16];
                end
                6'h28,6'h29,6'h2b: rmask=(32'b1<<ins[25:21]) | (32'b1<<ins[20:16]);
                6'h04,6'h05: begin
                    rmask=(32'b1<<ins[25:21]) | (32'b1<<ins[20:16]);
                    control[i]=1; fence[i]=1;
                end
                6'h01,6'h06,6'h07: begin
                    rmask=32'b1<<ins[25:21]; control[i]=1; fence[i]=1;
                end
                6'h02,6'h03: begin
                    control[i]=1; fence[i]=1;
                    if(op==6'h03) wmask=32'h80000000;
                end
                default: fence[i]=1;
            endcase
            reads[i]=rmask & 32'hfffffffe;
            writes[i]=wmask & 32'hfffffffe;
        end
        // Completion-time reclamation cannot recycle a still-pending load's
        // physical destination. Wait before replacing that RAT mapping.
        head_blocked = (|(reads[0] & (control[0] ? branch_busy : source_busy))) |
                       (|(writes[0] & source_busy));
        select_index=0; bypass_safe=0; chosen=0; older_reads=0; older_writes=0; older_fence=0;
        for(i=0; i<4; i=i+1) begin
            if(i<count) begin
                if(i!=0 && head_blocked && simple[i] && !older_fence &&
                   !(|(reads[i] & source_busy)) &&
                   !(|(writes[i] & source_busy)) &&
                   !(|(reads[i] & older_writes)) && // RAW: wait for older writer
                   !(|(writes[i] & older_reads)) && // WAR: older reader keeps old RAT
                   !(|(writes[i] & older_writes))) begin // WAW: preserve write order
                    bypass_safe[i]=1;
                    if(!chosen) begin select_index=i[1:0]; chosen=1; end
                end
                older_reads=older_reads | reads[i];
                older_writes=older_writes | writes[i];
                older_fence=older_fence | fence[i];
            end
        end
    end
endmodule
`default_nettype wire
