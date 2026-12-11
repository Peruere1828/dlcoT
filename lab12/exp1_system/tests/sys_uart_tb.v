`timescale 1ns / 1ps

// sys_uart_tb.v : 串口控制台 + 硬件加载器的全系统自检
//
// 例化完整的 sys_top, 从 UART_TXD_IN 送入 115200 8N1 的字节, 在
// UART_RXD_OUT 上收 FPGA 的输出. 分两段:
//   1. 控制台: 等启动横幅 "RV32I System", 发 "hello\r", 检查串口回
//      "Hello World!", 覆盖 UART 输入并入键盘 FIFO 和 C 的 putch 镜像.
//   2. 加载器: 等串口空闲后发 ESC L, 后面 CPU 一直被加载器复位, 所以
//      main.hex 里是什么程序都不影响这一段.
//
// 加载器流程: ESC L -> banner "LOADER"; #I; #C (等清零结束); @00000000;
//       00500093; 0000006F; #D; #C; @00000000; DEADBEEF; #R.
// 最后检查 imem[0]/imem[1]/dmem[0] 的内容和 cpu_hold, 以及 CPU 从 0 开始取指.
//
// 仿真时间约 20ms, 不要用 Vivado 默认的 1000ns.
// iverilog -g2012 -Wall -s sys_uart_tb -o /tmp/sys_uart.out \
//     sys_top.v rv32ip.v tests/sys_uart_tb.v && vvp /tmp/sys_uart.out

module sys_uart_tb;

    localparam integer BIT_NS = 8680;   // 115200, 25MHz / 115200 = 217 个周期

    reg clk100 = 1'b0;
    always #5 clk100 = ~clk100;         // 100MHz

    reg  cpu_resetn = 1'b0;
    reg  btnc       = 1'b0;
    reg  [15:0] sw  = 16'h0000;
    reg  ps2_clk    = 1'b1;
    reg  ps2_data   = 1'b1;
    reg  uart_txd_in = 1'b1;
    wire uart_rxd_out;
    wire uart_rts;

    wire [7:0]  AN, HEX;
    wire [15:0] LED;
    wire        VGA_HS, VGA_VS;
    wire [3:0]  VGA_R, VGA_G, VGA_B;
    wire        AUD_PWM, AUD_SD;

    integer errors = 0;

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

    // --------------------------------------------------------------
    // 后台接收 UART_RXD_OUT, 存进队列
    // --------------------------------------------------------------
    reg [7:0] rxq [0:1023];
    integer   rdn = 0;
    integer   ri;

    initial begin : uart_monitor
        reg [7:0] b;
        integer i;
        forever begin
            @(negedge uart_rxd_out);            // 起始位
            #(BIT_NS + BIT_NS/2);               // 数据位 0 中间
            for (i = 0; i < 8; i = i + 1) begin
                b[i] = uart_rxd_out;
                #(BIT_NS);
            end
            if (uart_rxd_out !== 1'b1) begin
                errors = errors + 1;
                $display("[%0t] MISMATCH uart rx stop bit low", $time);
            end
            #(BIT_NS/2);
            if (rdn < 1024) begin
                rxq[rdn] = b;
                $display("[%0t] UART 收到 %02h", $time, b);
            end
            rdn = rdn + 1;
        end
    end

    // --------------------------------------------------------------
    // 115200 发送一个字节
    // --------------------------------------------------------------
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

    // --------------------------------------------------------------
    // 等待输出空闲: 连续 high_ns 保持高电平
    // --------------------------------------------------------------
    task wait_tx_idle;
        input integer high_ns;
        integer acc;
        integer guard;
        begin
            acc = 0;
            guard = 0;
            while ((acc < high_ns) && (guard < 2_000_000)) begin
                @(posedge clk100);
                if (uart_rxd_out)
                    acc = acc + 10;
                else
                    acc = 0;
                guard = guard + 1;
            end
        end
    endtask

    // --------------------------------------------------------------
    // 在接收队列里找一段文本 (从 search_pos 开始, 找到后推进)
    // --------------------------------------------------------------
    integer ack_pos = 0;
    integer search_pos = 0;

    task wait_text;
        input [8*16-1:0] s;
        input integer    len;
        input [255:0]    name;
        integer guard;
        integer j;
        integer k;
        reg     found;
        reg     match;
        begin
            found = 1'b0;
            guard = 0;
            // 20ms 预算, 轮询队列而不是固定延时
            while (!found && (guard < 2_000_000)) begin
                @(posedge clk100);
                for (j = search_pos; (j + len) <= rdn; j = j + 1) begin
                    if (!found) begin
                        match = 1'b1;
                        for (k = 0; k < len; k = k + 1)
                            if (rxq[j+k] !== s[8*(len-1-k) +: 8])
                                match = 1'b0;
                        if (match) begin
                            found      = 1'b1;
                            search_pos = j + len;
                        end
                    end
                end
                guard = guard + 1;
            end
            if (!found) begin
                errors = errors + 1;
                $display("MISMATCH %0s: 串口输出里没有找到, rdn=%0d search_pos=%0d",
                         name, rdn, search_pos);
            end else begin
                $display("[%0t] 串口输出里找到 %0s", $time, name);
            end
        end
    endtask

    task wait_loader;
        integer guard;
        integer j;
        reg found;
        begin
            found  = 1'b0;
            guard  = 0;
            while (!found && (guard < 2_000_000)) begin
                @(posedge clk100);
                for (j = ack_pos; (j + 5) < rdn; j = j + 1) begin
                    if (!found &&
                        (rxq[j]   === 8'h4C) && (rxq[j+1] === 8'h4F) &&
                        (rxq[j+2] === 8'h41) && (rxq[j+3] === 8'h44) &&
                        (rxq[j+4] === 8'h45) && (rxq[j+5] === 8'h52)) begin
                        found   = 1'b1;
                        ack_pos = j + 6;
                    end
                end
                guard = guard + 1;
            end
            if (!found) begin
                errors = errors + 1;
                $display("MISMATCH banner: 没有收到 LOADER");
            end
        end
    endtask

    // 从 ack_pos 往后找一个应答字节
    task wait_ack;
        input [7:0] b;
        integer guard;
        integer j;
        reg found;
        begin
            found = 1'b0;
            guard = 0;
            while (!found && (guard < 2_000_000)) begin
                @(posedge clk100);
                for (j = ack_pos; j < rdn; j = j + 1) begin
                    if (!found && (rxq[j] === b)) begin
                        found   = 1'b1;
                        ack_pos = j + 1;
                    end
                end
                guard = guard + 1;
            end
            if (!found) begin
                errors = errors + 1;
                $display("MISMATCH ack: 没有收到 %02h", b);
            end
        end
    endtask

    // --------------------------------------------------------------
    // 测试流程
    // --------------------------------------------------------------
    integer i;

    initial begin
        $dumpfile("sys_uart_tb.vcd");
        $dumpvars(0, sys_uart_tb);

        // 上电复位: por_cnt 要数满 2^18 个 100MHz 周期, 约 2.6ms,
        // 之后 UART 和加载器才退出复位. 等同步复位真正释放再发 ESC L,
        // 这样软件还没来得及打印, CPU 就被加载器接管.
        cpu_resetn = 1'b1;
        i = 0;
        while ((u_dut.cpu_rst_sync[1] !== 1'b0) && (i < 2_000_000)) begin
            @(posedge clk100);
            i = i + 1;
        end
        if (u_dut.cpu_rst_sync[1] !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH reset: cpu_rst_sync 一直不释放");
        end
        repeat (20) @(posedge clk100);

        // ================= 串口控制台 =================
        // 软件把 putch 镜像到 UART, 先等启动横幅, 证明 UART TX 通路
        wait_text("RV32I System", 12, "boot banner");

        // 从串口敲 hello + CR, 硬件 keymap 把 CR 映射成 0x0A.
        // 这证明 UART RX -> 键盘 FIFO -> C readline -> putch -> UART TX 整条通路.
        uart_send(8'h68);   // h
        uart_send(8'h65);   // e
        uart_send(8'h6C);   // l
        uart_send(8'h6C);   // l
        uart_send(8'h6F);   // o
        uart_send(8'h0D);   // CR
        wait_text("Hello World!", 12, "hello reply");

        // 控制台阶段结束: loader 的 banner/ack 搜索从当前队列末尾开始,
        // 不能匹配到刚才的控制台字节
        ack_pos = rdn;
        wait_tx_idle(3 * BIT_NS);
        ack_pos = rdn;

        // ---------------- 进入加载模式 ----------------
        uart_send(8'h1B);              // ESC
        uart_send(8'h4C);              // L
        wait_loader;

        // ---------------- 指令存储器 ----------------
        send_str("#I");
        wait_ack(8'h49);               // 'I'

        send_str("#C");
        wait_ack(8'h43);               // 'C'

        send_str("@00000000");
        send_str("00500093");          // addi x1, x0, 5
        send_str("0000006F");          // jal x0, 0
        repeat (20) @(posedge clk100);

        // ---------------- 数据存储器 ----------------
        send_str("#D");
        wait_ack(8'h44);               // 'D'

        send_str("#C");
        wait_ack(8'h43);               // 'C'

        send_str("@00000000");
        send_str("DEADBEEF");
        repeat (20) @(posedge clk100);

        // ---------------- 释放 CPU ----------------
        send_str("#R");
        wait_ack(8'h4B);               // 'K'

        // #R 的 R 不能漏进键盘 FIFO, 否则 CPU 启动后命令行会多一个 R
        repeat (4) @(posedge clk100);
        if (u_dut.u_bus.kbd_valid !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH loader release: kbd FIFO not empty, first=%02h",
                     u_dut.u_bus.kfifo[u_dut.u_bus.kfifo_rptr]);
        end

        // ---------------- 检查存储器 ----------------
        if (u_dut.u_imem.mem[0] !== 32'h0050_0093) begin
            errors = errors + 1;
            $display("MISMATCH imem[0]: got %08h, expected 00500093",
                     u_dut.u_imem.mem[0]);
        end
        if (u_dut.u_imem.mem[1] !== 32'h0000_006F) begin
            errors = errors + 1;
            $display("MISMATCH imem[1]: got %08h, expected 0000006F",
                     u_dut.u_imem.mem[1]);
        end
        if (u_dut.u_bus.u_dmem.dmem[0] !== 32'hDEAD_BEEF) begin
            errors = errors + 1;
            $display("MISMATCH dmem[0]: got %08h, expected DEADBEEF",
                     u_dut.u_bus.u_dmem.dmem[0]);
        end
        if (u_dut.loader_cpu_hold !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH loader_cpu_hold: %0b, expected 0",
                     u_dut.loader_cpu_hold);
        end

        // ---------------- CPU 开始取指 ----------------
        i = 0;
        while ((u_dut.u_cpu.pc === 32'd0) && (i < 20_000)) begin
            @(posedge clk100);
            i = i + 1;
        end
        if (u_dut.u_cpu.pc === 32'd0) begin
            errors = errors + 1;
            $display("MISMATCH cpu: PC 一直为 0, CPU 没有启动");
        end else begin
            $display("[%0t] CPU 已启动, pc=%08h", $time, u_dut.u_cpu.pc);
        end

        // ---------------- 结果 ----------------
        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

    initial begin
        #100_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
