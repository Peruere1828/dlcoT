`timescale 1ns / 1ps

// sys_mmio_tb.v : 外设与总线译码的自检 testbench
//
// 不例化 CPU, 由 testbench 直接模拟 MEM 级的总线时序 (上升沿给地址,
// 下降沿写外设). 覆盖:
//   1. 字符显存按字节读改写, VGA 读端口看到同一内容
//   2. 起始行 top_row 与光标寄存器
//   3. 数据存储器 sw/lw/sb/lbu, 以及 0x0010_FFFC 栈顶
//   4. PS/2 键盘收一个字符, ASCII 正确 (含 Enter 与断码)
//   5. Tab 键产生 0x09, 且只入队一次
//   6. 扩展键 E0 + 通码: Up 0x11, Down 0x12, Right 0x13, Left 0x14,
//      Home 0x01, End 0x05, Delete 0x7F; E0 F0 + 通码不产生字符
//   7. 键盘 FIFO: 读数据不出队, 写弹出寄存器才出队
//   8. 毫秒定时器递增
//   9. Ctrl 组合键: Ctrl+A 0x81, Ctrl+C 0x83, Ctrl+L 0x8C, Ctrl+U 0x95,
//      松开 Ctrl 后小写字母恢复正常
//  10. 中断控制器: PEND/MASK/ACK 语义, 读 PEND 无副作用, 键盘电平位
//  11. 鼠标寄存器: 位移符号扩展、累加、饱和、MOUSE_ACK 清零且保留按键
// 定时器分频用参数 DIV=100 缩短仿真时间, 逻辑与上板的 100000 相同.

module sys_mmio_tb;

    localparam integer PS2_HALF = 2000;   // PS/2 时钟半周期 2us

    reg  clk   = 1'b0;
    reg  rst   = 1'b1;
    reg  ps2_clk  = 1'b1;
    reg  ps2_data = 1'b1;
    reg  [15:0] sw = 16'hA55A;

    always #20 clk = ~clk;   // 40ns 周期, 25MHz

    // 模拟 CPU 的总线
    reg  [31:0] addr = 32'b0;
    reg  [31:0] datain = 32'b0;
    reg         we = 1'b0;
    reg  [2:0]  memop = 3'b010;
    wire [31:0] dataout;

    // 字符显存: 总线写口, tb 里用一个简单模型接住, 只验证总线的写选通和读回
    wire        char_we;
    wire [11:0] char_waddr;
    wire [7:0]  char_wdata;
    wire [7:0]  char_rdata;

    reg [7:0] char_mem [0:4095];
    integer mi;
    initial begin
        for (mi = 0; mi < 4096; mi = mi + 1)
            char_mem[mi] = 8'h00;
    end
    always @(negedge clk)
        if (char_we)
            char_mem[char_waddr] <= char_wdata;
    assign char_rdata = char_mem[char_waddr];

    // 图形写选通
    wire        gfx_wr_ctrl, gfx_wr_pal, gfx_wr_pix;
    wire [17:0] gfx_waddr;
    wire [31:0] gfx_wdata;

    // GPU 命令与控制
    wire        gpu_cmd_wr;
    wire [31:0] gpu_cmd_data;
    wire        gpu_fence_wr;
    wire [31:0] gpu_fence_data;
    wire        gpu_stats_wr;
    wire [3:0]  gpu_stats_idx;
    wire        gpu_ctrl_wr;
    wire [31:0] gpu_ctrl_data;

    reg  [31:0] gpu_cmd_seen;
    reg         gpu_cmd_flag;
    initial begin
        gpu_cmd_seen = 32'd0;
        gpu_cmd_flag = 1'b0;
    end
    always @(posedge clk) begin
        if (gpu_cmd_wr) begin
            gpu_cmd_seen <= gpu_cmd_data;
            gpu_cmd_flag <= 1'b1;
        end
    end

    // 音频: 本 tb 不例化 sys_audio, 只检查总线影子寄存器
    wire        aud_wr_ctrl, aud_wr_step0, aud_wr_step1;
    wire [31:0] aud_wdata;
    wire [31:0] aud_ctrl_val, aud_step0_val, aud_step1_val;
    wire [31:0] aud_status = 32'h0;

    // 键盘
    wire        kbd_push;
    wire [7:0]  kbd_ch;
    wire        kbd_shift, kbd_ready, kbd_ovf;

    wire [31:0] ms_cnt;

    // 中断控制器与鼠标
    reg         irq_timer_tick = 1'b0;
    reg         mouse_event = 1'b0;
    reg  [2:0]  mouse_btn = 3'd0;
    reg  signed [8:0] mouse_dx = 9'sd0;
    reg  signed [8:0] mouse_dy = 9'sd0;
    wire        irq_ext;

    // 外设
    wire [4:0]  top_row;
    wire [11:0] cursor;
    wire [15:0] led;
    wire [31:0] dbg;

    // 串口 MMIO
    reg  [7:0]  uart_rx_data = 8'd0;
    reg         uart_rx_valid = 1'b0;
    reg         uart_rx_fe = 1'b0;
    reg         uart_tx_full = 1'b0;
    wire        uart_tx_push;
    wire [7:0]  uart_tx_data;
    wire        uart_tx_flush;
    wire        uart_console_enable;

    integer errors = 0;

    // --------------------------------------------------------------
    // 被测试模块
    // --------------------------------------------------------------

    sys_bus u_bus (
        .clk      (clk),
        .reset    (rst),
        .addr     (addr),
        .datain   (datain),
        .we       (we),
        .memop    (memop),
        .dataout  (dataout),
        .char_we      (char_we),
        .char_waddr   (char_waddr),
        .char_wdata   (char_wdata),
        .char_rdata   (char_rdata),
        .gfx_wr_ctrl  (gfx_wr_ctrl),
        .gfx_wr_pal   (gfx_wr_pal),
        .gfx_wr_pix   (gfx_wr_pix),
        .gfx_waddr    (gfx_waddr),
        .gfx_wdata    (gfx_wdata),
        .gfx_ctrl_val (32'b0),
        .gfx_pal_val  (32'b0),
        .gfx_status_val(32'b0),
        .gpu_cmd_wr   (gpu_cmd_wr),
        .gpu_cmd_data (gpu_cmd_data),
        .gpu_fence_wr (gpu_fence_wr),
        .gpu_fence_data(gpu_fence_data),
        .gpu_stats_wr (gpu_stats_wr),
        .gpu_stats_idx(gpu_stats_idx),
        .gpu_ctrl_wr  (gpu_ctrl_wr),
        .gpu_ctrl_data(gpu_ctrl_data),
        .gpu_status_val(32'b0),
        .gpu_fence_val(32'b0),
        .gpu_stats_val(32'b0),
        .gpu_vsync_val(32'b0),
        .gpu_frame_cycles_val(32'b0),
        .gpu_ctrl_val(32'b0),
        .kbd_ch   (kbd_ch),
        .kbd_push (kbd_push),
        .kbd_flush(1'b0),
        .ms_cnt   (ms_cnt),
        .irq_timer_tick(irq_timer_tick),
        .mouse_event   (mouse_event),
        .mouse_btn     (mouse_btn),
        .mouse_dx      (mouse_dx),
        .mouse_dy      (mouse_dy),
        .irq_ext       (irq_ext),
        .sw       (sw),
        .top_row  (top_row),
        .cursor   (cursor),
        .led      (led),
        .dbg      (dbg),
        .uart_rx_data  (uart_rx_data),
        .uart_rx_valid (uart_rx_valid),
        .uart_rx_frame_error (uart_rx_fe),
        .uart_tx_full  (uart_tx_full),
        .uart_tx_push  (uart_tx_push),
        .uart_tx_data  (uart_tx_data),
        .uart_tx_flush (uart_tx_flush),
        .uart_console_enable (uart_console_enable),
        .aud_wr_ctrl  (aud_wr_ctrl),
        .aud_wr_step0 (aud_wr_step0),
        .aud_wr_step1 (aud_wr_step1),
        .aud_wdata    (aud_wdata),
        .aud_ctrl_val (aud_ctrl_val),
        .aud_step0_val(aud_step0_val),
        .aud_step1_val(aud_step1_val),
        .aud_status   (aud_status),
        .ld_we_dmem (1'b0),
        .ld_addr    (15'd0),
        .ld_data    (32'd0)
    );

    ps2_ascii u_ps2 (
        .clk      (clk),
        .reset    (rst),
        .ps2_clk  (ps2_clk),
        .ps2_data (ps2_data),
        .push     (kbd_push),
        .ch       (kbd_ch),
        .shift    (kbd_shift),
        .ready    (kbd_ready),
        .overflow (kbd_ovf)
    );

    tick_ms #(.DIV(100)) u_tick (
        .clk   (clk),
        .reset (rst),
        .ms    (ms_cnt)
    );

    // --------------------------------------------------------------
    // 总线时序
    // --------------------------------------------------------------

    task bus_write;
        input [31:0] a;
        input [31:0] d;
        input [2:0]  op;
        begin
            // 与 CPU 时序一致: 下降沿给出地址, 中间经过一个上升沿读旧字,
            // 下一个下降沿写入
            @(negedge clk); #1;
            addr = a; datain = d; memop = op; we = 1'b1;
            @(negedge clk);            // 外设在这一刻写入
            #1 we = 1'b0;
            @(posedge clk); #1;
        end
    endtask

    task bus_read;
        input  [31:0] a;
        input  [2:0]  op;
        output [31:0] d;
        begin
            @(posedge clk); #1;
            addr = a; memop = op; we = 1'b0;
            @(posedge clk); #1;        // 同步读在上升沿取数
            d = dataout;
        end
    endtask

    task check;
        input [31:0] got;
        input [31:0] exp;
        input [255:0] name;
        begin
            if (got !== exp) begin
                errors = errors + 1;
                $display("MISMATCH %0s: got %08h, expected %08h", name, got, exp);
            end
        end
    endtask

    // 中断与鼠标激励: 都在时钟下降沿之后给出单周期脉冲, 与总线时序一致
    task pulse_timer;
        begin
            @(negedge clk); #1 irq_timer_tick = 1'b1;
            @(negedge clk); #1 irq_timer_tick = 1'b0;
        end
    endtask

    task mouse_pkt;
        input [2:0]  b;
        input signed [8:0] dxv;
        input signed [8:0] dyv;
        begin
            @(negedge clk); #1;
            mouse_btn = b; mouse_dx = dxv; mouse_dy = dyv; mouse_event = 1'b1;
            @(negedge clk); #1;
            mouse_event = 1'b0;
        end
    endtask

    // --------------------------------------------------------------
    // PS/2 发送一个字节
    // --------------------------------------------------------------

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
            ps2_data = 1'b0;                       // 起始位
            ps2_pulse;
            for (i = 0; i < 8; i = i + 1) begin    // 8 位数据, LSB 在前
                ps2_data = code[i];
                ps2_pulse;
            end
            ps2_data = ~(^code);                   // 奇校验
            ps2_pulse;
            ps2_data = 1'b1;                       // 停止位
            ps2_pulse;
        end
    endtask

    // --------------------------------------------------------------
    // 测试
    // --------------------------------------------------------------

    reg [31:0] rd;
    reg [31:0] ms1, ms2;

    initial begin
        $dumpfile("sys_mmio_tb.vcd");
        $dumpvars(0, sys_mmio_tb);

        repeat (10) @(posedge clk);
        rst = 1'b0;
        repeat (3) @(posedge clk);

        // ---------------- 1. 字符显存 ----------------
        bus_write(32'h0020_0005, 32'h0000_0041, 3'b000);   // sb 'A'
        bus_write(32'h0020_0006, 32'h0000_0042, 3'b000);   // sb 'B'
        bus_read (32'h0020_0005, 3'b100, rd);
        check(rd, 32'h0000_0041, "vga mem read A");
        bus_read (32'h0020_0006, 3'b100, rd);
        check(rd, 32'h0000_0042, "vga mem read B");

        check({24'b0, char_mem[12'd5]}, 32'h0000_0041, "char mem col 5");
        check({24'b0, char_mem[12'd6]}, 32'h0000_0042, "char mem col 6");

        // 相邻字节不能被覆盖
        bus_read (32'h0020_0000, 3'b100, rd);
        check(rd, 32'h0000_0000, "vga mem col 0 blank");

        // GPU 命令窗口: 写命令字和统计项编号
        bus_write(32'h00E0_0000, 32'h0200_0000, 3'b010);
        check(gpu_cmd_seen, 32'h0200_0000, "gpu cmd word");
        bus_write(32'h00E0_000C, 32'h0000_0003, 3'b010);
        check({28'b0, gpu_stats_idx}, 32'h0000_0003, "gpu stats index");
        bus_write(32'h00E0_001C, 32'h0000_0001, 3'b010);
        check(gpu_ctrl_wr, 1'b0, "gpu ctrl write pulse ends");
        bus_read (32'h00E0_0004, 3'b010, rd);
        check(rd, 32'b0, "gpu status read");

        // ---------------- 2. 起始行与光标 ----------------
        bus_write(32'h0021_0000, 32'd3, 3'b010);
        bus_read (32'h0021_0000, 3'b010, rd);
        check(rd, 32'd3, "top row");
        check({27'b0, top_row}, 32'd3, "top row port");

        bus_write(32'h0021_0004, 32'h0000_0A5C, 3'b010);
        bus_read (32'h0021_0004, 3'b010, rd);
        check(rd, 32'h0000_0A5C, "cursor");
        check({20'b0, cursor}, 32'h0000_0A5C, "cursor port");

        // ---------------- 3. 数据存储器 ----------------
        bus_write(32'h0010_0000, 32'h1234_5678, 3'b010);   // sw
        bus_read (32'h0010_0000, 3'b010, rd);
        check(rd, 32'h1234_5678, "dmem word");

        bus_write(32'h0010_0001, 32'h0000_00AA, 3'b000);   // sb, 只改第 1 字节
        bus_read (32'h0010_0000, 3'b010, rd);
        check(rd, 32'h1234_AA78, "dmem byte merge");
        bus_read (32'h0010_0001, 3'b100, rd);
        check(rd, 32'h0000_00AA, "dmem lbu");

        // 栈顶 0x0010_FFFC
        bus_write(32'h0010_FFFC, 32'hDEAD_BEEF, 3'b010);
        bus_read (32'h0010_FFFC, 3'b010, rd);
        check(rd, 32'hDEAD_BEEF, "dmem stack top");

        // 半字写
        bus_write(32'h0010_0000, 32'h0000_BEEF, 3'b001);   // sh, 只改低半字
        bus_read (32'h0010_0000, 3'b010, rd);
        check(rd, 32'h1234_BEEF, "dmem half merge");

        // ---------------- 4. LED 与开关 ----------------
        bus_write(32'h0060_0000, 32'h0000_1234, 3'b010);
        check({16'b0, led}, 32'h0000_1234, "led reg");
        bus_read (32'h0050_0000, 3'b010, rd);
        check(rd, 32'h0000_A55A, "sw reg");

        // ---------------- 5. 键盘: 收到 'a' ----------------
        ps2_send(8'h1C);                     // 'a' 的通码
        repeat (6) @(posedge clk);
        bus_read (32'h0030_0004, 3'b010, rd);
        check(rd, 32'h0000_0001, "kbd valid");
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0061, "kbd ascii a");

        // 再发 'b', 读数据寄存器不出队
        ps2_send(8'h32);
        repeat (6) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0061, "kbd read no pop");
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0061, "kbd read still no pop");

        // 写弹出寄存器后队首变成 'b'
        bus_write(32'h0030_0008, 32'd0, 3'b010);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0062, "kbd ascii b after pop");

        // 再弹一次, FIFO 空
        bus_write(32'h0030_0008, 32'd0, 3'b010);
        bus_read (32'h0030_0004, 3'b010, rd);
        check(rd, 32'h0000_0000, "kbd empty");

        // 回车键送 0x0A
        ps2_send(8'h5A);
        repeat (6) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_000A, "kbd enter ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        // 断码不能被当成字符: F0 1C
        ps2_send(8'hF0);
        ps2_send(8'h1C);
        repeat (6) @(posedge clk);
        bus_read (32'h0030_0004, 3'b010, rd);
        check(rd, 32'h0000_0000, "kbd release ignored");

        // ---------------- 5.1 键盘: Tab 与扩展键 ----------------
        // Tab 通码 0D 送 0x09
        ps2_send(8'h0D);
        repeat (6) @(posedge clk);
        bus_read (32'h0030_0004, 3'b010, rd);
        check(rd, 32'h0000_0001, "kbd tab valid");
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0009, "kbd tab ascii");

        // 读数据不出队, 弹出后 FIFO 空: Tab 只入队一次
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0009, "kbd tab read no pop");
        bus_write(32'h0030_0008, 32'd0, 3'b010);
        bus_read (32'h0030_0004, 3'b010, rd);
        check(rd, 32'h0000_0000, "kbd tab only once");

        // 扩展键: E0 前缀 + 通码, 解析需要两次 ready 握手
        ps2_send(8'hE0);                     // Up
        ps2_send(8'h75);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0011, "kbd up ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        ps2_send(8'hE0);                     // Down
        ps2_send(8'h72);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0012, "kbd down ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        ps2_send(8'hE0);                     // Left
        ps2_send(8'h6B);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0014, "kbd left ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        ps2_send(8'hE0);                     // Right
        ps2_send(8'h74);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0013, "kbd right ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        ps2_send(8'hE0);                     // Home
        ps2_send(8'h6C);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0001, "kbd home ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        ps2_send(8'hE0);                     // End
        ps2_send(8'h69);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0005, "kbd end ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        ps2_send(8'hE0);                     // Delete
        ps2_send(8'h71);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_007F, "kbd delete ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        // 扩展键断码 E0 F0 6B (Left 释放) 不产生字符
        ps2_send(8'hE0);
        ps2_send(8'hF0);
        ps2_send(8'h6B);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0004, 3'b010, rd);
        check(rd, 32'h0000_0000, "kbd left release ignored");

        // 扩展键断码 E0 F0 75 (Up 释放) 不产生字符
        ps2_send(8'hE0);
        ps2_send(8'hF0);
        ps2_send(8'h75);
        repeat (12) @(posedge clk);
        bus_read (32'h0030_0004, 3'b010, rd);
        check(rd, 32'h0000_0000, "kbd up release ignored");

        // ---------------- 5.2 键盘: Ctrl 组合键 ----------------
        // Ctrl 按住时字母送 0x80 | 字母序号: a=1 ... z=26
        // 断码顺序固定为 通码, 断码前缀 F0, 通码, 再松开 Ctrl 的 F0 14

        // Ctrl + A: 14 1C F0 1C F0 14 -> 0x81
        ps2_send(8'h14);
        ps2_send(8'h1C);
        ps2_send(8'hF0);
        ps2_send(8'h1C);
        ps2_send(8'hF0);
        ps2_send(8'h14);
        repeat (24) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0081, "kbd ctrl a ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        // Ctrl + C: 14 21 F0 21 F0 14 -> 0x83
        ps2_send(8'h14);
        ps2_send(8'h21);
        ps2_send(8'hF0);
        ps2_send(8'h21);
        ps2_send(8'hF0);
        ps2_send(8'h14);
        repeat (24) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0083, "kbd ctrl c ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        // Ctrl + L: 14 4B F0 4B F0 14 -> 0x8C
        ps2_send(8'h14);
        ps2_send(8'h4B);
        ps2_send(8'hF0);
        ps2_send(8'h4B);
        ps2_send(8'hF0);
        ps2_send(8'h14);
        repeat (24) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_008C, "kbd ctrl l ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        // Ctrl + U: 14 3C F0 3C F0 14 -> 0x95
        // 注意: u 的扫描码是 3C, 16 是数字 1
        ps2_send(8'h14);
        ps2_send(8'h3C);
        ps2_send(8'hF0);
        ps2_send(8'h3C);
        ps2_send(8'hF0);
        ps2_send(8'h14);
        repeat (24) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_0095, "kbd ctrl u ascii");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        // Ctrl 已经放开, 小写 l 正常送 0x6C: 4B F0 4B -> 0x6C
        ps2_send(8'h4B);
        ps2_send(8'hF0);
        ps2_send(8'h4B);
        repeat (8) @(posedge clk);
        bus_read (32'h0030_0000, 3'b010, rd);
        check(rd, 32'h0000_006C, "kbd plain l after ctrl");
        bus_write(32'h0030_0008, 32'd0, 3'b010);

        // 断码与组合键都不额外入队, FIFO 应为空
        bus_read (32'h0030_0004, 3'b010, rd);
        check(rd, 32'h0000_0000, "kbd ctrl combo no extra");

        // ---------------- 5.3 串口 MMIO ----------------
        // 写 UART_DATA: 低 8 位进发送 FIFO, 单周期 push 脉冲
        bus_write(32'h0070_0000, 32'h0000_005A, 3'b000);
        check({24'b0, uart_tx_data}, 32'h0000_005A, "uart tx data");
        if (uart_tx_push !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH uart tx push: got %0b, expected 1", uart_tx_push);
        end
        @(negedge clk); #1;
        if (uart_tx_push !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH uart tx push: not a one-cycle pulse");
        end

        // 收一个字节: 记录原始字节, 置 RX_SEEN 粘滞位
        @(negedge clk); #1;
        uart_rx_data  = 8'h41;
        uart_rx_valid = 1'b1;
        @(negedge clk); #1;
        uart_rx_valid = 1'b0;
        bus_read (32'h0070_0000, 3'b010, rd);
        check(rd, 32'h0000_0041, "uart rx byte");
        bus_read (32'h0070_0004, 3'b010, rd);
        check(rd, 32'h0000_0010, "uart status rx seen");

        // 帧错误粘滞
        @(negedge clk); #1;
        uart_rx_fe = 1'b1;
        @(negedge clk); #1;
        uart_rx_fe = 1'b0;
        bus_read (32'h0070_0004, 3'b010, rd);
        check(rd, 32'h0000_0018, "uart status frame err");

        // CTRL 复位值为 1, 写 0 关闭控制台
        bus_read (32'h0070_0008, 3'b010, rd);
        check(rd, 32'h0000_0001, "uart ctrl reset");
        bus_write(32'h0070_0008, 32'h0000_0000, 3'b010);
        bus_read (32'h0070_0008, 3'b010, rd);
        check(rd, 32'h0000_0000, "uart ctrl off");
        check({31'b0, uart_console_enable}, 32'd0, "uart enable port");

        // bit1 清发送 FIFO, 单周期脉冲
        bus_write(32'h0070_0008, 32'h0000_0002, 3'b010);
        if (uart_tx_flush !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH uart tx flush: got %0b, expected 1", uart_tx_flush);
        end
        @(negedge clk); #1;
        if (uart_tx_flush !== 1'b0) begin
            errors = errors + 1;
            $display("MISMATCH uart tx flush: not a one-cycle pulse");
        end

        // bit2 清粘滞标志, 同时恢复使能
        bus_write(32'h0070_0008, 32'h0000_0005, 3'b010);
        bus_read (32'h0070_0004, 3'b010, rd);
        check(rd, 32'h0000_0000, "uart status cleared");
        bus_read (32'h0070_0008, 3'b010, rd);
        check(rd, 32'h0000_0001, "uart ctrl on again");

        // ---------------- 6. 定时器 ----------------
        bus_read (32'h0040_0000, 3'b010, ms1);
        repeat (400) @(posedge clk);          // 400 * 40ns = 16us, DIV=100
        bus_read (32'h0040_0000, 3'b010, ms2);
        if (ms2 <= ms1) begin
            errors = errors + 1;
            $display("MISMATCH timer: %0d -> %0d", ms1, ms2);
        end

        // ---------------- 7. 中断控制器 ----------------
        // 先清掉前面串口测试留下的粘滞位, 屏蔽全关
        bus_write(32'h00D0_0008, 32'h0000_000F, 3'b010);
        bus_write(32'h00D0_0004, 32'h0000_0000, 3'b010);
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0000, "pic pend idle");
        check({31'b0, irq_ext}, 32'd0, "irq_ext idle");

        // 定时器脉冲置粘滞位; 读 PEND 没有副作用; 屏蔽为 0 时不产生中断
        pulse_timer;
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0001, "pic pend timer");
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0001, "pic pend read no side effect");
        check({31'b0, irq_ext}, 32'd0, "irq_ext masked off");

        bus_write(32'h00D0_0004, 32'h0000_0001, 3'b010);
        check({31'b0, irq_ext}, 32'd1, "irq_ext timer on");
        bus_write(32'h00D0_0008, 32'h0000_0001, 3'b010);
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0000, "pic ack timer");
        check({31'b0, irq_ext}, 32'd0, "irq_ext after ack");

        // 键盘挂起位是 FIFO 非空的电平, 出队后自动消失
        bus_write(32'h00D0_0004, 32'h0000_0002, 3'b010);
        ps2_send(8'h1C);                     // 'a'
        repeat (6) @(posedge clk);
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0002, "pic pend kbd");
        check({31'b0, irq_ext}, 32'd1, "irq_ext kbd");
        bus_write(32'h0030_0008, 32'd0, 3'b010);
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0000, "pic pend kbd cleared by pop");
        check({31'b0, irq_ext}, 32'd0, "irq_ext kbd cleared");

        // ---------------- 8. 鼠标寄存器 ----------------
        mouse_pkt(3'b001, 9'sd5, -9'sd3);
        bus_read (32'h0030_0010, 3'b010, rd);
        check(rd, 32'h0000_0005, "mouse dx");
        bus_read (32'h0030_0014, 3'b010, rd);
        check(rd, 32'hFFFF_FFFD, "mouse dy sign extend");
        bus_read (32'h0030_0018, 3'b010, rd);
        check(rd, 32'h0000_0001, "mouse btn");
        bus_read (32'h0030_001C, 3'b010, rd);
        check(rd, 32'h0000_0001, "mouse pending");
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0004, "pic pend mouse");

        // 第二个事件在旧位移上累加
        mouse_pkt(3'b010, 9'sd2, 9'sd4);
        bus_read (32'h0030_0010, 3'b010, rd);
        check(rd, 32'h0000_0007, "mouse dx accumulate");
        bus_read (32'h0030_0014, 3'b010, rd);
        check(rd, 32'h0000_0001, "mouse dy accumulate");
        bus_read (32'h0030_0018, 3'b010, rd);
        check(rd, 32'h0000_0002, "mouse btn updated");

        // 大量同向位移, 累加值饱和到 16 位有符号范围
        for (mi = 0; mi < 130; mi = mi + 1)
            mouse_pkt(3'b101, 9'sd255, -9'sd255);
        bus_read (32'h0030_0010, 3'b010, rd);
        check(rd, 32'h0000_7FFF, "mouse dx saturate");
        bus_read (32'h0030_0014, 3'b010, rd);
        check(rd, 32'hFFFF_8000, "mouse dy saturate");
        bus_read (32'h0030_0018, 3'b010, rd);
        check(rd, 32'h0000_0005, "mouse btn before ack");

        // 写 MOUSE_ACK 清待处理位并清零位移, 按键保持
        bus_write(32'h0030_0020, 32'h0000_0000, 3'b010);
        bus_read (32'h0030_0010, 3'b010, rd);
        check(rd, 32'h0000_0000, "mouse dx after ack");
        bus_read (32'h0030_0014, 3'b010, rd);
        check(rd, 32'h0000_0000, "mouse dy after ack");
        bus_read (32'h0030_0018, 3'b010, rd);
        check(rd, 32'h0000_0005, "mouse btn kept after ack");
        bus_read (32'h0030_001C, 3'b010, rd);
        check(rd, 32'h0000_0000, "mouse pending cleared");
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0000, "pic pend mouse cleared");

        // 串口字节置粘滞位, ACK 的 bit3 清零
        @(negedge clk); #1;
        uart_rx_data  = 8'h55;
        uart_rx_valid = 1'b1;
        @(negedge clk); #1;
        uart_rx_valid = 1'b0;
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0008, "pic pend uart");
        bus_write(32'h00D0_0008, 32'h0000_0008, 3'b010);
        bus_read (32'h00D0_0000, 3'b010, rd);
        check(rd, 32'h0000_0000, "pic ack uart");

        // ---------------- 结果 ----------------
        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);

        $finish;
    end

    // 超时保护
    initial begin
        #5_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
