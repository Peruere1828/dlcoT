`timescale 1ns / 1ps

// mines_serial_tb.v : 扫雷串口镜像自检
//
// 通过 J6 串口发 "mines s 7"，检查 RXD_OUT 上出现棋盘标题、"moves:" 和
// 隐藏格 '#'，同时 VGA 第 0 行仍然是 "MINES  9x9  10 mines"。最后发 'q'
// 退出，确认提示符回到第 0 行。
//
// 仿真约 125ms，内部超时保护 250ms。

module mines_serial_tb;

    localparam integer BIT_NS = 8680;      // 115200, 25MHz 下 217 个时钟

    reg  clk100 = 1'b0;
    reg  cpu_resetn = 1'b0;
    reg  btnc = 1'b0;
    reg  [15:0] sw = 16'h0000;
    reg  ps2_clk  = 1'b1;
    reg  ps2_data = 1'b1;
    reg  uart_txd_in = 1'b1;
    wire uart_rxd_out;
    wire uart_rts;

    wire [7:0]  AN, HEX;
    wire [15:0] LED;
    wire        VGA_HS, VGA_VS;
    wire [3:0]  VGA_R, VGA_G, VGA_B;
    wire        AUD_PWM, AUD_SD;

    integer errors = 0;

    always #5 clk100 = ~clk100;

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

    function [7:0] scr;
        input integer row;
        input integer col;
        integer phys;
        begin
            phys = (u_dut.u_bus.top_row_r + row) & 5'h1F;
            scr  = u_dut.u_video.charmem[phys * 128 + col];
        end
    endfunction

    // 后台接收 UART_RXD_OUT
    reg [7:0] rxq [0:8191];
    integer   rdn = 0;

    initial begin : uart_monitor
        reg [7:0] b;
        integer i;
        forever begin
            @(negedge uart_rxd_out);
            #(BIT_NS + BIT_NS/2);
            for (i = 0; i < 8; i = i + 1) begin
                b[i] = uart_rxd_out;
                #(BIT_NS);
            end
            if (uart_rxd_out !== 1'b1) begin
                errors = errors + 1;
                $display("[%0t] MISMATCH uart stop bit low", $time);
            end
            #(BIT_NS/2);
            if (rdn < 8192)
                rxq[rdn] = b;
            rdn = rdn + 1;
        end
    end

    task uart_send;
        input [7:0] b;
        integer i;
        begin
            uart_txd_in = 1'b0;
            #(BIT_NS);
            for (i = 0; i < 8; i = i + 1) begin
                uart_txd_in = b[i];
                #(BIT_NS);
            end
            uart_txd_in = 1'b1;
            #(BIT_NS);
        end
    endtask

    task send_str;
        input [8*24-1:0] s;
        integer i;
        reg [7:0] c;
        begin
            for (i = 23; i >= 0; i = i - 1) begin
                c = s[8*i +: 8];
                if (c != 8'h00)
                    uart_send(c);
            end
        end
    endtask

    // 在接收队列里找一段 ASCII
    function integer find_str;
        input [8*16-1:0] s;
        integer len;
        integer i;
        integer j;
        reg found;
        begin
            len = 0;
            for (i = 0; i < 16; i = i + 1)
                if (s[8*i +: 8] != 8'h00)
                    len = i + 1;
            find_str = -1;
            found = 1'b0;
            for (i = 0; (i + len <= rdn) && !found; i = i + 1) begin
                found = 1'b1;
                for (j = 0; j < len; j = j + 1)
                    if (rxq[i + j] !== s[8*(len - 1 - j) +: 8])
                        found = 1'b0;
                if (found)
                    find_str = i;
            end
        end
    endfunction

    task wait_rx_str;
        input [8*16-1:0] s;
        integer guard;
        integer pos;
        begin
            guard = 0;
            pos   = -1;
            while ((pos < 0) && (guard < 2_000_000)) begin
                @(posedge clk100);
                pos = find_str(s);
                guard = guard + 1;
            end
            if (pos < 0) begin
                errors = errors + 1;
                $display("MISMATCH: 串口没有收到 \"%0s\"", s);
            end
        end
    endtask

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
                $display("MISMATCH: 第 %0d 行没有提示符", row);
            end
        end
    endtask

    initial begin
        $dumpfile("mines_serial_tb.vcd");
        $dumpvars(1, mines_serial_tb);

        repeat (200) @(posedge clk100);
        cpu_resetn = 1'b1;

        wait_prompt(2);
        $display("[%0t] 提示符已显示", $time);

        send_str("mines s 7");
        uart_send(8'h0D);

        /* 棋盘约 900 字节, 115200 下约 78ms; 等 120ms 再一次性检查接收队列,
         * 不在每个时钟上扫描整个队列, 否则仿真会慢得离谱.
         */
        #120_000_000;
        if (find_str("MINES") < 0) begin
            errors = errors + 1;
            $display("MISMATCH: 串口没有收到 MINES");
        end
        if (find_str("#") < 0) begin
            errors = errors + 1;
            $display("MISMATCH: 串口棋盘没有隐藏格 #");
        end
        if (find_str("moves:") < 0) begin
            errors = errors + 1;
            $display("MISMATCH: 串口没有收到状态行");
        end
        $display("[%0t] 串口已收到棋盘和状态行, 共 %0d 字节", $time, rdn);

        if (scr(0, 0) !== 8'h4D) begin
            errors = errors + 1;
            $display("MISMATCH: VGA 第 0 行不是 MINES, got %02h", scr(0, 0));
        end

        uart_send(8'h71);               // 'q'
        wait_prompt(0);
        $display("[%0t] 已退出扫雷", $time);

        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);

        $display("[%0t] 仿真结束", $time);
        $finish;
    end

    initial begin
        #250_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
