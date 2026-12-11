`timescale 1ns / 1ps

// ----------------------------------------------------------------------
// 3D 图形子系统 M1: 命令 FIFO、清屏、实心三角形、RGB565 帧缓冲、扫描输出
//
// GPU 挂在 CPU 数据总线的 0x00E0_0000. CPU 只写命令字, 大块几何和纹理以后
// 常驻 GPU 自己的 BRAM. 命令通过 16 项异步 FIFO 从 cpu_clk 送到 clk100.
//
// 本阶段只实现固定管线的最前面一段:
//   CLEAR    全屏填一个 RGB565 颜色
//   TRI      屏幕空间实心三角形, 边函数逐像素判定
//   PRESENT  锁存统计, 帧计数器归零, 置帧结束标志
//   FENCE    帧号完成通知, 也支持 GPU_FENCE 寄存器写
//
// 帧缓冲是 320x240 RGB565, 32 位一字放两个像素, 写口 clk100, 读口 pclk.
// 扫描输出把像素 2 倍放大到 640x480, 并把 RGB565 截成 RGB444 送 VGA.
// ----------------------------------------------------------------------
module sys_gpu (
    input  wire        clk100,
    input  wire        reset100,
    input  wire        pclk,
    input  wire        pclk_reset,
    // 像素坐标, 来自 sys_video 的 VGA 时序
    input  wire [9:0]  h_addr,
    input  wire [9:0]  v_addr,
    input  wire        vsync,
    // CPU 侧寄存器接口, cpu_clk 域
    input  wire        cpu_clk,
    input  wire        cpu_reset,
    input  wire        cmd_wr,
    input  wire [31:0] cmd_data,
    input  wire        fence_wr,
    input  wire [31:0] fence_data,
    input  wire        stats_wr,
    input  wire [3:0]  stats_idx,
    input  wire        ctrl_wr,
    input  wire [31:0] ctrl_data,
    output wire [31:0] status_val,
    output wire [31:0] fence_val,
    output wire [31:0] stats_val,
    output wire [31:0] vsync_val,
    output wire [31:0] frame_cycles_val,
    output wire [31:0] ctrl_val,
    // 像素输出, 相对 h_addr/v_addr 延迟三拍, 与 sys_video 的文字通路对齐
    output wire [11:0] pix_rgb,
    output wire        mode
);

    // ------------------------------------------------------------------
    // 复位同步
    // ------------------------------------------------------------------

    (* ASYNC_REG = "TRUE" *) reg [1:0] rst100_sync;
    initial rst100_sync = 2'b11;
    always @(posedge clk100)
        rst100_sync <= {rst100_sync[0], reset100};

    wire rst100 = rst100_sync[1];

    // ------------------------------------------------------------------
    // 命令 FIFO
    // ------------------------------------------------------------------

    wire [31:0] fifo_rdata;
    wire        fifo_rvalid;
    wire        fifo_empty;
    wire        fifo_full;
    wire        fifo_consume;

    // GPU_FENCE 寄存器写也变成一条 FENCE 命令, 这样帧号不需要跨时钟域
    wire        fifo_wr_en   = cmd_wr | fence_wr;
    wire [31:0] fifo_wr_data = fence_wr ? {8'h04, fence_data[23:0]} : cmd_data;

    gpu_cmd_fifo u_fifo (
        .wclk      (cpu_clk),
        .wrst      (cpu_reset),
        .wr_en     (fifo_wr_en),
        .wdata     (fifo_wr_data),
        .wfull     (fifo_full),
        .rclk      (clk100),
        .rrst      (rst100),
        .rdata     (fifo_rdata),
        .rvalid    (fifo_rvalid),
        .rempty    (fifo_empty),
        .rconsume  (fifo_consume)
    );

    // ------------------------------------------------------------------
    // 命令处理与光栅
    // ------------------------------------------------------------------

    wire [15:0] fb_waddr;
    wire [31:0] fb_wdata;
    wire [3:0]  fb_we;

    wire        core_busy;
    wire        core_present;
    wire [31:0] core_tri_count;
    wire [31:0] core_pix_count;
    wire [31:0] core_cmd_count;
    wire [31:0] core_frame_cycles;

    wire [31:0] fence_done100;

    gpu_core u_core (
        .clk           (clk100),
        .reset         (rst100),
        .cmd_data      (fifo_rdata),
        .cmd_valid     (fifo_rvalid),
        .cmd_empty     (fifo_empty),
        .cmd_consume   (fifo_consume),
        .busy          (core_busy),
        .fb_addr       (fb_waddr),
        .fb_data       (fb_wdata),
        .fb_we         (fb_we),
        .tri_count     (core_tri_count),
        .pix_count     (core_pix_count),
        .cmd_count     (core_cmd_count),
        .frame_cycles  (core_frame_cycles),
        .present_pulse (core_present),
        .fence_done    (fence_done100)
    );

    // ------------------------------------------------------------------
    // 帧缓冲: 写口 clk100, 读口 pclk
    // ------------------------------------------------------------------

    wire [31:0] fb_rdata;

    wire [8:0] scan_x = h_addr[9:1];
    wire [7:0] scan_y = v_addr[8:1];
    wire [15:0] scan_addr = ({8'd0, scan_y} * 16'd160) + {7'd0, scan_x[8:1]};

    gpu_fb u_fb (
        .wr_clk  (clk100),
        .wr_addr (fb_waddr),
        .wr_data (fb_wdata),
        .wr_we   (fb_we),
        .rd_clk  (pclk),
        .rd_addr (scan_addr),
        .rd_data (fb_rdata)
    );

    // ------------------------------------------------------------------
    // 扫描输出: RGB565 -> RGB444, 相对像素坐标延迟三拍
    // ------------------------------------------------------------------

    reg [15:0] scan_pix;
    reg [11:0] scan_rgb;

    always @(posedge pclk) begin
        if (pclk_reset) begin
            scan_pix <= 16'd0;
            scan_rgb <= 12'd0;
        end else begin
            scan_pix <= scan_x[0] ? fb_rdata[31:16] : fb_rdata[15:0];
            scan_rgb <= {scan_pix[15:12], scan_pix[10:7], scan_pix[4:1]};
        end
    end

    assign pix_rgb = scan_rgb;

    // ------------------------------------------------------------------
    // CPU 侧寄存器与统计
    // ------------------------------------------------------------------

    reg [3:0]  stats_idx_r;
    reg [31:0] ctrl_r;

    (* ASYNC_REG = "TRUE" *) reg [1:0] pres_sync;
    reg        pres_last;
    reg [31:0] st_cycles_cpu, st_tri_cpu, st_pix_cpu, st_cmd_cpu;
    reg        frame_done_cpu;
    reg [31:0] fifo_drop_cnt;

    (* ASYNC_REG = "TRUE" *) reg [1:0] busy_sync;
    (* ASYNC_REG = "TRUE" *) reg [1:0] vs_tog_sync;
    reg        vs_tog_last;
    reg [31:0] vsync_count;
    (* ASYNC_REG = "TRUE" *) reg [31:0] fence_meta;
    reg [31:0] fence_sync;

    // clk100 域的统计快照
    reg [31:0] st_tri_lat, st_pix_lat, st_cmd_lat, st_cyc_lat;
    reg        pres_tog;

    always @(posedge clk100) begin
        if (rst100) begin
            st_tri_lat <= 32'd0;
            st_pix_lat <= 32'd0;
            st_cmd_lat <= 32'd0;
            st_cyc_lat <= 32'd0;
            pres_tog   <= 1'b0;
        end else if (core_present) begin
            st_tri_lat <= core_tri_count;
            st_pix_lat <= core_pix_count;
            st_cmd_lat <= core_cmd_count;
            st_cyc_lat <= core_frame_cycles;
            pres_tog   <= ~pres_tog;
        end
    end

    // 场同步计数在 pclk 域, 每个上升沿翻转一次, 再同步到 cpu 域计数
    reg vs_d;
    reg vs_tog;
    always @(posedge pclk) begin
        if (pclk_reset) begin
            vs_d   <= 1'b0;
            vs_tog <= 1'b0;
        end else begin
            vs_d <= vsync;
            if (vsync && !vs_d)
                vs_tog <= ~vs_tog;
        end
    end

    initial begin
        stats_idx_r    = 4'd0;
        ctrl_r         = 32'd0;
        pres_sync      = 2'b00;
        pres_last      = 1'b0;
        st_cycles_cpu  = 32'd0;
        st_tri_cpu     = 32'd0;
        st_pix_cpu     = 32'd0;
        st_cmd_cpu     = 32'd0;
        frame_done_cpu = 1'b0;
        fifo_drop_cnt  = 32'd0;
        busy_sync      = 2'b00;
        vs_tog_sync    = 2'b00;
        vs_tog_last    = 1'b0;
        vsync_count    = 32'd0;
        fence_meta     = 32'd0;
        fence_sync     = 32'd0;
    end

    always @(posedge cpu_clk) begin
        if (cpu_reset) begin
            stats_idx_r    <= 4'd0;
            ctrl_r         <= 32'd0;
            pres_sync      <= 2'b00;
            pres_last      <= 1'b0;
            st_cycles_cpu  <= 32'd0;
            st_tri_cpu     <= 32'd0;
            st_pix_cpu     <= 32'd0;
            st_cmd_cpu     <= 32'd0;
            frame_done_cpu <= 1'b0;
            fifo_drop_cnt  <= 32'd0;
            busy_sync      <= 2'b00;
            vs_tog_sync    <= 2'b00;
            vs_tog_last    <= 1'b0;
            vsync_count    <= 32'd0;
            fence_meta     <= 32'd0;
            fence_sync     <= 32'd0;
        end else begin
            if (stats_wr)
                stats_idx_r <= stats_idx;
            if (ctrl_wr)
                ctrl_r <= ctrl_data;

            if (fifo_wr_en && fifo_full)
                fifo_drop_cnt <= fifo_drop_cnt + 1'b1;

            // 新的绘制命令开始, 帧结束标志清掉
            if (cmd_wr && ((cmd_data[31:24] == 8'h01) || (cmd_data[31:24] == 8'h02)))
                frame_done_cpu <= 1'b0;

            busy_sync <= {busy_sync[0], core_busy};

            pres_sync <= {pres_sync[0], pres_tog};
            pres_last <= pres_sync[1];
            if (pres_sync[1] != pres_last) begin
                st_cycles_cpu  <= st_cyc_lat;
                st_tri_cpu     <= st_tri_lat;
                st_pix_cpu     <= st_pix_lat;
                st_cmd_cpu     <= st_cmd_lat;
                frame_done_cpu <= 1'b1;
            end

            vs_tog_sync <= {vs_tog_sync[0], vs_tog};
            vs_tog_last <= vs_tog_sync[1];
            if (vs_tog_sync[1] != vs_tog_last)
                vsync_count <= vsync_count + 1'b1;

            fence_meta <= fence_done100;
            fence_sync <= fence_meta;
        end
    end

    // ------------------------------------------------------------------
    // 读回值
    // ------------------------------------------------------------------

    assign status_val = {28'b0, 1'b0, frame_done_cpu, busy_sync[1], fifo_full};
    assign fence_val  = fence_sync;
    assign vsync_val  = vsync_count;

    assign frame_cycles_val = st_cycles_cpu;

    reg [31:0] stats_mux;
    always @(*) begin
        case (stats_idx_r)
            4'd0:    stats_mux = st_cycles_cpu;
            4'd1:    stats_mux = st_tri_cpu;
            4'd2:    stats_mux = st_pix_cpu;
            4'd3:    stats_mux = fifo_drop_cnt;
            4'd4:    stats_mux = st_cmd_cpu;
            default: stats_mux = 32'd0;
        endcase
    end

    assign stats_val = stats_mux;

    assign ctrl_val = {31'b0, ctrl_r[0]};
    assign mode = ctrl_r[0];

endmodule


// ----------------------------------------------------------------------
// 16 项异步命令 FIFO, 32 位宽, Gray 码指针
// ----------------------------------------------------------------------
module gpu_cmd_fifo (
    input  wire        wclk,
    input  wire        wrst,
    input  wire        wr_en,
    input  wire [31:0] wdata,
    output wire        wfull,
    input  wire        rclk,
    input  wire        rrst,
    output wire [31:0] rdata,
    output wire        rvalid,
    output wire        rempty,
    input  wire        rconsume
);

    (* ram_style = "distributed" *) reg [31:0] mem [0:15];

    reg [4:0] wbin, wgray;
    reg [4:0] rbin, rgray;

    (* ASYNC_REG = "TRUE" *) reg [4:0] wq1_rgray, wq2_rgray;
    (* ASYNC_REG = "TRUE" *) reg [4:0] rq1_wgray, rq2_wgray;

    reg wfull_r;

    wire [4:0] wbin_nxt  = wbin + {{4{1'b0}}, (wr_en && !wfull_r)};
    wire [4:0] wgray_nxt = (wbin_nxt >> 1) ^ wbin_nxt;

    wire [4:0] rbin_nxt  = rbin + {{4{1'b0}}, (rconsume && !rempty)};
    wire [4:0] rgray_nxt = (rbin_nxt >> 1) ^ rbin_nxt;

    wire wfull_val = (wgray_nxt == {~wq2_rgray[4], ~wq2_rgray[3], wq2_rgray[2:0]});

    assign wfull  = wfull_r;
    assign rempty = (rgray == rq2_wgray);
    assign rvalid = !rempty;

    // 写口
    always @(posedge wclk) begin
        if (wrst) begin
            wbin      <= 5'd0;
            wgray     <= 5'd0;
            wfull_r   <= 1'b0;
            wq1_rgray <= 5'd0;
            wq2_rgray <= 5'd0;
        end else begin
            wbin      <= wbin_nxt;
            wgray     <= wgray_nxt;
            wfull_r   <= wfull_val;
            wq1_rgray <= rgray;
            wq2_rgray <= wq1_rgray;
        end
    end

    always @(posedge wclk) begin
        if (wr_en && !wfull_r)
            mem[wbin[3:0]] <= wdata;
    end

    // 读口. 16 项深度很小, 用异步读的分布式 RAM, 指针同步保证不会读到
    // 还没写完的项.
    assign rdata = mem[rbin[3:0]];

    always @(posedge rclk) begin
        if (rrst) begin
            rbin      <= 5'd0;
            rgray     <= 5'd0;
            rq1_wgray <= 5'd0;
            rq2_wgray <= 5'd0;
        end else begin
            rbin  <= rbin_nxt;
            rgray <= rgray_nxt;
            rq1_wgray <= wgray;
            rq2_wgray <= rq1_wgray;
        end
    end

endmodule


// ----------------------------------------------------------------------
// 命令处理、清屏与实心三角形光栅
// ----------------------------------------------------------------------
module gpu_core (
    input  wire        clk,
    input  wire        reset,
    input  wire [31:0] cmd_data,
    input  wire        cmd_valid,
    input  wire        cmd_empty,
    output wire        cmd_consume,
    output wire        busy,
    output reg  [15:0] fb_addr,
    output reg  [31:0] fb_data,
    output reg  [3:0]  fb_we,
    output reg  [31:0] tri_count,
    output reg  [31:0] pix_count,
    output reg  [31:0] cmd_count,
    output reg  [31:0] frame_cycles,
    output reg         present_pulse,
    output reg  [31:0] fence_done
);

    localparam [7:0] CMD_CLEAR   = 8'h01,
                     CMD_TRI     = 8'h02,
                     CMD_PRESENT = 8'h03,
                     CMD_FENCE   = 8'h04;

    localparam [3:0] S_IDLE    = 4'd0,
                     S_ARG     = 4'd1,
                     S_CLR     = 4'd2,
                     S_SETUP0  = 4'd3,
                     S_SETUP1  = 4'd4,
                     S_SETUP2  = 4'd5,
                     S_SETUP3  = 4'd6,
                     S_SETUP4  = 4'd7,
                     S_TRI     = 4'd8,
                     S_PRESENT = 4'd9,
                     S_PRESENT2= 4'd10;

    reg [3:0]  state;
    reg [7:0]  cur_op;
    reg [2:0]  arg_idx;
    reg [2:0]  arg_need;

    reg [31:0] arg0, arg1, arg2, arg3;

    reg [15:0] clr_color;
    reg [15:0] clr_addr;

    // ------------------------------------------------------------------
    // 三角形参数
    // ------------------------------------------------------------------

    reg signed [17:0] r_x0, r_y0, r_x1, r_y1, r_x2, r_y2;
    reg signed [17:0] r_a0, r_b0, r_a1, r_b1, r_a2, r_b2;
    reg signed [17:0] r_xmin, r_xmax, r_ymin, r_ymax;
    reg signed [35:0] r_area;

    reg signed [17:0] r_dxa1, r_dya1, r_dxa2, r_dya2;
    reg signed [35:0] e0, e1, e2;
    reg signed [35:0] re0, re1, re2;

    reg signed [17:0] px, py, row_xmin, row_xmax, row_ymax;
    reg [15:0] tri_color;

    // 坐标先钳到 ±4096, 保证边函数乘积不溢出 36 位
    function signed [17:0] clamp_coord;
        input signed [31:0] v;
        begin
            if (v > 32'sd4095)
                clamp_coord = 18'sd4095;
            else if (v < -32'sd4096)
                clamp_coord = -18'sd4096;
            else
                clamp_coord = v[17:0];
        end
    endfunction

    function signed [17:0] min3;
        input signed [17:0] a, b, c;
        reg signed [17:0] m;
        begin
            m = a;
            if (b < m) m = b;
            if (c < m) m = c;
            min3 = m;
        end
    endfunction

    function signed [17:0] max3;
        input signed [17:0] a, b, c;
        reg signed [17:0] m;
        begin
            m = a;
            if (b > m) m = b;
            if (c > m) m = c;
            max3 = m;
        end
    endfunction

    wire signed [17:0] cx0 = clamp_coord({{14{arg0[15]}}, arg0[15:0]});
    wire signed [17:0] cy0 = clamp_coord({{14{arg0[31]}}, arg0[31:16]});
    wire signed [17:0] cx1 = clamp_coord({{14{arg1[15]}}, arg1[15:0]});
    wire signed [17:0] cy1 = clamp_coord({{14{arg1[31]}}, arg1[31:16]});
    wire signed [17:0] cx2 = clamp_coord({{14{arg2[15]}}, arg2[15:0]});
    wire signed [17:0] cy2 = clamp_coord({{14{arg2[31]}}, arg2[31:16]});

    wire signed [17:0] dx10 = cx1 - cx0;
    wire signed [17:0] dy10 = cy1 - cy0;
    wire signed [17:0] dx20 = cx2 - cx0;
    wire signed [17:0] dy20 = cy2 - cy0;
    wire signed [35:0] area_w = (dx10 * dy20) - (dy10 * dx20);

    wire swap = r_area < 0;

    wire signed [17:0] ux0 = cx0;
    wire signed [17:0] uy0 = cy0;
    wire signed [17:0] ux1 = swap ? cx2 : cx1;
    wire signed [17:0] uy1 = swap ? cy2 : cy1;
    wire signed [17:0] ux2 = swap ? cx1 : cx2;
    wire signed [17:0] uy2 = swap ? cy1 : cy2;

    wire signed [17:0] aw0 = uy2 - uy1;
    wire signed [17:0] bw0 = ux2 - ux1;
    wire signed [17:0] aw1 = uy0 - uy2;
    wire signed [17:0] bw1 = ux0 - ux2;
    wire signed [17:0] aw2 = uy1 - uy0;
    wire signed [17:0] bw2 = ux1 - ux0;

    wire signed [17:0] minx_w = min3(ux0, ux1, ux2);
    wire signed [17:0] maxx_w = max3(ux0, ux1, ux2);
    wire signed [17:0] miny_w = min3(uy0, uy1, uy2);
    wire signed [17:0] maxy_w = max3(uy0, uy1, uy2);

    wire tri_ok_w = (r_area != 0) &&
                    (maxx_w >= 0) && (minx_w <= 18'sd319) &&
                    (maxy_w >= 0) && (miny_w <= 18'sd239);

    wire signed [17:0] xmin_w = (minx_w < 0) ? 18'sd0 : minx_w;
    wire signed [17:0] xmax_w = (maxx_w > 18'sd319) ? 18'sd319 : maxx_w;
    wire signed [17:0] ymin_w = (miny_w < 0) ? 18'sd0 : miny_w;
    wire signed [17:0] ymax_w = (maxy_w > 18'sd239) ? 18'sd239 : maxy_w;

    wire signed [17:0] dxa0_w = r_xmin - r_x1;
    wire signed [17:0] dya0_w = r_ymin - r_y1;
    wire signed [17:0] dxa1_w = r_xmin - r_x2;
    wire signed [17:0] dya1_w = r_ymin - r_y2;
    wire signed [17:0] dxa2_w = r_xmin - r_x0;
    wire signed [17:0] dya2_w = r_ymin - r_y0;

    // 边函数 E(a,b,p) = (p-a) x (b-a), 在面积为正时内部三个值都非正
    wire signed [35:0] e2_w = (r_dxa2 * r_a2) - (r_dya2 * r_b2);
    wire inside_w = (e0 <= 0) && (e1 <= 0) && (e2 <= 0);
    wire [15:0] tri_addr = (py[7:0] * 16'd160) + {7'd0, px[8:1]};

    // ------------------------------------------------------------------
    // 命令字握手
    // ------------------------------------------------------------------

    assign cmd_consume = cmd_valid &&
                         ((state == S_IDLE) || (state == S_ARG));

    assign busy = (state != S_IDLE) || !cmd_empty || cmd_valid;

    // ------------------------------------------------------------------
    // 主状态机
    // ------------------------------------------------------------------

    initial begin
        state          = S_IDLE;
        cur_op         = 8'd0;
        arg_idx        = 3'd0;
        arg_need       = 3'd0;
        arg0           = 32'd0;
        arg1           = 32'd0;
        arg2           = 32'd0;
        arg3           = 32'd0;
        clr_color      = 16'd0;
        clr_addr       = 16'd0;
        r_x0           = 18'sd0;
        r_y0           = 18'sd0;
        r_x1           = 18'sd0;
        r_y1           = 18'sd0;
        r_x2           = 18'sd0;
        r_y2           = 18'sd0;
        r_a0           = 18'sd0;
        r_b0           = 18'sd0;
        r_a1           = 18'sd0;
        r_b1           = 18'sd0;
        r_a2           = 18'sd0;
        r_b2           = 18'sd0;
        r_xmin         = 18'sd0;
        r_xmax         = 18'sd0;
        r_ymin         = 18'sd0;
        r_ymax         = 18'sd0;
        r_area         = 36'sd0;
        r_dxa1         = 18'sd0;
        r_dya1         = 18'sd0;
        r_dxa2         = 18'sd0;
        r_dya2         = 18'sd0;
        e0             = 36'sd0;
        e1             = 36'sd0;
        e2             = 36'sd0;
        re0            = 36'sd0;
        re1            = 36'sd0;
        re2            = 36'sd0;
        px             = 18'sd0;
        py             = 18'sd0;
        row_xmin       = 18'sd0;
        row_xmax       = 18'sd0;
        row_ymax       = 18'sd0;
        tri_color      = 16'd0;
        tri_count      = 32'd0;
        pix_count      = 32'd0;
        cmd_count      = 32'd0;
        frame_cycles   = 32'd0;
        present_pulse  = 1'b0;
        fence_done     = 32'd0;
        fb_addr        = 16'd0;
        fb_data        = 32'd0;
        fb_we          = 4'b0000;
    end

    always @(posedge clk) begin
        if (reset) begin
            state         <= S_IDLE;
            fb_we         <= 4'b0000;
            present_pulse <= 1'b0;
            frame_cycles  <= 32'd0;
            tri_count     <= 32'd0;
            pix_count     <= 32'd0;
            cmd_count     <= 32'd0;
            clr_addr      <= 16'd0;
        end else begin
            present_pulse <= 1'b0;
            fb_we         <= 4'b0000;
            if (busy)
                frame_cycles <= frame_cycles + 1'b1;

            case (state)
                // ------------------------------------------------
                S_IDLE: begin
                    if (cmd_valid) begin
                        cmd_count <= cmd_count + 1'b1;
                        cur_op    <= cmd_data[31:24];
                        case (cmd_data[31:24])
                            CMD_CLEAR: begin
                                arg_need  <= 3'd1;
                                arg_idx   <= 3'd0;
                                state     <= S_ARG;
                            end
                            CMD_TRI: begin
                                arg_need  <= 3'd4;
                                arg_idx   <= 3'd0;
                                state     <= S_ARG;
                            end
                            CMD_PRESENT: begin
                                state <= S_PRESENT;
                            end
                            CMD_FENCE: begin
                                fence_done <= cmd_data[23:0];
                            end
                            default: begin
                                state <= S_IDLE;
                            end
                        endcase
                    end
                end

                // ------------------------------------------------
                S_ARG: begin
                    if (cmd_valid) begin
                        cmd_count <= cmd_count + 1'b1;
                        case (arg_idx)
                            3'd0: arg0 <= cmd_data;
                            3'd1: arg1 <= cmd_data;
                            3'd2: arg2 <= cmd_data;
                            default: arg3 <= cmd_data;
                        endcase

                        if (arg_idx == (arg_need - 3'd1)) begin
                            if (cur_op == CMD_CLEAR) begin
                                clr_color <= cmd_data[15:0];
                                clr_addr  <= 16'd0;
                                state     <= S_CLR;
                            end else begin
                                state <= S_SETUP0;
                            end
                        end else begin
                            arg_idx <= arg_idx + 3'd1;
                        end
                    end
                end

                // ------------------------------------------------
                S_CLR: begin
                    fb_we   <= 4'b1111;
                    fb_addr <= clr_addr;
                    fb_data <= {clr_color, clr_color};
                    if (clr_addr == 16'd38399)
                        state <= S_IDLE;
                    else
                        clr_addr <= clr_addr + 1'b1;
                end

                // ------------------------------------------------
                // 面积, 决定是否交换 v1/v2 使绕向为正
                S_SETUP0: begin
                    r_area <= area_w;
                    state  <= S_SETUP1;
                end

                // ------------------------------------------------
                S_SETUP1: begin
                    r_x0 <= ux0;
                    r_y0 <= uy0;
                    r_x1 <= ux1;
                    r_y1 <= uy1;
                    r_x2 <= ux2;
                    r_y2 <= uy2;
                    r_a0 <= aw0;
                    r_b0 <= bw0;
                    r_a1 <= aw1;
                    r_b1 <= bw1;
                    r_a2 <= aw2;
                    r_b2 <= bw2;
                    r_xmin <= xmin_w;
                    r_xmax <= xmax_w;
                    r_ymin <= ymin_w;
                    r_ymax <= ymax_w;

                    if (tri_ok_w) begin
                        tri_count <= tri_count + 1'b1;
                        state     <= S_SETUP2;
                    end else begin
                        state <= S_IDLE;
                    end
                end

                // ------------------------------------------------
                S_SETUP2: begin
                    r_dxa1 <= dxa1_w;
                    r_dya1 <= dya1_w;
                    r_dxa2 <= dxa2_w;
                    r_dya2 <= dya2_w;
                    e0     <= (dxa0_w * r_a0) - (dya0_w * r_b0);
                    state  <= S_SETUP3;
                end

                // ------------------------------------------------
                S_SETUP3: begin
                    e1    <= (r_dxa1 * r_a1) - (r_dya1 * r_b1);
                    state <= S_SETUP4;
                end

                // ------------------------------------------------
                S_SETUP4: begin
                    e2        <= e2_w;
                    re0       <= e0;
                    re1       <= e1;
                    re2       <= e2_w;
                    px        <= r_xmin;
                    py        <= r_ymin;
                    row_xmin  <= r_xmin;
                    row_xmax  <= r_xmax;
                    row_ymax  <= r_ymax;
                    tri_color <= arg3[15:0];
                    state     <= S_TRI;
                end

                // ------------------------------------------------
                S_TRI: begin
                    if (inside_w) begin
                        fb_we   <= px[0] ? 4'b1100 : 4'b0011;
                        fb_addr <= tri_addr;
                        fb_data <= {tri_color, tri_color};
                        pix_count <= pix_count + 1'b1;
                    end

                    if (px == row_xmax) begin
                        px <= row_xmin;
                        if (py == row_ymax) begin
                            state <= S_IDLE;
                        end else begin
                            py <= py + 1'b1;
                            re0 <= re0 - r_b0;
                            re1 <= re1 - r_b1;
                            re2 <= re2 - r_b2;
                            e0 <= re0 - r_b0;
                            e1 <= re1 - r_b1;
                            e2 <= re2 - r_b2;
                        end
                    end else begin
                        px <= px + 1'b1;
                        e0 <= e0 + r_a0;
                        e1 <= e1 + r_a1;
                        e2 <= e2 + r_a2;
                    end
                end

                // ------------------------------------------------
                S_PRESENT: begin
                    present_pulse <= 1'b1;
                    state         <= S_PRESENT2;
                end

                S_PRESENT2: begin
                    frame_cycles <= 32'd0;
                    tri_count    <= 32'd0;
                    pix_count    <= 32'd0;
                    cmd_count    <= 32'd0;
                    state        <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule


// ----------------------------------------------------------------------
// GPU 帧缓冲: 320x240 RGB565, 32 位一字两个像素
// 写口 clk100 (CPU/GPU 侧), 读口 pclk (扫描输出)
// ----------------------------------------------------------------------
module gpu_fb (
    input  wire        wr_clk,
    input  wire [15:0] wr_addr,
    input  wire [31:0] wr_data,
    input  wire [3:0]  wr_we,
    input  wire        rd_clk,
    input  wire [15:0] rd_addr,
    output reg  [31:0] rd_data
);

    (* ram_style = "block" *) reg [31:0] mem [0:38399];

    always @(posedge wr_clk) begin
        if (wr_we[0])
            mem[wr_addr][7:0]   <= wr_data[7:0];
        if (wr_we[1])
            mem[wr_addr][15:8]  <= wr_data[15:8];
        if (wr_we[2])
            mem[wr_addr][23:16] <= wr_data[23:16];
        if (wr_we[3])
            mem[wr_addr][31:24] <= wr_data[31:24];
    end

    always @(posedge rd_clk)
        rd_data <= mem[rd_addr];

endmodule
