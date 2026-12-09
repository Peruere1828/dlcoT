`timescale 1ns / 1ps

// ----------------------------------------------------------------------
// 串口: 收发、字节到键盘控制码、串口鼠标、硬件加载器
//
// 115200 8N1, 接 J6 USB-UART. 接收字节一方面给软件读状态, 一方面经
// uart_keymap 转成键盘字节并入键盘 FIFO; 写口进 4096 字节发送 FIFO.
// 串口鼠标的六字节包由 uart_mouse 单独解析, 不进入键盘 FIFO.
// 加载器一直监听原始串口, 收到 ESC L 就复位 CPU 并接管存储器写端口.
//
// 全部逻辑在 25MHz 的 cpu_clk 上: 位周期 25MHz/115200 = 217.01 个时钟,
// 取 217, 帧误差不到千分之一位.
// ----------------------------------------------------------------------
module sys_serial (
    input  wire        clk,
    input  wire        reset,
    input  wire        rx_pin,        // PC -> FPGA
    output wire        tx_pin,        // FPGA -> PC
    // 软件发送口
    input  wire        tx_push_sw,
    input  wire [7:0]  tx_data_sw,
    input  wire        tx_flush_sw,
    output wire        tx_full,
    // 原始接收字节, 供软件读状态
    output wire [7:0]  rx_data,
    output wire        rx_valid,
    output wire        rx_frame_error,
    // 串口字节并入键盘 FIFO
    input  wire        key_enable,
    output wire        key_push,
    output wire [7:0]  key_ch,
    // 串口鼠标 (xterm 的 1B 5B 4D btn dx dy 六字节包)
    output wire        mouse_event,
    output wire [2:0]  mouse_btn,
    output wire signed [8:0] mouse_dx,
    output wire signed [8:0] mouse_dy,
    // 硬件加载器
    output wire        cpu_hold,
    output wire        kbd_flush,
    output wire        ld_we_imem,
    output wire        ld_we_dmem,
    output wire [14:0] ld_addr,
    output wire [31:0] ld_data
);

    wire        uart_tx_line;
    wire        ld_tx_push;
    wire [7:0]  ld_tx_data;
    wire        ld_tx_flush;
    wire        mouse_swallow;

    uart_rx u_uart_rx (
        .clk         (clk),
        .reset       (reset),
        .rx          (rx_pin),
        .data        (rx_data),
        .valid       (rx_valid),
        .frame_error (rx_frame_error)
    );

    uart_tx u_uart_tx (
        .clk       (clk),
        .reset     (reset),
        .flush     (ld_tx_flush | tx_flush_sw),
        .push      (ld_tx_push | tx_push_sw),
        .push_data (ld_tx_push ? ld_tx_data : tx_data_sw),
        .full      (tx_full),
        .tx        (uart_tx_line)
    );

    assign tx_pin = uart_tx_line;

    // 鼠标包里的 payload 字节不能进键盘 FIFO (1B 5B 4D 这三个前缀可以
    // 照常送进去: ESC [ M 在键映射里本来就是一个被丢弃的完整序列)
    uart_mouse u_mouse (
        .clk      (clk),
        .reset    (reset),
        .enable   (~cpu_hold),
        .rx_data  (rx_data),
        .rx_valid (rx_valid),
        .swallow  (mouse_swallow),
        .evt      (mouse_event),
        .btn      (mouse_btn),
        .dx       (mouse_dx),
        .dy       (mouse_dy)
    );

    // 加载器占着 CPU 时不把串口字节并入键盘
    uart_keymap u_keymap (
        .clk      (clk),
        .reset    (reset),
        .enable   (key_enable & ~cpu_hold),
        .rx_data  (rx_data),
        .rx_valid (rx_valid & ~mouse_swallow),
        .push     (key_push),
        .ch       (key_ch)
    );

    uart_loader u_loader (
        .clk         (clk),
        .reset       (reset),
        .rx_data     (rx_data),
        .rx_valid    (rx_valid),
        .tx_full     (tx_full),
        .tx_push     (ld_tx_push),
        .tx_data     (ld_tx_data),
        .tx_flush    (ld_tx_flush),
        .cpu_hold    (cpu_hold),
        .kbd_flush   (kbd_flush),
        .ld_we_imem  (ld_we_imem),
        .ld_we_dmem  (ld_we_dmem),
        .ld_addr     (ld_addr),
        .ld_data     (ld_data)
    );

endmodule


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
// 串口鼠标: xterm 在鼠标上报模式下发送六字节包
//
//   1B 5B 4D btn dx dy
//
// btn 的 bit0/bit1/bit2 是左/右/中键, dx/dy 是二进制补码的一字节位移.
//
// 只有确认了 1B 5B 4D 这个前缀才开始吞字节, 所以 ESC [ A 这类方向键序列
// 完全不受影响. 前缀三个字节照常送进 uart_keymap: ESC [ M 在键映射里本来
// 就是"不认识的转义序列", 不产生字符, 但能把状态机带回正常态. 真正要挡住
// 的是后面三个 payload 字节, swallow 在这一拍组合地给出, 键映射看不到它们.
//
// 加载器占用 CPU (cpu_hold) 期间状态机保持在空闲, 鼠标包被丢弃且不产生
// 事件, 避免鼠标字节把加载器的十六进制解析搞乱.
// ----------------------------------------------------------------------
module uart_mouse (
    input  wire       clk,
    input  wire       reset,
    input  wire       enable,
    input  wire [7:0] rx_data,
    input  wire       rx_valid,
    output wire       swallow,     // 本拍的字节是鼠标包 payload
    output reg        evt,         // 第 6 个字节到达, 单周期脉冲
    output reg  [2:0] btn,
    output reg signed [8:0] dx,
    output reg signed [8:0] dy
);

    localparam [1:0] M_IDLE = 2'd0,
                     M_ESC  = 2'd1,
                     M_CSI  = 2'd2,
                     M_PAY  = 2'd3;

    reg [1:0] st;
    reg [1:0] pay_cnt;
    reg [7:0] btn_b;
    reg [7:0] dx_b;
    reg [7:0] dy_b;

    // payload 字节要和 rx_valid 同一拍屏蔽, 所以用组合输出
    assign swallow = (st == M_PAY);

    initial begin
        st      = M_IDLE;
        pay_cnt = 2'd0;
        btn_b   = 8'd0;
        dx_b    = 8'd0;
        dy_b    = 8'd0;
        evt     = 1'b0;
        btn     = 3'd0;
        dx      = 9'sd0;
        dy      = 9'sd0;
    end

    always @(posedge clk) begin
        evt   <= 1'b0;
        if (reset || !enable) begin
            st      <= M_IDLE;
            pay_cnt <= 2'd0;
            btn_b   <= 8'd0;
            dx_b    <= 8'd0;
            dy_b    <= 8'd0;
        end else if (rx_valid) begin
            case (st)
                M_IDLE: begin
                    if (rx_data == 8'h1B)
                        st <= M_ESC;
                    else
                        st <= M_IDLE;
                end
                M_ESC: begin
                    if (rx_data == 8'h5B)
                        st <= M_CSI;
                    else
                        st <= M_IDLE;
                end
                M_CSI: begin
                    if (rx_data == 8'h4D) begin
                        st      <= M_PAY;
                        pay_cnt <= 2'd0;
                    end else begin
                        st <= M_IDLE;
                    end
                end
                M_PAY: begin
                    case (pay_cnt)
                        2'd0: btn_b <= rx_data;
                        2'd1: dx_b  <= rx_data;
                        default: dy_b <= rx_data;
                    endcase
                    if (pay_cnt == 2'd2) begin
                        // 第 6 个字节: 本拍就把按键和位移送出去
                        st      <= M_IDLE;
                        pay_cnt <= 2'd0;
                        evt     <= 1'b1;
                        btn     <= btn_b[2:0];
                        dx      <= {dx_b[7], dx_b};
                        dy      <= {rx_data[7], rx_data};
                    end else begin
                        pay_cnt <= pay_cnt + 2'd1;
                    end
                end
                default: st <= M_IDLE;
            endcase
        end
    end

endmodule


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
    reg        release_pending;   // #R 后多保持一个 negedge, 避免 R 漏进键盘 FIFO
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

    // 当前选择存储器的最后一个字地址: imem 和 dmem 都是 16K 字
    wire [14:0] clear_last = 15'd16383;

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
            release_pending <= 1'b0;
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

            if (release_pending) begin
                // #R 已经收到, 再等一个 negedge 才释放 CPU. 这样 R 字节的
                // rx_valid 上升沿还在 cpu_hold=1 期间, keymap 不会把它当成
                // 键盘输入; 下一个 posedge 已没有 rx_valid, 不会漏字符.
                cpu_hold_r      <= 1'b0;
                release_pending <= 1'b0;
            end else if (!cpu_hold_r) begin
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
                            release_pending <= 1'b1;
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

