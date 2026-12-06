`timescale 1ns / 1ps

// sys_top.v : lab12 计算机系统上板顶层
//
// 上板文件: sys_top.v + rv32ip.v + main.hex + main_d.hex + vga_font.txt
//           + sys_top.xdc
//   rv32ip.v      RV32I 五段流水线 CPU (与 lab10 相同)
//   main.hex      指令存储器初始化, sw/Makefile 生成
//   main_d.hex    数据存储器初始化, sw/Makefile 生成
//   vga_font.txt  256 字符 x 16 行字模, 从 lab11 复制
// 这些文件都要加入 Vivado 工程, 顶层设为 sys_top. $readmemh 的默认路径是相对的,
// Vivado 找不到时用下面的 MAIN_HEX_FILE / MAIN_D_HEX_FILE / FONT_FILE 参数改成绝对路径.
//
// 板上操作:
//   CPU_RESETN 或 BTNC 复位, 复位后屏幕清空并显示提示符
//   键盘接 USB HID 口, VGA 接显示器, 分辨率 640x480@60Hz
//   LED[15]    系统心跳, 约 1Hz 闪烁; LED[14:0] 为软件写 0x0060_0000 的值
//   AN/HEX     八位数码管显示调试寄存器 0x0060_0004; SW[15]=1 时显示毫秒计数
//
// 内存映射 (CPU 数据地址):
//   0x0001_0000  16KB   指令存储器, 16K 字, 只读
//   0x0010_0000  128KB  数据存储器, 32K 字, 支持 sb/sh/sw
//   0x0020_0000  4KB    字符显存, 32 行 x 128 列, 按字节写
//   0x0021_0000         显示起始行 top_row, 写
//   0x0021_0004         光标位置 {物理行[4:0], 列[6:0]}, 写; 行号是 32 行环形缓冲里的
//                       物理行, 硬件减去 top_row 换成屏幕行再比较
//   0x0030_0000         键盘数据, 低 8 位 ASCII, 读不出队
//   0x0030_0004         键盘状态: bit0 有数据, bit1 溢出
//   0x0030_0008         键盘弹出, 写任意值出队
//   0x0040_0000         毫秒定时器, 只读
//   0x0050_0000         拨动开关 SW[15:0], 只读
//   0x0060_0000         LED[14:0], 写
//   0x0060_0004         数码管调试值, 写
//   0x0070_0000         串口数据, 写低 8 位发送, 读低 8 位是最近收到的原始字节
//   0x0070_0004         串口状态: bit0 键盘有数据, bit1 发送满, bit2 键盘溢出,
//                       bit3 接收帧错误(粘滞), bit4 收到过字节(粘滞)
//   0x0070_0008         串口控制: bit0 并入键盘使能(复位 1), bit1 清发送 FIFO,
//                       bit2 清粘滞标志
//
// 串口 115200 8N1, 接 J6 USB-UART. 硬件加载器一直监听原始串口, 收到 ESC L
// 就复位 CPU 并接管指令/数据存储器写端口, 协议见 uart_loader 的注释.
//
// 时钟: 100MHz 四分频, CPU 与 VGA 都用 25MHz. CPU 时钟为 10ns 高的脉冲,
// VGA 像素时钟为 50% 占空比, 两者同源, 显存按异步读处理, 不需要跨时钟域.
//
// 时序约定与 lab10 相同: CPU 在时钟上升沿读指令/读数据存储器/写寄存器堆,
// 下降沿更新 PC 和段寄存器并写数据存储器. 外设寄存器写在下降沿, 读是组合的.

module sys_top #(
    parameter integer POR_BITS  = 19,   // 上电复位计数位宽, 计数到 2^18 约 2.6ms
    parameter integer SCAN_BITS = 15,   // 数码管扫描分频
    // $readmemh 的初始化文件. 默认用相对路径, iverilog 在 exp1_system 目录下运行.
    // Vivado 在工程目录下综合时找不到相对路径, 可以在综合设置的
    // Generics/Parameters 里把这三个参数改成绝对路径, 例如
    //   MAIN_HEX_FILE   = "D:/Code/vivado/lab12/main.hex"
    //   MAIN_D_HEX_FILE = "D:/Code/vivado/lab12/main_d.hex"
    //   FONT_FILE       = "D:/Code/vivado/lab12/vga_font.txt"
    // Verilog 字符串里用正斜杠, 不要用反斜杠.
    parameter [8*255:0] MAIN_HEX_FILE   = "main.hex",
    parameter [8*255:0] MAIN_D_HEX_FILE = "main_d.hex",
    parameter [8*255:0] FONT_FILE       = "vga_font.txt"
) (
    input  wire        CLK100MHZ,
    input  wire        CPU_RESETN,
    input  wire        BTNC,
    input  wire [15:0] SW,
    input  wire        PS2_CLK,
    input  wire        PS2_DATA,
    input  wire        UART_TXD_IN,    // PC -> FPGA, C4
    output wire        UART_RXD_OUT,   // FPGA -> PC, D4
    input  wire        UART_CTS,       // D3, 未使用
    output wire        UART_RTS,       // E5, 始终为 1
    output wire [7:0]  AN,
    output wire [7:0]  HEX,
    output wire [15:0] LED,
    output wire        VGA_HS,
    output wire        VGA_VS,
    output wire [3:0]  VGA_R,
    output wire [3:0]  VGA_G,
    output wire [3:0]  VGA_B
);

    // ------------------------------------------------------------------
    // 时钟与复位
    // ------------------------------------------------------------------

    // div_cnt 每 10ns 加一. div_cnt[1] 是 25MHz 方波, 作像素时钟;
    // div_cnt == 3 时给出一个 10ns 高的脉冲, 作 CPU 时钟.
    reg [1:0] div_cnt;
    initial div_cnt = 2'd0;
    always @(posedge CLK100MHZ)
        div_cnt <= div_cnt + 1'b1;

    wire pclk_raw   = div_cnt[1];
    wire cpu_pulse  = (div_cnt == 2'd3);

    wire pclk;

`ifdef __ICARUS__
    assign pclk = pclk_raw;
`else
    // 像素时钟要驱动整片 VGA 逻辑, 走全局时钟网络
    BUFG u_bufg_pclk (
        .I (pclk_raw),
        .O (pclk)
    );
`endif

    // 上电复位与按键复位. CPU_RESETN 低有效, BTNC 高有效.
    reg [POR_BITS-1:0] por_cnt;
    initial por_cnt = {POR_BITS{1'b0}};
    always @(posedge CLK100MHZ)
        if (!por_cnt[POR_BITS-1])
            por_cnt <= por_cnt + 1'b1;

    wire reset_raw = (~CPU_RESETN) | BTNC | (~por_cnt[POR_BITS-1]);

    wire cpu_clk;

`ifdef __ICARUS__
    // iverilog 没有 Xilinx 原语, 直接透传
    assign cpu_clk = cpu_pulse;
`else
    BUFG u_bufg_cpu (
        .I (cpu_pulse),
        .O (cpu_clk)
    );
`endif

    // 复位释放与 cpu_clk 的下降沿对齐, 避免在 CPU 时钟沿附近撤销复位
    reg [1:0] cpu_rst_sync;
    initial cpu_rst_sync = 2'b11;
    always @(negedge cpu_clk)
        cpu_rst_sync <= {cpu_rst_sync[0], reset_raw};

    // 外设使用这个同步复位; 加载器只额外复位 CPU, 自身和串口继续运行
    wire sys_reset_cpu_clk = cpu_rst_sync[1];
    wire loader_cpu_hold;

    // CPU_RESETN/BTNC 复位, 或加载器要求保持 CPU 复位
    wire cpu_reset = sys_reset_cpu_clk | loader_cpu_hold;

    // 像素时钟域的复位
    reg [1:0] pclk_rst_sync;
    initial pclk_rst_sync = 2'b11;
    always @(posedge pclk)
        pclk_rst_sync <= {pclk_rst_sync[0], reset_raw};

    wire vga_reset = pclk_rst_sync[1];

    // ------------------------------------------------------------------
    // 串口控制台与硬件加载器
    //
    // 全部逻辑跑在 25MHz 的 cpu_clk 上: 位周期 25MHz/115200 = 217.01 个
    // 时钟, 取 217, 帧误差不到千分之一位. 接收在每位中间取 104/108/112
    // 三个采样点多数表决; 发送用 217 分频, 8N1, 空闲为高.
    //
    // 串口收到的字节并入键盘 FIFO, 软件用 getchar() 就能读; 写
    // UART_DATA 进入 4096 字节发送 FIFO. 加载器一直监听原始串口, 看到
    // ESC L 就拉高 cpu_hold 接管存储器写端口, 与软件无关, 所以程序跑飞
    // 后也能重新装载.
    // ------------------------------------------------------------------

    wire [7:0] uart_rx_data;
    wire       uart_rx_valid;
    wire       uart_rx_fe;
    wire       uart_tx_line;
    wire       uart_tx_full;
    wire       uart_tx_push_cpu;
    wire [7:0] uart_tx_data_cpu;
    wire       uart_tx_flush_cpu;
    wire       uart_console_enable;

    wire       uart_key_push;
    wire [7:0] uart_key_ch;

    wire       ld_tx_push;
    wire [7:0] ld_tx_data;
    wire       ld_tx_flush;
    wire       kbd_flush;

    wire       ld_we_imem;
    wire       ld_we_dmem;
    wire [14:0] ld_addr;
    wire [31:0] ld_data;

    uart_rx u_uart_rx (
        .clk         (cpu_clk),
        .reset       (sys_reset_cpu_clk),
        .rx          (UART_TXD_IN),
        .data        (uart_rx_data),
        .valid       (uart_rx_valid),
        .frame_error (uart_rx_fe)
    );

    uart_tx u_uart_tx (
        .clk       (cpu_clk),
        .reset     (sys_reset_cpu_clk),
        .flush     (ld_tx_flush | uart_tx_flush_cpu),
        .push      (ld_tx_push | uart_tx_push_cpu),
        .push_data (ld_tx_push ? ld_tx_data : uart_tx_data_cpu),
        .full      (uart_tx_full),
        .tx        (uart_tx_line)
    );

    // 加载器占着 CPU 或软件关掉控制台时不把串口字节并入键盘
    wire uart_key_en = uart_console_enable & ~loader_cpu_hold;

    uart_keymap u_keymap (
        .clk      (cpu_clk),
        .reset    (sys_reset_cpu_clk),
        .enable   (uart_key_en),
        .rx_data  (uart_rx_data),
        .rx_valid (uart_rx_valid),
        .push     (uart_key_push),
        .ch       (uart_key_ch)
    );

    uart_loader u_loader (
        .clk         (cpu_clk),
        .reset       (sys_reset_cpu_clk),
        .rx_data     (uart_rx_data),
        .rx_valid    (uart_rx_valid),
        .tx_full     (uart_tx_full),
        .tx_push     (ld_tx_push),
        .tx_data     (ld_tx_data),
        .tx_flush    (ld_tx_flush),
        .cpu_hold    (loader_cpu_hold),
        .kbd_flush   (kbd_flush),
        .ld_we_imem  (ld_we_imem),
        .ld_we_dmem  (ld_we_dmem),
        .ld_addr     (ld_addr),
        .ld_data     (ld_data)
    );

    assign UART_RXD_OUT = uart_tx_line;
    assign UART_RTS     = 1'b1;
    // UART_CTS 不使用, 保持未连接

    // ------------------------------------------------------------------
    // CPU 与总线
    // ------------------------------------------------------------------

    wire [31:0] imemaddr, imemdataout;
    wire [31:0] dmemaddr, dmemdataout, dmemdatain;
    wire [2:0]  dmemop;
    wire        dmemwe;

    rv32ip u_cpu (
        .clock        (cpu_clk),
        .reset        (cpu_reset),
        .imemaddr     (imemaddr),
        .imemdataout  (imemdataout),
        .imemclk      (),
        .dmemaddr     (dmemaddr),
        .dmemdataout  (dmemdataout),
        .dmemdatain   (dmemdatain),
        .dmemrdclk    (),
        .dmemwrclk    (),
        .dmemop       (dmemop),
        .dmemwe       (dmemwe),
        .dbgdata      ()
    );

    // 指令存储器: 与 CPU 共用 cpu_clk, 上升沿按 PC 读出, 下降沿由 IF/ID 采样.
    // 加载器在下降沿通过独立写端口写入, 不干扰 CPU 的读.
    sys_imem #(.INIT_FILE(MAIN_HEX_FILE)) u_imem (
        .clk     (cpu_clk),
        .addr    (imemaddr),
        .dout    (imemdataout),
        .ld_we   (ld_we_imem),
        .ld_addr (ld_addr[13:0]),
        .ld_data (ld_data)
    );

    // 毫秒定时器在 100MHz 时钟域
    wire [31:0] ms_cnt;
    tick_ms u_tick (
        .clk   (CLK100MHZ),
        .reset (reset_raw),
        .ms    (ms_cnt)
    );

    // 键盘: PS/2 帧接收 + 扫描码转 ASCII; 串口字节也并入同一个 FIFO
    wire [7:0] kbd_ch;
    wire       kbd_push;
    wire [7:0] kbd_ch_ps2;
    wire       kbd_push_ps2;
    wire       kbd_shift, kbd_ready, kbd_ovf;

    ps2_ascii u_ps2 (
        .clk      (cpu_clk),
        .reset    (cpu_reset),
        .ps2_clk  (PS2_CLK),
        .ps2_data (PS2_DATA),
        .push     (kbd_push_ps2),
        .ch       (kbd_ch_ps2),
        .shift    (kbd_shift),
        .ready    (kbd_ready),
        .overflow (kbd_ovf)
    );

    // 两个来源同一周期到达时 PS/2 优先, 这种情况极少, 丢一个串口字符可接受
    assign kbd_push = kbd_push_ps2 | uart_key_push;
    assign kbd_ch   = kbd_push_ps2 ? kbd_ch_ps2 : uart_key_ch;

    // 外设与总线译码
    wire [4:0]  top_row;
    wire [11:0] cursor;
    wire [15:0] led_reg;
    wire [31:0] dbg_value;
    wire [11:0] vga_char_addr;
    wire [7:0]  vga_char;

    sys_bus #(.DMEM_INIT_FILE(MAIN_D_HEX_FILE)) u_bus (
        .clk          (cpu_clk),
        .reset        (sys_reset_cpu_clk),
        .addr         (dmemaddr),
        .datain       (dmemdatain),
        .we           (dmemwe),
        .memop        (dmemop),
        .dataout      (dmemdataout),
        .vga_addr     (vga_char_addr),
        .vga_char     (vga_char),
        .kbd_ch       (kbd_ch),
        .kbd_push     (kbd_push),
        .kbd_flush    (kbd_flush),
        .ms_cnt       (ms_cnt),
        .sw           (SW),
        .top_row      (top_row),
        .cursor       (cursor),
        .led          (led_reg),
        .dbg          (dbg_value),
        .uart_rx_data       (uart_rx_data),
        .uart_rx_valid      (uart_rx_valid),
        .uart_rx_frame_error(uart_rx_fe),
        .uart_tx_full       (uart_tx_full),
        .uart_tx_push       (uart_tx_push_cpu),
        .uart_tx_data       (uart_tx_data_cpu),
        .uart_tx_flush      (uart_tx_flush_cpu),
        .uart_console_enable(uart_console_enable),
        .ld_we_dmem   (ld_we_dmem),
        .ld_addr      (ld_addr),
        .ld_data      (ld_data)
    );

    // ------------------------------------------------------------------
    // VGA 字符显示
    // ------------------------------------------------------------------

    wire [9:0] h_addr, v_addr;
    wire [6:0] char_col;
    wire [3:0] pix_col;
    wire       hsync, vsync, valid;

    vga_ctrl u_vga (
        .pclk     (pclk),
        .reset    (vga_reset),
        .h_addr   (h_addr),
        .v_addr   (v_addr),
        .char_col (char_col),
        .pix_col  (pix_col),
        .hsync    (hsync),
        .vsync    (vsync),
        .valid    (valid)
    );

    wire [4:0] v_row  = v_addr[8:4];     // 0~29
    wire [3:0] v_line = v_addr[3:0];     // 字符内行号 0~15

    // 起始行寄存器把 32 行显存当作环形缓冲
    wire [5:0] row_sum   = {1'b0, top_row} + {1'b0, v_row};
    wire [4:0] disp_phys = row_sum[4:0];

    assign vga_char_addr = {disp_phys, char_col};

    // 字模 ROM: 地址 {ASCII, 行号}, 每行 12 bit, bit0 为最左侧点
    reg [11:0] font_rom [0:4095];
    initial $readmemh(FONT_FILE, font_rom);

    wire [11:0] font_row = font_rom[{vga_char, v_line}];
    wire        font_bit = font_row[pix_col];

    // 光标: 约 1.5Hz 闪烁的下划线
    reg [25:0] blink_cnt;
    initial blink_cnt = 26'd0;
    always @(posedge CLK100MHZ)
        blink_cnt <= blink_cnt + 1'b1;

    // 光标寄存器里的行号是显存的物理行, 屏幕行 = 物理行 - top_row, 6 位减法超出范围时变负
    wire [4:0]  cur_row_phys = cursor[11:7];
    wire [6:0]  cur_col      = cursor[6:0];
    wire [5:0]  cur_row_diff = {1'b0, cur_row_phys} - {1'b0, top_row};
    wire [4:0]  cur_disp_row = cur_row_diff[4:0];
    wire        cur_row_vis  = (cur_row_diff[5] == 1'b0) && (cur_disp_row < 5'd30);
    wire        cursor_here  = valid && cur_row_vis &&
                               (v_row == cur_disp_row) && (char_col == cur_col);
    wire        cursor_pix  = cursor_here && blink_cnt[25] &&
                              (v_line == 4'd14) && (pix_col <= 4'd6);

    wire pixel_on = valid && (char_col < 7'd70) && (font_bit || cursor_pix);

    assign VGA_HS = hsync;
    assign VGA_VS = vsync;
    assign VGA_R  = pixel_on ? 4'hF : 4'h0;
    assign VGA_G  = pixel_on ? 4'hF : 4'h0;
    assign VGA_B  = pixel_on ? 4'hF : 4'h0;

    // ------------------------------------------------------------------
    // LED 与数码管
    // ------------------------------------------------------------------

    // LED[15] 是心跳, 说明时钟和定时器在运行; 低 15 位由软件写
    assign LED = {ms_cnt[9], led_reg[14:0]};

    // 数码管显示调试值; SW[15] 置 1 时改显示毫秒计数, 便于观察系统是否在跑
    wire [31:0] disp = SW[15] ? ms_cnt : dbg_value;

    reg [SCAN_BITS+2:0] scan_cnt;
    initial scan_cnt = {(SCAN_BITS+3){1'b0}};
    always @(posedge CLK100MHZ)
        scan_cnt <= scan_cnt + 1'b1;

    wire [2:0] dig = scan_cnt[SCAN_BITS+2:SCAN_BITS];

    reg [3:0] nib;
    always @(*) begin
        case (dig)
            3'd0:    nib = disp[3:0];
            3'd1:    nib = disp[7:4];
            3'd2:    nib = disp[11:8];
            3'd3:    nib = disp[15:12];
            3'd4:    nib = disp[19:16];
            3'd5:    nib = disp[23:20];
            3'd6:    nib = disp[27:24];
            default: nib = disp[31:28];
        endcase
    end

    // AN[n] = 0 选中第 n 位数码管
    wire [7:0] an = ~(8'b0000_0001 << dig);

    // 共阳极段码 seg[6:0] = {G,F,E,D,C,B,A}, 低电平点亮
    localparam [6:0] SEG_0 = 7'b1000000,
                     SEG_1 = 7'b1111001,
                     SEG_2 = 7'b0100100,
                     SEG_3 = 7'b0110000,
                     SEG_4 = 7'b0011001,
                     SEG_5 = 7'b0010010,
                     SEG_6 = 7'b0000010,
                     SEG_7 = 7'b1111000,
                     SEG_8 = 7'b0000000,
                     SEG_9 = 7'b0010000,
                     SEG_A = 7'b0001000,
                     SEG_B = 7'b0000011,
                     SEG_C = 7'b1000110,
                     SEG_D = 7'b0100001,
                     SEG_E = 7'b0000110,
                     SEG_F = 7'b0001110;

    function [6:0] seg7;
        input [3:0] d;
        begin
            case (d)
                4'h0:    seg7 = SEG_0;
                4'h1:    seg7 = SEG_1;
                4'h2:    seg7 = SEG_2;
                4'h3:    seg7 = SEG_3;
                4'h4:    seg7 = SEG_4;
                4'h5:    seg7 = SEG_5;
                4'h6:    seg7 = SEG_6;
                4'h7:    seg7 = SEG_7;
                4'h8:    seg7 = SEG_8;
                4'h9:    seg7 = SEG_9;
                4'hA:    seg7 = SEG_A;
                4'hB:    seg7 = SEG_B;
                4'hC:    seg7 = SEG_C;
                4'hD:    seg7 = SEG_D;
                4'hE:    seg7 = SEG_E;
                default: seg7 = SEG_F;
            endcase
        end
    endfunction

    assign AN  = an;
    assign HEX = {seg7(nib), 1'b1};

endmodule


// ----------------------------------------------------------------------
// 指令存储器: 64KB, 16K 字, 同步读, 加载器写
// 读和写都在上升沿: 这样 Vivado 能推断成 simple dual-port block RAM.
// 加载器在下降沿把地址/数据/写使能准备好, 保持一个完整周期, 上升沿写入;
// 加载期间 CPU 被复位, 读写不会冲突.
// ----------------------------------------------------------------------
module sys_imem #(
    parameter [8*255:0] INIT_FILE = "main.hex"
) (
    input  wire        clk,
    input  wire [31:0] addr,
    output reg  [31:0] dout,
    input  wire        ld_we,
    input  wire [13:0] ld_addr,
    input  wire [31:0] ld_data
);

    localparam integer IMEM_WORDS = 16384;   // 64KB / 4B

    (* ram_style = "block" *) reg [31:0] mem [0:IMEM_WORDS-1];

    initial begin
        $readmemh(INIT_FILE, mem);
    end

    always @(posedge clk) begin
        if (ld_we)
            mem[ld_addr] <= ld_data;
        dout <= mem[addr[15:2]];
    end

endmodule


// ----------------------------------------------------------------------
// 毫秒定时器: 100MHz 计数到 DIV 产生 1ms, 32 位毫秒计数
// ----------------------------------------------------------------------
module tick_ms #(
    parameter integer DIV = 100000
) (
    input  wire        clk,
    input  wire        reset,
    output reg  [31:0] ms
);

    reg [16:0] cnt;

    initial begin
        cnt = 17'd0;
        ms  = 32'd0;
    end

    always @(posedge clk) begin
        if (reset) begin
            cnt <= 17'd0;
            ms  <= 32'd0;
        end else if (cnt == DIV - 1) begin
            cnt <= 17'd0;
            ms  <= ms + 1'b1;
        end else begin
            cnt <= cnt + 1'b1;
        end
    end

endmodule


// ----------------------------------------------------------------------
// 数据存储器 + 外设总线译码
//
// 数据存储器是 simple dual-port Block RAM, 读写在上升沿; CPU 的 store 在
// negedge 进写缓冲, 下一个 posedge 写进 BRAM, 同地址 load 用写缓冲前递.
// 外设寄存器写在时钟下降沿, 读是组合逻辑, 由 MEM 级的 dmemaddr 直接译码,
// 下一个下降沿被 WB 采样.
// ----------------------------------------------------------------------
module sys_bus #(
    parameter [8*255:0] DMEM_INIT_FILE = "main_d.hex"
) (
    input  wire        clk,
    input  wire        reset,
    // CPU 数据总线
    input  wire [31:0] addr,
    input  wire [31:0] datain,
    input  wire        we,
    input  wire [2:0]  memop,
    output reg  [31:0] dataout,
    // 字符显存的 VGA 读端口
    input  wire [11:0] vga_addr,
    output wire [7:0]  vga_char,
    // 键盘
    input  wire [7:0]  kbd_ch,
    input  wire        kbd_push,
    input  wire        kbd_flush,
    // 定时器
    input  wire [31:0] ms_cnt,
    // 板上 I/O
    input  wire [15:0] sw,
    output wire [4:0]  top_row,
    output wire [11:0] cursor,
    output wire [15:0] led,
    output wire [31:0] dbg,
    // 串口
    input  wire [7:0]  uart_rx_data,
    input  wire        uart_rx_valid,
    input  wire        uart_rx_frame_error,
    input  wire        uart_tx_full,
    output wire        uart_tx_push,
    output wire [7:0]  uart_tx_data,
    output wire        uart_tx_flush,
    output wire        uart_console_enable,
    // 加载器写数据存储器
    input  wire        ld_we_dmem,
    input  wire [14:0] ld_addr,
    input  wire [31:0] ld_data
);

    localparam [31:0] ADDR_VGA_TOP = 32'h0021_0000,
                      ADDR_CURSOR  = 32'h0021_0004,
                      ADDR_KBD_DAT = 32'h0030_0000,
                      ADDR_KBD_ST  = 32'h0030_0004,
                      ADDR_KBD_POP = 32'h0030_0008,
                      ADDR_TIMER   = 32'h0040_0000,
                      ADDR_SW      = 32'h0050_0000,
                      ADDR_LED     = 32'h0060_0000,
                      ADDR_DBG     = 32'h0060_0004,
                      ADDR_UART_DAT= 32'h0070_0000,
                      ADDR_UART_ST = 32'h0070_0004,
                      ADDR_UART_CT = 32'h0070_0008;

    localparam integer DMEM_WORDS = 32768;   // 128KB / 4B

    // ------------------------------------------------------------------
    // 设备选择
    // 0x0020_0000 和 0x0021_0000 的高 12 位相同, 所以显存按 addr[31:16] 区分,
    // 寄存器再按整字地址精确比较
    // ------------------------------------------------------------------

    wire sel_dmem = (addr[31:20] == 12'h001);      // 0x0010_0000 起 128KB
    wire sel_char = (addr[31:16] == 16'h0020);     // 0x0020_0000 起 4KB

    wire wr_top  = we & (addr == ADDR_VGA_TOP);
    wire wr_cur  = we & (addr == ADDR_CURSOR);
    wire wr_led  = we & (addr == ADDR_LED);
    wire wr_dbg  = we & (addr == ADDR_DBG);
    wire kbd_pop = we & (addr == ADDR_KBD_POP);
    wire wr_uart_dat = we & (addr == ADDR_UART_DAT);
    wire wr_uart_ctl = we & (addr == ADDR_UART_CT);

    // ------------------------------------------------------------------
    // 数据存储器: 读和写都在上升沿, 推断成 simple dual-port Block RAM
    //
    // CPU 的 store 在 MEM 级的 negedge 才稳定, 所以先在 negedge 把地址/
    // 数据和写使能收进一个写缓冲, 下一个 posedge 再写进 BRAM. 这样 BRAM
    // 的读端口和写端口都在上升沿, dmem 不再占 16K 个 RAMD64E.
    //
    // 上一条 store 还没写进 BRAM 时, 同地址的 load 用 dmem_rdword_fwd
    // 直接取写缓冲的数据, 不依赖 BRAM 的 read-during-write 行为. 紧跟着
    // 的 sb/sh 读改写也从写缓冲取旧字, 所以字节写不会丢.
    // ------------------------------------------------------------------

    (* ram_style = "block" *) reg [31:0] dmem [0:DMEM_WORDS-1];

    initial begin
        $readmemh(DMEM_INIT_FILE, dmem);
    end

    wire [14:0] dst_idx = addr[16:2];
    wire [1:0]  dst_off = addr[1:0];

    reg        dmem_wb_we;
    reg [14:0] dmem_wb_addr;
    reg [31:0] dmem_wb_data;

    reg [31:0] dmem_rdword;
    always @(posedge clk) begin
        if (ld_we_dmem)
            dmem[ld_addr] <= ld_data;
        else if (dmem_wb_we)
            dmem[dmem_wb_addr] <= dmem_wb_data;
        dmem_rdword <= dmem[dst_idx];
    end

    // store-to-load 前递: 写缓冲里还是上一条 store 时, 同地址直接读它
    wire [31:0] dmem_rdword_fwd =
        (dmem_wb_we && (dmem_wb_addr == dst_idx)) ? dmem_wb_data : dmem_rdword;

    // 按 memop 从整字中取出要读的字节/半字
    reg [31:0] dmem_rdata;
    always @(*) begin
        case (memop)
            3'b001:  dmem_rdata = dst_off[1] ? {{16{dmem_rdword_fwd[31]}}, dmem_rdword_fwd[31:16]}
                                            : {{16{dmem_rdword_fwd[15]}}, dmem_rdword_fwd[15:0]};
            3'b101:  dmem_rdata = dst_off[1] ? {16'b0, dmem_rdword_fwd[31:16]}
                                            : {16'b0, dmem_rdword_fwd[15:0]};
            3'b000:  dmem_rdata = (dst_off == 2'd0) ? {{24{dmem_rdword_fwd[7]}},  dmem_rdword_fwd[7:0]}
                                : (dst_off == 2'd1) ? {{24{dmem_rdword_fwd[15]}}, dmem_rdword_fwd[15:8]}
                                : (dst_off == 2'd2) ? {{24{dmem_rdword_fwd[23]}}, dmem_rdword_fwd[23:16]}
                                                    : {{24{dmem_rdword_fwd[31]}}, dmem_rdword_fwd[31:24]};
            3'b100:  dmem_rdata = (dst_off == 2'd0) ? {24'b0, dmem_rdword_fwd[7:0]}
                                : (dst_off == 2'd1) ? {24'b0, dmem_rdword_fwd[15:8]}
                                : (dst_off == 2'd2) ? {24'b0, dmem_rdword_fwd[23:16]}
                                                    : {24'b0, dmem_rdword_fwd[31:24]};
            default: dmem_rdata = dmem_rdword_fwd;
        endcase
    end

    // 把新数据拼进整字
    reg [31:0] dmem_wdata;
    always @(*) begin
        case (memop)
            3'b001, 3'b101:
                dmem_wdata = dst_off[1] ? {datain[15:0], dmem_rdword_fwd[15:0]}
                                        : {dmem_rdword_fwd[31:16], datain[15:0]};
            3'b000, 3'b100:
                dmem_wdata = (dst_off == 2'd0) ? {dmem_rdword_fwd[31:8],  datain[7:0]}
                           : (dst_off == 2'd1) ? {dmem_rdword_fwd[31:16], datain[7:0], dmem_rdword_fwd[7:0]}
                           : (dst_off == 2'd2) ? {dmem_rdword_fwd[31:24], datain[7:0], dmem_rdword_fwd[15:0]}
                                               : {datain[7:0], dmem_rdword_fwd[23:0]};
            default: dmem_wdata = datain;
        endcase
    end

    // CPU store 在 negedge 进写缓冲; 下一个 posedge 由上面的 always 写 BRAM
    always @(negedge clk) begin
        if (reset) begin
            dmem_wb_we   <= 1'b0;
            dmem_wb_addr <= 15'd0;
            dmem_wb_data <= 32'd0;
        end else begin
            dmem_wb_we   <= we && sel_dmem;
            dmem_wb_addr <= dst_idx;
            dmem_wb_data <= dmem_wdata;
        end
    end

    // ------------------------------------------------------------------
    // 字符显存: 32 行 x 128 列, CPU 按字节写, VGA 异步读
    // ------------------------------------------------------------------

    (* ram_style = "distributed" *) reg [7:0] charmem [0:4095];

    // 上电后显存为空白字符(0 的字模是空), 软件再按需要清屏
    integer ci;
    initial begin
        for (ci = 0; ci < 4096; ci = ci + 1)
            charmem[ci] = 8'h00;
    end

    always @(negedge clk)
        if (we && sel_char)
            charmem[addr[11:0]] <= datain[7:0];

    assign vga_char = charmem[vga_addr];

    // ------------------------------------------------------------------
    // 外设寄存器
    // ------------------------------------------------------------------

    reg [4:0]  top_row_r;
    reg [11:0] cursor_r;
    reg [14:0] led_r;
    reg [31:0] dbg_r;

    // 键盘 FIFO: 64 项, 容纳串口一次粘贴的一串字符; 队首不出队, 写弹出寄存器才出队
    localparam integer KFIFO_DEPTH = 64;
    reg [7:0]  kfifo [0:KFIFO_DEPTH-1];
    reg [5:0]  kfifo_wptr, kfifo_rptr;
    reg        kbd_overflow;

    wire kbd_valid = (kfifo_wptr != kfifo_rptr);
    wire kbd_full  = ((kfifo_wptr + 6'd1) == kfifo_rptr);
    wire kbd_accept = kbd_push && ~kbd_flush && (~kbd_full | kbd_pop);

    // 串口控制寄存器与粘滞标志
    reg        uart_en;
    reg [7:0]  uart_rx_byte;
    reg        uart_rx_seen;
    reg        uart_rx_fe_st;
    reg        uart_tx_push_r;
    reg [7:0]  uart_tx_data_r;
    reg        uart_tx_flush_r;

    assign uart_console_enable = uart_en;
    assign uart_tx_push        = uart_tx_push_r;
    assign uart_tx_data        = uart_tx_data_r;
    assign uart_tx_flush       = uart_tx_flush_r;

    initial begin
        top_row_r    = 5'd0;
        cursor_r     = 12'd0;
        led_r        = 15'd0;
        dbg_r        = 32'd0;
        kfifo_wptr   = 6'd0;
        kfifo_rptr   = 6'd0;
        kbd_overflow = 1'b0;
        uart_en         = 1'b1;
        uart_rx_byte    = 8'd0;
        uart_rx_seen    = 1'b0;
        uart_rx_fe_st   = 1'b0;
        uart_tx_push_r  = 1'b0;
        uart_tx_data_r  = 8'd0;
        uart_tx_flush_r = 1'b0;
    end

    always @(negedge clk) begin
        // 发送脉冲和清空脉冲都是单周期
        uart_tx_push_r  <= 1'b0;
        uart_tx_flush_r <= 1'b0;

        if (reset) begin
            top_row_r    <= 5'd0;
            cursor_r     <= 12'd0;
            led_r        <= 15'd0;
            dbg_r        <= 32'd0;
            kfifo_wptr   <= 6'd0;
            kfifo_rptr   <= 6'd0;
            kbd_overflow <= 1'b0;
            uart_en         <= 1'b1;
            uart_rx_byte    <= 8'd0;
            uart_rx_seen    <= 1'b0;
            uart_rx_fe_st   <= 1'b0;
            uart_tx_data_r  <= 8'd0;
        end else begin
            if (wr_top) top_row_r <= datain[4:0];
            if (wr_cur) cursor_r  <= datain[11:0];
            if (wr_led) led_r     <= datain[14:0];
            if (wr_dbg) dbg_r     <= datain;

            // 串口数据寄存器: 写低 8 位发送; 读低 8 位是最近收到的原始字节
            if (wr_uart_dat) begin
                uart_tx_push_r <= 1'b1;
                uart_tx_data_r <= datain[7:0];
            end

            // 控制寄存器 bit0 使能, bit1 清空发送 FIFO, bit2 清粘滞标志
            if (wr_uart_ctl) begin
                uart_en <= datain[0];
                if (datain[1])
                    uart_tx_flush_r <= 1'b1;
                if (datain[2]) begin
                    uart_rx_seen    <= 1'b0;
                    uart_rx_fe_st   <= 1'b0;
                    kbd_overflow    <= 1'b0;
                end
            end

            // 键盘 FIFO: 加载器拉高 kbd_flush 时清空并暂停写入
            if (kbd_flush) begin
                kfifo_wptr   <= 6'd0;
                kfifo_rptr   <= 6'd0;
                kbd_overflow <= 1'b0;
            end else begin
                if (kbd_accept) begin
                    kfifo[kfifo_wptr] <= kbd_ch;
                    kfifo_wptr        <= kfifo_wptr + 6'd1;
                end

                if (kbd_push && kbd_full && ~kbd_pop)
                    kbd_overflow <= 1'b1;

                if (kbd_pop && kbd_valid)
                    kfifo_rptr <= kfifo_rptr + 6'd1;
            end

            // 接收字节与粘滞标志
            if (uart_rx_valid) begin
                uart_rx_byte <= uart_rx_data;
                uart_rx_seen <= 1'b1;
            end
            if (uart_rx_frame_error)
                uart_rx_fe_st <= 1'b1;
        end
    end

    assign top_row = top_row_r;
    assign cursor  = cursor_r;
    assign led     = led_r;
    assign dbg     = dbg_r;

    // ------------------------------------------------------------------
    // 读数据选择
    // ------------------------------------------------------------------

    always @(*) begin
        dataout = 32'b0;
        if (sel_dmem)
            dataout = dmem_rdata;
        else if (sel_char)
            dataout = {24'b0, charmem[addr[11:0]]};
        else begin
            case (addr)
                ADDR_VGA_TOP: dataout = {27'b0, top_row_r};
                ADDR_CURSOR:  dataout = {20'b0, cursor_r};
                ADDR_KBD_DAT: dataout = {24'b0, kfifo[kfifo_rptr]};
                ADDR_KBD_ST:  dataout = {30'b0, kbd_overflow, kbd_valid};
                ADDR_TIMER:   dataout = ms_cnt;
                ADDR_SW:      dataout = {16'b0, sw};
                ADDR_DBG:     dataout = dbg_r;
                ADDR_UART_DAT:dataout = {24'b0, uart_rx_byte};
                ADDR_UART_ST: dataout = {27'b0, uart_rx_seen, uart_rx_fe_st,
                                         kbd_overflow, uart_tx_full, kbd_valid};
                ADDR_UART_CT: dataout = {31'b0, uart_en};
                default:      dataout = 32'b0;
            endcase
        end
    end

endmodule


// ----------------------------------------------------------------------
// PS/2 键盘接收: 11 位帧同步, 奇校验, 8 项扫描码 FIFO
// 帧格式: 起始位 0, 8 位数据 LSB 在前, 奇校验位, 停止位 1
// ----------------------------------------------------------------------
module ps2_keyboard(
    input  wire        clk,
    input  wire        clrn,
    input  wire        ps2_clk,
    input  wire        ps2_data,
    input  wire        nextdata_n,   // 低电平弹出队首
    output wire [7:0]  data,
    output reg         ready,
    output reg         overflow
);

    reg [9:0] buffer;
    reg [7:0] fifo [7:0];
    reg [2:0] w_ptr, r_ptr;
    reg [3:0] count;
    reg [2:0] ps2_clk_sync;

    always @(posedge clk)
        ps2_clk_sync <= {ps2_clk_sync[1:0], ps2_clk};

    // PS/2 时钟的下降沿采样数据
    wire sampling = ps2_clk_sync[2] & ~ps2_clk_sync[1];

    initial begin
        buffer   = 10'd0;
        w_ptr    = 3'd0;
        r_ptr    = 3'd0;
        count    = 4'd0;
        ready    = 1'b0;
        overflow = 1'b0;
    end

    always @(posedge clk) begin
        if (clrn == 0) begin
            count    <= 0;
            w_ptr    <= 0;
            r_ptr    <= 0;
            overflow <= 0;
            ready    <= 0;
        end else begin
            if (ready) begin
                if (nextdata_n == 1'b0) begin
                    r_ptr <= r_ptr + 3'b1;
                    if (w_ptr == (r_ptr + 1'b1))
                        ready <= 1'b0;
                end
            end
            if (sampling) begin
                if (count == 4'd10) begin
                    if ((buffer[0] == 0) && (ps2_data) && (^buffer[9:1])) begin
                        fifo[w_ptr] <= buffer[8:1];
                        w_ptr <= w_ptr + 3'b1;
                        ready <= 1'b1;
                        overflow <= overflow | (r_ptr == (w_ptr + 3'b1));
                    end
                    count <= 0;
                end else begin
                    buffer[count] <= ps2_data;
                    count <= count + 3'b1;
                end
            end
        end
    end

    assign data = fifo[r_ptr];

endmodule


// ----------------------------------------------------------------------
// 扫描码解析: 处理 F0 断码与 E0 扩展码, Shift 大小写, Ctrl 组合键, 输出 ASCII
// Enter -> 0x0A, Backspace -> 0x08, Tab -> 0x09
// 扩展键送出控制码: Up 0x11, Down 0x12, Right 0x13, Left 0x14,
//                   Home 0x01, End 0x05, Delete 0x7F; 其它功能键丢弃
// 按住 Ctrl 再按字母送出 0x80 | 字母序号, 例如 Ctrl+L 是 0x8C, Ctrl+C 是 0x83,
// 这样 Ctrl 组合键和 Home/End 等控制码不会撞车.
// push 为单周期脉冲, ch 同时有效
// ----------------------------------------------------------------------
module ps2_ascii(
    input  wire       clk,
    input  wire       reset,
    input  wire       ps2_clk,
    input  wire       ps2_data,
    output reg        push,
    output reg  [7:0] ch,
    output wire       shift,
    output wire       ready,
    output wire       overflow
);

    // 扫描码转 ASCII, 带 Shift 大小写与符号变体
    function [7:0] ascii_of;
        input [7:0] code;
        input       sh;
        begin
            case (code)
                8'h1C: ascii_of = sh ? 8'h41 : 8'h61; // a A
                8'h32: ascii_of = sh ? 8'h42 : 8'h62; // b B
                8'h21: ascii_of = sh ? 8'h43 : 8'h63; // c C
                8'h23: ascii_of = sh ? 8'h44 : 8'h64; // d D
                8'h24: ascii_of = sh ? 8'h45 : 8'h65; // e E
                8'h2B: ascii_of = sh ? 8'h46 : 8'h66; // f F
                8'h34: ascii_of = sh ? 8'h47 : 8'h67; // g G
                8'h33: ascii_of = sh ? 8'h48 : 8'h68; // h H
                8'h43: ascii_of = sh ? 8'h49 : 8'h69; // i I
                8'h3B: ascii_of = sh ? 8'h4A : 8'h6A; // j J
                8'h42: ascii_of = sh ? 8'h4B : 8'h6B; // k K
                8'h4B: ascii_of = sh ? 8'h4C : 8'h6C; // l L
                8'h3A: ascii_of = sh ? 8'h4D : 8'h6D; // m M
                8'h31: ascii_of = sh ? 8'h4E : 8'h6E; // n N
                8'h44: ascii_of = sh ? 8'h4F : 8'h6F; // o O
                8'h4D: ascii_of = sh ? 8'h50 : 8'h70; // p P
                8'h15: ascii_of = sh ? 8'h51 : 8'h71; // q Q
                8'h2D: ascii_of = sh ? 8'h52 : 8'h72; // r R
                8'h1B: ascii_of = sh ? 8'h53 : 8'h73; // s S
                8'h2C: ascii_of = sh ? 8'h54 : 8'h74; // t T
                8'h3C: ascii_of = sh ? 8'h55 : 8'h75; // u U
                8'h2A: ascii_of = sh ? 8'h56 : 8'h76; // v V
                8'h1D: ascii_of = sh ? 8'h57 : 8'h77; // w W
                8'h22: ascii_of = sh ? 8'h58 : 8'h78; // x X
                8'h35: ascii_of = sh ? 8'h59 : 8'h79; // y Y
                8'h1A: ascii_of = sh ? 8'h5A : 8'h7A; // z Z
                8'h16: ascii_of = sh ? 8'h21 : 8'h31; // 1 !
                8'h1E: ascii_of = sh ? 8'h40 : 8'h32; // 2 @
                8'h26: ascii_of = sh ? 8'h23 : 8'h33; // 3 #
                8'h25: ascii_of = sh ? 8'h24 : 8'h34; // 4 $
                8'h2E: ascii_of = sh ? 8'h25 : 8'h35; // 5 %
                8'h36: ascii_of = sh ? 8'h5E : 8'h36; // 6 ^
                8'h3D: ascii_of = sh ? 8'h26 : 8'h37; // 7 &
                8'h3E: ascii_of = sh ? 8'h2A : 8'h38; // 8 *
                8'h46: ascii_of = sh ? 8'h28 : 8'h39; // 9 (
                8'h45: ascii_of = sh ? 8'h29 : 8'h30; // 0 )
                8'h0E: ascii_of = sh ? 8'h7E : 8'h60; // ` ~
                8'h4E: ascii_of = sh ? 8'h5F : 8'h2D; // - _
                8'h55: ascii_of = sh ? 8'h2B : 8'h3D; // = +
                8'h54: ascii_of = sh ? 8'h7B : 8'h5B; // [ {
                8'h5B: ascii_of = sh ? 8'h7D : 8'h5D; // ] }
                8'h5D: ascii_of = sh ? 8'h7C : 8'h5C; // \ |
                8'h4C: ascii_of = sh ? 8'h3A : 8'h3B; // ; :
                8'h52: ascii_of = sh ? 8'h22 : 8'h27; // ' "
                8'h41: ascii_of = sh ? 8'h3C : 8'h2C; // , <
                8'h49: ascii_of = sh ? 8'h3E : 8'h2E; // . >
                8'h4A: ascii_of = sh ? 8'h3F : 8'h2F; // / ?
                8'h29: ascii_of = 8'h20;              // space
                8'h5A: ascii_of = 8'h0A;              // Enter
                8'h66: ascii_of = 8'h08;              // BackSpace
                default: ascii_of = 8'h00;
            endcase
        end
    endfunction

    reg       shift_l, shift_r;
    reg       ctrl_l, ctrl_r;
    reg [1:0] kstate;
    reg       nextdata_n;
    wire [7:0] rx;

    assign shift = shift_l | shift_r;
    wire   ctrl  = ctrl_l | ctrl_r;

    ps2_keyboard u_kbd (
        .clk       (clk),
        .clrn      (~reset),
        .ps2_clk   (ps2_clk),
        .ps2_data  (ps2_data),
        .nextdata_n(nextdata_n),
        .data      (rx),
        .ready     (ready),
        .overflow  (overflow)
    );

    wire [7:0] rx_ascii = ascii_of(rx, shift);

    initial begin
        push       = 1'b0;
        ch         = 8'h00;
        shift_l    = 1'b0;
        shift_r    = 1'b0;
        ctrl_l     = 1'b0;
        ctrl_r     = 1'b0;
        kstate     = 2'd0;
        nextdata_n = 1'b1;
    end

    always @(posedge clk) begin
        push       <= 1'b0;
        nextdata_n <= 1'b1;
        if (reset) begin
            kstate  <= 2'd0;
            shift_l <= 1'b0;
            shift_r <= 1'b0;
            ctrl_l  <= 1'b0;
            ctrl_r  <= 1'b0;
        end else if (ready && nextdata_n) begin
            nextdata_n <= 1'b0;
            case (kstate)
            2'd0: begin
                case (rx)
                    8'hF0: kstate  <= 2'd1;   // 断码前缀
                    8'hE0: kstate  <= 2'd2;   // 扩展码前缀
                    8'h12: shift_l <= 1'b1;
                    8'h59: shift_r <= 1'b1;
                    8'h14: ctrl_l  <= 1'b1;
                    8'h0D: begin ch <= 8'h09; push <= 1'b1; end  // Tab
                    default: begin
                        if (rx_ascii == 8'h0A) begin
                            ch <= 8'h0A; push <= 1'b1;
                        end else if (rx_ascii == 8'h08) begin
                            ch <= 8'h08; push <= 1'b1;
                        end else if (ctrl &&
                                     (((rx_ascii >= 8'h41) && (rx_ascii <= 8'h5A)) ||
                                      ((rx_ascii >= 8'h61) && (rx_ascii <= 8'h7A)))) begin
                            // Ctrl + 字母: 0x80 加上字母序号, 88 个字母 1~26
                            ch <= 8'h80 | rx_ascii[4:0];
                            push <= 1'b1;
                        end else if (rx_ascii != 8'h00) begin
                            ch <= rx_ascii; push <= 1'b1;
                        end
                    end
                endcase
            end
            2'd1: begin
                // 通码的断码: 只处理 Shift、Ctrl 释放
                if (rx == 8'h12)      shift_l <= 1'b0;
                else if (rx == 8'h59) shift_r <= 1'b0;
                else if (rx == 8'h14) ctrl_l  <= 1'b0;
                kstate <= 2'd0;
            end
            2'd2: begin
                if (rx == 8'hF0)
                    kstate <= 2'd3;
                else begin
                    case (rx)
                        8'h59: shift_r <= 1'b1;
                        8'h14: ctrl_r  <= 1'b1;
                        8'h5A: begin ch <= 8'h0A; push <= 1'b1; end  // 小键盘 Enter
                        8'h75: begin ch <= 8'h11; push <= 1'b1; end  // Up
                        8'h72: begin ch <= 8'h12; push <= 1'b1; end  // Down
                        8'h74: begin ch <= 8'h13; push <= 1'b1; end  // Right
                        8'h6B: begin ch <= 8'h14; push <= 1'b1; end  // Left
                        8'h6C: begin ch <= 8'h01; push <= 1'b1; end  // Home
                        8'h69: begin ch <= 8'h05; push <= 1'b1; end  // End
                        8'h71: begin ch <= 8'h7F; push <= 1'b1; end  // Delete
                        default: ;
                    endcase
                    kstate <= 2'd0;
                end
            end
            2'd3: begin
                if (rx == 8'h59)      shift_r <= 1'b0;
                else if (rx == 8'h14) ctrl_r  <= 1'b0;
                kstate <= 2'd0;
            end
            endcase
        end
    end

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
    output wire       valid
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

    assign h_addr   = h_valid ? (x_cnt - 10'd145) : 10'd0;
    assign v_addr   = v_valid ? (y_cnt - 10'd36)  : 10'd0;
    assign char_col = ccol;
    assign pix_col  = cpix;

endmodule


// ----------------------------------------------------------------------
// 串口接收: 115200 8N1, 25MHz 时钟下每位 217 个周期
//
// 输入经 3 级同步, 检测起始位下降沿后启动 217 分频. 每一位在 104/108/112
// 三个偏移采样并多数表决, 抗毛刺. 起始位表决为 1 或者停止位为 0 都产生
// 单周期 frame_error; 正常帧结束时 data 有效, valid 拉高一个周期.
// ----------------------------------------------------------------------
module uart_rx #(
    parameter integer CLK_PER_BIT = 217
) (
    input  wire       clk,
    input  wire       reset,
    input  wire       rx,
    output reg  [7:0] data,
    output reg        valid,
    output reg        frame_error
);

    localparam integer T_S1  = 104;
    localparam integer T_S2  = 108;
    localparam integer T_S3  = 112;
    localparam integer T_END = CLK_PER_BIT - 1;   // 216

    reg [2:0] rx_sync;
    reg       rx_prev;

    always @(posedge clk) begin
        if (reset) begin
            rx_sync <= 3'b111;
            rx_prev <= 1'b1;
        end else begin
            rx_sync <= {rx_sync[1:0], rx};
            rx_prev <= rx_sync[2];
        end
    end

    wire rx_s  = rx_sync[2];
    wire start = rx_prev & ~rx_s;

    reg [7:0] t;          // 位内计数, 0..216
    reg [3:0] bit_idx;    // 0 起始位, 1..8 数据位, 9 停止位
    reg [7:0] sh;         // 接收移位寄存器
    reg [2:0] rx_smp;     // 三个采样点
    reg       active;

    // 多数表决: 三个采样点中至少两个为 1
    wire maj = (rx_smp[0] & rx_smp[1]) |
               (rx_smp[1] & rx_smp[2]) |
               (rx_smp[0] & rx_smp[2]);

    // 停止位在 T_S3 当拍就要判决, 此时第三个采样还没写进 rx_smp,
    // 用当前 rx_s 和已采到的两个点一起表决
    wire maj_now = (rx_smp[0] & rx_smp[1]) |
                   (rx_smp[1] & rx_s) |
                   (rx_smp[0] & rx_s);

    always @(posedge clk) begin
        valid       <= 1'b0;
        frame_error <= 1'b0;
        if (reset) begin
            t       <= 8'd0;
            bit_idx <= 4'd0;
            sh      <= 8'd0;
            rx_smp  <= 3'b000;
            active  <= 1'b0;
            data    <= 8'd0;
        end else if (!active) begin
            if (start) begin
                active  <= 1'b1;
                t       <= 8'd0;
                bit_idx <= 4'd0;
                sh      <= 8'd0;
                rx_smp  <= 3'b000;
            end
        end else begin
            if (t == T_S1)
                rx_smp[0] <= rx_s;
            else if (t == T_S2)
                rx_smp[1] <= rx_s;
            else if (t == T_S3)
                rx_smp[2] <= rx_s;

            if ((bit_idx == 4'd9) && (t == T_S3)) begin
                // 停止位在中间判决, 立即回到空闲, 给背靠背的下一个起始位
                // 留出半个位的时间去检测下降沿
                if (maj_now) begin
                    data  <= sh;
                    valid <= 1'b1;
                end else begin
                    frame_error <= 1'b1;
                end
                active <= 1'b0;
                t      <= 8'd0;
            end else if (t == T_END) begin
                t <= 8'd0;
                if (bit_idx == 4'd0) begin
                    // 起始位必须是 0, 否则是假起始
                    if (!maj) begin
                        bit_idx <= 4'd1;
                    end else begin
                        frame_error <= 1'b1;
                        active      <= 1'b0;
                    end
                    rx_smp <= 3'b000;
                end else if (bit_idx <= 4'd8) begin
                    // 数据位 LSB 在前
                    sh <= {maj, sh[7:1]};
                    if (bit_idx == 4'd8)
                        bit_idx <= 4'd9;
                    else
                        bit_idx <= bit_idx + 4'd1;
                    rx_smp <= 3'b000;
                end else begin
                    // 停止位(正常不会走到这里, 已在 T_S3 提前判决)
                    if (maj) begin
                        data  <= sh;
                        valid <= 1'b1;
                    end else begin
                        frame_error <= 1'b1;
                    end
                    active <= 1'b0;
                end
            end else begin
                t <= t + 8'd1;
            end
        end
    end

endmodule


// ----------------------------------------------------------------------
// 串口发送: 4096 字节同步 FIFO, 115200 8N1, 空闲为高
//
// 写口在上升沿入队, 读口把队首字节装进移位寄存器后按 217 个周期一位
// 发送: 起始位 0, 8 位数据 LSB 在前, 停止位 1. flush 清空 FIFO 并中止
// 当前字节, 输出立即回到高电平.
//
// 队首是组合读, 4096x8 用分布式 RAM 实现, 约 512 个 LUT, 不占 Block RAM.
// 设计里 dmem 已经占掉大部分 LUTRAM, 但加这一块仍在 7A100T 的 19000 个
// RAMD64E 以内; 如果以后 dmem 也改成 BRAM, 这里可以再改回同步读.
// ----------------------------------------------------------------------
module uart_tx #(
    parameter integer CLK_PER_BIT = 217
) (
    input  wire       clk,
    input  wire       reset,
    input  wire       flush,
    input  wire       push,
    input  wire [7:0] push_data,
    output wire       full,
    output wire       tx
);

    localparam integer FIFO_AW    = 12;
    localparam integer FIFO_DEPTH = 4096;

    reg [7:0] fifo [0:FIFO_DEPTH-1];
    reg [FIFO_AW-1:0] wptr;
    reg [FIFO_AW-1:0] rptr;
    reg [FIFO_AW:0]   count;

    reg       tx_r;
    reg [8:0] shift;
    reg [7:0] tick;
    reg [3:0] sym;
    reg       busy;

    assign full = (count == (1 << FIFO_AW));

    wire do_push = push && (count != (1 << FIFO_AW));
    wire do_read = ~busy && (count != 0);

    assign tx = tx_r;

    always @(posedge clk) begin
        if (reset) begin
            wptr  <= {FIFO_AW{1'b0}};
            rptr  <= {FIFO_AW{1'b0}};
            count <= {(FIFO_AW+1){1'b0}};
            tx_r  <= 1'b1;
            shift <= 9'h1FF;
            tick  <= 8'd0;
            sym   <= 4'd0;
            busy  <= 1'b0;
        end else if (flush) begin
            // 清空 FIFO 并中止当前字节, 线路回到空闲高电平
            wptr  <= {FIFO_AW{1'b0}};
            rptr  <= {FIFO_AW{1'b0}};
            count <= {(FIFO_AW+1){1'b0}};
            tx_r  <= 1'b1;
            tick  <= 8'd0;
            sym   <= 4'd0;
            busy  <= 1'b0;
        end else begin
            if (do_push) begin
                fifo[wptr] <= push_data;
                wptr       <= wptr + 1'b1;
            end

            if (busy) begin
                if (tick == CLK_PER_BIT - 1) begin
                    tick <= 8'd0;
                    if (sym == 4'd9) begin
                        busy <= 1'b0;
                        tx_r <= 1'b1;
                    end else begin
                        tx_r  <= shift[0];
                        shift <= {1'b1, shift[8:1]};
                        sym   <= sym + 4'd1;
                    end
                end else begin
                    tick <= tick + 8'd1;
                end
            end else if (count != 0) begin
                // 装载队首字节, 发送起始位; sh[8] 放停止位
                shift <= {1'b1, fifo[rptr]};
                rptr  <= rptr + 1'b1;
                tx_r  <= 1'b0;
                tick  <= 8'd0;
                sym   <= 4'd0;
                busy  <= 1'b1;
            end

            if (do_push && !do_read)
                count <= count + 1'b1;
            else if (!do_push && do_read)
                count <= count - 1'b1;
        end
    end

endmodule


// ----------------------------------------------------------------------
// 串口字节 -> 键盘控制码
//
// 可打印字符直接通过; 回车/换行统一成 0x0A, Backspace 0x08, Tab 0x09;
// 终端里的 Ctrl+A/C/E/L/U 映射成软件自定义的 0x81/0x83/0x85/0x8C/0x95;
// ESC [ ... 与 ESC O ... 解析成方向键/Home/End/Delete, 未知序列丢弃.
// reset 或 enable=0 清空解析状态; 状态机带字节计数, 不会卡死.
// ----------------------------------------------------------------------
module uart_keymap (
    input  wire       clk,
    input  wire       reset,
    input  wire       enable,
    input  wire [7:0] rx_data,
    input  wire       rx_valid,
    output reg        push,
    output reg  [7:0] ch
);

    localparam [1:0] K_NORM = 2'd0,
                     K_ESC  = 2'd1,
                     K_CSI  = 2'd2,
                     K_SS3  = 2'd3;

    reg [1:0] st;
    reg [3:0] esc_cnt;
    reg [3:0] param;
    reg       has_param;

    always @(posedge clk) begin
        push <= 1'b0;
        if (reset || !enable) begin
            st        <= K_NORM;
            esc_cnt   <= 4'd0;
            param     <= 4'd0;
            has_param <= 1'b0;
        end else if (rx_valid) begin
            case (st)
            K_NORM: begin
                if (rx_data == 8'h1B) begin
                    st <= K_ESC;
                end else if ((rx_data >= 8'h20) && (rx_data <= 8'h7E)) begin
                    push <= 1'b1;
                    ch   <= rx_data;
                end else begin
                    case (rx_data)
                        8'h0D, 8'h0A: begin push <= 1'b1; ch <= 8'h0A; end
                        8'h08, 8'h7F: begin push <= 1'b1; ch <= 8'h08; end
                        8'h09:        begin push <= 1'b1; ch <= 8'h09; end
                        8'h01:        begin push <= 1'b1; ch <= 8'h81; end
                        8'h03:        begin push <= 1'b1; ch <= 8'h83; end
                        8'h05:        begin push <= 1'b1; ch <= 8'h85; end
                        8'h0C:        begin push <= 1'b1; ch <= 8'h8C; end
                        8'h15:        begin push <= 1'b1; ch <= 8'h95; end
                        default: ;
                    endcase
                end
            end

            K_ESC: begin
                esc_cnt <= 4'd0;
                if (rx_data == 8'h5B) begin          // '['
                    st        <= K_CSI;
                    param     <= 4'd0;
                    has_param <= 1'b0;
                end else if (rx_data == 8'h4F) begin // 'O'
                    st <= K_SS3;
                end else begin
                    st <= K_NORM;                     // 其它 ESC 序列丢弃
                end
            end

            K_CSI: begin
                esc_cnt <= esc_cnt + 4'd1;
                if ((rx_data >= 8'h30) && (rx_data <= 8'h3F)) begin
                    // 参数区: 只记第一个数字, 后续数字/分号忽略
                    if (!has_param && (rx_data >= 8'h30) && (rx_data <= 8'h39)) begin
                        param     <= rx_data[3:0];
                        has_param <= 1'b1;
                    end
                end else if (rx_data == 8'h41) begin  // A Up
                    push <= 1'b1; ch <= 8'h11; st <= K_NORM;
                end else if (rx_data == 8'h42) begin  // B Down
                    push <= 1'b1; ch <= 8'h12; st <= K_NORM;
                end else if (rx_data == 8'h43) begin  // C Right
                    push <= 1'b1; ch <= 8'h13; st <= K_NORM;
                end else if (rx_data == 8'h44) begin  // D Left
                    push <= 1'b1; ch <= 8'h14; st <= K_NORM;
                end else if (rx_data == 8'h48) begin  // H Home
                    push <= 1'b1; ch <= 8'h01; st <= K_NORM;
                end else if (rx_data == 8'h46) begin  // F End
                    push <= 1'b1; ch <= 8'h05; st <= K_NORM;
                end else if (rx_data == 8'h7E) begin  // '~'
                    if ((param == 4'd1) || (param == 4'd7))
                        begin push <= 1'b1; ch <= 8'h01; end
                    else if ((param == 4'd4) || (param == 4'd8))
                        begin push <= 1'b1; ch <= 8'h05; end
                    else if (param == 4'd3)
                        begin push <= 1'b1; ch <= 8'h7F; end
                    else
                        push <= 1'b0;
                    st <= K_NORM;
                end else if (rx_data >= 8'h40) begin  // 其它结束字节, 丢弃
                    st <= K_NORM;
                end else if (esc_cnt >= 4'd6) begin
                    st <= K_NORM;                     // 防止卡死
                end else begin
                    // 中间字节/空格, 继续等结束字节
                end
            end

            K_SS3: begin
                case (rx_data)
                    8'h41: begin push <= 1'b1; ch <= 8'h11; end  // A Up
                    8'h42: begin push <= 1'b1; ch <= 8'h12; end  // B Down
                    8'h43: begin push <= 1'b1; ch <= 8'h13; end  // C Right
                    8'h44: begin push <= 1'b1; ch <= 8'h14; end  // D Left
                    8'h48: begin push <= 1'b1; ch <= 8'h01; end  // H Home
                    8'h46: begin push <= 1'b1; ch <= 8'h05; end  // F End
                    default: ;
                endcase
                st <= K_NORM;
            end

            default: st <= K_NORM;
            endcase
        end
    end

endmodule


// ----------------------------------------------------------------------
// 串口硬件加载器
//
// 在 negedge cpu_clk 上运行, 地址/数据/写使能更新后保持一个完整周期.
// imem 和 dmem 都在上升沿写, 加载器信号在上升沿已经稳定; 加载期间 CPU
// 被复位, 不会和 CPU 的访问冲突. 正常模式下监听原始串口的 ESC L;
// 进入后拉高 cpu_hold 复位 CPU, 清空发送和键盘 FIFO, 然后按行接收:
//   #I / #D        选择指令/数据存储器
//   #C             清零当前存储器
//   @XXXXXXXX      设置字地址
//   XXXXXXXX       写一个 32 位字, 地址加一
//   #R             释放 CPU, 从 0 开始运行
// 每个命令回一个简短应答, 非法字符回 "?". 应答按字节写入发送 FIFO.
// ----------------------------------------------------------------------
module uart_loader (
    input  wire        clk,
    input  wire        reset,
    input  wire [7:0]  rx_data,
    input  wire        rx_valid,
    input  wire        tx_full,
    output wire        tx_push,
    output wire [7:0]  tx_data,
    output wire        tx_flush,
    output wire        cpu_hold,
    output wire        kbd_flush,
    output wire        ld_we_imem,
    output wire        ld_we_dmem,
    output wire [14:0] ld_addr,
    output wire [31:0] ld_data
);

    localparam [2:0] P_IDLE = 3'd0,
                     P_HASH = 3'd1,
                     P_AT   = 3'd2,
                     P_WORD = 3'd3;

    localparam [2:0] MSG_NONE   = 3'd0,
                     MSG_BANNER = 3'd1,
                     MSG_I      = 3'd2,
                     MSG_D      = 3'd3,
                     MSG_C      = 3'd4,
                     MSG_OK     = 3'd5,
                     MSG_Q      = 3'd6;

    // ------------------------------------------------------------------
    // 十六进制字符
    // ------------------------------------------------------------------
    function is_hex;
        input [7:0] c;
        begin
            is_hex = ((c >= 8'h30) && (c <= 8'h39)) ||
                     ((c >= 8'h41) && (c <= 8'h46)) ||
                     ((c >= 8'h61) && (c <= 8'h66));
        end
    endfunction

    function [3:0] hex_val;
        input [7:0] c;
        begin
            if (c <= 8'h39)
                hex_val = c[3:0];
            else
                hex_val = c[3:0] + 4'd9;
        end
    endfunction

    // ------------------------------------------------------------------
    // 应答消息: 返回第 pos 个字节和总长度
    // ------------------------------------------------------------------
    function [7:0] msg_char;
        input [2:0] id;
        input [3:0] pos;
        begin
            case (id)
                MSG_BANNER: case (pos)
                    4'd0: msg_char = 8'h0D;
                    4'd1: msg_char = 8'h0A;
                    4'd2: msg_char = 8'h4C;   // L
                    4'd3: msg_char = 8'h4F;   // O
                    4'd4: msg_char = 8'h41;   // A
                    4'd5: msg_char = 8'h44;   // D
                    4'd6: msg_char = 8'h45;   // E
                    4'd7: msg_char = 8'h52;   // R
                    4'd8: msg_char = 8'h0D;
                    default: msg_char = 8'h0A;
                endcase
                MSG_I: case (pos)
                    4'd0: msg_char = 8'h0D;
                    4'd1: msg_char = 8'h0A;
                    4'd2: msg_char = 8'h49;   // I
                    4'd3: msg_char = 8'h0D;
                    default: msg_char = 8'h0A;
                endcase
                MSG_D: case (pos)
                    4'd0: msg_char = 8'h0D;
                    4'd1: msg_char = 8'h0A;
                    4'd2: msg_char = 8'h44;   // D
                    4'd3: msg_char = 8'h0D;
                    default: msg_char = 8'h0A;
                endcase
                MSG_C: case (pos)
                    4'd0: msg_char = 8'h0D;
                    4'd1: msg_char = 8'h0A;
                    4'd2: msg_char = 8'h43;   // C
                    4'd3: msg_char = 8'h0D;
                    default: msg_char = 8'h0A;
                endcase
                MSG_OK: case (pos)
                    4'd0: msg_char = 8'h0D;
                    4'd1: msg_char = 8'h0A;
                    4'd2: msg_char = 8'h4F;   // O
                    4'd3: msg_char = 8'h4B;   // K
                    4'd4: msg_char = 8'h0D;
                    default: msg_char = 8'h0A;
                endcase
                default: case (pos)             // MSG_Q
                    4'd0: msg_char = 8'h0D;
                    4'd1: msg_char = 8'h0A;
                    4'd2: msg_char = 8'h3F;   // ?
                    4'd3: msg_char = 8'h0D;
                    default: msg_char = 8'h0A;
                endcase
            endcase
        end
    endfunction

    function [3:0] msg_len;
        input [2:0] id;
        begin
            case (id)
                MSG_BANNER: msg_len = 4'd10;
                MSG_OK:     msg_len = 4'd6;
                default:    msg_len = 4'd5;
            endcase
        end
    endfunction

    // ------------------------------------------------------------------
    // 状态寄存器
    // ------------------------------------------------------------------
    reg        esc_seen;
    reg [2:0]  pstate;
    reg [3:0]  nib_cnt;
    reg [31:0] hex_acc;
    reg [14:0] cur_addr;
    reg        sel_dmem;
    reg        clearing;
    reg [14:0] clear_idx;

    reg        cpu_hold_r;
    reg        ld_we_r;
    reg [14:0] ld_addr_r;
    reg [31:0] ld_data_r;

    reg        tx_push_r;
    reg [7:0]  tx_data_r;
    reg        tx_flush_r;

    reg [2:0]  msg_id;
    reg [3:0]  msg_pos;
    reg        msg_active;
    reg        pend_valid;
    reg [2:0]  pend_id;

    // 组合的本周期消息请求, 在 always 块里用阻塞赋值设置
    reg        msg_req;
    reg [2:0]  msg_req_id;

    assign tx_push  = tx_push_r;
    assign tx_data  = tx_data_r;
    assign tx_flush = tx_flush_r;
    assign cpu_hold = cpu_hold_r;
    assign kbd_flush = cpu_hold_r;
    assign ld_we_imem = ld_we_r & ~sel_dmem;
    assign ld_we_dmem = ld_we_r &  sel_dmem;
    assign ld_addr = ld_addr_r;
    assign ld_data = ld_data_r;

    // 当前选择存储器的最后一个字地址
    wire [14:0] clear_last = sel_dmem ? 15'd32767 : 15'd16383;

    always @(negedge clk) begin
        // 单周期脉冲默认值
        tx_push_r  <= 1'b0;
        tx_flush_r <= 1'b0;
        msg_req     = 1'b0;
        msg_req_id  = MSG_NONE;

        if (reset) begin
            esc_seen   <= 1'b0;
            pstate     <= P_IDLE;
            nib_cnt    <= 4'd0;
            hex_acc    <= 32'd0;
            cur_addr   <= 15'd0;
            sel_dmem   <= 1'b0;
            clearing   <= 1'b0;
            clear_idx  <= 15'd0;
            cpu_hold_r <= 1'b0;
            ld_we_r    <= 1'b0;
            ld_addr_r  <= 15'd0;
            ld_data_r  <= 32'd0;
            tx_data_r  <= 8'd0;
            msg_id     <= MSG_NONE;
            msg_pos    <= 4'd0;
            msg_active <= 1'b0;
            pend_valid <= 1'b0;
            pend_id    <= MSG_NONE;
        end else begin
            // 字写完成后, 下一个 negedge 撤销写使能, 地址数据保持
            if (ld_we_r && !clearing)
                ld_we_r <= 1'b0;

            if (!cpu_hold_r) begin
                // ---------------- 正常模式: 搜索 ESC L ----------------
                if (rx_valid) begin
                    if (esc_seen) begin
                        esc_seen <= 1'b0;
                        if ((rx_data == 8'h4C) || (rx_data == 8'h6C)) begin
                            // 进入加载模式: 复位 CPU, 清空发送和键盘 FIFO,
                            // 一周期后再启动 banner, 避免第一条被 flush 吃掉
                            cpu_hold_r <= 1'b1;
                            tx_flush_r <= 1'b1;
                            pstate     <= P_IDLE;
                            nib_cnt    <= 4'd0;
                            hex_acc    <= 32'd0;
                            cur_addr   <= 15'd0;
                            sel_dmem   <= 1'b0;
                            clearing   <= 1'b0;
                            clear_idx  <= 15'd0;
                            ld_we_r    <= 1'b0;
                            ld_addr_r  <= 15'd0;
                            ld_data_r  <= 32'd0;
                            msg_active <= 1'b0;
                            pend_valid <= 1'b1;
                            pend_id    <= MSG_BANNER;
                        end
                    end else if (rx_data == 8'h1B) begin
                        esc_seen <= 1'b1;
                    end
                end
            end else if (clearing) begin
                // ---------------- 清零存储器 ----------------
                if (clear_idx == clear_last) begin
                    clearing  <= 1'b0;
                    ld_we_r   <= 1'b0;
                    ld_addr_r <= 15'd0;
                    clear_idx <= 15'd0;
                    msg_req    = 1'b1;
                    msg_req_id = MSG_C;
                end else begin
                    clear_idx <= clear_idx + 15'd1;
                    ld_addr_r <= clear_idx + 15'd1;
                    ld_we_r   <= 1'b1;
                end
            end else if (rx_valid) begin
                // ---------------- 加载命令 ----------------
                if ((rx_data == 8'h0D) || (rx_data == 8'h0A) || (rx_data == 8'h20)) begin
                    // 忽略行结束与空格
                end else begin
                    case (pstate)
                    P_IDLE: begin
                        if (rx_data == 8'h23) begin             // '#'
                            pstate <= P_HASH;
                        end else if (rx_data == 8'h40) begin    // '@'
                            pstate  <= P_AT;
                            nib_cnt <= 4'd0;
                            hex_acc <= 32'd0;
                        end else if (is_hex(rx_data)) begin
                            pstate  <= P_WORD;
                            nib_cnt <= 4'd1;
                            hex_acc <= {28'd0, hex_val(rx_data)};
                        end else begin
                            msg_req    = 1'b1;
                            msg_req_id = MSG_Q;
                        end
                    end

                    P_HASH: begin
                        pstate <= P_IDLE;
                        if (rx_data == 8'h49) begin           // 'I'
                            sel_dmem <= 1'b0;
                            msg_req    = 1'b1;
                            msg_req_id = MSG_I;
                        end else if (rx_data == 8'h44) begin  // 'D'
                            sel_dmem <= 1'b1;
                            msg_req    = 1'b1;
                            msg_req_id = MSG_D;
                        end else if (rx_data == 8'h43) begin  // 'C'
                            clearing  <= 1'b1;
                            clear_idx <= 15'd0;
                            ld_we_r   <= 1'b1;
                            ld_addr_r <= 15'd0;
                            ld_data_r <= 32'd0;
                            nib_cnt   <= 4'd0;
                            hex_acc   <= 32'd0;
                        end else if (rx_data == 8'h52) begin  // 'R'
                            cpu_hold_r <= 1'b0;
                            ld_we_r    <= 1'b0;
                            nib_cnt    <= 4'd0;
                            hex_acc    <= 32'd0;
                            sel_dmem   <= 1'b0;
                            msg_req    = 1'b1;
                            msg_req_id = MSG_OK;
                        end else begin
                            msg_req    = 1'b1;
                            msg_req_id = MSG_Q;
                        end
                    end

                    P_AT: begin
                        if (is_hex(rx_data)) begin
                            if (nib_cnt == 4'd7) begin
                                cur_addr <= {hex_acc[10:0], hex_val(rx_data)};
                                pstate   <= P_IDLE;
                                nib_cnt  <= 4'd0;
                                hex_acc  <= 32'd0;
                            end else begin
                                hex_acc <= {hex_acc[27:0], hex_val(rx_data)};
                                nib_cnt <= nib_cnt + 4'd1;
                            end
                        end else begin
                            msg_req    = 1'b1;
                            msg_req_id = MSG_Q;
                            pstate     <= P_IDLE;
                            nib_cnt    <= 4'd0;
                            hex_acc    <= 32'd0;
                        end
                    end

                    P_WORD: begin
                        if (is_hex(rx_data)) begin
                            if (nib_cnt == 4'd7) begin
                                // 第 8 个 nibble: 写入当前地址, 地址加一
                                ld_data_r <= {hex_acc[27:0], hex_val(rx_data)};
                                ld_addr_r <= cur_addr;
                                ld_we_r   <= 1'b1;
                                cur_addr  <= cur_addr + 15'd1;
                                pstate    <= P_IDLE;
                                nib_cnt   <= 4'd0;
                                hex_acc   <= 32'd0;
                            end else begin
                                hex_acc <= {hex_acc[27:0], hex_val(rx_data)};
                                nib_cnt <= nib_cnt + 4'd1;
                            end
                        end else begin
                            msg_req    = 1'b1;
                            msg_req_id = MSG_Q;
                            pstate     <= P_IDLE;
                            nib_cnt    <= 4'd0;
                            hex_acc    <= 32'd0;
                        end
                    end

                    default: begin
                        pstate     <= P_IDLE;
                        msg_req    = 1'b1;
                        msg_req_id = MSG_Q;
                    end
                    endcase
                end
            end
        end

        // ------------------------------------------------------------------
        // 应答消息序列器: 每个 negedge 在发送 FIFO 未满时推一个字节
        // ------------------------------------------------------------------
        if (msg_active) begin
            if (!tx_full) begin
                tx_push_r <= 1'b1;
                tx_data_r <= msg_char(msg_id, msg_pos);
                if (msg_pos == (msg_len(msg_id) - 4'd1)) begin
                    if (pend_valid) begin
                        msg_id     <= pend_id;
                        msg_pos    <= 4'd0;
                        pend_valid <= 1'b0;
                    end else begin
                        msg_active <= 1'b0;
                    end
                end else begin
                    msg_pos <= msg_pos + 4'd1;
                end
            end
        end else if (pend_valid) begin
            msg_active <= 1'b1;
            msg_id     <= pend_id;
            msg_pos    <= 4'd0;
            pend_valid <= 1'b0;
        end else if (msg_req) begin
            msg_active <= 1'b1;
            msg_id     <= msg_req_id;
            msg_pos    <= 4'd0;
        end

        // 当前消息未发完时到达的新请求排到下一个
        if (msg_req && msg_active) begin
            pend_valid <= 1'b1;
            pend_id    <= msg_req_id;
        end
    end

endmodule
