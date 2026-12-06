`timescale 1ns / 1ps

// ----------------------------------------------------------------------
// PS/2 键盘: 帧接收、扫描码转 ASCII
//
// PS/2_CLK 最多 100kHz, 两级同步后采样. 11 位帧: 起始位 0, 8 位数据 LSB
// 在前, 奇校验位, 停止位 1. 转 ASCII 时处理 Shift、F0 断码、E0 扩展码,
// 特殊键映射成 0x01~0x14 的控制字节, 与键盘 FIFO 的约定一致.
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

