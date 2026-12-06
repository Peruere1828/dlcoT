`timescale 1ns / 1ps

// uart_tb.v : uart_tx / uart_rx / uart_keymap 的自检 testbench
//
// 115200 8N1, 25MHz 下每位 217 个周期 = 8680ns. 覆盖:
//   1. 发送 0x55 / 0xA3, 用 115200 接收任务检查起始位/数据/停止位
//   2. 起始位长度必须是 8680ns
//   3. 发送 FIFO 写满后 full 拉高, push 被丢弃, flush 后恢复
//   4. 接收: 正常字节, 停止位错误, 两个字节背靠背
//   5. 键映射: 回车/退格/可打印字符, ESC [ A/B/C/D/H/F, ESC [ 3~,
//      ESC O A, Ctrl+A/C/E/L/U
//
// iverilog -g2012 -Wall -s uart_tb -o /tmp/uart.out sys_top.v uart_tb.v
// vvp /tmp/uart.out

module uart_tb;

    localparam integer BIT_NS = 8680;   // 217 * 40ns

    reg clk = 1'b0;
    always #20 clk = ~clk;              // 40ns, 25MHz

    integer errors = 0;

    task check8;
        input [7:0] got;
        input [7:0] exp;
        input [255:0] name;
        begin
            if (got !== exp) begin
                errors = errors + 1;
                $display("MISMATCH %0s: got %02h, expected %02h", name, got, exp);
            end
        end
    endtask

    // --------------------------------------------------------------
    // 发送侧
    // --------------------------------------------------------------
    reg        rst       = 1'b1;
    reg        tx_push   = 1'b0;
    reg        tx_flush  = 1'b0;
    reg  [7:0] tx_dat    = 8'd0;
    wire       tx_full;
    wire       tx_line;

    uart_tx #(.CLK_PER_BIT(217)) dut_tx (
        .clk       (clk),
        .reset     (rst),
        .flush     (tx_flush),
        .push      (tx_push),
        .push_data (tx_dat),
        .full      (tx_full),
        .tx        (tx_line)
    );

    // 115200 接收: 等起始位, 在每位中间采样
    task uart_recv;
        output [7:0] b;
        integer i;
        begin
            @(negedge tx_line);
            #(BIT_NS + BIT_NS/2);
            for (i = 0; i < 8; i = i + 1) begin
                b[i] = tx_line;
                #(BIT_NS);
            end
            // 现在在停止位中间
            if (tx_line !== 1'b1) begin
                errors = errors + 1;
                $display("MISMATCH tx stop bit: got %0b, expected 1", tx_line);
            end
            #(BIT_NS/2);
        end
    endtask

    task tx_push_byte;
        input [7:0] b;
        begin
            @(negedge clk);
            tx_dat  = b;
            tx_push = 1'b1;
            @(negedge clk);
            tx_push = 1'b0;
        end
    endtask

    // --------------------------------------------------------------
    // 接收侧
    // --------------------------------------------------------------
    reg        rx_line  = 1'b1;
    wire [7:0] rx_data;
    wire       rx_valid;
    wire       rx_fe;

    uart_rx #(.CLK_PER_BIT(217)) dut_rx (
        .clk         (clk),
        .reset       (rst),
        .rx          (rx_line),
        .data        (rx_data),
        .valid       (rx_valid),
        .frame_error (rx_fe)
    );

    // 记录接收事件
    reg [7:0]  rx_last  = 8'd0;
    reg        rx_got   = 1'b0;
    reg        rx_fe_got= 1'b0;
    reg [3:0]  rx_cnt   = 4'd0;
    reg [15:0] rx_seq   = 16'd0;

    always @(negedge clk) begin
        if (rx_valid) begin
            rx_last <= rx_data;
            rx_got  <= 1'b1;
            rx_seq  <= {rx_seq[7:0], rx_data};
            rx_cnt  <= rx_cnt + 1'b1;
        end
        if (rx_fe)
            rx_fe_got <= 1'b1;
    end

    task uart_drive;
        input [7:0] b;
        input       stop_bit;
        integer i;
        begin
            rx_line = 1'b0;             // 起始位
            #(BIT_NS);
            for (i = 0; i < 8; i = i + 1) begin
                rx_line = b[i];         // LSB 在前
                #(BIT_NS);
            end
            rx_line = stop_bit;         // 停止位
            #(BIT_NS);
            rx_line = 1'b1;
        end
    endtask

    // --------------------------------------------------------------
    // 键映射
    // --------------------------------------------------------------
    reg        km_en    = 1'b1;
    reg  [7:0] km_dat   = 8'd0;
    reg        km_valid = 1'b0;
    wire       km_push;
    wire [7:0] km_ch;

    uart_keymap dut_km (
        .clk      (clk),
        .reset    (rst),
        .enable   (km_en),
        .rx_data  (km_dat),
        .rx_valid (km_valid),
        .push     (km_push),
        .ch       (km_ch)
    );

    reg       km_got  = 1'b0;
    reg [7:0] km_last = 8'd0;

    always @(posedge clk)
        if (km_push) begin
            km_got  <= 1'b1;
            km_last <= km_ch;
        end

    task km_byte;
        input [7:0] b;
        begin
            @(negedge clk);
            km_dat   = b;
            km_valid = 1'b1;
            @(negedge clk);
            km_valid = 1'b0;
        end
    endtask

    // 送一个字节并检查映射结果; exp_push=0 表示不应产生字符
    task km_expect;
        input [7:0]  b;
        input        exp_push;
        input [7:0]  exp_ch;
        input [255:0] name;
        begin
            km_got = 1'b0;
            km_byte(b);
            repeat (2) @(posedge clk);
            if (exp_push) begin
                if (km_got !== 1'b1) begin
                    errors = errors + 1;
                    $display("MISMATCH %0s: no push", name);
                end else if (km_last !== exp_ch) begin
                    errors = errors + 1;
                    $display("MISMATCH %0s: got %02h, expected %02h",
                             name, km_last, exp_ch);
                end
            end else begin
                if (km_got !== 1'b0) begin
                    errors = errors + 1;
                    $display("MISMATCH %0s: unexpected push %02h",
                             name, km_last);
                end
            end
        end
    endtask

    // --------------------------------------------------------------
    // 测试流程
    // --------------------------------------------------------------
    reg [7:0] rb;
    real      t0, t1;
    integer   i;

    initial begin
        $dumpfile("uart_tb.vcd");
        $dumpvars(0, uart_tb);

        repeat (10) @(posedge clk);
        rst = 1'b0;
        repeat (5) @(posedge clk);

        // ---------------- 1. 起始位长度 ----------------
        tx_push_byte(8'h55);
        @(negedge tx_line);
        t0 = $time;
        @(posedge tx_line);             // 0x55 的 bit0 是 1
        t1 = $time;
        if ((t1 - t0) < (BIT_NS - 80) || (t1 - t0) > (BIT_NS + 80)) begin
            errors = errors + 1;
            $display("MISMATCH tx bit period: %0.0f ns, expected %0d ns",
                     t1 - t0, BIT_NS);
        end
        // 收完这一帧
        #(BIT_NS*9);

        // ---------------- 2. 发送字节 ----------------
        tx_push_byte(8'h55);
        uart_recv(rb);
        check8(rb, 8'h55, "tx 0x55");

        tx_push_byte(8'hA3);
        uart_recv(rb);
        check8(rb, 8'hA3, "tx 0xA3");

        // ---------------- 3. 发送 FIFO 满 ----------------
        for (i = 0; i < 4200; i = i + 1) begin
            @(negedge clk);
            tx_dat  = i[7:0];
            tx_push = 1'b1;
        end
        @(negedge clk);
        tx_push = 1'b0;
        if (tx_full !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH tx fifo: full=%0b after 4200 pushes", tx_full);
        end

        // flush 清空 FIFO, 中止当前字节
        @(negedge clk);
        tx_flush = 1'b1;
        @(negedge clk);
        tx_flush = 1'b0;
        repeat (3) @(posedge clk);
        if (tx_full !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH tx flush: full=%0b", tx_full);
        end
        if (tx_line !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH tx flush: line=%0b, expected idle high", tx_line);
        end
        repeat (BIT_NS/40 + 4) @(posedge clk);

        // ---------------- 4. 接收 ----------------
        rx_got = 1'b0; rx_fe_got = 1'b0; rx_cnt = 1'b0; rx_seq = 16'd0;
        uart_drive(8'h55, 1'b1);
        repeat (12) @(posedge clk);
        if (rx_got !== 1'b1 || rx_last !== 8'h55) begin
            errors = errors + 1;
            $display("MISMATCH rx good: got=%0b data=%02h", rx_got, rx_last);
        end
        if (rx_fe_got !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH rx good: unexpected frame error");
        end

        // 停止位为 0 应报帧错误
        rx_got = 1'b0; rx_fe_got = 1'b0;
        uart_drive(8'h41, 1'b0);
        repeat (12) @(posedge clk);
        if (rx_fe_got !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH rx frame error: not reported");
        end

        // 背靠背两个字节
        rx_got = 1'b0; rx_cnt = 4'd0; rx_seq = 16'd0; rx_fe_got = 1'b0;
        uart_drive(8'h41, 1'b1);
        uart_drive(8'h42, 1'b1);
        repeat (12) @(posedge clk);
        if (rx_cnt !== 4'd2 || rx_seq !== 16'h4142) begin
            errors = errors + 1;
            $display("MISMATCH rx back-to-back: cnt=%0d seq=%04h",
                     rx_cnt, rx_seq);
        end

        // ---------------- 5. 键映射 ----------------
        km_expect(8'h0D, 1'b1, 8'h0A, "key CR");
        km_expect(8'h08, 1'b1, 8'h08, "key BS 08");
        km_expect(8'h7F, 1'b1, 8'h08, "key DEL 7F");
        km_expect(8'h09, 1'b1, 8'h09, "key Tab");
        km_expect(8'h41, 1'b1, 8'h41, "key printable A");
        km_expect(8'h20, 1'b1, 8'h20, "key space");

        // ESC [ A/B/C/D
        km_byte(8'h1B); km_byte(8'h5B);
        km_expect_seq(8'h41, 8'h11, "key CSI A up");
        km_byte(8'h1B); km_byte(8'h5B);
        km_expect_seq(8'h42, 8'h12, "key CSI B down");
        km_byte(8'h1B); km_byte(8'h5B);
        km_expect_seq(8'h43, 8'h13, "key CSI C right");
        km_byte(8'h1B); km_byte(8'h5B);
        km_expect_seq(8'h44, 8'h14, "key CSI D left");
        km_byte(8'h1B); km_byte(8'h5B);
        km_expect_seq(8'h48, 8'h01, "key CSI H home");
        km_byte(8'h1B); km_byte(8'h5B);
        km_expect_seq(8'h46, 8'h05, "key CSI F end");

        // ESC [ 3 ~
        km_byte(8'h1B); km_byte(8'h5B); km_byte(8'h33);
        km_expect_seq(8'h7E, 8'h7F, "key CSI 3~ delete");

        // ESC O A / ESC O H
        km_byte(8'h1B); km_byte(8'h4F);
        km_expect_seq(8'h41, 8'h11, "key SS3 A up");
        km_byte(8'h1B); km_byte(8'h4F);
        km_expect_seq(8'h48, 8'h01, "key SS3 H home");

        // Ctrl 组合键
        km_expect(8'h01, 1'b1, 8'h81, "key ctrl A");
        km_expect(8'h03, 1'b1, 8'h83, "key ctrl C");
        km_expect(8'h05, 1'b1, 8'h85, "key ctrl E");
        km_expect(8'h0C, 1'b1, 8'h8C, "key ctrl L");
        km_expect(8'h15, 1'b1, 8'h95, "key ctrl U");

        // 未知 ESC 序列不产生字符, 且后面还能正常映射
        km_got = 1'b0;
        km_byte(8'h1B); km_byte(8'h41);
        repeat (2) @(posedge clk);
        if (km_got !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH key unknown ESC: unexpected push %02h", km_last);
        end
        km_expect(8'h42, 1'b1, 8'h42, "key printable after ESC");

        // ---------------- 结果 ----------------
        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

    // km_byte 已经送过前导字节, 这里只送最后一个并检查
    task km_expect_seq;
        input [7:0]  last_b;
        input [7:0]  exp_ch;
        input [255:0] name;
        begin
            km_got = 1'b0;
            km_byte(last_b);
            repeat (2) @(posedge clk);
            if (km_got !== 1'b1 || km_last !== exp_ch) begin
                errors = errors + 1;
                $display("MISMATCH %0s: push=%0b got %02h, expected %02h",
                         name, km_got, km_last, exp_ch);
            end
        end
    endtask

    initial begin
        #5_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
