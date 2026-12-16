`timescale 1ns / 1ps

// ----------------------------------------------------------------------
// 视频: 640x480@60Hz VGA、字符显存与字模、320x240 图形层
//
// 字符层是 32 行 x 128 列的字节显存, 屏幕显示 30 行 x 70 列, 多出的 2 行
// 做环形缓冲, 由 top_row 决定起始行. 字符 16 行 x 9 列, 字模每行 12 bit,
// bit0 是最左像素.
//
// 图形层是 320x240、8 位索引色, 每像素放大成 2x2, 调色板 256 项 RGB444.
// 字符层叠在图形层上面: 字模点亮的像素一律是白色, 其余像素显示图形颜色.
//
// 字符显存的读写都在 pclk 域, 读出保持组合, 字模输出后再寄存三级;
// 图形帧缓冲是 Block RAM. 字符、图形和 GPU 扫描三条通路相对像素坐标
// 统一延迟三拍, 文字和画面才能对齐.
// ----------------------------------------------------------------------
module sys_video #(
    parameter [8*255:0] FONT_FILE = "vga_font.txt"
) (
    input  wire        clk,            // CPU 25MHz
    input  wire        reset,
    input  wire        pclk,           // 像素时钟 25MHz
    input  wire        pclk_reset,
    // 字符显存写口, 由总线在下降沿驱动
    input  wire        char_we,
    input  wire [11:0] char_waddr,
    input  wire [7:0]  char_wdata,
    output wire [7:0]  char_rdata,
    // 显示寄存器
    input  wire [4:0]  top_row,
    input  wire [11:0] cursor,
    // 图形写口与读回值
    input  wire        gfx_wr_ctrl,
    input  wire        gfx_wr_pal,
    input  wire        gfx_wr_pix,
    input  wire [17:0] gfx_waddr,
    input  wire [31:0] gfx_wdata,
    input  wire [2:0]  gfx_wop,
    output wire [31:0] gfx_ctrl_val,
    output wire [31:0] gfx_pal_val,
    output wire [31:0] gfx_status_val,
    output wire        gfx_mode,
    // GPU 像素输入与扫描坐标输出
    input  wire [11:0] gpu_rgb,
    input  wire        gpu_mode,
    output wire [9:0]  vga_h_addr,
    output wire [9:0]  vga_v_addr,
    output wire        vga_vblank,
    output wire        vga_vsync,
    // VGA 输出
    output wire        vga_hs,
    output wire        vga_vs,
    output wire [3:0]  vga_r,
    output wire [3:0]  vga_g,
    output wire [3:0]  vga_b
);

    // ------------------------------------------------------------------
    // VGA 时序
    // ------------------------------------------------------------------

    wire [9:0] vga_h, vga_v;
    wire [6:0] char_col;
    wire [3:0] pix_col;
    wire       hsync, vsync, valid, vblank;

    vga_ctrl u_vga (
        .pclk     (pclk),
        .reset    (pclk_reset),
        .h_addr   (vga_h),
        .v_addr   (vga_v),
        .char_col (char_col),
        .pix_col  (pix_col),
        .hsync    (hsync),
        .vsync    (vsync),
        .valid    (valid),
        .vblank   (vblank)
    );

    // ------------------------------------------------------------------
    // 字符显存与字模
    // ------------------------------------------------------------------

    // 字符显存写口在 pclk 域采样总线电平. char_we/char_waddr/char_wdata
    // 在 cpu_clk 周期内保持整拍稳定, pclk 上升沿落在周期内 30ns 处, 建立
    // 和保持都够. 读写同域后显存按分布式 RAM 推断, 字模输出再打拍, 不需要
    // Block RAM. CPU 不读字符显存, 读回值固定为 0.
    (* ram_style = "distributed" *) reg [7:0] charmem [0:4095];

    // 软件启动时会把整屏写成 0, 这里不用 initial 初始化.
    always @(posedge pclk)
        if (char_we)
            charmem[char_waddr] <= char_wdata;

    assign char_rdata = 8'h00;

    wire [4:0] v_row  = vga_v[8:4];      // 0~29
    wire [3:0] v_line = vga_v[3:0];      // 字符内行号 0~15

    // 起始行寄存器把 32 行显存当作环形缓冲. top_row 由 cpu_clk 域写入,
    // 这里先打一拍再参与显存地址, 避免 cpu_clk 到 pclk 的地址路径被拉长.
    reg [4:0] top_row_p;
    always @(posedge pclk)
        if (pclk_reset)
            top_row_p <= 5'd0;
        else
            top_row_p <= top_row;

    wire [5:0] row_sum   = {1'b0, top_row_p} + {1'b0, v_row};
    wire [4:0] disp_phys = row_sum[4:0];

    // 显存读出保持组合, 不要在 pclk 时钟块里直接索引存储器再寄存输出:
    // 那个写法会让 Vivado 2022.1 在存储器推断阶段崩溃. 长路径改由字模
    // 输出的寄存器切断, 从显存地址到 s1_font 是一段完整的 pclk 周期.
    wire [7:0] vga_char = charmem[{disp_phys, char_col}];

    // 字模 ROM: 地址 {ASCII, 行号}, 每行 12 bit, bit0 为最左侧点.
    // 读是组合的, Vivado 只能把它做成分布式 ROM.
    reg [11:0] font_rom [0:4095];
    initial $readmemh(FONT_FILE, font_rom);

    wire [11:0] font_row = font_rom[{vga_char, v_line}];
    wire        font_bit = font_row[pix_col];

    // 光标: 约 1.5Hz 闪烁的下划线
    reg [25:0] blink_cnt;
    initial blink_cnt = 26'd0;
    always @(posedge pclk)
        blink_cnt <= blink_cnt + 1'b1;

    // 光标寄存器里的行号是显存的物理行, 屏幕行 = 物理行 - top_row
    wire [4:0]  cur_row_phys = cursor[11:7];
    wire [6:0]  cur_col      = cursor[6:0];
    wire [5:0]  cur_row_diff = {1'b0, cur_row_phys} - {1'b0, top_row_p};
    wire [4:0]  cur_disp_row = cur_row_diff[4:0];
    wire        cur_row_vis  = (cur_row_diff[5] == 1'b0) && (cur_disp_row < 5'd30);
    wire        cursor_here  = valid && cur_row_vis &&
                               (v_row == cur_disp_row) && (char_col == cur_col);
    wire        cursor_pix   = cursor_here && blink_cnt[25] &&
                               (v_line == 4'd14) && (pix_col <= 4'd6);

    // ------------------------------------------------------------------
    // 图形层
    // ------------------------------------------------------------------

    wire [11:0] gfx_rgb;

    sys_gfx u_gfx (
        .clk        (clk),
        .reset      (reset),
        .pclk       (pclk),
        .pclk_reset (pclk_reset),
        .vblank     (vblank),
        .wr_ctrl    (gfx_wr_ctrl),
        .wr_pal     (gfx_wr_pal),
        .wr_pix     (gfx_wr_pix),
        .waddr      (gfx_waddr),
        .wdata      (gfx_wdata),
        .wop        (gfx_wop),
        .ctrl_val   (gfx_ctrl_val),
        .pal_val    (gfx_pal_val),
        .status_val (gfx_status_val),
        .h_addr     (vga_h),
        .v_addr     (vga_v),
        .pix_rgb    (gfx_rgb),
        .mode       (gfx_mode)
    );

    // ------------------------------------------------------------------
    // 像素合成
    //
    // 字符显存读、字模选择和三级寄存都在 pclk 域, 文字相对像素坐标延迟
    // 三拍. 图形通路同步补一拍, 保证文字和图形对齐.
    // ------------------------------------------------------------------

    reg [11:0] gfx_rgb_d;
    always @(posedge pclk) begin
        if (pclk_reset)
            gfx_rgb_d <= 12'd0;
        else
            gfx_rgb_d <= gfx_rgb;
    end

    reg s1_valid, s1_hs, s1_vs, s1_cursor, s1_col_ok;
    reg s2_valid, s2_hs, s2_vs, s2_cursor, s2_col_ok;
    reg s3_valid, s3_hs, s3_vs, s3_cursor, s3_col_ok;
    reg s1_font, s2_font, s3_font;

    wire pix_valid = s3_valid;

    always @(posedge pclk) begin
        if (pclk_reset) begin
            s1_valid  <= 1'b0;
            s1_hs     <= 1'b0;
            s1_vs     <= 1'b0;
            s1_cursor <= 1'b0;
            s1_col_ok <= 1'b0;
            s1_font   <= 1'b0;
            s2_valid  <= 1'b0;
            s2_hs     <= 1'b0;
            s2_vs     <= 1'b0;
            s2_cursor <= 1'b0;
            s2_col_ok <= 1'b0;
            s2_font   <= 1'b0;
            s3_font   <= 1'b0;
            s3_valid  <= 1'b0;
            s3_hs     <= 1'b0;
            s3_vs     <= 1'b0;
            s3_cursor <= 1'b0;
            s3_col_ok <= 1'b0;
        end else begin
            s1_valid  <= valid;
            s1_hs     <= hsync;
            s1_vs     <= vsync;
            s1_cursor <= cursor_pix;
            s1_col_ok <= (char_col < 7'd70);
            s1_font   <= font_bit;

            s2_valid  <= s1_valid;
            s2_hs     <= s1_hs;
            s2_vs     <= s1_vs;
            s2_cursor <= s1_cursor;
            s2_col_ok <= s1_col_ok;
            s2_font   <= s1_font;

            s3_valid  <= s2_valid;
            s3_hs     <= s2_hs;
            s3_vs     <= s2_vs;
            s3_cursor <= s2_cursor;
            s3_col_ok <= s2_col_ok;
            s3_font   <= s2_font;
        end
    end

    // 图形模式在 pclk 域再同步一次, 避免模式切换时出现半帧杂色
    reg [1:0] mode_sync;
    initial mode_sync = 2'b00;
    always @(posedge pclk)
        mode_sync <= {mode_sync[0], gfx_mode};

    reg [1:0] gpu_mode_sync;
    initial gpu_mode_sync = 2'b00;
    always @(posedge pclk)
        gpu_mode_sync <= {gpu_mode_sync[0], gpu_mode};

    // 字模、光标、有效信号都在第三级寄存, 三者对齐
    wire        text_on = (s3_font | s3_cursor) & s3_col_ok;
    wire [11:0] pix_rgb = text_on ? 12'hFFF
                        : gpu_mode_sync[1] ? gpu_rgb
                        : mode_sync[1] ? gfx_rgb_d
                                       : 12'h000;

    assign vga_h_addr = vga_h;
    assign vga_v_addr = vga_v;
    assign vga_vblank = vblank;
    assign vga_vsync  = vsync;

    assign vga_hs = s3_hs;
    assign vga_vs = s3_vs;
    assign vga_r  = s3_valid ? pix_rgb[11:8] : 4'h0;
    assign vga_g  = s3_valid ? pix_rgb[7:4]  : 4'h0;
    assign vga_b  = s3_valid ? pix_rgb[3:0]  : 4'h0;

endmodule


// ----------------------------------------------------------------------
// VGA 640x480@60Hz 时序, 同时输出字符列号与字符内列号
// 行时序 96/48/640/16, 场时序 2/33/480/10
// ----------------------------------------------------------------------
module vga_ctrl(
    input  wire       pclk,
    input  wire       reset,
    output wire [9:0] h_addr,
    output wire [9:0] v_addr,
    output wire [6:0] char_col,
    output wire [3:0] pix_col,
    output wire       hsync,
    output wire       vsync,
    output wire       valid,
    output wire       vblank
);

    parameter h_frontporch = 96;
    parameter h_active     = 144;
    parameter h_backporch  = 784;
    parameter h_total      = 800;

    parameter v_frontporch = 2;
    parameter v_active     = 35;
    parameter v_backporch  = 515;
    parameter v_total      = 525;

    reg [9:0] x_cnt;
    reg [9:0] y_cnt;
    reg [6:0] ccol;
    reg [3:0] cpix;

    initial begin
        x_cnt = 10'd1;
        y_cnt = 10'd1;
        ccol  = 7'd0;
        cpix  = 4'd0;
    end

    always @(posedge pclk) begin
        if (reset) begin
            x_cnt <= 10'd1;
            ccol  <= 7'd0;
            cpix  <= 4'd0;
        end else if (x_cnt == h_total) begin
            x_cnt <= 10'd1;
            ccol  <= 7'd0;
            cpix  <= 4'd0;
        end else begin
            x_cnt <= x_cnt + 10'd1;
            if ((x_cnt > h_active) && (x_cnt <= h_backporch)) begin
                if (cpix == 4'd8) begin
                    cpix <= 4'd0;
                    ccol <= ccol + 1'b1;
                end else begin
                    cpix <= cpix + 1'b1;
                end
            end else begin
                cpix <= 4'd0;
                ccol <= 7'd0;
            end
        end
    end

    always @(posedge pclk) begin
        if (reset)
            y_cnt <= 10'd1;
        else if (x_cnt == h_total) begin
            if (y_cnt == v_total)
                y_cnt <= 10'd1;
            else
                y_cnt <= y_cnt + 10'd1;
        end
    end

    wire h_valid = (x_cnt > h_active) && (x_cnt <= h_backporch);
    wire v_valid = (y_cnt > v_active) && (y_cnt <= v_backporch);

    assign hsync = (x_cnt > h_frontporch);
    assign vsync = (y_cnt > v_frontporch);
    assign valid = h_valid & v_valid;
    assign vblank = ~v_valid;

    assign h_addr   = h_valid ? (x_cnt - 10'd145) : 10'd0;
    assign v_addr   = v_valid ? (y_cnt - 10'd36)  : 10'd0;
    assign char_col = ccol;
    assign pix_col  = cpix;

endmodule


module sys_gfx (
    input  wire        clk,          // CPU 25MHz
    input  wire        reset,
    input  wire        pclk,         // 像素时钟 25MHz
    input  wire        pclk_reset,
    input  wire        vblank,       // pclk 域, 场消隐期间为 1
    // CPU 写端口, 全部在 clk 上升沿采样 (MEM 级信号在整个周期内稳定)
    input  wire        wr_ctrl,
    input  wire        wr_pal,
    input  wire        wr_pix,
    input  wire [17:0] waddr,        // 帧缓冲字节地址, 低 17 位
    input  wire [31:0] wdata,
    input  wire [2:0]  wop,          // 访存宽度: 000 字节, 001 半字, 010 字
    // 读回值, 组合输出, 由 sys_bus 选择
    output wire [31:0] ctrl_val,
    output wire [31:0] pal_val,
    output wire [31:0] status_val,
    // VGA 像素坐标与调色板颜色
    input  wire [9:0]  h_addr,
    input  wire [9:0]  v_addr,
    output wire [11:0] pix_rgb,
    output wire        mode
);

    localparam integer FB_BYTES = 76800;         // 320*240
    localparam integer FB_WORDS = FB_BYTES / 4;  // 19200

    // ------------------------------------------------------------------
    // 控制寄存器与调色板
    // ------------------------------------------------------------------

    reg        mode_r;
    reg [7:0]  pal_idx;
    reg        clr_busy;
    reg [14:0] clr_idx;

    reg [11:0] pal_ram [0:255];

    // 上电给一个灰度斜坡, 软件通常会用 gfx_palette 覆盖
    integer pi;
    initial begin
        for (pi = 0; pi < 256; pi = pi + 1)
            pal_ram[pi] = {pi[7:4], pi[7:4], pi[7:4]};
    end

    initial begin
        mode_r   = 1'b0;
        pal_idx  = 8'd0;
        clr_busy = 1'b0;
        clr_idx  = 15'd0;
    end

    always @(posedge clk) begin
        if (reset) begin
            mode_r   <= 1'b0;
            pal_idx  <= 8'd0;
            clr_busy <= 1'b0;
            clr_idx  <= 15'd0;
        end else begin
            if (wr_ctrl) begin
                mode_r  <= wdata[0];
                pal_idx <= wdata[15:8];
                if (wdata[1]) begin
                    clr_busy <= 1'b1;
                    clr_idx  <= 15'd0;
                end
            end
            if (wr_pal)
                pal_ram[pal_idx] <= wdata[11:0];

            if (clr_busy) begin
                clr_idx <= clr_idx + 15'd1;
                if (clr_idx == FB_WORDS - 1)
                    clr_busy <= 1'b0;
            end
        end
    end

    assign mode = mode_r;

    // ------------------------------------------------------------------
    // 帧缓冲
    // ------------------------------------------------------------------

    // 拆成 4 个 8 位存储体, 各存储体再按 16384 字拆成两个存储体,
    // 避免 19200 字的深度被 Vivado 向上取整到 32768 字占双倍 Block RAM
    (* ram_style = "block" *) reg [7:0] gfb0a [0:16383];
    (* ram_style = "block" *) reg [7:0] gfb0b [0:2815];
    (* ram_style = "block" *) reg [7:0] gfb1a [0:16383];
    (* ram_style = "block" *) reg [7:0] gfb1b [0:2815];
    (* ram_style = "block" *) reg [7:0] gfb2a [0:16383];
    (* ram_style = "block" *) reg [7:0] gfb2b [0:2815];
    (* ram_style = "block" *) reg [7:0] gfb3a [0:16383];
    (* ram_style = "block" *) reg [7:0] gfb3b [0:2815];

    wire [14:0] widx  = waddr[16:2];
    wire [1:0]  wlane = waddr[1:0];

    // 写口: 清屏引擎和 CPU 共用一组地址/数据, 用 4 位字节使能选要写的字节.
    //
    // 这里必须是"一个地址 + 一个数据 + 独立的逐字节使能"这一种写法, 也就是
    // Vivado 推断 BRAM 字节写的要求. 不能写成 if/else 选字节, 也不能在两个
    // 分支里用不同的写地址: 那样 Vivado 认不出字节写, 会把 32 位存储器拆成
    // 几个 8 位存储器并互相复制, 最后落成分布式 RAM (RAMD64E), 8 字节像素
    // 的 76800 字节一复制就把 7A100T 的 19000 个 LUTRAM 撑爆.
    wire [14:0] fb_waddr = clr_busy ? clr_idx : widx;

    // 按 sb/sh/sw 选字节使能. CPU 的 wdata 已经按小端放在对应字节位上,
    // 半字和字节要复制到所有被选中的 lane; 清屏时整字写 0.
    localparam [2:0] W_BYTE = 3'b000,
                     W_HALF = 3'b001,
                     W_WORD = 3'b010;

    wire [3:0] fb_lane_we = (wop == W_WORD) ? 4'b1111 :
                            (wop == W_HALF) ? (waddr[1] ? 4'b1100 : 4'b0011) :
                                              (4'b0001 << wlane);
    wire [31:0] fb_lane_data = (wop == W_WORD) ? wdata :
                               (wop == W_HALF) ? {2{wdata[15:0]}} :
                                                 {4{wdata[7:0]}};
    wire [31:0] fb_wdata = clr_busy ? 32'd0 : fb_lane_data;
    wire [3:0]  fb_we    = clr_busy ? 4'b1111
                                    : (wr_pix ? fb_lane_we : 4'b0000);

    // 每个存储体单独一个写进程, 避免条件写把多个存储体混在同一个进程里.
    always @(posedge clk)
        if (fb_we[0] && !fb_waddr[14]) gfb0a[fb_waddr[13:0]] <= fb_wdata[7:0];
    always @(posedge clk)
        if (fb_we[0] && fb_waddr[14])  gfb0b[fb_waddr[13:0]] <= fb_wdata[7:0];
    always @(posedge clk)
        if (fb_we[1] && !fb_waddr[14]) gfb1a[fb_waddr[13:0]] <= fb_wdata[15:8];
    always @(posedge clk)
        if (fb_we[1] && fb_waddr[14])  gfb1b[fb_waddr[13:0]] <= fb_wdata[15:8];
    always @(posedge clk)
        if (fb_we[2] && !fb_waddr[14]) gfb2a[fb_waddr[13:0]] <= fb_wdata[23:16];
    always @(posedge clk)
        if (fb_we[2] && fb_waddr[14])  gfb2b[fb_waddr[13:0]] <= fb_wdata[23:16];
    always @(posedge clk)
        if (fb_we[3] && !fb_waddr[14]) gfb3a[fb_waddr[13:0]] <= fb_wdata[31:24];
    always @(posedge clk)
        if (fb_we[3] && fb_waddr[14])  gfb3b[fb_waddr[13:0]] <= fb_wdata[31:24];

    // VGA 读口: 320x240 像素 2 倍放大到 640x480
    wire [8:0]  gx   = h_addr[9:1];      // 0~319
    wire [7:0]  gy   = v_addr[8:1];      // 0~239
    wire [16:0] byte_addr = ({9'd0, gy} << 8) + ({9'd0, gy} << 6) + {8'd0, gx};

    reg [7:0] gfb_rd0a, gfb_rd0b, gfb_rd1a, gfb_rd1b;
    reg [7:0] gfb_rd2a, gfb_rd2b, gfb_rd3a, gfb_rd3b;
    reg       gfb_bank;
    reg [1:0] fb_lane;

    // 读口无条件寄存每个存储体, 再按 bank 组合选通, 避免条件读破坏 BRAM 推断
    always @(posedge pclk) begin
        gfb_rd0a <= gfb0a[byte_addr[15:2]];
        gfb_rd0b <= gfb0b[byte_addr[15:2]];
        gfb_rd1a <= gfb1a[byte_addr[15:2]];
        gfb_rd1b <= gfb1b[byte_addr[15:2]];
        gfb_rd2a <= gfb2a[byte_addr[15:2]];
        gfb_rd2b <= gfb2b[byte_addr[15:2]];
        gfb_rd3a <= gfb3a[byte_addr[15:2]];
        gfb_rd3b <= gfb3b[byte_addr[15:2]];
    end

    always @(posedge pclk) begin
        if (pclk_reset) begin
            gfb_bank <= 1'b0;
            fb_lane  <= 2'd0;
        end else begin
            gfb_bank <= byte_addr[16];
            fb_lane  <= byte_addr[1:0];
        end
    end

    wire [31:0] fb_word = gfb_bank ?
        {gfb_rd3b, gfb_rd2b, gfb_rd1b, gfb_rd0b} :
        {gfb_rd3a, gfb_rd2a, gfb_rd1a, gfb_rd0a};

    // 取出的字节再查调色板, 寄存器输出, 相对 h_addr/v_addr 共延迟两拍
    reg [7:0] fb_pix;
    always @(*) begin
        case (fb_lane)
            2'd0:    fb_pix = fb_word[7:0];
            2'd1:    fb_pix = fb_word[15:8];
            2'd2:    fb_pix = fb_word[23:16];
            default: fb_pix = fb_word[31:24];
        endcase
    end

    reg [11:0] pal_rgb;
    always @(posedge pclk) begin
        if (pclk_reset)
            pal_rgb <= 12'd0;
        else
            pal_rgb <= pal_ram[fb_pix];
    end

    assign pix_rgb = pal_rgb;

    // ------------------------------------------------------------------
    // 读回值
    // ------------------------------------------------------------------

    // 场消隐同步到 CPU 时钟域, 软件用它做动画的节拍
    reg [1:0] vb_sync;
    initial vb_sync = 2'b00;
    always @(posedge clk)
        vb_sync <= {vb_sync[0], vblank};

    assign ctrl_val   = {16'b0, pal_idx, 6'b0, clr_busy, mode_r};
    assign pal_val    = {20'b0, pal_ram[pal_idx]};
    assign status_val = {30'b0, vb_sync[1], clr_busy};

endmodule
