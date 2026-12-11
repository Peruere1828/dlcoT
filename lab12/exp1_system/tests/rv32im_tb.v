`timescale 1ns / 1ps

// rv32im_tb.v : RV32IM 乘法与除法的 CPU 级自检 testbench
//
// 例化 rv32ip, 16K 字指令存储器由 tests/tb_cpu/muldiv.hex 装入, 数据存储器是
// 16K 字的简单模型 (上升沿读, 下降沿写, 与 sys_bus.v 里的 sys_dmem 一致).
// 程序把每条 mul/mulh/mulhsu/mulhu/div/divu/rem/remu 的结果写到 0x0010_0000
// 起的不同字, 最后往 0x0010_0800 写 1 表示跑完.
//
// 覆盖: 7*6, (-7)*6, 0x80000000*2, 0x7fffffff^2, 有符号/无符号/混合符号的
//       高半积, 7/2, -7/2, 7/-2, -7/-2 及其余数, 0x80000000/-1, 除零的四种
//       除法, 0xffffffff/2 的无符号除法, load-use 后面紧跟 div, 连续两次除法.
//
// iverilog -g2012 -Wall -s rv32im_tb -o /tmp/muldiv.out rv32ip.v tests/rv32im_tb.v
// vvp /tmp/muldiv.out

module rv32im_tb;

    reg clk = 1'b0;
    always #20 clk = ~clk;          // 40ns 周期, 25MHz

    reg rst      = 1'b1;
    reg irq_ext  = 1'b0;            // 本 tb 不用中断

    wire [31:0] imemaddr, imemdataout;
    wire        imemclk;
    wire [31:0] dmemaddr, dmemdatain, dmemdataout;
    wire        dmemrdclk, dmemwrclk, dmemwe;
    wire [2:0]  dmemop;
    wire [31:0] dbgdata;

    // 指令存储器: 16K 字, 上升沿同步读
    reg [31:0] imem [0:16383];
    reg [31:0] imem_rdata;

    // 数据存储器: 16K 字, 上升沿读出整字, 下降沿写入
    reg [31:0] dmem [0:16383];
    reg [31:0] dmem_rdword;

    integer i;
    initial begin
        for (i = 0; i < 16384; i = i + 1) begin
            imem[i] = 32'b0;
            dmem[i] = 32'b0;
        end
        $readmemh("tests/tb_cpu/muldiv.hex", imem);
    end

    always @(posedge clk) begin
        imem_rdata  <= imem[imemaddr[15:2]];
        dmem_rdword <= dmem[dmemaddr[15:2]];
    end

    assign imemdataout = imem_rdata;
    assign dmemdataout = dmem_rdword;

    always @(negedge clk)
        if (dmemwe)
            dmem[dmemaddr[15:2]] <= dmemdatain;

    rv32ip u_cpu (
        .clock       (clk),
        .reset       (rst),
        .irq_ext     (irq_ext),
        .imemaddr    (imemaddr),
        .imemdataout (imemdataout),
        .imemclk     (imemclk),
        .dmemaddr    (dmemaddr),
        .dmemdataout (dmemdataout),
        .dmemdatain  (dmemdatain),
        .dmemrdclk   (dmemrdclk),
        .dmemwrclk   (dmemwrclk),
        .dmemop      (dmemop),
        .dmemwe      (dmemwe),
        .dbgdata     (dbgdata)
    );

    // 期望结果: 与 muldiv.S 的存储顺序一一对应
    localparam integer NW = 37;
    localparam [31:0] DONE_WORD = 32'd512;   // 0x0010_0800 / 4

    reg [31:0] exp_val [0:NW-1];
    initial begin
        exp_val[0]  = 32'd42;            // 7*6
        exp_val[1]  = -32'd42;           // (-7)*6
        exp_val[2]  = 32'h0000_0000;     // 0x80000000*2 低半
        // mulh 是带符号高半: -2^31 * 2 = -2^32, 高 32 位全是 1
        exp_val[3]  = 32'hffff_ffff;
        exp_val[4]  = 32'h3fff_ffff;     // 0x7fffffff^2 高半
        exp_val[5]  = 32'hffff_ffff;     // mulh  (-7)*6
        exp_val[6]  = 32'hffff_ffd6;     // mul   (-7)*6
        exp_val[7]  = 32'h0000_0005;     // mulhu 0xfffffff9*6
        exp_val[8]  = 32'hffff_ffff;     // mulhsu (-7)*6
        exp_val[9]  = 32'h0000_0005;     // mulhsu 6*(-7)
        exp_val[10] = 32'h0000_0005;     // mulhu  6*0xfffffff9
        exp_val[11] = 32'hffff_ffff;     // mulh   6*(-7)
        exp_val[12] = 32'd3;             // 7/2
        exp_val[13] = 32'd1;             // 7%2
        exp_val[14] = -32'd3;            // -7/2
        exp_val[15] = -32'd1;            // -7%2
        exp_val[16] = -32'd3;            // 7/-2
        exp_val[17] = 32'd1;             // 7%-2
        exp_val[18] = 32'd3;             // -7/-2
        exp_val[19] = -32'd1;            // -7%-2
        exp_val[20] = 32'h8000_0000;     // 0x80000000/-1
        exp_val[21] = 32'h0000_0000;     // 0x80000000%-1
        exp_val[22] = 32'hffff_ffff;     // 7/0
        exp_val[23] = 32'd7;             // 7%0
        exp_val[24] = 32'hffff_ffff;     // 0xffffffff/1
        exp_val[25] = 32'h0000_0000;     // 0xffffffff%1
        exp_val[26] = 32'h7fff_ffff;     // 0xffffffff/2
        exp_val[27] = 32'h0000_0001;     // 0xffffffff%2
        exp_val[28] = 32'hffff_ffff;     // 7/0 (无符号)
        exp_val[29] = 32'd7;             // 7%0 (无符号)
        exp_val[30] = 32'hffff_ffff;     // 0xffffffff/0
        exp_val[31] = 32'hffff_ffff;     // 0xffffffff%0
        exp_val[32] = 32'hc000_0000;     // 0x80000000/2
        exp_val[33] = 32'h0000_0000;     // 0x80000000%2
        exp_val[34] = 32'd21;            // lw 42 后 div 42/2
        exp_val[35] = 32'd14;            // 100/7
        exp_val[36] = 32'd2;             // 100%7
    end

    integer errors = 0;
    integer guard;
    reg [31:0] got;

    initial begin
        $dumpfile("rv32im_tb.vcd");
        $dumpvars(0, rv32im_tb);

        repeat (10) @(posedge clk);
        rst = 1'b0;

        guard = 0;
        while ((dmem[DONE_WORD] !== 32'd1) && (guard < 20000)) begin
            @(posedge clk);
            guard = guard + 1;
        end
        if (dmem[DONE_WORD] !== 32'd1) begin
            errors = errors + 1;
            $display("MISMATCH done flag: dmem[%0d] = %08h, 程序没有跑完",
                     DONE_WORD, dmem[DONE_WORD]);
            $display("  当前 pc = %08h", dbgdata);
        end

        for (i = 0; i < NW; i = i + 1) begin
            got = dmem[i];
            if (got !== exp_val[i]) begin
                errors = errors + 1;
                $display("MISMATCH word %0d (addr %08h): got %08h, expected %08h",
                         i, 32'h0010_0000 + i * 4, got, exp_val[i]);
            end
        end

        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

    initial begin
        #2_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
