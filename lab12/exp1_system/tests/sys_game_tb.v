`timescale 1ns / 1ps

// sys_game_tb.v : 中断、串口鼠标和打砖块物理的全系统自检
//
// 例化完整的 sys_top, 装入 sw/Makefile 生成的 main.hex / main_d.hex,
// 用 PS/2 时序敲命令, 用真实的 115200 串口时序发鼠标报文, 再读字符显存检查
// 屏幕内容. 覆盖:
//   1. 开机提示符;
//   2. 串口鼠标报文 1B 5B 4D 01 05 FB 经中断进入软件, mouse 命令打印
//      "mouse: dx=5 dy=-5 btn=1", 并且鼠标报文没有混进命令行;
//   3. breakout test 打印 GAME TEST PASSED;
//   4. irq 3 的两行 ticks 计数相差至少 3, 说明定时器中断真的在走;
//   5. 真正进入 breakout 图形游戏: 右方向键和串口鼠标都能移动挡板,
//      空格发球后球向上运动, Q 退出后图形模式关闭、终端恢复.
//
// 仿真时间约 100ms, Vivado 里把仿真时长改到 250ms 以上; testbench 内部
// 超时保护 250ms.
//
// 用 iverilog 跑 (要在 exp1_system 目录, $readmemh 的初始化文件在旁边):
//   iverilog -g2012 -Wall -s sys_game_tb -o /tmp/sim.out \
//       sys_top.v rv32ip.v sys_bus.v sys_video.v sys_keyboard.v \
//       sys_serial.v sys_audio.v tests/sys_game_tb.v && vvp /tmp/sim.out

module sys_game_tb;

    localparam integer PS2_HALF = 1000;    // PS/2 时钟半周期 1us, 只为缩短仿真时间
    localparam integer UART_BIT = 8680;    // 115200 波特, 25MHz 下 217 个 CPU 时钟

    reg  clk100 = 1'b0;
    reg  cpu_resetn = 1'b0;
    reg  btnc = 1'b0;
    reg  [15:0] sw = 16'h0000;
    reg  ps2_clk  = 1'b1;
    reg  ps2_data = 1'b1;
    reg  uart_txd_in = 1'b1;   // 串口空闲为高
    wire uart_rxd_out;
    wire uart_rts;

    wire [7:0]  AN, HEX;
    wire [15:0] LED;
    wire        VGA_HS, VGA_VS;
    wire [3:0]  VGA_R, VGA_G, VGA_B;
    wire        AUD_PWM, AUD_SD;

    integer errors = 0;

    always #5 clk100 = ~clk100;   // 100MHz

    sys_top u_dut (
        .CLK100MHZ (clk100),
        .CPU_RESETN(cpu_resetn),
        .BTNC      (btnc),
        .SW        (sw),
        .PS2_CLK   (ps2_clk),
        .PS2_DATA  (ps2_data),
        .UART_TXD_IN (uart_txd_in),
        .UART_RXD_OUT(uart_rxd_out),
        .UART_CTS  (1'b0),
        .UART_RTS  (uart_rts),
        .AN        (AN),
        .HEX       (HEX),
        .LED       (LED),
        .VGA_HS    (VGA_HS),
        .VGA_VS    (VGA_VS),
        .VGA_R     (VGA_R),
        .VGA_G     (VGA_G),
        .VGA_B     (VGA_B),
        .AUD_PWM   (AUD_PWM),
        .AUD_SD    (AUD_SD)
    );

    // ------------------------------------------------------------------
    // 显存读取: 把逻辑行换算成环形缓冲里的物理行
    // ------------------------------------------------------------------

    function [7:0] scr;
        input integer row;
        input integer col;
        integer phys;
        begin
            phys = (u_dut.u_bus.top_row_r + row) & 5'h1F;
            scr  = u_dut.u_video.charmem[phys * 128 + col];
        end
    endfunction

    // 读图形帧缓冲的一个像素. 帧缓冲拆成 4 个 8 位存储体.
    function [7:0] fb_pix;
        input integer x;
        input integer y;
        integer idx;
        integer w;
        begin
            idx = y * 320 + x;
            w = idx >> 2;
            if (w >= 16384) begin
                w = w - 16384;
                case (idx & 3)
                    0:       fb_pix = u_dut.u_video.u_gfx.gfb0b[w];
                    1:       fb_pix = u_dut.u_video.u_gfx.gfb1b[w];
                    2:       fb_pix = u_dut.u_video.u_gfx.gfb2b[w];
                    default: fb_pix = u_dut.u_video.u_gfx.gfb3b[w];
                endcase
            end else begin
                case (idx & 3)
                    0:       fb_pix = u_dut.u_video.u_gfx.gfb0a[w];
                    1:       fb_pix = u_dut.u_video.u_gfx.gfb1a[w];
                    2:       fb_pix = u_dut.u_video.u_gfx.gfb2a[w];
                    default: fb_pix = u_dut.u_video.u_gfx.gfb3a[w];
                endcase
            end
        end
    endfunction

    // 找第 220 行最左边的挡板像素, 没有返回 -1
    task find_paddle;
        output integer xpos;
        integer x;
        begin
            xpos = -1;
            for (x = 0; x < 320; x = x + 1)
                if ((xpos < 0) && (fb_pix(x, 220) == 8'd7))
                    xpos = x;
        end
    endtask

    // 等挡板走到 want 附近. 游戏每个场消隐才重画一帧, 固定延时采样会和
    // 重画赛跑, 所以轮询帧缓冲直到到位或超时.
    task wait_paddle;
        input integer want;
        integer guard2;
        integer xp;
        begin
            guard2 = 0;
            xp     = -1;
            while (guard2 < 100) begin
                find_paddle(xp);
                if ((xp >= want - 2) && (xp <= want + 2))
                    guard2 = 200;
                else begin
                    #1_000_000;
                    guard2 = guard2 + 1;
                end
            end
            if ((xp < want - 2) || (xp > want + 2)) begin
                errors = errors + 1;
                $display("MISMATCH: 挡板停在 %0d, 期望约 %0d", xp, want);
            end
        end
    endtask

    // 整行比对, 字符串长度按字面量算, 从第 0 列开始
    task expect_str;
        input integer row;
        input [8*96-1:0] text;
        integer n, i, base;
        reg [7:0] got;
        begin
            n = 0;
            for (i = 0; i < 96; i = i + 1)
                if (text[8*i +: 8] != 8'h00)
                    n = i + 1;
            for (i = 0; i < n; i = i + 1) begin
                base = (n - 1 - i) * 8;
                got  = scr(row, i);
                if (got !== text[base +: 8]) begin
                    errors = errors + 1;
                    $display("MISMATCH row %0d col %0d: got %02h, want %02h",
                             row, i, got, text[base +: 8]);
                end
            end
        end
    endtask

    // 读屏幕上一段十进制数, 遇到非数字就停
    function integer dec_at;
        input integer row;
        input integer col;
        integer i;
        reg [7:0] ch;
        reg done;
        begin
            dec_at = 0;
            done   = 1'b0;
            for (i = 0; i < 10; i = i + 1) begin
                ch = scr(row, col + i);
                if ((ch >= 8'h30) && (ch <= 8'h39)) begin
                    if (!done)
                        dec_at = dec_at * 10 + (ch - 8'h30);
                end else begin
                    done = 1'b1;
                end
            end
        end
    endfunction

    // ------------------------------------------------------------------
    // PS/2 发送
    // ------------------------------------------------------------------

    task ps2_pulse;
        begin
            #(PS2_HALF);
            ps2_clk = 1'b0;
            #(PS2_HALF);
            ps2_clk = 1'b1;
        end
    endtask

    task ps2_send;
        input [7:0] code;
        integer i;
        begin
            ps2_data = 1'b0;
            ps2_pulse;
            for (i = 0; i < 8; i = i + 1) begin
                ps2_data = code[i];
                ps2_pulse;
            end
            ps2_data = ~(^code);
            ps2_pulse;
            ps2_data = 1'b1;
            ps2_pulse;
        end
    endtask

    function [7:0] scan_of;
        input [7:0] c;
        begin
            case (c)
                8'h61: scan_of = 8'h1C; // a
                8'h62: scan_of = 8'h32; // b
                8'h65: scan_of = 8'h24; // e
                8'h69: scan_of = 8'h43; // i
                8'h6B: scan_of = 8'h42; // k
                8'h6D: scan_of = 8'h3A; // m
                8'h6F: scan_of = 8'h44; // o
                8'h71: scan_of = 8'h15; // q
                8'h72: scan_of = 8'h2D; // r
                8'h73: scan_of = 8'h1B; // s
                8'h74: scan_of = 8'h2C; // t
                8'h75: scan_of = 8'h3C; // u
                8'h33: scan_of = 8'h26; // 3
                8'h20: scan_of = 8'h29; // space
                8'h0A: scan_of = 8'h5A; // Enter
                default: scan_of = 8'h00;
            endcase
        end
    endfunction

    // 敲一个普通键: 通码 + 断码, 和真实键盘一致
    task type_key;
        input [7:0] code;
        begin
            ps2_send(code);
            ps2_send(8'hF0);
            ps2_send(code);
            repeat (5) @(posedge clk100);
        end
    endtask

    task type_char;
        input [7:0] c;
        begin
            type_key(scan_of(c));
        end
    endtask

    task key_enter; begin type_key(8'h5A); end endtask

    // 敲一串字符, 字符串右对齐, 前面的 0 跳过
    task type_line;
        input [8*40-1:0] s;
        integer k;
        reg [7:0] ch;
        begin
            for (k = 39; k >= 0; k = k - 1) begin
                ch = s[8*k +: 8];
                if (ch != 8'h00)
                    type_char(ch);
            end
        end
    endtask

    // ------------------------------------------------------------------
    // 串口发送: 115200 8N1, 一位 8680ns
    // ------------------------------------------------------------------

    task uart_send;
        input [7:0] b;
        integer i;
        begin
            uart_txd_in = 1'b0;           // 起始位
            #(UART_BIT);
            for (i = 0; i < 8; i = i + 1) begin
                uart_txd_in = b[i];       // 低位先发
                #(UART_BIT);
            end
            uart_txd_in = 1'b1;           // 停止位
            #(UART_BIT);
        end
    endtask

    // ------------------------------------------------------------------
    // 等待屏幕变化
    // ------------------------------------------------------------------

    // 等某一行出现完整提示符 "> ", 说明该条命令已经处理完
    task wait_prompt;
        input integer row;
        integer guard;
        begin
            guard = 0;
            while (((scr(row, 0) !== 8'h3E) || (scr(row, 1) !== 8'h20)) &&
                   (guard < 5_000_000)) begin
                @(posedge clk100);
                guard = guard + 1;
            end
            if (guard >= 5_000_000) begin
                errors = errors + 1;
                $display("MISMATCH: 第 %0d 行没有出现提示符, got %02h %02h",
                         row, scr(row, 0), scr(row, 1));
            end
        end
    endtask

    // 等屏幕上某一格变成指定字符
    task wait_byte;
        input integer row;
        input integer col;
        input [7:0] exp;
        integer guard;
        begin
            guard = 0;
            while ((scr(row, col) !== exp) && (guard < 3_000_000)) begin
                @(posedge clk100);
                guard = guard + 1;
            end
            if (guard >= 3_000_000) begin
                errors = errors + 1;
                $display("MISMATCH: 等 row %0d col %0d 变成 %02h 超时, got %02h",
                         row, col, exp, scr(row, col));
            end
        end
    endtask

    // ------------------------------------------------------------------
    // 测试流程
    // ------------------------------------------------------------------

    integer ticks1, ticks2;
    integer guard, pad_x, ball_y, xx, yy;

    initial begin
        $dumpfile("sys_game_tb.vcd");
        $dumpvars(1, sys_game_tb);

        repeat (200) @(posedge clk100);   // 1us
        cpu_resetn = 1'b1;

        // 等待程序跑完 vga_init 并显示提示符
        wait_prompt(2);
        $display("[%0t] 提示符已显示", $time);
        expect_str(0, "RV32I System  lab12");
        expect_str(1, "hello | time | fib n | help");
        expect_str(2, "> ");

        // ---------------- 串口鼠标 ----------------
        // 报文 1B 5B 4D 01 05 FB: 左键, dx=+5, dy=-5.
        // 先发报文再敲命令, 中断服务程序会把状态存下来.
        uart_send(8'h1B);
        uart_send(8'h5B);
        uart_send(8'h4D);
        uart_send(8'h01);
        uart_send(8'h05);
        uart_send(8'hFB);
        repeat (20) @(posedge clk100);
        $display("[%0t] 鼠标报文已发送", $time);

        type_line("mouse");
        key_enter;
        wait_prompt(4);
        $display("[%0t] mouse 命令已执行", $time);

        // 鼠标报文不能混进命令行, 这一行必须还是干净的 "> mouse"
        expect_str(2, "> mouse");
        expect_str(3, "mouse: dx=5 dy=-5 btn=1");
        expect_str(4, "> ");

        // ---------------- 打砖块物理自检 ----------------
        type_line("breakout test");
        key_enter;
        wait_byte(5, 15, "D");            // "GAME TEST PASSED" 的最后一个字符
        wait_prompt(6);
        $display("[%0t] breakout test 已执行", $time);

        expect_str(4, "> breakout test");
        expect_str(5, "GAME TEST PASSED");
        expect_str(6, "> ");

        // ---------------- 定时器中断 ----------------
        type_line("irq 3");
        key_enter;
        // irq 3 打印第一行后等 3 个 tick, 再打印一行, 所以等第二行下面的提示符
        wait_prompt(9);
        $display("[%0t] irq 3 已执行", $time);

        expect_str(6, "> irq 3");
        ticks1 = dec_at(7, 11);           // "irq: ticks=" 共 11 列
        ticks2 = dec_at(8, 11);
        $display("[%0t] irq ticks: %0d -> %0d", $time, ticks1, ticks2);
        if ((ticks2 - ticks1) < 3) begin
            errors = errors + 1;
            $display("MISMATCH irq: ticks 只增加 %0d, 期望至少 3",
                     ticks2 - ticks1);
        end
        if (ticks1 <= 0) begin
            errors = errors + 1;
            $display("MISMATCH irq: 开机到现在没有定时器中断");
        end
        expect_str(9, "> ");

        // ---------------- 真正进入图形游戏 ----------------
        // 前面的 breakout test 只跑物理; 这里进游戏主循环, 验证图形模式、
        // 鼠标和方向键都能动挡板, 空格发球, 按 Q 退出后恢复终端.
        type_line("breakout");
        key_enter;

        guard = 0;
        while ((u_dut.u_video.gfx_mode !== 1'b1) && (guard < 3_000_000)) begin
            @(posedge clk100);
            guard = guard + 1;
        end
        if (u_dut.u_video.gfx_mode !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH: breakout 没有进入图形模式");
        end
        wait_paddle(140);
        $display("[%0t] 图形模式, 挡板初始位置 140", $time);

        // 增量重画的第一帧: 砖块、砖缝、挡板都必须画对
        if (fb_pix(16, 34) !== 8'd1) begin
            errors = errors + 1;
            $display("MISMATCH brick(0,0) color %0d, want 1", fb_pix(16, 34));
        end
        if (fb_pix(304, 82) !== 8'd5) begin
            errors = errors + 1;
            $display("MISMATCH brick(4,9) color %0d, want 5", fb_pix(304, 82));
        end
        if (fb_pix(31, 34) !== 8'd0) begin
            errors = errors + 1;
            $display("MISMATCH brick gap color %0d, want 0", fb_pix(31, 34));
        end

        // 右方向键 E0 74: 挡板右移 6 像素
        ps2_send(8'hE0);
        type_key(8'h74);
        wait_paddle(146);
        $display("[%0t] 右键把挡板移到 146", $time);
        if (fb_pix(142, 222) !== 8'd0) begin
            errors = errors + 1;
            $display("MISMATCH old paddle pixel %0d still set", fb_pix(142, 222));
        end

        // 串口鼠标 dx=+40: 挡板再右移 40 像素
        uart_send(8'h1B);
        uart_send(8'h5B);
        uart_send(8'h4D);
        uart_send(8'h00);
        uart_send(8'h28);
        uart_send(8'h00);
        wait_paddle(186);
        $display("[%0t] 鼠标 dx=40 把挡板移到 186", $time);

        // 空格发球, 等几帧后球应该离开挡板向上走
        type_key(8'h29);
        #60_000_000;
        ball_y = -1;
        for (yy = 95; yy < 210; yy = yy + 1) begin
            for (xx = 0; xx < 320; xx = xx + 1) begin
                if ((ball_y < 0) && (fb_pix(xx, yy) == 8'd4))
                    ball_y = yy;
            end
        end
        $display("[%0t] 发球后球的最上面一行 %0d", $time, ball_y);
        if (ball_y < 0 || ball_y > 211) begin
            errors = errors + 1;
            $display("MISMATCH: 发球后没看到球向上运动, y=%0d", ball_y);
        end

        // Q 退出, 图形模式关闭; vga_init 会把软件光标归零, 提示符回到第 0 行
        type_char("q");
        guard = 0;
        while ((u_dut.u_video.gfx_mode !== 1'b0) && (guard < 3_000_000)) begin
            @(posedge clk100);
            guard = guard + 1;
        end
        wait_prompt(0);
        $display("[%0t] 已退出游戏, 图形模式 %0d", $time, u_dut.u_video.gfx_mode);
        if (u_dut.u_video.gfx_mode !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH: 退出游戏后图形模式没有关闭");
        end

        // ---------------- 结果 ----------------
        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);

        $display("[%0t] 仿真结束", $time);
        $finish;
    end

    // 超时保护: 软件还没换成带中断和游戏的版本时, 这里先报超时
    initial begin
        #250_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
