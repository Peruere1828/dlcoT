`timescale 1ns / 1ps

// ----------------------------------------------------------------------
// 数据总线译码与外设寄存器
//
// 数据存储器、字符显存、键盘 FIFO、LED/调试寄存器、串口控制寄存器、图形
// 寄存器、GPU 寄存器、鼠标寄存器、中断控制器都挂在这条总线上. 外设寄存器写在时钟下降
// 沿, 读是组合逻辑, 由 MEM 级的 dmemaddr 直接译码, 下一个下降沿被 WB 采样.
//
// 字符显存在 sys_video.v 里 (VGA 读端口和字模在一起), 这里只送写口和地址.
// 图形帧缓冲在 sys_video.v 的 sys_gfx 里, GPU 帧缓冲在 sys_gpu.v 里,
// 这里只产生写选通.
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
    // 字符显存写口
    output wire        char_we,
    output wire [11:0] char_waddr,
    output wire [7:0]  char_wdata,
    input  wire [7:0]  char_rdata,
    // 图形写口与读回值
    output wire        gfx_wr_ctrl,
    output wire        gfx_wr_pal,
    output wire        gfx_wr_pix,
    output wire [17:0] gfx_waddr,
    output wire [31:0] gfx_wdata,
    output wire [2:0]  gfx_wop,
    input  wire [31:0] gfx_ctrl_val,
    input  wire [31:0] gfx_pal_val,
    input  wire [31:0] gfx_status_val,
    // GPU 寄存器与命令 FIFO
    output wire        gpu_cmd_wr,
    output wire [31:0] gpu_cmd_data,
    output wire        gpu_fence_wr,
    output wire [31:0] gpu_fence_data,
    output wire        gpu_stats_wr,
    output wire [3:0]  gpu_stats_idx,
    output wire        gpu_ctrl_wr,
    output wire [31:0] gpu_ctrl_data,
    input  wire [31:0] gpu_status_val,
    input  wire [31:0] gpu_fence_val,
    input  wire [31:0] gpu_stats_val,
    input  wire [31:0] gpu_vsync_val,
    input  wire [31:0] gpu_frame_cycles_val,
    input  wire [31:0] gpu_ctrl_val,
    // 键盘
    input  wire [7:0]  kbd_ch,
    input  wire        kbd_push,
    input  wire        kbd_flush,
    // 定时器
    input  wire [31:0] ms_cnt,
    // 中断控制器与鼠标
    input  wire        irq_timer_tick,       // 每个毫秒一拍的脉冲
    input  wire        mouse_event,          // 收到一个完整的鼠标包
    input  wire [2:0]  mouse_btn,
    input  wire signed [8:0] mouse_dx,
    input  wire signed [8:0] mouse_dy,
    output wire        irq_ext,              // 送 CPU 的机器外部中断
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
    // 音频
    output wire        aud_wr_ctrl,
    output wire        aud_wr_step0,
    output wire        aud_wr_step1,
    output wire [31:0] aud_wdata,
    output wire [31:0] aud_ctrl_val,
    output wire [31:0] aud_step0_val,
    output wire [31:0] aud_step1_val,
    input  wire [31:0] aud_status,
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
                      ADDR_MOUSE_DX= 32'h0030_0010,
                      ADDR_MOUSE_DY= 32'h0030_0014,
                      ADDR_MOUSE_BTN=32'h0030_0018,
                      ADDR_MOUSE_ST= 32'h0030_001C,
                      ADDR_MOUSE_ACK=32'h0030_0020,
                      ADDR_TIMER   = 32'h0040_0000,
                      ADDR_SW      = 32'h0050_0000,
                      ADDR_LED     = 32'h0060_0000,
                      ADDR_DBG     = 32'h0060_0004,
                      ADDR_UART_DAT= 32'h0070_0000,
                      ADDR_UART_ST = 32'h0070_0004,
                      ADDR_UART_CT = 32'h0070_0008,
                      ADDR_AUD_CTRL= 32'h0080_0000,
                      ADDR_AUD_STEP0=32'h0080_0004,
                      ADDR_AUD_STEP1=32'h0080_0008,
                      ADDR_AUD_ST  = 32'h0080_000C,
                      ADDR_GFX_CTRL= 32'h00A0_0000,
                      ADDR_GFX_PAL = 32'h00A0_0004,
                      ADDR_GFX_ST  = 32'h00A0_0008,
                      ADDR_FB_BASE = 32'h00B0_0000,
                      ADDR_PIC_PEND= 32'h00D0_0000,
                      ADDR_PIC_MASK= 32'h00D0_0004,
                      ADDR_PIC_ACK = 32'h00D0_0008,
                      ADDR_GPU_CMD = 32'h00E0_0000,
                      ADDR_GPU_ST  = 32'h00E0_0004,
                      ADDR_GPU_FENCE=32'h00E0_0008,
                      ADDR_GPU_SIDX= 32'h00E0_000C,
                      ADDR_GPU_SDAT= 32'h00E0_0010,
                      ADDR_GPU_VSYNC=32'h00E0_0014,
                      ADDR_GPU_CYC = 32'h00E0_0018,
                      ADDR_GPU_CTRL= 32'h00E0_001C;

    localparam [31:0] FB_BYTES = 32'd76800;

    // ------------------------------------------------------------------
    // 设备选择
    // 0x0020_0000 和 0x0021_0000 的高 12 位相同, 所以显存按 addr[31:16] 区分,
    // 寄存器再按整字地址精确比较
    // ------------------------------------------------------------------

    wire sel_dmem = (addr[31:16] == 16'h0010);     // 0x0010_0000 起 64KB
    wire sel_char = (addr[31:16] == 16'h0020);     // 0x0020_0000 起 4KB
    wire sel_gfx  = (addr[31:20] == 12'h00A);      // 0x00A0_0000 起 4KB
    wire sel_fb   = (addr >= ADDR_FB_BASE) &&
                    (addr < ADDR_FB_BASE + FB_BYTES);

    wire wr_top  = we & (addr == ADDR_VGA_TOP);
    wire wr_cur  = we & (addr == ADDR_CURSOR);
    wire wr_led  = we & (addr == ADDR_LED);
    wire wr_dbg  = we & (addr == ADDR_DBG);
    wire kbd_pop = we & (addr == ADDR_KBD_POP);
    wire wr_uart_dat = we & (addr == ADDR_UART_DAT);
    wire wr_uart_ctl = we & (addr == ADDR_UART_CT);
    wire wr_aud_ctrl = we & (addr == ADDR_AUD_CTRL);
    wire wr_aud_step0= we & (addr == ADDR_AUD_STEP0);
    wire wr_aud_step1= we & (addr == ADDR_AUD_STEP1);
    wire wr_mouse_ack= we & (addr == ADDR_MOUSE_ACK);
    wire wr_pic_mask = we & (addr == ADDR_PIC_MASK);
    wire wr_pic_ack  = we & (addr == ADDR_PIC_ACK);

    assign char_we    = we & sel_char;
    assign char_waddr = addr[11:0];
    assign char_wdata = datain[7:0];

    assign gfx_wr_ctrl = we & (addr == ADDR_GFX_CTRL);
    assign gfx_wr_pal  = we & (addr == ADDR_GFX_PAL);
    assign gfx_wr_pix  = we & sel_fb;
    assign gfx_waddr   = addr[17:0];
    assign gfx_wdata   = datain;
    assign gfx_wop     = memop;

    assign gpu_cmd_wr     = we & (addr == ADDR_GPU_CMD);
    assign gpu_cmd_data   = datain;
    assign gpu_fence_wr   = we & (addr == ADDR_GPU_FENCE);
    assign gpu_fence_data = datain;
    assign gpu_stats_wr   = we & (addr == ADDR_GPU_SIDX);
    assign gpu_stats_idx  = datain[3:0];
    assign gpu_ctrl_wr    = we & (addr == ADDR_GPU_CTRL);
    assign gpu_ctrl_data  = datain;

    // 音频写口: sys_audio 在 100MHz 域自己锁存, 这里同时保留一份影子
    // 寄存器供 CPU 读回, 读回值不跨时钟域.
    assign aud_wr_ctrl  = wr_aud_ctrl;
    assign aud_wr_step0 = wr_aud_step0;
    assign aud_wr_step1 = wr_aud_step1;
    assign aud_wdata    = datain;

    // 数据存储器: 64KB, 16K 字
    wire [31:0] dmem_rdata;
    sys_dmem #(.INIT_FILE(DMEM_INIT_FILE)) u_dmem (
        .clk     (clk),
        .addr    (addr),
        .datain  (datain),
        .we      (we),
        .sel     (sel_dmem),
        .memop   (memop),
        .rdata   (dmem_rdata),
        .ld_we   (ld_we_dmem),
        .ld_addr (ld_addr),
        .ld_data (ld_data)
    );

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

    // 音频影子寄存器: 位定义与 sys_audio.v 一致
    reg [31:0] aud_ctrl_r;
    reg [31:0] aud_step0_r;
    reg [31:0] aud_step1_r;

    // ------------------------------------------------------------------
    // 鼠标寄存器与中断控制器
    //
    // 鼠标位移按 16 位有符号累加: 没有待处理事件时从新位移开始累加, 已经有
    // 待处理事件时继续往上加, 到 +-32767 饱和. 软件读 MOUSE_ACK 清零.
    // 中断控制器四个源: bit0 定时器 (粘滞), bit1 键盘 (FIFO 非空, 电平),
    // bit2 鼠标 (有待处理事件, 电平), bit3 串口 (收到字节, 粘滞).
    // ------------------------------------------------------------------
    reg signed [15:0] mouse_dx_r;
    reg signed [15:0] mouse_dy_r;
    reg [2:0]  mouse_btn_r;
    reg        mouse_pend;
    reg        pic_timer_pend;
    reg        pic_uart_pend;
    reg [31:0] pic_mask;

    // 17 位和饱和到 16 位有符号范围
    function signed [15:0] sat16;
        input signed [16:0] v;
        begin
            if (v > 17'sd32767)
                sat16 = 16'sh7fff;
            else if (v < -17'sd32768)
                sat16 = 16'sh8000;
            else
                sat16 = v[15:0];
        end
    endfunction

    wire signed [16:0] mouse_dx_sum =
        {mouse_dx_r[15], mouse_dx_r} + {{8{mouse_dx[8]}}, mouse_dx};
    wire signed [16:0] mouse_dy_sum =
        {mouse_dy_r[15], mouse_dy_r} + {{8{mouse_dy[8]}}, mouse_dy};

    // 中断挂起位: 读 PEND 没有任何副作用
    wire [31:0] pic_pend = {28'b0, pic_uart_pend, mouse_pend,
                            kbd_valid, pic_timer_pend};

    assign irq_ext = |(pic_pend & pic_mask);

    // 包络状态来自 100MHz 域, 只用于调试. 打两拍再读, 避免亚稳态.
    (* ASYNC_REG = "TRUE" *) reg [15:0] aud_st_m;
    (* ASYNC_REG = "TRUE" *) reg [15:0] aud_st_s;

    assign aud_ctrl_val  = aud_ctrl_r;
    assign aud_step0_val = aud_step0_r;
    assign aud_step1_val = aud_step1_r;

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
        aud_ctrl_r      = 32'd0;
        aud_step0_r     = 32'd0;
        aud_step1_r     = 32'd0;
        aud_st_m        = 16'd0;
        aud_st_s        = 16'd0;
        mouse_dx_r      = 16'sd0;
        mouse_dy_r      = 16'sd0;
        mouse_btn_r     = 3'd0;
        mouse_pend      = 1'b0;
        pic_timer_pend  = 1'b0;
        pic_uart_pend   = 1'b0;
        pic_mask        = 32'd0;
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
            aud_ctrl_r      <= 32'd0;
            aud_step0_r     <= 32'd0;
            aud_step1_r     <= 32'd0;
            aud_st_m        <= 16'd0;
            aud_st_s        <= 16'd0;
            mouse_dx_r      <= 16'sd0;
            mouse_dy_r      <= 16'sd0;
            mouse_btn_r     <= 3'd0;
            mouse_pend      <= 1'b0;
            pic_timer_pend  <= 1'b0;
            pic_uart_pend   <= 1'b0;
            pic_mask        <= 32'd0;
        end else begin
            aud_st_m <= aud_status[15:0];
            aud_st_s <= aud_st_m;

            if (wr_top) top_row_r <= datain[4:0];
            if (wr_cur) cursor_r  <= datain[11:0];
            if (wr_led) led_r     <= datain[14:0];
            if (wr_dbg) dbg_r     <= datain;

            // 串口数据寄存器: 写低 8 位发送; 读低 8 位是最近收到的原始字节
            if (wr_uart_dat) begin
                uart_tx_push_r <= 1'b1;
                uart_tx_data_r <= datain[7:0];
            end

            // 音频寄存器影子
            if (wr_aud_ctrl)
                aud_ctrl_r  <= datain;
            if (wr_aud_step0)
                aud_step0_r <= datain;
            if (wr_aud_step1)
                aud_step1_r <= datain;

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

            // 鼠标: 有待处理事件时累加新位移, 否则从这次位移开始
            if (mouse_event) begin
                if (mouse_pend) begin
                    mouse_dx_r <= sat16(mouse_dx_sum);
                    mouse_dy_r <= sat16(mouse_dy_sum);
                end else begin
                    mouse_dx_r <= {{7{mouse_dx[8]}}, mouse_dx};
                    mouse_dy_r <= {{7{mouse_dy[8]}}, mouse_dy};
                end
                mouse_btn_r <= mouse_btn;
                mouse_pend  <= 1'b1;
            end
            // 确认和新的鼠标包同一拍到达时保留新包, 否则会丢掉一次位移
            if (wr_mouse_ack && ~mouse_event) begin
                mouse_pend <= 1'b0;
                mouse_dx_r <= 16'sd0;
                mouse_dy_r <= 16'sd0;
            end

            // 中断控制器: 定时器和串口的挂起位粘滞, 写 ACK 的对应位清零;
            // 键盘和鼠标的挂起位是电平, 各自通过 FIFO 出队和 MOUSE_ACK 清除
            if (irq_timer_tick)
                pic_timer_pend <= 1'b1;
            if (uart_rx_valid)
                pic_uart_pend  <= 1'b1;
            if (wr_pic_mask)
                pic_mask <= datain;
            // 确认和新事件同一拍到达时保留新事件, 否则会少计一次中断
            if (wr_pic_ack) begin
                if (datain[0] && ~irq_timer_tick)
                    pic_timer_pend <= 1'b0;
                if (datain[3] && ~uart_rx_valid)
                    pic_uart_pend  <= 1'b0;
            end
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
            dataout = {24'b0, char_rdata};
        else if (sel_gfx) begin
            case (addr)
                ADDR_GFX_CTRL: dataout = gfx_ctrl_val;
                ADDR_GFX_PAL:  dataout = gfx_pal_val;
                ADDR_GFX_ST:   dataout = gfx_status_val;
                default:       dataout = 32'b0;
            endcase
        end else begin
            case (addr)
                ADDR_VGA_TOP: dataout = {27'b0, top_row_r};
                ADDR_CURSOR:  dataout = {20'b0, cursor_r};
                ADDR_KBD_DAT: dataout = {24'b0, kfifo[kfifo_rptr]};
                ADDR_KBD_ST:  dataout = {30'b0, kbd_overflow, kbd_valid};
                ADDR_MOUSE_DX:dataout = {{16{mouse_dx_r[15]}}, mouse_dx_r};
                ADDR_MOUSE_DY:dataout = {{16{mouse_dy_r[15]}}, mouse_dy_r};
                ADDR_MOUSE_BTN:dataout = {29'b0, mouse_btn_r};
                ADDR_MOUSE_ST:dataout = {31'b0, mouse_pend};
                ADDR_TIMER:   dataout = ms_cnt;
                ADDR_SW:      dataout = {16'b0, sw};
                ADDR_DBG:     dataout = dbg_r;
                ADDR_UART_DAT:dataout = {24'b0, uart_rx_byte};
                ADDR_UART_ST: dataout = {27'b0, uart_rx_seen, uart_rx_fe_st,
                                         kbd_overflow, uart_tx_full, kbd_valid};
                ADDR_UART_CT: dataout = {31'b0, uart_en};
                ADDR_AUD_CTRL:  dataout = aud_ctrl_r;
                ADDR_AUD_STEP0: dataout = aud_step0_r;
                ADDR_AUD_STEP1: dataout = aud_step1_r;
                ADDR_AUD_ST:    dataout = {16'b0, aud_st_s};
                ADDR_PIC_PEND:  dataout = pic_pend;
                ADDR_PIC_MASK:  dataout = pic_mask;
                ADDR_GPU_CMD:   dataout = 32'b0;
                ADDR_GPU_ST:    dataout = gpu_status_val;
                ADDR_GPU_FENCE: dataout = gpu_fence_val;
                ADDR_GPU_SIDX:  dataout = {28'b0, gpu_stats_idx};
                ADDR_GPU_SDAT:  dataout = gpu_stats_val;
                ADDR_GPU_VSYNC: dataout = gpu_vsync_val;
                ADDR_GPU_CYC:   dataout = gpu_frame_cycles_val;
                ADDR_GPU_CTRL:  dataout = gpu_ctrl_val;
                default:      dataout = 32'b0;
            endcase
        end
    end

endmodule


// ----------------------------------------------------------------------
// 数据存储器: 64KB, 16K 字
//
// 用 LUTRAM (ram_style = distributed) 实现, 上升沿读整字, 下降沿按 memop
// 拼出新字写回, 支持 sb/sh/sw 的字节和半字写. 加载器通过独立写端口在
// 下降沿整字写入, 优先于 CPU 的访问.
//
// 64KB 约 8K 个 RAMD64E, 加上字符显存、字模和串口 FIFO 仍在 7A100T 的
// 19000 个以内; 128KB 会超. 若以后要更大容量, 应改成 Block RAM 的
// simple dual-port 加写缓冲, 而不是继续堆 LUTRAM.
// ----------------------------------------------------------------------
module sys_dmem #(
    parameter [8*255:0] INIT_FILE = "main_d.hex"
) (
    input  wire        clk,
    input  wire [31:0] addr,
    input  wire [31:0] datain,
    input  wire        we,
    input  wire        sel,       // 地址命中数据存储器
    input  wire [2:0]  memop,
    output reg  [31:0] rdata,     // 按 memop 取出的字节/半字/整字
    input  wire        ld_we,
    input  wire [14:0] ld_addr,
    input  wire [31:0] ld_data
);

    localparam integer DMEM_WORDS = 16384;   // 64KB / 4B

    (* ram_style = "distributed" *) reg [31:0] dmem [0:DMEM_WORDS-1];

    initial begin
        $readmemh(INIT_FILE, dmem);
    end

    wire [13:0] dst_idx = addr[15:2];
    wire [1:0]  dst_off = addr[1:0];

    reg [31:0] dmem_rdword;
    always @(posedge clk)
        dmem_rdword <= dmem[dst_idx];

    // 按 memop 从整字中取出要读的字节/半字
    always @(*) begin
        case (memop)
            3'b001:  rdata = dst_off[1] ? {{16{dmem_rdword[31]}}, dmem_rdword[31:16]}
                                        : {{16{dmem_rdword[15]}}, dmem_rdword[15:0]};
            3'b101:  rdata = dst_off[1] ? {16'b0, dmem_rdword[31:16]}
                                        : {16'b0, dmem_rdword[15:0]};
            3'b000:  rdata = (dst_off == 2'd0) ? {{24{dmem_rdword[7]}},  dmem_rdword[7:0]}
                            : (dst_off == 2'd1) ? {{24{dmem_rdword[15]}}, dmem_rdword[15:8]}
                            : (dst_off == 2'd2) ? {{24{dmem_rdword[23]}}, dmem_rdword[23:16]}
                                                : {{24{dmem_rdword[31]}}, dmem_rdword[31:24]};
            3'b100:  rdata = (dst_off == 2'd0) ? {24'b0, dmem_rdword[7:0]}
                            : (dst_off == 2'd1) ? {24'b0, dmem_rdword[15:8]}
                            : (dst_off == 2'd2) ? {24'b0, dmem_rdword[23:16]}
                                                : {24'b0, dmem_rdword[31:24]};
            default: rdata = dmem_rdword;
        endcase
    end

    // 把新数据拼进整字
    reg [31:0] dmem_wdata;
    always @(*) begin
        case (memop)
            3'b001, 3'b101:
                dmem_wdata = dst_off[1] ? {datain[15:0], dmem_rdword[15:0]}
                                        : {dmem_rdword[31:16], datain[15:0]};
            3'b000, 3'b100:
                dmem_wdata = (dst_off == 2'd0) ? {dmem_rdword[31:8],  datain[7:0]}
                           : (dst_off == 2'd1) ? {dmem_rdword[31:16], datain[7:0], dmem_rdword[7:0]}
                           : (dst_off == 2'd2) ? {dmem_rdword[31:24], datain[7:0], dmem_rdword[15:0]}
                                               : {datain[7:0], dmem_rdword[23:0]};
            default: dmem_wdata = datain;
        endcase
    end

    // 加载器写端口优先; CPU 的 sb/sh/sw 读改写照旧
    always @(negedge clk)
        if (ld_we)
            dmem[ld_addr[13:0]] <= ld_data;
        else if (we && sel)
            dmem[dst_idx] <= dmem_wdata;

endmodule
