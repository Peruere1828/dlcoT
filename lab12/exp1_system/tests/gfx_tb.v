`timescale 1ns / 1ps

// gfx_tb.v : 图形层与字符叠加的自检 testbench
//
// 只例化 sys_video, 不跑 CPU. 依次检查:
//   1. 调色板写入与读回
//   2. 帧缓冲字节写, 相邻字节不被覆盖
//   3. 清屏引擎: busy 拉高后 19200 个周期回落, 帧缓冲全零
//   4. 图形模式寄存器的置位与复位
//   5. VGA 输出: 2 倍放大、调色板颜色、字符层白色叠加
//
// 第 5 项要等 VGA 扫到第 0、1 行, 仿真时间约 1.2ms, 比普通 testbench 长,
// 这是 640x480 时序决定的, 没有更短的办法.
module gfx_tb;

    reg clk = 1'b0;
    reg pclk = 1'b0;
    always #20 clk  = ~clk;      // 40ns 周期, 25MHz
    always #20 pclk = ~pclk;

    reg         rst = 1'b1;
    reg         pclk_rst = 1'b1;

    // 字符显存写口
    reg         char_we = 1'b0;
    reg  [11:0] char_waddr = 12'd0;
    reg  [7:0]  char_wdata = 8'd0;
    wire [7:0]  char_rdata;

    // 图形写口
    reg         gfx_wr_ctrl = 1'b0;
    reg         gfx_wr_pal = 1'b0;
    reg         gfx_wr_pix = 1'b0;
    reg  [17:0] gfx_waddr = 18'd0;
    reg  [31:0] gfx_wdata = 32'd0;
    reg  [2:0]  gfx_wop = 3'b000;
    wire [31:0] gfx_ctrl_val, gfx_pal_val, gfx_status_val;
    wire        gfx_mode;

    wire        vga_hs, vga_vs;
    wire [3:0]  vga_r, vga_g, vga_b;

    integer errors = 0;
    integer bytes_sent = 0;

    // sys_video 不再在 RTL 里初始化字符显存, 仿真时由 tb 清零
    integer char_init_i;
    initial begin
        for (char_init_i = 0; char_init_i < 4096; char_init_i = char_init_i + 1)
            u_video.charmem[char_init_i] = 8'h00;
    end

    sys_video #(.FONT_FILE("vga_font.txt")) u_video (
        .clk            (clk),
        .reset          (rst),
        .pclk           (pclk),
        .pclk_reset     (pclk_rst),
        .char_we        (char_we),
        .char_waddr     (char_waddr),
        .char_wdata     (char_wdata),
        .char_rdata     (char_rdata),
        .top_row        (5'd0),
        .cursor         ({5'd31, 7'd0}),      // 光标移到屏幕外, 不干扰像素检查
        .gfx_wr_ctrl    (gfx_wr_ctrl),
        .gfx_wr_pal     (gfx_wr_pal),
        .gfx_wr_pix     (gfx_wr_pix),
        .gfx_waddr      (gfx_waddr),
        .gfx_wdata      (gfx_wdata),
        .gfx_wop        (gfx_wop),
        .gfx_ctrl_val   (gfx_ctrl_val),
        .gfx_pal_val    (gfx_pal_val),
        .gfx_status_val (gfx_status_val),
        .gfx_mode       (gfx_mode),
        .gpu_rgb        (12'b0),
        .gpu_mode       (1'b0),
        .vga_hs         (vga_hs),
        .vga_vs         (vga_vs),
        .vga_r          (vga_r),
        .vga_g          (vga_g),
        .vga_b          (vga_b)
    );

    // ------------------------------------------------------------------
    // 激励任务
    // ------------------------------------------------------------------

    task gfx_ctrl_write;
        input [31:0] v;
        begin
            @(negedge clk);
            gfx_wr_ctrl = 1'b1;
            gfx_wdata   = v;
            @(negedge clk);
            gfx_wr_ctrl = 1'b0;
        end
    endtask

    task gfx_pal_write;
        input [31:0] v;
        begin
            @(negedge clk);
            gfx_wr_pal = 1'b1;
            gfx_wdata  = v;
            @(negedge clk);
            gfx_wr_pal = 1'b0;
        end
    endtask

    task fb_write_op;
        input integer a;
        input [2:0]   op;
        input [31:0]  v;
        begin
            @(negedge clk);
            gfx_wr_pix = 1'b1;
            gfx_waddr  = a[17:0];
            gfx_wdata  = v;
            gfx_wop    = op;
            @(negedge clk);
            gfx_wr_pix = 1'b0;
            gfx_wop    = 3'b000;
        end
    endtask

    task fb_write;
        input integer a;
        input [7:0]   v;
        begin
            fb_write_op(a, 3'b000, {24'b0, v});
        end
    endtask

    task char_write;
        input [11:0] a;
        input [7:0]  v;
        begin
            @(negedge clk);
            char_we    = 1'b1;
            char_waddr = a;
            char_wdata = v;
            @(negedge clk);
            char_we    = 1'b0;
        end
    endtask

    // 从帧缓冲里取一个字节, 帧缓冲是 4 个 8 位存储体, 每个再分高低两半
    function [7:0] fb_byte;
        input integer a;
        integer idx;
        integer loc;
        reg hi;
        begin
            idx = a / 4;
            hi = (idx >= 16384);
            loc = hi ? (idx - 16384) : idx;
            case (a % 4)
                0:       fb_byte = hi ? u_video.u_gfx.gfb0b[loc] : u_video.u_gfx.gfb0a[loc];
                1:       fb_byte = hi ? u_video.u_gfx.gfb1b[loc] : u_video.u_gfx.gfb1a[loc];
                2:       fb_byte = hi ? u_video.u_gfx.gfb2b[loc] : u_video.u_gfx.gfb2a[loc];
                default: fb_byte = hi ? u_video.u_gfx.gfb3b[loc] : u_video.u_gfx.gfb3a[loc];
            endcase
        end
    endfunction

    task check_byte;
        input integer a;
        input [7:0]   want;
        input [8*32-1:0] name;
        begin
            if (fb_byte(a) !== want) begin
                errors = errors + 1;
                $display("MISMATCH %0s: fb[%0d] = %02h, want %02h",
                         name, a, fb_byte(a), want);
            end
        end
    endtask

    // ------------------------------------------------------------------
    // 像素检查: 等 VGA 扫到第 0、1 行, 逐像素比对颜色
    //
    // 字符 'A' 写在字符显存的 (0,0), 占据屏幕 x 0~8, y 0~15.
    // 帧缓冲 (10,0) = 调色板 1 (红), (319,0) = 调色板 2 (绿),
    // 放大 2 倍后分别落在屏幕 x 20~21 和 x 318~319 的第 0、1 行.
    // ------------------------------------------------------------------

    reg        prev_valid = 1'b0;
    integer    line_no = 0;
    integer    pix_x = 0;
    integer    px_checked = 0;

    task check_pixel;
        input integer line;
        input integer x;
        input [11:0]  rgb;
        reg   [11:0]  want;
        reg           is_text;
        begin
            is_text = (x < 9) && (line < 16) &&
                      u_video.font_rom[16'h410 + line][x];

            if (is_text)
                want = 12'hFFF;
            else if ((line < 2) && (x >= 20) && (x <= 21))
                want = 12'hF00;
            else if ((line < 2) && (x >= 638) && (x <= 639))
                want = 12'h0F0;
            else
                want = 12'h000;

            px_checked = px_checked + 1;
            if (rgb !== want) begin
                errors = errors + 1;
                if (errors < 20)
                    $display("MISMATCH pixel (%0d,%0d): rgb=%03h, want %03h",
                             x, line, rgb, want);
            end
        end
    endtask

    always @(posedge pclk) begin
        if (!pclk_rst) begin
            // 活动行结束, 行号加一; 行内像素序号在消隐时归零
            if (!u_video.pix_valid && prev_valid)
                line_no <= line_no + 1;

            if (u_video.pix_valid) begin
                if (line_no < 2)
                    check_pixel(line_no, pix_x, u_video.pix_rgb);
                pix_x <= pix_x + 1;
            end else begin
                pix_x <= 0;
            end
            prev_valid <= u_video.pix_valid;
        end
    end

    // ------------------------------------------------------------------
    // 主流程
    // ------------------------------------------------------------------

    integer i;
    integer guard;

    initial begin
        repeat (10) @(posedge clk);
        rst      = 1'b0;
        pclk_rst = 1'b0;
        repeat (4) @(posedge clk);

        // ---------------- 1. 调色板 ----------------
        gfx_ctrl_write(32'h0000_0100);      // 调色板地址 1, 字符模式
        gfx_pal_write (32'h0000_0F00);      // 红
        if (gfx_pal_val[11:0] !== 12'hF00) begin
            errors = errors + 1;
            $display("MISMATCH pal readback 1: %03h", gfx_pal_val[11:0]);
        end

        gfx_ctrl_write(32'h0000_0200);      // 调色板地址 2
        gfx_pal_write (32'h0000_00F0);      // 绿
        gfx_ctrl_write(32'h0000_0300);
        gfx_pal_write (32'h0000_000F);      // 蓝
        gfx_ctrl_write(32'h0000_0400);
        gfx_pal_write (32'h0000_0FFF);      // 白

        // ---------------- 2. 字节写 ----------------
        fb_write(0,          8'h11);
        fb_write(1,          8'h22);
        fb_write(2,          8'h33);
        fb_write(3,          8'h44);
        fb_write(76799,      8'h55);

        check_byte(0,     8'h11, "fb[0]");
        check_byte(1,     8'h22, "fb[1]");
        check_byte(2,     8'h33, "fb[2]");
        check_byte(3,     8'h44, "fb[3]");
        check_byte(76799, 8'h55, "fb[76799]");

        // 32 位和 16 位写: 游戏的全屏填充用 sw, 必须一次写四个像素
        fb_write_op(8, 3'b010, 32'h4433_2211);
        check_byte(8,  8'h11, "word fb[8]");
        check_byte(9,  8'h22, "word fb[9]");
        check_byte(10, 8'h33, "word fb[10]");
        check_byte(11, 8'h44, "word fb[11]");
        fb_write(14, 8'h00);
        fb_write(15, 8'h00);
        fb_write_op(12, 3'b001, 32'h0000_6655);
        check_byte(12, 8'h55, "half fb[12]");
        check_byte(13, 8'h66, "half fb[13]");
        check_byte(14, 8'h00, "half fb[14]");
        fb_write_op(14, 3'b001, 32'h0000_8877);
        check_byte(14, 8'h77, "half fb[14]");
        check_byte(15, 8'h88, "half fb[15]");

        // ---------------- 3. 清屏引擎 ----------------
        gfx_ctrl_write(32'h0000_0002);
        if (gfx_ctrl_val[1] !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH clear busy not set");
        end
        guard = 0;
        while ((gfx_ctrl_val[1] !== 1'b0) && (guard < 40000)) begin
            @(posedge clk);
            guard = guard + 1;
        end
        if (guard >= 40000) begin
            errors = errors + 1;
            $display("MISMATCH clear never finished");
        end else if ((guard < 19000) || (guard > 19400)) begin
            errors = errors + 1;
            $display("MISMATCH clear took %0d cycles, want about 19200", guard);
        end

        check_byte(0,     8'h00, "cleared fb[0]");
        check_byte(3,     8'h00, "cleared fb[3]");
        check_byte(76799, 8'h00, "cleared fb[76799]");

        // ---------------- 4. 图形模式 ----------------
        gfx_ctrl_write(32'h0000_0001);
        if (gfx_ctrl_val[0] !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH mode bit not set");
        end

        // 画两个测试像素, 并写一个字符 'A' 到字符显存 (0,0)
        fb_write(0 * 320 + 10, 8'h01);
        fb_write(0 * 320 + 319, 8'h02);
        char_write(12'd0, 8'h41);

        // ---------------- 5. 等 VGA 扫过前两行 ----------------
        guard = 0;
        while ((line_no < 2) && (guard < 300000)) begin
            @(posedge pclk);
            guard = guard + 1;
        end
        if (guard >= 300000) begin
            errors = errors + 1;
            $display("MISMATCH VGA 扫描超时, line_no=%0d", line_no);
        end

        $display("checked %0d pixels in lines 0 and 1", px_checked);

        // 回到字符模式, 不影响后续使用
        gfx_ctrl_write(32'h0000_0000);

        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

endmodule
