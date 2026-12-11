`timescale 1ns / 1ps

// loader_tb.v : uart_loader 的自检 testbench
//
// 只例化 uart_rx + uart_loader, 用 115200 的比特率从 rx 送入命令.
// 存储器用简单模型代替: imem 在 posedge 写, dmem 在 negedge 写, 和
// sys_imem/sys_bus 相同. 加载器在 negedge 改地址/数据/写使能后保持一个
// 完整周期, 两种存储器都能看到稳定的值. 两个存储器都是 16K 字.
//
// 覆盖: ESC L 进入并拉高 cpu_hold, banner, #I/#D 选择, #C 清零(检查全部
// 字和写次数), @ 设地址, 8 位十六进制写字, 重复地址覆盖, #R 释放 CPU.
//
// iverilog -g2012 -Wall -s loader_tb -o /tmp/loader.out sys_top.v tests/loader_tb.v
// vvp /tmp/loader.out

module loader_tb;

    localparam integer BIT_NS = 8680;   // 217 * 40ns

    reg clk = 1'b0;
    always #20 clk = ~clk;              // 40ns, 25MHz

    integer errors = 0;

    task check32;
        input [31:0] got;
        input [31:0] exp;
        input [255:0] name;
        begin
            if (got !== exp) begin
                errors = errors + 1;
                $display("MISMATCH %0s: got %08h, expected %08h",
                         name, got, exp);
            end
        end
    endtask

    task check_int;
        input integer got;
        input integer exp;
        input [255:0] name;
        begin
            if (got !== exp) begin
                errors = errors + 1;
                $display("MISMATCH %0s: got %0d, expected %0d",
                         name, got, exp);
            end
        end
    endtask

    // --------------------------------------------------------------
    // 串口接收 (与 sys_top 内的 uart_rx 相同)
    // --------------------------------------------------------------
    reg        rst     = 1'b1;
    reg        rx_line = 1'b1;
    wire [7:0] rx_data;
    wire       rx_valid;
    wire       rx_fe;

    uart_rx #(.CLK_PER_BIT(217)) u_rx (
        .clk         (clk),
        .reset       (rst),
        .rx          (rx_line),
        .data        (rx_data),
        .valid       (rx_valid),
        .frame_error (rx_fe)
    );

    // --------------------------------------------------------------
    // 加载器
    // --------------------------------------------------------------
    wire        tx_push;
    wire [7:0]  tx_data;
    wire        tx_flush;
    wire        cpu_hold;
    wire        kbd_flush;
    wire        ld_we_imem;
    wire        ld_we_dmem;
    wire [14:0] ld_addr;
    wire [31:0] ld_data;

    uart_loader u_loader (
        .clk        (clk),
        .reset      (rst),
        .rx_data    (rx_data),
        .rx_valid   (rx_valid),
        .tx_full    (1'b0),
        .tx_push    (tx_push),
        .tx_data    (tx_data),
        .tx_flush   (tx_flush),
        .cpu_hold   (cpu_hold),
        .kbd_flush  (kbd_flush),
        .ld_we_imem (ld_we_imem),
        .ld_we_dmem (ld_we_dmem),
        .ld_addr    (ld_addr),
        .ld_data    (ld_data)
    );

    // --------------------------------------------------------------
    // 存储器模型: 初始全 1, 便于检查 #C 是否清零
    // --------------------------------------------------------------
    reg [31:0] imem [0:16383];
    reg [31:0] dmem [0:16383];

    integer imem_wr = 0;
    integer dmem_wr = 0;
    integer k;

    initial begin
        for (k = 0; k < 16384; k = k + 1)
            imem[k] = 32'hFFFF_FFFF;
        for (k = 0; k < 16384; k = k + 1)
            dmem[k] = 32'hFFFF_FFFF;
    end

    always @(posedge clk) begin
        if (ld_we_imem) begin
            imem[ld_addr[13:0]] <= ld_data;
            imem_wr = imem_wr + 1;
        end
    end

    always @(negedge clk) begin
        if (ld_we_dmem) begin
            dmem[ld_addr[13:0]] <= ld_data;
            dmem_wr = dmem_wr + 1;
        end
    end

    // --------------------------------------------------------------
    // 监视加载器发出的字节 (在 posedge 采样, tx_push 保持一个周期)
    // --------------------------------------------------------------
    reg [7:0]  txlog [0:255];
    integer    txn = 0;

    always @(posedge clk) begin
        if (tx_push) begin
            txlog[txn] = tx_data;
            txn = txn + 1;
            $display("[%0t] loader tx %02h", $time, tx_data);
        end
    end

    // --------------------------------------------------------------
    // 115200 发送一个字节
    // --------------------------------------------------------------
    task uart_send;
        input [7:0] b;
        integer i;
        begin
            rx_line = 1'b0;
            #(BIT_NS);
            for (i = 0; i < 8; i = i + 1) begin
                rx_line = b[i];
                #(BIT_NS);
            end
            rx_line = 1'b1;             // 停止位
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

    // 等 #C 清零开始并结束
    task wait_clear;
        integer guard;
        begin
            guard = 0;
            while ((u_loader.clearing !== 1'b1) && (guard < 200_000)) begin
                @(negedge clk);
                guard = guard + 1;
            end
            if (u_loader.clearing !== 1'b1) begin
                errors = errors + 1;
                $display("MISMATCH clear: did not start");
            end
            guard = 0;
            while ((u_loader.clearing === 1'b1) && (guard < 200_000)) begin
                @(negedge clk);
                guard = guard + 1;
            end
            if (u_loader.clearing === 1'b1) begin
                errors = errors + 1;
                $display("MISMATCH clear: did not finish");
            end
            repeat (6) @(negedge clk);
        end
    endtask

    // --------------------------------------------------------------
    // 测试流程
    // --------------------------------------------------------------
    integer i;

    initial begin
        $dumpfile("loader_tb.vcd");
        $dumpvars(0, loader_tb);

        repeat (10) @(posedge clk);
        rst = 1'b0;
        repeat (5) @(posedge clk);

        // ---------------- 进入加载模式 ----------------
        uart_send(8'h1B);              // ESC
        uart_send(8'h4C);              // L
        repeat (30) @(posedge clk);
        if (cpu_hold !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH entry: cpu_hold=%0b", cpu_hold);
        end
        if (kbd_flush !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH entry: kbd_flush=%0b", kbd_flush);
        end
        // banner: \r\nLOADER\r\n
        check32({24'b0, txlog[0]}, 32'h0D, "banner CR");
        check32({24'b0, txlog[1]}, 32'h0A, "banner LF");
        check32({24'b0, txlog[2]}, 32'h4C, "banner L");
        check32({24'b0, txlog[3]}, 32'h4F, "banner O");
        check32({24'b0, txlog[4]}, 32'h41, "banner A");
        check32({24'b0, txlog[5]}, 32'h44, "banner D");
        check32({24'b0, txlog[6]}, 32'h45, "banner E");
        check32({24'b0, txlog[7]}, 32'h52, "banner R");
        check32({24'b0, txlog[8]}, 32'h0D, "banner CR2");
        check32({24'b0, txlog[9]}, 32'h0A, "banner LF2");

        // ---------------- #I, #C ----------------
        send_str("#I");
        repeat (20) @(posedge clk);
        send_str("#C");
        wait_clear;
        check_int(imem_wr, 16384, "imem clear write count");
        for (i = 0; i < 16384; i = i + 1)
            if (imem[i] !== 32'h0000_0000) begin
                errors = errors + 1;
                $display("MISMATCH imem clear [%0d]=%08h", i, imem[i]);
                i = 16384;
            end

        // ---------------- 写两个字, 检查地址自增 ----------------
        send_str("@00000000");
        send_str("00500093");
        send_str("0000006F");
        repeat (10) @(posedge clk);
        check32(imem[0], 32'h0050_0093, "imem[0] word0");
        check32(imem[1], 32'h0000_006F, "imem[1] word1");
        check_int(imem_wr, 16384 + 2, "imem word writes");

        // ---------------- 重复地址覆盖 ----------------
        send_str("@00000000");
        send_str("DEADBEEF");
        repeat (10) @(posedge clk);
        check32(imem[0], 32'hDEAD_BEEF, "imem[0] overwritten");
        check32(imem[1], 32'h0000_006F, "imem[1] untouched");

        // ---------------- #D, #C ----------------
        send_str("#D");
        repeat (20) @(posedge clk);
        send_str("#C");
        wait_clear;
        check_int(dmem_wr, 16384, "dmem clear write count");
        for (i = 0; i < 16384; i = i + 1)
            if (dmem[i] !== 32'h0000_0000) begin
                errors = errors + 1;
                $display("MISMATCH dmem clear [%0d]=%08h", i, dmem[i]);
                i = 16384;
            end

        // ---------------- 写数据字 ----------------
        send_str("@00000000");
        send_str("CAFEBABE");
        repeat (10) @(posedge clk);
        check32(dmem[0], 32'hCAFE_BABE, "dmem[0] word");

        // ---------------- #R 释放 CPU ----------------
        send_str("#R");
        repeat (20) @(posedge clk);
        if (cpu_hold !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH release: cpu_hold=%0b", cpu_hold);
        end
        if (kbd_flush !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH release: kbd_flush=%0b", kbd_flush);
        end
        // 最后一个应答应以 OK 结尾 (共 36 个字节, OK 在第 32/33 个)
        check32({24'b0, txlog[txn-4]}, 32'h4F, "ack O");
        check32({24'b0, txlog[txn-3]}, 32'h4B, "ack K");

        // ---------------- 结果 ----------------
        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

    initial begin
        #50_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
