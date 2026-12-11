`timescale 1ns / 1ps
`default_nettype none

module icache(
    input  wire        clk,
    input  wire        rst,
    
    input  wire [31:0] cpu_pc,
    input  wire [31:0] next_pc,
    input  wire        pipeline_stall,
    output wire [31:0] cpu_instr,
    // 【双发射】同一 16B 行内的下一条指令 (cpu_pc+4), 以及它是否有效
    //   pc[3:2]==3 时下一条落在下一行, 本拍不提供 -> pair_ok=0
    output wire [31:0] cpu_instr1,
    output wire        pair_ok,
    output wire        cache_stall,
  
    output wire        mem_en,
    output wire        mem_we,
    output wire [31:0] mem_addr,
    output wire [31:0] mem_wdata,
    output wire [3:0]  byte_sel,
    input  wire [31:0] mem_rdata,
    input  wire        stall_req,
    // 【解耦 LSU】本次重填字的响应有效 (控制器已标记属于 I-Cache)。
    //   FSM 推进/数据采样只用它, 不再用 !stall_req —— 否则会把
    //   LSU 数据读的完成拍误当成自己的重填数据。
    input  wire        refill_valid
);

    wire [1:0]  cpu_word_sel = cpu_pc[3:2];
    wire [4:0]  cpu_index    = cpu_pc[8:4];
    wire [22:0] cpu_tag      = cpu_pc[31:9];
    wire [4:0]  next_index   = next_pc[8:4];

    reg  [31:0] miss_addr;
    wire [4:0]  miss_index   = miss_addr[8:4];
    wire [22:0] miss_tag     = miss_addr[31:9];

    // 【时序根治】victim 选择在 miss 起始拍锁存: miss 期间 (IDLE→REQ0..REQ3)
    //   lru[miss_index] 稳定 (命中才更新 lru, 且只在 IDLE 发生), 提前锁存与
    //   finish 拍读 RAM 等价, 但把 lru RAM 读移出 finish_refill→wea 路径
    //   (CI 失败路径 "tag→lru→hit→FSM→BRAM" 的 lru→BRAM 写使能段)。
    reg         victim_lru;

    // 【125MHz】valid 改 FF 数组 (与 tag 并行比较合并):
    //   原 valid 分布式RAM异步读(32深≈3-4级) 与 tag_0_eq 的 32选1 并行
    //   再 & —— 路径 12 级 (CI WNS -0.718)。FF 数组 + 每行提前算
    //   hit_row[i] = valid[i] && tag_eq[i] (与 index 无关), 路径只剩
    //   一个 32选1 → hit (砍 2-3 级)。
    (* ram_style = "registers" *) reg valid_0 [31:0];
    (* ram_style = "registers" *) reg valid_1 [31:0];

    (* ram_style = "distributed" *) reg [22:0]  lru     [31:0];

    // ==========================================
    // 【125MHz 时序】tag 改 FF 数组 + 并行比较器:
    //   CI 最差路径 (WNS -1.011 @8ns): tag 分布式RAM异步读(32深
    //   ≈4级mux) + 23位比较串行在 index→hit→指令mux→instrd 上,
    //   13级逻辑+6.2ns布线。FF 数组 + generate 常数索引直连比较器,
    //   比较结果与 index 无关提前就绪, 关键路径只剩
    //   index→32选1→指令3选1→instrd (~8级)。
    //   语义与分布式 RAM 完全等价 (同步写 tag_0[miss_index]<=miss_tag)。
    // ==========================================
    (* ram_style = "registers" *) reg [22:0] tag_0 [31:0];
    (* ram_style = "registers" *) reg [22:0] tag_1 [31:0];

    wire [31:0] tag_0_eq;
    wire [31:0] tag_1_eq;
    wire [31:0] hit_row_0;   // 每行: valid && tag 匹配 (提前算, 与 index 无关)
    wire [31:0] hit_row_1;
    genvar tg;
    generate
        for (tg = 0; tg < 32; tg = tg + 1) begin : tag_cmp_gen
            assign tag_0_eq[tg] = (tag_0[tg] == cpu_tag);
            assign tag_1_eq[tg] = (tag_1[tg] == cpu_tag);
            assign hit_row_0[tg] = valid_0[tg] && tag_0_eq[tg];
            assign hit_row_1[tg] = valid_1[tg] && tag_1_eq[tg];
        end
    endgenerate

    wire hit_0 = hit_row_0[cpu_index];
    wire hit_1 = hit_row_1[cpu_index];

    reg [127:0] bypass_data;
    reg         use_bypass;

    wire hit_bypass = use_bypass && (cpu_pc[31:4] == miss_addr[31:4]);
    wire hit   = hit_0 | hit_1 | hit_bypass;

    // ==========================================
    // 【时序根治】LRU 更新延迟 1 拍 (capture → 下一拍写):
    //   原 `lru[cpu_index] <= hit_0/hit_1` 使 PC→tag 比较→hit→lru 写数据 mux
    //   长路径以 32 个分散的 lru 位为终点 (CI 关键路径族, 15 级逻辑)。
    //   现在把 hit_0/hit_1 结果锁存进单一捕获寄存器, lru 写数据路径全寄存器化:
    //   PC→hit 路径只在 capture FF 上结算, lru RAM 写使能/数据不再吃该长路径。
    //   LRU 语义延迟 1 拍无感知 (victim 选择是启发式; 且 miss 期间 lru 稳定)。
    //   写冲突分析: capture 写落在 "hit 后第 1 拍" (state 为 IDLE/REQ0),
    //   finish_refill 写落在 REQ3 拍, 两写永不同拍。
    reg        lru_hit_0_r, lru_hit_1_r;
    reg [4:0]  lru_idx_r;

    localparam STATE_IDLE = 3'd0;
    localparam STATE_REQ0 = 3'd1;
    localparam STATE_REQ1 = 3'd2;
    localparam STATE_REQ2 = 3'd3;
    localparam STATE_REQ3 = 3'd4;
    
    reg [2:0] state, next_state;

    always @(posedge clk or posedge rst) begin
        if (rst) state <= STATE_IDLE;
        else     state <= next_state;
    end

    always @(*) begin
        next_state = state;
        case (state)
            STATE_IDLE: if (!hit)          next_state = STATE_REQ0;
            STATE_REQ0: if (refill_valid)  next_state = STATE_REQ1;
            STATE_REQ1: if (refill_valid)  next_state = STATE_REQ2;
            STATE_REQ2: if (refill_valid)  next_state = STATE_REQ3;
            STATE_REQ3: if (refill_valid)  next_state = STATE_IDLE;
            default:    next_state = STATE_IDLE;
        endcase
    end

    wire [127:0] bram_data_0;
    wire [127:0] bram_data_1;
    reg  [127:0] refill_buffer;
    
    wire finish_refill = (state == STATE_REQ3) && refill_valid;
    wire [127:0] direct_refill_data = {mem_rdata, refill_buffer[95:0]};

    wire we_0 = finish_refill && (victim_lru == 1'b0);
    wire we_1 = finish_refill && (victim_lru == 1'b1);

    // 永远无条件预取下一指，只在重填周期避开写冲突
    // BRAM 地址完全摆脱 Hit->Stall 组合逻辑链
    // 【时序根治】读地址无条件 = next_index, 切断 state→finish_refill→stall_req
    //   长环进入 BRAM 地址 (CI 7 条失败路径 "tag→lru→hit→FSM→BRAM地址" 的
    //   FSM→BRAM 段, 真机 0 分 WaitBoot timeout 的时序悬崖)。重填期间 doutb
    //   即使与写口同址读到未定义值也无害: 该行 valid=0/use_bypass=0 → hit=0,
    //   hit_line mux 忽略 doutb, cpu_instr=0 且 CPU 已被 stall; 重填完成后
    //   首个命中走 bypass_data, 之后 BRAM 早已写完。
    wire [4:0] bram_rd_index = next_index;

    blk_mem_gen_0 way0_data_ram (
        .clka  (clk), 
        .wea   (we_0), 
        .addra (miss_index), 
        .dina  (direct_refill_data), 
        .clkb  (clk),           
        .addrb (bram_rd_index), 
        .doutb (bram_data_0)
    );

    blk_mem_gen_0 way1_data_ram (
        .clka  (clk),
        .wea   (we_1),
        .addra (miss_index),
        .dina  (direct_refill_data),
        .clkb  (clk),
        .addrb (bram_rd_index),      
        .doutb (bram_data_1)
    );

    // 【时序根治】hit 选择从 128 位 mux 改为 32 位:
    //   原 hit_line(128位 3选1, hit 驱动 128 个选择位) + hit_instr(4选1 word)
    //   串成 2 级大扇出 mux, hit→128位数据 的布线是取指关键路径路由(7.5ns)主因。
    //   现先并行做 3 个 word 选择(4选1, 选择信号 cpu_word_sel 是 PC 寄存器早到),
    //   再做 way 选择(3选1 32位, hit 晚到但只驱动 32 位), 扇出/位宽减 4 倍。
    wire [31:0] way0_word = (cpu_word_sel == 2'b00) ? bram_data_0[31:0]   :
                            (cpu_word_sel == 2'b01) ? bram_data_0[63:32]  :
                            (cpu_word_sel == 2'b10) ? bram_data_0[95:64]  :
                                                      bram_data_0[127:96] ;
    wire [31:0] way1_word = (cpu_word_sel == 2'b00) ? bram_data_1[31:0]   :
                            (cpu_word_sel == 2'b01) ? bram_data_1[63:32]  :
                            (cpu_word_sel == 2'b10) ? bram_data_1[95:64]  :
                                                      bram_data_1[127:96] ;
    wire [31:0] bypass_word = (cpu_word_sel == 2'b00) ? bypass_data[31:0]   :
                              (cpu_word_sel == 2'b01) ? bypass_data[63:32]  :
                              (cpu_word_sel == 2'b10) ? bypass_data[95:64]  :
                                                        bypass_data[127:96] ;

    wire [31:0] hit_instr = hit_bypass ? bypass_word :
                            hit_0      ? way0_word    :
                            hit_1      ? way1_word    : 32'd0;

    // 【双发射】同拍取相邻两条: 从同一 128 位行里按 word_sel 取 64 位
    //   word_sel=3 时 +4 已跨行, 只给第一条
    wire [63:0] way0_pair = (cpu_word_sel == 2'b00) ? bram_data_0[63:0]   :
                            (cpu_word_sel == 2'b01) ? bram_data_0[95:32]  :
                            (cpu_word_sel == 2'b10) ? bram_data_0[127:64] :
                                                      {32'd0, bram_data_0[127:96]};
    wire [63:0] way1_pair = (cpu_word_sel == 2'b00) ? bram_data_1[63:0]   :
                            (cpu_word_sel == 2'b01) ? bram_data_1[95:32]  :
                            (cpu_word_sel == 2'b10) ? bram_data_1[127:64] :
                                                      {32'd0, bram_data_1[127:96]};
    wire [63:0] bypass_pair = (cpu_word_sel == 2'b00) ? bypass_data[63:0]   :
                              (cpu_word_sel == 2'b01) ? bypass_data[95:32]  :
                              (cpu_word_sel == 2'b10) ? bypass_data[127:64] :
                                                        {32'd0, bypass_data[127:96]};
    wire [63:0] hit_pair = hit_bypass ? bypass_pair :
                           hit_0      ? way0_pair   :
                           hit_1      ? way1_pair   : 64'd0;

    integer i;
    always @(posedge clk or posedge rst) begin
        if (rst) begin
            use_bypass  <= 1'b0;
            bypass_data <= 128'd0;
            miss_addr   <= 32'd0;
            victim_lru  <= 1'b0;
            lru_hit_0_r <= 1'b0;
            lru_hit_1_r <= 1'b0;
            lru_idx_r   <= 5'd0;
            for (i = 0; i < 32; i = i + 1) begin
                valid_0[i] <= 1'b0;
                valid_1[i] <= 1'b0;
            end
        end else begin
            if (state == STATE_IDLE && !hit) begin
                miss_addr   <= cpu_pc;
                victim_lru  <= lru[cpu_pc[8:4]];   // miss 起始锁存 victim (miss 期间稳定)
            end

            // 【时序根治】hit 结果锁存 (LRU 延迟更新, 见上注释)
            lru_hit_0_r <= (state == STATE_IDLE) && hit_0;
            lru_hit_1_r <= (state == STATE_IDLE) && hit_1;
            lru_idx_r   <= cpu_index;

            if (finish_refill) begin
                bypass_data <= direct_refill_data;
                use_bypass  <= 1'b1;
            end else if (state == STATE_IDLE && hit) begin
                use_bypass  <= 1'b0;
            end

            // LRU 写: 仅由捕获寄存器驱动 (延迟 1 拍), 不再依赖组合 hit
            if (lru_hit_1_r)      lru[lru_idx_r] <= 1'b0;
            else if (lru_hit_0_r) lru[lru_idx_r] <= 1'b1;

            if (state == STATE_REQ0 && refill_valid) refill_buffer[31:0]   <= mem_rdata;
            if (state == STATE_REQ1 && refill_valid) refill_buffer[63:32]  <= mem_rdata;
            if (state == STATE_REQ2 && refill_valid) refill_buffer[95:64]  <= mem_rdata;
            if (state == STATE_REQ3 && refill_valid) refill_buffer[127:96] <= mem_rdata;

            if (finish_refill) begin
                if (victim_lru == 1'b0) begin
                    valid_0[miss_index] <= 1'b1;
                    tag_0[miss_index]   <= miss_tag;
                    lru[miss_index]     <= 1'b1;
                end else begin
                    valid_1[miss_index] <= 1'b1;
                    tag_1[miss_index]   <= miss_tag;
                    lru[miss_index]     <= 1'b0;
                end
            end
        end
    end

    wire [1:0] req_word_offset = (state == STATE_REQ0) ? 2'b00 :
                                 (state == STATE_REQ1) ? 2'b01 :
                                 (state == STATE_REQ2) ? 2'b10 :
                                 (state == STATE_REQ3) ? 2'b11 : 2'b00;

    assign mem_addr = {miss_addr[31:4], req_word_offset, 2'b00};
    assign mem_en = (state >= STATE_REQ0 && state <= STATE_REQ3);
    assign mem_we    = 1'b0;
    assign mem_wdata = 32'd0;
    assign byte_sel  = 4'b1111; 

    // ==========================================
    // 停顿指令缓冲 (Stall Buffer)
    // 用于在 CPU 发生阻塞时，顶替掉 BRAM 被错误预取的输出
    // 【时序根治】pipeline_stall 输入已改为"不含 icache miss 回环"的停顿并集
    //   (见 thinpad_top 的 icache_pipeline_stall): hit=1 时 cache_stall 恒 0,
    //   该回环对 stall buffer 逻辑等价于不存在, 但物理上切断
    //   PC→hit→cache_stall→sram_stall→stallf→pipeline_stall 长链。
    // ==========================================
    reg [63:0] stall_instr_buffer;
    reg        is_stalled_reg;

    // 仿真初值：iverilog 不把 X->1 当作异步复位沿，若不初始化则
    // valid/tag/lru/state 等保持 X，命中判断恒为 X，指令流无法启动。
    integer init_i;
    initial begin
        state           = 3'd0;
        miss_addr       = 32'd0;
        victim_lru      = 1'b0;
        lru_hit_0_r     = 1'b0;
        lru_hit_1_r     = 1'b0;
        lru_idx_r       = 5'd0;
        use_bypass      = 1'b0;
        bypass_data     = 128'd0;
        refill_buffer   = 128'd0;
        stall_instr_buffer = 64'd0;
        is_stalled_reg  = 1'b0;
        for (init_i = 0; init_i < 32; init_i = init_i + 1) begin
            valid_0[init_i] = 1'b0;
            valid_1[init_i] = 1'b0;
            tag_0[init_i]   = 23'd0;
            tag_1[init_i]   = 23'd0;
            lru[init_i]     = 1'b0;
        end
    end

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            is_stalled_reg     <= 1'b0;
            stall_instr_buffer <= 64'd0;
        end else begin
            // 只有在 Cache 命中且流水线突然请求停顿时，才启动缓冲
            if (state == STATE_IDLE && hit && pipeline_stall) begin
                is_stalled_reg <= 1'b1;
                // 仅在停顿的第一拍，将当时正确的指令抓取进缓冲器
                if (!is_stalled_reg) begin
                    stall_instr_buffer <= hit_pair;
                end
            end else if (!pipeline_stall) begin
                is_stalled_reg <= 1'b0; // 流水线恢复，解除缓冲模式
            end
        end
    end

    // 最终的有效信号：如果处于停顿缓冲模式，强制输出 1 和缓冲的指令
    wire effective_hit = is_stalled_reg ? 1'b1 : hit;
    // 【时序根治】effective_instr 与 cpu_instr 门控合并为一级嵌套 mux:
    //   原 effective_instr(2选1) + cpu_instr 门控(命中/停顿 2 条件) 串成 2 级,
    //   is_stalled_reg 是寄存器(早到), 嵌套后只剩 hit(晚到) 在最内层,
    //   32 位 mux 级数减 1, 且 hit 扇出从 32+门控 2 处减为 1 处。
    wire [63:0] effective_pair = is_stalled_reg ? stall_instr_buffer :
                                 (hit ? hit_pair : 64'd0);
    wire [31:0] effective_instr = effective_pair[31:0];

    // 替换原有的输出 assign
    assign cpu_instr   = (state == STATE_IDLE) ? effective_instr : 32'd0;
    // 【双发射】第二条指令 + 有效性 (末字跨行时无效)
    assign cpu_instr1  = (state == STATE_IDLE && cpu_word_sel != 2'b11) ?
                         effective_pair[63:32] : 32'd0;
    assign pair_ok     = (state == STATE_IDLE) && effective_hit &&
                         (cpu_word_sel != 2'b11);
    // 【WNS优化】cache_stall 高扇出，max_fanout 缩短 PC->hit->stall 路径布线延迟
    (* max_fanout = "16" *) wire cache_stall_int = (state != STATE_IDLE || !effective_hit);
    assign cache_stall = cache_stall_int;

endmodule
`default_nettype wire