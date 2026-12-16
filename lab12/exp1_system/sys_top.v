`timescale 1ns / 1ps

// sys_top.v : lab12 计算机系统上板顶层
//
// 顶层只做连线: 时钟分频、复位、CPU、存储器、外设总线、VGA 与键盘、串口.
// 上板把这些文件全部加入 Vivado 工程:
//
//   sys_top.v      顶层连线、指令 BRAM、毫秒定时器、数码管扫描
//   rv32ip.v       RV32IM 五段流水线 CPU, 带机器模式 CSR、异常与中断
//   sys_bus.v      数据存储器、总线译码、字符显存写口、键盘 FIFO、外设寄存器、
//                  鼠标寄存器与中断控制器
//   sys_video.v    VGA 时序、字符显存与字模、图形帧缓冲与调色板
//   sys_gpu.v      GPU 命令 FIFO、顶点变换、Z-buffer、兔子模型、RGB444 双缓冲与扫描输出
//   sys_keyboard.v PS/2 帧接收与扫描码转 ASCII
//   sys_serial.v   串口收发、字节转键盘码、串口鼠标包解析、硬件加载器
//   sys_audio.v    双通道正弦波、包络与 8 位 PWM 音频
//
// 数据文件: main.hex 指令初始化, main_d.hex 数据初始化, vga_font.txt 字模,
// sine256.hex 正弦表, bunny_vtx.hex 兔子顶点, bunny_tri.hex 兔子三角形.
// 这些文件也要加入工程, 顶层设为 sys_top. $readmemh 的默认路径是相对的,
// Vivado 找不到时用下面的六个字符串参数改成绝对路径.
//
// 板上操作:
//   CPU_RESETN 或 BTNC 复位, 复位后屏幕清空并显示提示符
//   键盘接 USB HID 口, VGA 接显示器, 分辨率 640x480@60Hz
//   LED[15]    系统心跳, 约 1Hz 闪烁; LED[14:0] 为软件写 0x0060_0000 的值
//   AN/HEX     八位数码管显示调试寄存器 0x0060_0004; SW[15]=1 时显示毫秒计数
//
// 内存映射 (CPU 数据地址):
//   0x0010_0000  64KB   数据存储器, 16K 字, 支持 sb/sh/sw
//   0x0020_0000  4KB    字符显存, 32 行 x 128 列, 按字节写
//   0x0021_0000         显示起始行 top_row, 写
//   0x0021_0004         光标位置 {物理行[4:0], 列[6:0]}, 写
//   0x0030_0000         键盘数据, 低 8 位 ASCII, 读不出队
//   0x0030_0004         键盘状态: bit0 有数据, bit1 溢出
//   0x0030_0008         键盘弹出, 写任意值出队
//   0x0030_0010         鼠标累计 dx, 16 位有符号, 只读
//   0x0030_0014         鼠标累计 dy, 16 位有符号, 只读
//   0x0030_0018         鼠标按键 {29'b0, btn}
//   0x0030_001C         鼠标状态: bit0 有待处理事件
//   0x0030_0020         鼠标应答, 写任意值清零位移并清待处理位
//   0x0040_0000         毫秒定时器, 只读
//   0x0050_0000         拨动开关 SW[15:0], 只读
//   0x0060_0000         LED[14:0], 写
//   0x0060_0004         数码管调试值, 写
//   0x0070_0000         串口数据, 写低 8 位发送, 读低 8 位是最近收到的原始字节
//   0x0070_0004         串口状态: bit0 键盘有数据, bit1 发送满, bit2 键盘溢出,
//                       bit3 接收帧错误(粘滞), bit4 收到过字节(粘滞)
//   0x0070_0008         串口控制
//   0x0080_0000         音频控制: bit0 使能, bit1 通道 0, bit2 通道 1, bit[15:8] 音量
//   0x0080_0004         音频通道 0 相位步长
//   0x0080_0008         音频通道 1 相位步长
//   0x0080_000C         音频状态: {env1, env0}, 只读
//   0x00A0_0000         图形控制: bit0 图形模式, bit1 清屏(自清), bit[15:8] 调色板地址
//   0x00A0_0004         调色板数据, 低 12 位 RGB444
//   0x00A0_0008         图形状态: bit0 清屏忙, bit1 场消隐
//   0x00B0_0000         图形帧缓冲 320x240, 每像素一字节, 地址 y*320 + x
//   0x00D0_0000         中断挂起: bit0 定时器(粘滞), bit1 键盘(电平),
//                       bit2 鼠标(电平), bit3 串口(粘滞), 只读
//   0x00D0_0004         中断屏蔽, 写
//   0x00D0_0008         中断应答, 写 1 清定时器/串口的粘滞位
//   0x00E0_0000         GPU 命令字, 高 8 位 opcode
//   0x00E0_0004         GPU 状态: bit0 命令 FIFO 满, bit1 忙碌, bit2 帧结束
//   0x00E0_0008         GPU fence 帧号, 写目标, 读到已完成
//   0x00E0_000C         GPU 统计项编号
//   0x00E0_0010         GPU 统计值
//   0x00E0_0014         GPU 场同步计数
//   0x00E0_0018         GPU 上一帧忙碌周期数, 100MHz
//   0x00E0_001C         GPU 控制: bit0 显示使能
//
// 机器外部中断 = |(挂起 & 屏蔽), 接 CPU 的 irq_ext. 定时器每 1ms 产生一个
// 挂起位, 键盘和鼠标是电平, 由 FIFO 出队和 MOUSE_ACK 清除.
//
// 串口 115200 8N1, 接 J6 USB-UART. 硬件加载器一直监听原始串口, 收到 ESC L
// 就复位 CPU 并接管指令/数据存储器写端口, 协议见 sys_serial.v 的注释.
//
// 时钟: 100MHz 四分频, CPU 与 VGA 都用 25MHz, GPU 直接用 100MHz.
// 字符显存读写都在 pclk 域, 读出组合取数, 字模输出后寄存三级; 图形和 GPU
// 扫描通路同步补拍, 像素通路统一延迟三拍.
//
// 时序约定与 lab10 相同: CPU 在时钟上升沿读指令/读数据存储器/写寄存器堆,
// 下降沿更新 PC 和段寄存器并写数据存储器. 外设寄存器写在下降沿, 读是组合的.

module sys_top #(
    parameter integer POR_BITS  = 19,   // 上电复位计数位宽, 计数到 2^18 约 2.6ms
    parameter integer SCAN_BITS = 15,   // 数码管扫描分频
    parameter integer AUD_DEFAULT_VOL = 32, // 音频复位默认音量 0-255
    // $readmemh 的初始化文件. 默认用相对路径, iverilog 在 exp1_system 目录下运行.
    // Vivado 在工程目录下综合时找不到相对路径, 可以在综合设置的
    // Generics/Parameters 里把这七个参数改成绝对路径, 例如
    //   MAIN_HEX_FILE   = "D:/Code/vivado/lab12/main.hex"
    //   MAIN_D_HEX_FILE = "D:/Code/vivado/lab12/main_d.hex"
    //   FONT_FILE       = "D:/Code/vivado/lab12/vga_font.txt"
    //   SINE_FILE       = "D:/Code/vivado/lab12/sine256.hex"
    //   VTX_FILE        = "D:/Code/vivado/lab12/bunny_vtx.hex"
    //   TRI_FILE        = "D:/Code/vivado/lab12/bunny_tri.hex"
    //   TEX_FILE        = "D:/Code/vivado/lab12/tex_atlas.hex"
    // Verilog 字符串里用正斜杠, 不要用反斜杠.
    parameter [8*255:0] MAIN_HEX_FILE   = "main.hex",
    parameter [8*255:0] MAIN_D_HEX_FILE = "main_d.hex",
    parameter [8*255:0] FONT_FILE       = "vga_font.txt",
    parameter [8*255:0] SINE_FILE       = "sine256.hex",
    parameter [8*255:0] VTX_FILE        = "bunny_vtx.hex",
    parameter [8*255:0] TRI_FILE        = "bunny_tri.hex",
    parameter [8*255:0] TEX_FILE        = "tex_atlas.hex"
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
    output wire [3:0]  VGA_B,
    output wire        AUD_PWM,       // 开漏, A11
    output wire        AUD_SD         // 放大器使能, D12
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
    // ------------------------------------------------------------------

    wire [7:0]  uart_rx_data;
    wire        uart_rx_valid;
    wire        uart_rx_fe;
    wire        uart_tx_line;
    wire        uart_tx_full;
    wire        uart_tx_push_cpu;
    wire [7:0]  uart_tx_data_cpu;
    wire        uart_tx_flush_cpu;
    wire        uart_console_enable;

    wire        uart_key_push;
    wire [7:0]  uart_key_ch;

    wire        uart_mouse_event;
    wire [2:0]  uart_mouse_btn;
    wire signed [8:0] uart_mouse_dx;
    wire signed [8:0] uart_mouse_dy;

    // 中断控制器输出, 接 CPU 的机器外部中断
    wire        irq_ext;

    wire        kbd_flush;
    wire        ld_we_imem;
    wire        ld_we_dmem;
    wire [14:0] ld_addr;
    wire [31:0] ld_data;

    sys_serial u_serial (
        .clk            (cpu_clk),
        .reset          (sys_reset_cpu_clk),
        .rx_pin         (UART_TXD_IN),
        .tx_pin         (uart_tx_line),
        .tx_push_sw     (uart_tx_push_cpu),
        .tx_data_sw     (uart_tx_data_cpu),
        .tx_flush_sw    (uart_tx_flush_cpu),
        .tx_full        (uart_tx_full),
        .rx_data        (uart_rx_data),
        .rx_valid       (uart_rx_valid),
        .rx_frame_error (uart_rx_fe),
        .key_enable     (uart_console_enable),
        .key_push       (uart_key_push),
        .key_ch         (uart_key_ch),
        .mouse_event    (uart_mouse_event),
        .mouse_btn      (uart_mouse_btn),
        .mouse_dx       (uart_mouse_dx),
        .mouse_dy       (uart_mouse_dy),
        .cpu_hold       (loader_cpu_hold),
        .kbd_flush      (kbd_flush),
        .ld_we_imem     (ld_we_imem),
        .ld_we_dmem     (ld_we_dmem),
        .ld_addr        (ld_addr),
        .ld_data        (ld_data)
    );

    assign UART_RXD_OUT = uart_tx_line;
    assign UART_RTS     = 1'b1;
    // UART_CTS 不使用, 保持未连接

    // ------------------------------------------------------------------
    // CPU 与存储器
    // ------------------------------------------------------------------

    wire [31:0] imemaddr, imemdataout;
    wire [31:0] dmemaddr, dmemdataout, dmemdatain;
    wire [2:0]  dmemop;
    wire        dmemwe;

    rv32ip u_cpu (
        .clock        (cpu_clk),
        .reset        (cpu_reset),
        .irq_ext      (irq_ext),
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
    // 加载器在上升沿通过独立写端口写入, 不干扰 CPU 的读.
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

    // 毫秒计数跨到 CPU 时钟域: ms_cnt[0] 每 1ms 翻转一次, 三级触发器同步后
    // 检测跳变, 得到 CPU 时钟域里一拍宽的 irq_timer_tick. 25MHz 采样 1ms
    // 级的慢信号余量很大, 不会漏掉沿.
    (* ASYNC_REG = "TRUE" *) reg ms_meta;
    (* ASYNC_REG = "TRUE" *) reg ms_sync1;
    reg ms_sync2;

    initial begin
        ms_meta  = 1'b0;
        ms_sync1 = 1'b0;
        ms_sync2 = 1'b0;
    end

    always @(posedge cpu_clk) begin
        ms_meta  <= ms_cnt[0];
        ms_sync1 <= ms_meta;
        ms_sync2 <= ms_sync1;
    end

    wire irq_timer_tick = ms_sync1 ^ ms_sync2;

    // ------------------------------------------------------------------
    // 键盘: PS/2 帧接收 + 扫描码转 ASCII; 串口字节也并入同一个 FIFO
    // ------------------------------------------------------------------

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

    // ------------------------------------------------------------------
    // 总线、视频与板上 I/O
    // ------------------------------------------------------------------

    wire [4:0]  top_row;
    wire [11:0] cursor;
    wire [15:0] led_reg;
    wire [31:0] dbg_value;

    // 字符显存: 总线写口 <-> 视频模块
    wire        char_we;
    wire [11:0] char_waddr;
    wire [7:0]  char_wdata;
    wire [7:0]  char_rdata;

    // 图形寄存器与帧缓冲写口
    wire        gfx_wr_ctrl, gfx_wr_pal, gfx_wr_pix;
    wire [17:0] gfx_waddr;
    wire [31:0] gfx_wdata;
    wire [2:0]  gfx_wop;
    wire [31:0] gfx_ctrl_val, gfx_pal_val, gfx_status_val;
    wire        gfx_mode;

    // GPU 命令与寄存器
    wire        gpu_cmd_wr, gpu_fence_wr, gpu_stats_wr, gpu_ctrl_wr;
    wire [31:0] gpu_cmd_data, gpu_fence_data, gpu_ctrl_data;
    wire [3:0]  gpu_stats_idx;
    wire [31:0] gpu_status_val, gpu_fence_val, gpu_stats_val;
    wire [31:0] gpu_vsync_val, gpu_frame_cycles_val, gpu_ctrl_val;
    wire [11:0] gpu_pix_rgb;
    wire        gpu_mode;
    wire [9:0]  vga_h_addr, vga_v_addr;
    wire        vga_vblank, vga_vsync_raw;

    // 音频寄存器与写口
    wire        aud_wr_ctrl, aud_wr_step0, aud_wr_step1;
    wire [31:0] aud_wdata;
    wire [31:0] aud_ctrl_val, aud_step0_val, aud_step1_val;
    wire [31:0] aud_status;

    sys_bus #(.DMEM_INIT_FILE(MAIN_D_HEX_FILE)) u_bus (
        .clk          (cpu_clk),
        .reset        (sys_reset_cpu_clk),
        .addr         (dmemaddr),
        .datain       (dmemdatain),
        .we           (dmemwe),
        .memop        (dmemop),
        .dataout      (dmemdataout),
        .char_we      (char_we),
        .char_waddr   (char_waddr),
        .char_wdata   (char_wdata),
        .char_rdata   (char_rdata),
        .gfx_wr_ctrl  (gfx_wr_ctrl),
        .gfx_wr_pal   (gfx_wr_pal),
        .gfx_wr_pix   (gfx_wr_pix),
        .gfx_waddr    (gfx_waddr),
        .gfx_wdata    (gfx_wdata),
        .gfx_wop      (gfx_wop),
        .gfx_ctrl_val (gfx_ctrl_val),
        .gfx_pal_val  (gfx_pal_val),
        .gfx_status_val(gfx_status_val),
        .gpu_cmd_wr   (gpu_cmd_wr),
        .gpu_cmd_data (gpu_cmd_data),
        .gpu_fence_wr (gpu_fence_wr),
        .gpu_fence_data(gpu_fence_data),
        .gpu_stats_wr (gpu_stats_wr),
        .gpu_stats_idx(gpu_stats_idx),
        .gpu_ctrl_wr  (gpu_ctrl_wr),
        .gpu_ctrl_data(gpu_ctrl_data),
        .gpu_status_val(gpu_status_val),
        .gpu_fence_val(gpu_fence_val),
        .gpu_stats_val(gpu_stats_val),
        .gpu_vsync_val(gpu_vsync_val),
        .gpu_frame_cycles_val(gpu_frame_cycles_val),
        .gpu_ctrl_val (gpu_ctrl_val),
        .kbd_ch       (kbd_ch),
        .kbd_push     (kbd_push),
        .kbd_flush    (kbd_flush),
        .ms_cnt       (ms_cnt),
        .irq_timer_tick(irq_timer_tick),
        .mouse_event  (uart_mouse_event),
        .mouse_btn    (uart_mouse_btn),
        .mouse_dx     (uart_mouse_dx),
        .mouse_dy     (uart_mouse_dy),
        .irq_ext      (irq_ext),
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
        .aud_wr_ctrl  (aud_wr_ctrl),
        .aud_wr_step0 (aud_wr_step0),
        .aud_wr_step1 (aud_wr_step1),
        .aud_wdata    (aud_wdata),
        .aud_ctrl_val (aud_ctrl_val),
        .aud_step0_val(aud_step0_val),
        .aud_step1_val(aud_step1_val),
        .aud_status   (aud_status),
        .ld_we_dmem   (ld_we_dmem),
        .ld_addr      (ld_addr),
        .ld_data      (ld_data)
    );

    sys_video #(.FONT_FILE(FONT_FILE)) u_video (
        .clk           (cpu_clk),
        .reset         (sys_reset_cpu_clk),
        .pclk          (pclk),
        .pclk_reset    (vga_reset),
        .char_we       (char_we),
        .char_waddr    (char_waddr),
        .char_wdata    (char_wdata),
        .char_rdata    (char_rdata),
        .top_row       (top_row),
        .cursor        (cursor),
        .gfx_wr_ctrl   (gfx_wr_ctrl),
        .gfx_wr_pal    (gfx_wr_pal),
        .gfx_wr_pix    (gfx_wr_pix),
        .gfx_waddr     (gfx_waddr),
        .gfx_wdata     (gfx_wdata),
        .gfx_wop       (gfx_wop),
        .gfx_ctrl_val  (gfx_ctrl_val),
        .gfx_pal_val   (gfx_pal_val),
        .gfx_status_val(gfx_status_val),
        .gfx_mode      (gfx_mode),
        .gpu_rgb       (gpu_pix_rgb),
        .gpu_mode      (gpu_mode),
        .vga_h_addr    (vga_h_addr),
        .vga_v_addr    (vga_v_addr),
        .vga_vblank    (vga_vblank),
        .vga_vsync     (vga_vsync_raw),
        .vga_hs        (VGA_HS),
        .vga_vs        (VGA_VS),
        .vga_r         (VGA_R),
        .vga_g         (VGA_G),
        .vga_b         (VGA_B)
    );

    sys_gpu #(
        .VTX_FILE      (VTX_FILE),
        .TRI_FILE      (TRI_FILE),
        .TEX_FILE      (TEX_FILE)
    ) u_gpu (
        .clk100        (CLK100MHZ),
        .reset100      (reset_raw),
        .pclk          (pclk),
        .pclk_reset    (vga_reset),
        .h_addr        (vga_h_addr),
        .v_addr        (vga_v_addr),
        .vsync         (vga_vsync_raw),
        .cpu_clk       (cpu_clk),
        .cpu_reset     (sys_reset_cpu_clk),
        .cmd_wr        (gpu_cmd_wr),
        .cmd_data      (gpu_cmd_data),
        .fence_wr      (gpu_fence_wr),
        .fence_data    (gpu_fence_data),
        .stats_wr      (gpu_stats_wr),
        .stats_idx     (gpu_stats_idx),
        .ctrl_wr       (gpu_ctrl_wr),
        .ctrl_data     (gpu_ctrl_data),
        .status_val    (gpu_status_val),
        .fence_val     (gpu_fence_val),
        .stats_val     (gpu_stats_val),
        .vsync_val     (gpu_vsync_val),
        .frame_cycles_val(gpu_frame_cycles_val),
        .ctrl_val      (gpu_ctrl_val),
        .pix_rgb       (gpu_pix_rgb),
        .mode          (gpu_mode)
    );

    // ------------------------------------------------------------------
    // 音频: 100MHz 域, 48kHz 采样, 390.6kHz PWM
    // ------------------------------------------------------------------

    sys_audio #(
        .SINE_FILE   (SINE_FILE),
        .DEFAULT_VOL (AUD_DEFAULT_VOL)
    ) u_audio (
        .clk       (CLK100MHZ),
        .reset     (reset_raw),
        .wr_ctrl   (aud_wr_ctrl),
        .wr_step0  (aud_wr_step0),
        .wr_step1  (aud_wr_step1),
        .wdata     (aud_wdata),
        .status    (aud_status),
        .pwm       (AUD_PWM),
        .sd        (AUD_SD)
    );

    // ------------------------------------------------------------------
    // LED 与数码管
    // ------------------------------------------------------------------

    // LED[15] 是心跳, 说明时钟和定时器在运行; 低 15 位由软件写
    assign LED = {ms_cnt[9], led_reg[14:0]};

    // 数码管显示调试值; SW[15] 置 1 时改显示毫秒计数, 便于观察系统是否在跑
    wire [31:0] disp = SW[15] ? ms_cnt : dbg_value;

    seg7 #(.SCAN_BITS(SCAN_BITS)) u_seg7 (
        .clk   (CLK100MHZ),
        .value (disp),
        .an    (AN),
        .hex   (HEX)
    );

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
// 八位数码管动态扫描
//
// Nexys A7 的数码管共阳极、低电平点亮, seg[6:0] = {G,F,E,D,C,B,A}.
// 扫描时钟取 100MHz 的 SCAN_BITS+3 位计数器高 3 位, 每位约 0.3ms,
// 八位一轮约 2.6ms, 人眼看不出闪烁. AN[n] = 0 选中第 n 位, HEX[0] 是
// 小数点, 这里始终置 1 熄灭.
// ----------------------------------------------------------------------
module seg7 #(
    parameter integer SCAN_BITS = 15
) (
    input  wire        clk,      // 100MHz
    input  wire [31:0] value,    // 待显示的数, 高位在左
    output wire [7:0]  an,
    output wire [7:0]  hex
);

    reg [SCAN_BITS+2:0] scan_cnt;
    initial scan_cnt = {(SCAN_BITS+3){1'b0}};
    always @(posedge clk)
        scan_cnt <= scan_cnt + 1'b1;

    wire [2:0] dig = scan_cnt[SCAN_BITS+2:SCAN_BITS];

    reg [3:0] nib;
    always @(*) begin
        case (dig)
            3'd0:    nib = value[3:0];
            3'd1:    nib = value[7:4];
            3'd2:    nib = value[11:8];
            3'd3:    nib = value[15:12];
            3'd4:    nib = value[19:16];
            3'd5:    nib = value[23:20];
            3'd6:    nib = value[27:24];
            default: nib = value[31:28];
        endcase
    end

    // AN[n] = 0 选中第 n 位数码管
    assign an = ~(8'b0000_0001 << dig);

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

    function [6:0] seg_code;
        input [3:0] d;
        begin
            case (d)
                4'h0:    seg_code = SEG_0;
                4'h1:    seg_code = SEG_1;
                4'h2:    seg_code = SEG_2;
                4'h3:    seg_code = SEG_3;
                4'h4:    seg_code = SEG_4;
                4'h5:    seg_code = SEG_5;
                4'h6:    seg_code = SEG_6;
                4'h7:    seg_code = SEG_7;
                4'h8:    seg_code = SEG_8;
                4'h9:    seg_code = SEG_9;
                4'hA:    seg_code = SEG_A;
                4'hB:    seg_code = SEG_B;
                4'hC:    seg_code = SEG_C;
                4'hD:    seg_code = SEG_D;
                4'hE:    seg_code = SEG_E;
                default: seg_code = SEG_F;
            endcase
        end
    endfunction

    assign hex = {seg_code(nib), 1'b1};

endmodule
