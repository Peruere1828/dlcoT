`timescale 1ns / 1ps

// csr_tb.v : 机器模式 CSR、异常与中断的 CPU 级自检 testbench
//
// 例化 rv32ip, 装入 tests/tb_cpu/csr.hex. 程序先读写所有支持的 CSR, 然后依次
// 触发 ecall、ebreak、非法指令、非对齐 lw、非对齐 sw, 最后打开 MEIE 和
// mstatus.MIE 等本 testbench 拉高 irq_ext.
//
// 陷阱入口把 {mcause, mepc, mstatus, mtval} 依次写到 0x0010_0100 起,
// 每条记录四个字. 主程序把各种期望值和结果写到 0x0010_0000 起, 这里逐字
// 比对. 覆盖:
//   1. 全部支持 CSR 的读写与 csrrw/csrrs/csrrc 及三种立即数形式
//   2. CSRRS/CSRRC 的 rs1=x0 不写, misa 只读
//   3. mscratch 写完紧跟一条读, 必须看到新值 (CSR 冒险)
//   4. ecall/ebreak/非法指令/非对齐读写的原因码、mepc、mtval、mstatus
//   5. 中断: 原因码 0x8000000B, mepc 指向被打断的指令, 进陷阱时
//      MPIE=1、MIE=0, mret 后 MIE=MPIE=1 并从原处继续执行
//
// iverilog -g2012 -Wall -s csr_tb -o /tmp/csr.out rv32ip.v tests/csr_tb.v
// vvp /tmp/csr.out

module csr_tb;

    reg clk = 1'b0;
    always #20 clk = ~clk;          // 40ns 周期, 25MHz

    reg rst     = 1'b1;
    reg irq_ext = 1'b0;

    wire [31:0] imemaddr, imemdataout;
    wire        imemclk;
    wire [31:0] dmemaddr, dmemdatain, dmemdataout;
    wire        dmemrdclk, dmemwrclk, dmemwe;
    wire [2:0]  dmemop;
    wire [31:0] dbgdata;

    reg [31:0] imem [0:16383];
    reg [31:0] imem_rdata;
    reg [31:0] dmem [0:16383];
    reg [31:0] dmem_rdword;

    integer i;
    initial begin
        for (i = 0; i < 16384; i = i + 1) begin
            imem[i] = 32'b0;
            dmem[i] = 32'b0;
        end
        $readmemh("tests/tb_cpu/csr.hex", imem);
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

    localparam integer REC_BASE = 32'h100 / 4;   // 记录区首字
    localparam integer NTRAP    = 7;

    integer errors = 0;
    integer guard;
    integer r;
    reg [31:0] mtvec_exp;
    reg [31:0] irq_mepc;

    task check_word;
        input integer off;               // 字节偏移
        input [31:0]  exp;
        input [255:0] name;
        begin
            if (dmem[off/4] !== exp) begin
                errors = errors + 1;
                $display("MISMATCH %0s (offset %03h): got %08h, expected %08h",
                         name, off, dmem[off/4], exp);
            end
        end
    endtask

    task check_rec;
        input integer slot;              // 第几条记录
        input [31:0]  cause;
        input [31:0]  epc;
        input [31:0]  status;
        input [31:0]  tval;
        input [255:0] name;
        begin
            if (dmem[REC_BASE + slot*4 + 0] !== cause)
                begin errors = errors + 1;
                $display("MISMATCH %0s: mcause got %08h, expected %08h",
                         name, dmem[REC_BASE + slot*4 + 0], cause); end
            if (dmem[REC_BASE + slot*4 + 1] !== epc)
                begin errors = errors + 1;
                $display("MISMATCH %0s: mepc got %08h, expected %08h",
                         name, dmem[REC_BASE + slot*4 + 1], epc); end
            if (dmem[REC_BASE + slot*4 + 2] !== status)
                begin errors = errors + 1;
                $display("MISMATCH %0s: mstatus got %08h, expected %08h",
                         name, dmem[REC_BASE + slot*4 + 2], status); end
            if (dmem[REC_BASE + slot*4 + 3] !== tval)
                begin errors = errors + 1;
                $display("MISMATCH %0s: mtval got %08h, expected %08h",
                         name, dmem[REC_BASE + slot*4 + 3], tval); end
        end
    endtask

    initial begin
        $dumpfile("csr_tb.vcd");
        $dumpvars(0, csr_tb);

        repeat (10) @(posedge clk);
        rst = 1'b0;

        // ---------------- 等主程序做完同步陷阱 ----------------
        guard = 0;
        while ((dmem[32'h88/4] !== 32'h0000_5555) && (guard < 30000)) begin
            @(posedge clk);
            guard = guard + 1;
        end
        if (dmem[32'h88/4] !== 32'h0000_5555) begin
            errors = errors + 1;
            $display("MISMATCH: 程序没有走到等待中断的位置, pc=%08h", dbgdata);
        end

        // ---------------- 等程序进入等待循环后拉中断 ----------------
        // 0x88 写完还要再走三条指令, 多等 20 拍保证已经在循环里
        repeat (20) @(posedge clk);

        mtvec_exp = dmem[32'h50/4];       // 程序自己存的陷阱入口地址
        irq_ext   = 1'b1;

        // 等 PC 进入陷阱入口, 再撤销中断请求
        guard = 0;
        while ((dbgdata !== mtvec_exp) && (guard < 4000)) begin
            @(posedge clk);
            guard = guard + 1;
        end
        if (dbgdata !== mtvec_exp) begin
            errors = errors + 1;
            $display("MISMATCH: 中断没有进入陷阱入口, pc=%08h, mtvec=%08h",
                     dbgdata, mtvec_exp);
        end
        // 电平多保持几拍: 进入陷阱后 MIE 已经被清 0, 高电平不能再触发第二次
        repeat (5) @(posedge clk);
        irq_ext = 1'b0;

        // 放行等待循环
        dmem[32'h8C/4] = 32'h0000_0001;

        guard = 0;
        while ((dmem[32'h84/4] !== 32'h0000_6666) && (guard < 5000)) begin
            @(posedge clk);
            guard = guard + 1;
        end
        if (dmem[32'h84/4] !== 32'h0000_6666) begin
            errors = errors + 1;
            $display("MISMATCH: 中断返回后没有继续执行, pc=%08h", dbgdata);
        end
        repeat (20) @(posedge clk);

        // ---------------- CSR 读写结果 ----------------
        check_word(32'h00, 32'h0000_0000, "mscratch old (csrrw)");
        check_word(32'h04, 32'h1234_5678, "mscratch after csrrw");
        check_word(32'h08, 32'h1234_5678, "mscratch old (csrrc)");
        check_word(32'h0C, 32'h1234_5608, "mscratch after csrrc");
        check_word(32'h10, 32'h1234_5608, "mscratch old (csrrwi)");
        check_word(32'h18, 32'h0000_0015, "mscratch old (csrrsi)");
        check_word(32'h1C, 32'h0000_0017, "mscratch old (csrrci)");
        check_word(32'h20, 32'h0000_0016, "mscratch final");
        check_word(32'h24, 32'hCAFE_BABE, "csr read after csr write");
        check_word(32'h28, 32'h4000_1100, "misa reset");
        check_word(32'h2C, 32'h4000_1100, "misa read-only");
        check_word(32'h30, 32'h0000_0000, "mip reset");
        check_word(32'h34, 32'h0000_0000, "mtvec reset");
        check_word(32'h38, 32'h0000_0000, "mepc reset");
        check_word(32'h3C, 32'h0000_0000, "mcause reset");
        check_word(32'h40, 32'h0000_0000, "mtval reset");
        check_word(32'h44, 32'h0000_0000, "mstatus reset");
        check_word(32'h48, 32'h0000_0000, "mie reset");
        check_word(32'h4C, 32'h0000_0000, "mscratch reset");
        check_word(32'h54, dmem[32'h50/4], "mtvec readback");
        check_word(32'h58, 32'h0000_2000, "mepc readback");
        check_word(32'h78, 32'h0000_0000, "misaligned store suppressed");
        check_word(32'h94, 32'h0000_2222, "ecall returned");

        // ---------------- 陷阱记录 ----------------
        check_rec(0, 32'd11,           dmem[32'h5C/4], 32'h0, 32'h0, "ecall");
        check_rec(1, 32'd3,            dmem[32'h60/4], 32'h0, 32'h0, "ebreak");
        check_rec(2, 32'd2,            dmem[32'h64/4], 32'h0,
                  32'hFFFF_FFFF, "illegal");
        check_rec(3, 32'd4,            dmem[32'h68/4], 32'h0,
                  dmem[32'h70/4], "misaligned lw");
        check_rec(4, 32'd6,            dmem[32'h6C/4], 32'h0,
                  dmem[32'h74/4], "misaligned sw");
        check_rec(5, 32'd4,            dmem[32'h98/4], 32'h0,
                  dmem[32'h9C/4], "misaligned lhu");
        check_word(32'h70, 32'h0010_0002, "misaligned lw address");
        check_word(32'h74, 32'h0010_0002, "misaligned sw address");
        check_word(32'h9C, 32'h0010_0003, "misaligned lhu address");

        // 中断记录单独检查: mepc 必须落在等待循环里
        irq_mepc = dmem[REC_BASE + 6*4 + 1];
        if (dmem[REC_BASE + 6*4 + 0] !== 32'h8000_000B)
            begin errors = errors + 1;
            $display("MISMATCH irq: mcause got %08h, expected 8000000b",
                     dmem[REC_BASE + 6*4 + 0]); end
        if ((irq_mepc < dmem[32'h90/4]) || (irq_mepc > (dmem[32'h90/4] + 32'd8)))
            begin errors = errors + 1;
            $display("MISMATCH irq: mepc %08h 不在等待循环 [%08h, %08h] 里",
                     irq_mepc, dmem[32'h90/4], dmem[32'h90/4] + 32'd8); end
        if (dmem[REC_BASE + 6*4 + 2] !== 32'h0000_0080)
            begin errors = errors + 1;
            $display("MISMATCH irq: 进陷阱时 mstatus got %08h, expected 00000080",
                     dmem[REC_BASE + 6*4 + 2]); end
        if (dmem[REC_BASE + 6*4 + 3] !== 32'h0000_0000)
            begin errors = errors + 1;
            $display("MISMATCH irq: mtval got %08h, expected 0",
                     dmem[REC_BASE + 6*4 + 3]); end

        // 只应发生 7 次陷阱, 第 8 条记录的位置必须还是 0
        for (r = 0; r < 4; r = r + 1) begin
            if (dmem[REC_BASE + NTRAP*4 + r] !== 32'h0)
                begin errors = errors + 1;
                $display("MISMATCH: 发生了多余的陷阱, 第 8 条记录 [%0d] = %08h",
                         r, dmem[REC_BASE + NTRAP*4 + r]); end
        end

        // 中断前后的 mstatus
        check_word(32'h7C, 32'h0000_0088, "mstatus after MIE set");
        check_word(32'h80, 32'h0000_0088, "mstatus after irq mret");
        check_word(32'h84, 32'h0000_6666, "irq resume marker");

        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

    initial begin
        #5_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
