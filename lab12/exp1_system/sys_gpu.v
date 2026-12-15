`timescale 1ns / 1ps

// ----------------------------------------------------------------------
// 3D 图形子系统 M2: 命令 FIFO、顶点变换、背面剔除、Z-buffer、兔子模型
//
// GPU 挂在 CPU 数据总线的 0x00E0_0000. CPU 写命令字, 顶点和三角形数据
// 常驻 GPU 自己的 Block ROM. 命令通过 16 项异步 FIFO 从 cpu_clk 送到 clk100.
//
// 命令:
//   CLEAR   全屏清颜色和深度
//   TRI     屏幕空间实心三角形, 边函数逐像素判定
//   MATRIX  4x4 Q16.16 矩阵, 16 个字, 行主序
//   LIGHT   物体空间光方向 Q8.8 x3 和环境光
//   DEPTH   深度映射参数 {bias[15:0], scale[15:0]}
//   DRAW    画三角形索引缓冲, {count, color}
//   PRESENT 锁存统计, 帧计数器归零, 置帧结束标志
//   FENCE   帧号完成通知, 也支持 GPU_FENCE 寄存器写
//
// 帧缓冲是 320x240 RGB565, 32 位一字放两个像素.
// 深度缓冲是 320x240 8 位, 16 位一字放两个像素, 0 最远, 255 最近.
// 扫描输出把像素 2 倍放大到 640x480, 并把 RGB565 截成 RGB444 送 VGA.
// ----------------------------------------------------------------------
module sys_gpu #(
    parameter [8*255:0] VTX_FILE = "bunny_vtx.hex",
    parameter [8*255:0] TRI_FILE = "bunny_tri.hex"
) (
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

    wire [15:0] z_addr;
    wire [15:0] z_wdata;
    wire [1:0]  z_we;
    wire [15:0] z_raddr;
    wire [15:0] z_rdata;

    wire        core_busy;
    wire        core_present;
    wire [31:0] core_tri_count;
    wire [31:0] core_pix_count;
    wire [31:0] core_cmd_count;
    wire [31:0] core_frame_cycles;

    wire [31:0] fence_done100;

    // 矩阵/深度参数写口, 顶点变换接口
    wire               mat_we;
    wire [3:0]         mat_idx;
    wire signed [31:0] mat_data;
    wire               depth_we;
    wire signed [15:0] depth_scale;
    wire signed [15:0] depth_bias;
    wire               xf_start;
    wire signed [15:0] xf_vx, xf_vy, xf_vz;
    wire               xf_done;
    wire               xf_valid;
    wire signed [17:0] xf_sx, xf_sy;
    wire [7:0]         xf_depth;

    gpu_core #(
        .VTX_FILE (VTX_FILE),
        .TRI_FILE (TRI_FILE)
    ) u_core (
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
        .z_addr        (z_addr),
        .z_wdata       (z_wdata),
        .z_we          (z_we),
        .z_raddr       (z_raddr),
        .z_rdata       (z_rdata),
        .mat_we        (mat_we),
        .mat_idx       (mat_idx),
        .mat_data      (mat_data),
        .depth_we      (depth_we),
        .depth_scale   (depth_scale),
        .depth_bias    (depth_bias),
        .xf_start      (xf_start),
        .xf_vx         (xf_vx),
        .xf_vy         (xf_vy),
        .xf_vz         (xf_vz),
        .xf_done       (xf_done),
        .xf_valid      (xf_valid),
        .xf_sx         (xf_sx),
        .xf_sy         (xf_sy),
        .xf_depth      (xf_depth),
        .tri_count     (core_tri_count),
        .pix_count     (core_pix_count),
        .cmd_count     (core_cmd_count),
        .frame_cycles  (core_frame_cycles),
        .present_pulse (core_present),
        .fence_done    (fence_done100)
    );

    gpu_xform u_xform (
        .clk          (clk100),
        .reset        (rst100),
        .mat_we       (mat_we),
        .mat_idx      (mat_idx),
        .mat_data     (mat_data),
        .depth_we     (depth_we),
        .depth_scale_in (depth_scale),
        .depth_bias_in  (depth_bias),
        .start        (xf_start),
        .vx_in        (xf_vx),
        .vy_in        (xf_vy),
        .vz_in        (xf_vz),
        .done         (xf_done),
        .valid        (xf_valid),
        .sx           (xf_sx),
        .sy           (xf_sy),
        .depth        (xf_depth)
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
    // 深度缓冲: clk100 读写, 写口带两字节使能
    // ------------------------------------------------------------------

    gpu_zbuf u_zbuf (
        .wr_clk (clk100),
        .wr_addr(z_addr),
        .wr_data(z_wdata),
        .wr_we  (z_we),
        .rd_addr(z_raddr),
        .rd_data(z_rdata)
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
            if (cmd_wr && ((cmd_data[31:24] == 8'h01) ||
                           (cmd_data[31:24] == 8'h02) ||
                           (cmd_data[31:24] == 8'h07)))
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

    // 读口. 16 项深度很小, 用异步读的分布式 RAM.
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
// 48 位被除数 / 32 位除数, 无符号逐位除法, 48 拍出结果
// ----------------------------------------------------------------------
module gpu_udiv48 (
    input  wire        clk,
    input  wire        reset,
    input  wire        start,
    input  wire [47:0] dividend,
    input  wire [31:0] divisor,
    output reg         busy,
    output reg         done,
    output reg  [47:0] quotient
);

    reg [47:0] dvd;
    reg [47:0] q;
    reg [31:0] dvs;
    reg [32:0] rem;
    reg [5:0]  cnt;

    wire [32:0] rem_sh = {rem[31:0], dvd[47]};
    wire        ge     = (rem_sh >= {1'b0, dvs});
    wire [32:0] rem_nx = ge ? (rem_sh - {1'b0, dvs}) : rem_sh;
    wire [47:0] q_nx   = {q[46:0], ge};

    always @(posedge clk) begin
        if (reset) begin
            busy     <= 1'b0;
            done     <= 1'b0;
            quotient <= 48'd0;
            dvd      <= 48'd0;
            q        <= 48'd0;
            dvs      <= 32'd0;
            rem      <= 33'd0;
            cnt      <= 6'd0;
        end else begin
            done <= 1'b0;
            if (start) begin
                dvd   <= dividend;
                dvs   <= divisor;
                rem   <= 33'd0;
                q     <= 48'd0;
                cnt   <= 6'd48;
                busy  <= 1'b1;
            end else if (busy) begin
                dvd <= {dvd[46:0], 1'b0};
                rem <= rem_nx;
                q   <= q_nx;
                if (cnt == 6'd1) begin
                    busy     <= 1'b0;
                    done     <= 1'b1;
                    quotient <= q_nx;
                    cnt      <= 6'd0;
                end else begin
                    cnt <= cnt - 1'b1;
                end
            end
        end
    end

endmodule


// ----------------------------------------------------------------------
// 顶点变换: 4x4 Q16.16 矩阵乘 [x,y,z,1], 倒数 1/w, 屏幕坐标和 8 位深度
// 四个乘法器并行算四行, 每个顶点 5 拍完成矩阵乘法, 再 48 拍做除法.
// ----------------------------------------------------------------------
module gpu_xform (
    input  wire        clk,
    input  wire        reset,
    input  wire        mat_we,
    input  wire [3:0]  mat_idx,
    input  wire signed [31:0] mat_data,
    input  wire        depth_we,
    input  wire signed [15:0] depth_scale_in,
    input  wire signed [15:0] depth_bias_in,
    input  wire        start,
    input  wire signed [15:0] vx_in,
    input  wire signed [15:0] vy_in,
    input  wire signed [15:0] vz_in,
    output reg         done,
    output reg         valid,
    output reg  signed [17:0] sx,
    output reg  signed [17:0] sy,
    output reg  [7:0]  depth
);

    localparam [4:0] X_IDLE    = 5'd0,
                     X_K0      = 5'd1,
                     X_K1      = 5'd2,
                     X_K2      = 5'd3,
                     X_K3      = 5'd4,
                     X_SUM     = 5'd5,
                     X_CLAMP   = 5'd6,
                     X_DIVREQ  = 5'd7,
                     X_DIVREQ2 = 5'd8,
                     X_DIVWAIT = 5'd9,
                     X_MUL     = 5'd10,
                     X_NDC     = 5'd11,
                     X_SCREEN  = 5'd12,
                     X_SCREEN2 = 5'd13,
                     X_DEPTH   = 5'd14;

    reg [4:0] xs;

    reg signed [31:0] mat [0:15];
    reg signed [15:0] depth_scale, depth_bias;

    reg signed [15:0] vx, vy, vz;

    reg signed [53:0] prod0, prod1, prod2, prod3;
    reg signed [53:0] acc0, acc1, acc2, acc3;
    reg signed [53:0] sum0, sum1, sum2, sum3;
    reg signed [31:0] clip0, clip1, clip2, clip3;

    reg signed [31:0] R;
    reg signed [63:0] xprod, yprod;
    reg signed [31:0] ndcx, ndcy;
    reg signed [63:0] nxs, nys;
    reg [15:0] r_short_r;

    reg               div_start;
    reg  [47:0]       div_dividend;
    reg  [31:0]       div_divisor;
    wire              div_busy;
    wire              div_done;
    wire [47:0]       div_q;

    gpu_udiv48 u_div (
        .clk      (clk),
        .reset    (reset),
        .start    (div_start),
        .dividend (div_dividend),
        .divisor  (div_divisor),
        .busy     (div_busy),
        .done     (div_done),
        .quotient (div_q)
    );

    wire signed [17:0] vx18 = {{2{vx[15]}}, vx};
    wire signed [17:0] vy18 = {{2{vy[15]}}, vy};
    wire signed [17:0] vz18 = {{2{vz[15]}}, vz};
    wire signed [17:0] vw18 = 18'sd1;

    wire signed [31:0] m0 = (xs == X_K0) ? mat[0] :
                            (xs == X_K1) ? mat[1] :
                            (xs == X_K2) ? mat[2] : mat[3];
    wire signed [31:0] m1 = (xs == X_K0) ? mat[4] :
                            (xs == X_K1) ? mat[5] :
                            (xs == X_K2) ? mat[6] : mat[7];
    wire signed [31:0] m2 = (xs == X_K0) ? mat[8] :
                            (xs == X_K1) ? mat[9] :
                            (xs == X_K2) ? mat[10] : mat[11];
    wire signed [31:0] m3 = (xs == X_K0) ? mat[12] :
                            (xs == X_K1) ? mat[13] :
                            (xs == X_K2) ? mat[14] : mat[15];
    wire signed [17:0] vc = (xs == X_K0) ? vx18 :
                            (xs == X_K1) ? vy18 :
                            (xs == X_K2) ? vz18 : vw18;

    function signed [31:0] sat32_54;
        input signed [53:0] v;
        begin
            if (v > 54'sd2147483647)
                sat32_54 = 32'sh7fff_ffff;
            else if (v < -54'sd2147483648)
                sat32_54 = 32'sh8000_0000;
            else
                sat32_54 = v[31:0];
        end
    endfunction

    function signed [31:0] sat32_64;
        input signed [63:0] v;
        begin
            if (v > 64'sd2147483647)
                sat32_64 = 32'sh7fff_ffff;
            else if (v < -64'sd2147483648)
                sat32_64 = 32'sh8000_0000;
            else
                sat32_64 = v[31:0];
        end
    endfunction

    function signed [17:0] clamp18_64;
        input signed [63:0] v;
        begin
            if (v > 64'sd4095)
                clamp18_64 = 18'sd4095;
            else if (v < -64'sd4096)
                clamp18_64 = -18'sd4096;
            else
                clamp18_64 = v[17:0];
        end
    endfunction

    wire signed [63:0] nx160 = $signed(ndcx) * 64'sd160;
    wire signed [63:0] ny120 = $signed(ndcy) * 64'sd120;
    wire signed [63:0] sx_raw = (nxs >>> 16) + 64'sd160;
    wire signed [63:0] sy_raw = 64'sd120 - (nys >>> 16);

    wire signed [63:0] xprod_w = $signed(clip0) * $signed(R);
    wire signed [63:0] yprod_w = $signed(clip1) * $signed(R);

    wire [31:0] r_shift = R[31:0] >> 8;
    wire [15:0] r_short_w = (r_shift[31:16] != 16'd0) ? 16'hffff : r_shift[15:0];
    wire signed [16:0] r_short_s = {1'b0, r_short_r};
    wire signed [32:0] dprod = r_short_s * depth_scale;
    wire signed [32:0] dshift = dprod >>> 8;
    wire signed [34:0] dsum = {{2{dshift[32]}}, dshift} +
                              {{19{depth_bias[15]}}, depth_bias};

    initial begin
        mat[0] = 32'sd65536; mat[1] = 32'sd0; mat[2] = 32'sd0; mat[3] = 32'sd0;
        mat[4] = 32'sd0; mat[5] = 32'sd65536; mat[6] = 32'sd0; mat[7] = 32'sd0;
        mat[8] = 32'sd0; mat[9] = 32'sd0; mat[10] = 32'sd65536; mat[11] = 32'sd0;
        mat[12] = 32'sd0; mat[13] = 32'sd0; mat[14] = 32'sd0; mat[15] = 32'sd65536;
        depth_scale = 16'sd0;
        depth_bias  = 16'sd0;
        xs = X_IDLE;
        done = 1'b0;
        valid = 1'b0;
        sx = 18'sd0;
        sy = 18'sd0;
        depth = 8'd0;
        vx = 16'sd0; vy = 16'sd0; vz = 16'sd0;
        prod0 = 54'sd0; prod1 = 54'sd0; prod2 = 54'sd0; prod3 = 54'sd0;
        acc0 = 54'sd0; acc1 = 54'sd0; acc2 = 54'sd0; acc3 = 54'sd0;
        sum0 = 54'sd0; sum1 = 54'sd0; sum2 = 54'sd0; sum3 = 54'sd0;
        clip0 = 32'sd0; clip1 = 32'sd0; clip2 = 32'sd0; clip3 = 32'sd0;
        R = 32'sd0;
        xprod = 64'sd0; yprod = 64'sd0;
        ndcx = 32'sd0; ndcy = 32'sd0;
        nxs = 64'sd0; nys = 64'sd0;
        r_short_r = 16'd0;
        div_start = 1'b0;
        div_dividend = 48'd0;
        div_divisor = 32'd0;
    end

    always @(posedge clk) begin
        if (reset) begin
            xs <= X_IDLE;
            done <= 1'b0;
            valid <= 1'b0;
            div_start <= 1'b0;
        end else begin
            done <= 1'b0;
            div_start <= 1'b0;

            if (mat_we)
                mat[mat_idx] <= mat_data;
            if (depth_we) begin
                depth_scale <= depth_scale_in;
                depth_bias  <= depth_bias_in;
            end

            case (xs)
                X_IDLE: begin
                    if (start) begin
                        vx <= vx_in;
                        vy <= vy_in;
                        vz <= vz_in;
                        xs <= X_K0;
                    end
                end

                X_K0: begin
                    acc0 <= 54'sd0; acc1 <= 54'sd0;
                    acc2 <= 54'sd0; acc3 <= 54'sd0;
                    prod0 <= m0 * vc;
                    prod1 <= m1 * vc;
                    prod2 <= m2 * vc;
                    prod3 <= m3 * vc;
                    xs <= X_K1;
                end

                X_K1: begin
                    acc0 <= prod0; acc1 <= prod1;
                    acc2 <= prod2; acc3 <= prod3;
                    prod0 <= m0 * vc;
                    prod1 <= m1 * vc;
                    prod2 <= m2 * vc;
                    prod3 <= m3 * vc;
                    xs <= X_K2;
                end

                X_K2: begin
                    acc0 <= acc0 + prod0; acc1 <= acc1 + prod1;
                    acc2 <= acc2 + prod2; acc3 <= acc3 + prod3;
                    prod0 <= m0 * vc;
                    prod1 <= m1 * vc;
                    prod2 <= m2 * vc;
                    prod3 <= m3 * vc;
                    xs <= X_K3;
                end

                X_K3: begin
                    acc0 <= acc0 + prod0; acc1 <= acc1 + prod1;
                    acc2 <= acc2 + prod2; acc3 <= acc3 + prod3;
                    prod0 <= m0 * vc;
                    prod1 <= m1 * vc;
                    prod2 <= m2 * vc;
                    prod3 <= m3 * vc;
                    xs <= X_SUM;
                end

                X_SUM: begin
                    sum0 <= acc0 + prod0;
                    sum1 <= acc1 + prod1;
                    sum2 <= acc2 + prod2;
                    sum3 <= acc3 + prod3;
                    xs <= X_CLAMP;
                end

                X_CLAMP: begin
                    clip0 <= sat32_54(sum0);
                    clip1 <= sat32_54(sum1);
                    clip2 <= sat32_54(sum2);
                    clip3 <= sat32_54(sum3);
                    if (sum3 > 54'sd0) begin
                        xs <= X_DIVREQ;
                    end else begin
                        valid <= 1'b0;
                        done <= 1'b1;
                        xs <= X_IDLE;
                    end
                end

                X_DIVREQ: begin
                    div_start    <= 1'b1;
                    div_dividend <= 48'h1_0000_0000;
                    div_divisor  <= clip3;
                    xs <= X_DIVREQ2;
                end

                X_DIVREQ2: begin
                    div_start <= 1'b0;
                    xs <= X_DIVWAIT;
                end

                X_DIVWAIT: begin
                    if (div_done) begin
                        if (div_q[47:32] != 16'd0)
                            R <= 32'sh7fff_ffff;
                        else
                            R <= div_q[31:0];
                        xs <= X_MUL;
                    end
                end

                X_MUL: begin
                    xprod <= xprod_w;
                    yprod <= yprod_w;
                    xs <= X_NDC;
                end

                X_NDC: begin
                    ndcx <= sat32_64(xprod >>> 16);
                    ndcy <= sat32_64(yprod >>> 16);
                    xs <= X_SCREEN;
                end

                X_SCREEN: begin
                    nxs <= nx160;
                    nys <= ny120;
                    r_short_r <= r_short_w;
                    xs <= X_SCREEN2;
                end

                X_SCREEN2: begin
                    sx <= clamp18_64(sx_raw);
                    sy <= clamp18_64(sy_raw);
                    xs <= X_DEPTH;
                end

                X_DEPTH: begin
                    if (dsum < 35'sd0)
                        depth <= 8'd0;
                    else if (dsum > 35'sd255)
                        depth <= 8'd255;
                    else
                        depth <= dsum[7:0];
                    valid <= 1'b1;
                    done <= 1'b1;
                    xs <= X_IDLE;
                end

                default: xs <= X_IDLE;
            endcase
        end
    end

endmodule


// ----------------------------------------------------------------------
// 深度缓冲: 320x240, 8 位深度, 16 位一字两个像素, 写口带字节使能
// ----------------------------------------------------------------------
module gpu_zbuf (
    input  wire        wr_clk,
    input  wire [15:0] wr_addr,
    input  wire [15:0] wr_data,
    input  wire [1:0]  wr_we,
    input  wire [15:0] rd_addr,
    output reg  [15:0] rd_data
);

    (* ram_style = "block", ram_decomp = "power" *) reg [15:0] mem [0:38399];

    always @(posedge wr_clk) begin
        if (wr_we[0])
            mem[wr_addr][7:0]  <= wr_data[7:0];
        if (wr_we[1])
            mem[wr_addr][15:8] <= wr_data[15:8];
    end

    always @(posedge wr_clk)
        rd_data <= mem[rd_addr];

endmodule


// ----------------------------------------------------------------------
// 命令处理、清屏、三角形 setup、深度测试与光栅
// ----------------------------------------------------------------------
module gpu_core #(
    parameter [8*255:0] VTX_FILE = "bunny_vtx.hex",
    parameter [8*255:0] TRI_FILE = "bunny_tri.hex"
) (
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
    output reg  [15:0] z_addr,
    output reg  [15:0] z_wdata,
    output reg  [1:0]  z_we,
    output wire [15:0] z_raddr,
    input  wire [15:0] z_rdata,
    output reg         mat_we,
    output reg  [3:0]  mat_idx,
    output reg  signed [31:0] mat_data,
    output reg         depth_we,
    output reg  signed [15:0] depth_scale,
    output reg  signed [15:0] depth_bias,
    output reg         xf_start,
    output reg  signed [15:0] xf_vx, xf_vy, xf_vz,
    input  wire        xf_done,
    input  wire        xf_valid,
    input  wire signed [17:0] xf_sx, xf_sy,
    input  wire [7:0]  xf_depth,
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
                     CMD_FENCE   = 8'h04,
                     CMD_MATRIX  = 8'h05,
                     CMD_LIGHT   = 8'h06,
                     CMD_DRAW    = 8'h07,
                     CMD_DEPTH   = 8'h08;

    localparam [5:0] S_IDLE       = 6'd0,
                     S_ARG        = 6'd1,
                     S_CLR        = 6'd2,
                     S_NEXT_TRI   = 6'd3,
                     S_TRI_FETCH  = 6'd4,
                     S_TRI_SHADE1 = 6'd5,
                     S_TRI_SHADE2 = 6'd6,
                     S_TRI_SHADE3 = 6'd7,
                     S_VTX_ADDR   = 6'd8,
                     S_VTX_FETCH  = 6'd9,
                     S_VTX_GO     = 6'd10,
                     S_VTX_WAIT   = 6'd11,
                     S_SETUP0     = 6'd12,
                     S_SETUP1     = 6'd13,
                     S_SETUP2     = 6'd14,
                     S_SETUP2B    = 6'd15,
                     S_SETUP1B    = 6'd16,
                     S_DEPTH0     = 6'd17,
                     S_DEPTH1     = 6'd18,
                     S_DEPTH2     = 6'd19,
                     S_DEPTH2B    = 6'd20,
                     S_DEPTH3     = 6'd21,
                     S_DEPTH4B    = 6'd22,
                     S_DEPTH4     = 6'd23,
                     S_DEPTH5     = 6'd24,
                     S_DEPTH6     = 6'd25,
                     S_SETUP3A    = 6'd26,
                     S_SETUP3     = 6'd27,
                     S_SETUP4     = 6'd28,
                     S_SETUP5     = 6'd29,
                     S_TRI        = 6'd30,
                     S_DRAIN      = 6'd31,
                     S_PRESENT    = 6'd32,
                     S_PRESENT2   = 6'd33;

    reg [5:0]  state;
    reg [7:0]  cur_op;
    reg [4:0]  arg_idx;
    reg [4:0]  arg_need;

    reg [31:0] arg0, arg1, arg2, arg3;

    reg [15:0] clr_color;
    reg [15:0] clr_addr;

    // 顶点/三角形 ROM
    (* rom_style = "block" *) reg [127:0] vtx_mem [0:1023];
    (* rom_style = "block" *) reg [127:0] tri_mem [0:2047];
    initial begin
        $readmemh(VTX_FILE, vtx_mem);
        $readmemh(TRI_FILE, tri_mem);
    end

    reg [127:0] vtx_rdata;
    reg [127:0] tri_rdata;
    reg [15:0]  cur_idx;
    reg [15:0]  draw_ptr;
    reg [15:0]  draw_rem;
    reg         draw_mode;
    reg [15:0]  draw_count_lat;
    reg [15:0]  base_color;

    wire [9:0]  vtx_addr = cur_idx[9:0];
    wire [10:0] tri_addr_rd = draw_ptr[10:0];

    always @(posedge clk) begin
        vtx_rdata <= vtx_mem[vtx_addr];
        tri_rdata <= tri_mem[tri_addr_rd];
    end

    // 当前三角形的索引和面法线
    reg [15:0] idx0, idx1, idx2;
    reg signed [7:0] fnx, fny, fnz;
    reg [1:0]  vtx_num;

    // 光照寄存器
    reg signed [15:0] light_x, light_y, light_z;
    reg [5:0]  ambient;
    reg signed [31:0] dot_r;
    reg [5:0]  tri_bright;

    // 三个顶点的屏幕坐标和深度
    reg signed [17:0] vx0, vy0, vx1, vy1, vx2, vy2;
    reg [7:0] vd0, vd1, vd2;

    // 三角形参数
    reg               tri_cull;
    reg               tri_z_en;
    reg [15:0]        tri_color;

    reg signed [17:0] r_x0, r_y0, r_x1, r_y1, r_x2, r_y2;
    reg [7:0]         r_d0, r_d1, r_d2;
    reg signed [17:0] r_a0, r_b0, r_a1, r_b1, r_a2, r_b2;
    reg signed [17:0] r_xmin, r_xmax, r_ymin, r_ymax;
    reg signed [35:0] r_area;
    reg [31:0]        r_A;

    reg signed [17:0] r_dxa0, r_dya0, r_dxa1, r_dya1, r_dxa2, r_dya2;
    reg signed [35:0] e0, e1, e2;
    reg signed [35:0] re0, re1, re2;

    reg signed [17:0] px, py, row_xmin, row_xmax, row_ymax;

    // 深度 plane 参数
    reg signed [18:0] dx1, dy1, dx2, dy2;
    reg signed [9:0]  dd1, dd2;
    reg signed [31:0] num_dx, num_dy;
    reg signed [31:0] gdx, gdy;
    reg signed [49:0] term_x, term_y;
    reg signed [31:0] z_fixed, z_row;

    // 深度除法器
    reg         gdiv_start;
    reg  [47:0] gdiv_dividend;
    reg  [31:0] gdiv_divisor;
    reg         gdiv_neg;
    wire        gdiv_busy;
    wire        gdiv_done;
    wire [47:0] gdiv_q;

    gpu_udiv48 u_gdiv (
        .clk      (clk),
        .reset    (reset),
        .start    (gdiv_start),
        .dividend (gdiv_dividend),
        .divisor  (gdiv_divisor),
        .busy     (gdiv_busy),
        .done     (gdiv_done),
        .quotient (gdiv_q)
    );

    // 像素写回流水
    reg        pend_valid;
    reg [15:0] pend_addr;
    reg [3:0]  pend_fb_we;
    reg [31:0] pend_fb_data;
    reg [7:0]  pend_z;
    reg        pend_z_en;
    reg        pend_odd;

    reg [1:0]  drain_cnt;

    // 组合辅助
    wire signed [17:0] diff_x_min = r_xmin - r_x0;
    wire signed [17:0] diff_x_1   = r_xmin - r_x1;
    wire signed [17:0] diff_x_2   = r_xmin - r_x2;
    wire signed [17:0] diff_y_min = r_ymin - r_y0;
    wire signed [17:0] diff_y_1   = r_ymin - r_y1;
    wire signed [17:0] diff_y_2   = r_ymin - r_y2;

    wire [31:0] mag_x = num_dx[31] ? (~num_dx + 32'd1) : num_dx;
    wire [31:0] mag_y = num_dy[31] ? (~num_dy + 32'd1) : num_dy;
    wire [31:0] qmag_g = (gdiv_q[47:31] != 17'd0) ? 32'h7fff_ffff : gdiv_q[31:0];

    function signed [31:0] sat32_64;
        input signed [63:0] v;
        begin
            if (v > 64'sd2147483647)
                sat32_64 = 32'sh7fff_ffff;
            else if (v < -64'sd2147483648)
                sat32_64 = 32'sh8000_0000;
            else
                sat32_64 = v[31:0];
        end
    endfunction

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

    // CMD_TRI 的屏幕坐标来自 arg0..arg2
    wire signed [17:0] cx0 = clamp_coord({{14{arg0[15]}}, arg0[15:0]});
    wire signed [17:0] cy0 = clamp_coord({{14{arg0[31]}}, arg0[31:16]});
    wire signed [17:0] cx1 = clamp_coord({{14{arg1[15]}}, arg1[15:0]});
    wire signed [17:0] cy1 = clamp_coord({{14{arg1[31]}}, arg1[31:16]});
    wire signed [17:0] cx2 = clamp_coord({{14{arg2[15]}}, arg2[15:0]});
    wire signed [17:0] cy2 = clamp_coord({{14{arg2[31]}}, arg2[31:16]});

    // 面积
    wire signed [17:0] dx10 = r_x1 - r_x0;
    wire signed [17:0] dy10 = r_y1 - r_y0;
    wire signed [17:0] dx20 = r_x2 - r_x0;
    wire signed [17:0] dy20 = r_y2 - r_y0;
    wire signed [35:0] area_w = (dx10 * dy20) - (dy10 * dx20);

    wire swap = (!tri_cull) && (r_area < 36'sd0);

    wire signed [17:0] ux0 = r_x0;
    wire signed [17:0] uy0 = r_y0;
    wire signed [17:0] ux1 = swap ? r_x2 : r_x1;
    wire signed [17:0] uy1 = swap ? r_y2 : r_y1;
    wire signed [17:0] ux2 = swap ? r_x1 : r_x2;
    wire signed [17:0] uy2 = swap ? r_y1 : r_y2;

    wire signed [17:0] aw0 = r_y2 - r_y1;
    wire signed [17:0] bw0 = r_x2 - r_x1;
    wire signed [17:0] aw1 = r_y0 - r_y2;
    wire signed [17:0] bw1 = r_x0 - r_x2;
    wire signed [17:0] aw2 = r_y1 - r_y0;
    wire signed [17:0] bw2 = r_x1 - r_x0;

    wire signed [17:0] minx_w = min3(r_x0, r_x1, r_x2);
    wire signed [17:0] maxx_w = max3(r_x0, r_x1, r_x2);
    wire signed [17:0] miny_w = min3(r_y0, r_y1, r_y2);
    wire signed [17:0] maxy_w = max3(r_y0, r_y1, r_y2);

    wire tri_ok_r = (r_area != 36'sd0) &&
                    (r_xmax >= 0) && (r_xmin <= 18'sd319) &&
                    (r_ymax >= 0) && (r_ymin <= 18'sd239);

    wire signed [17:0] xmin_w = (minx_w < 0) ? 18'sd0 : minx_w;
    wire signed [17:0] xmax_w = (maxx_w > 18'sd319) ? 18'sd319 : maxx_w;
    wire signed [17:0] ymin_w = (miny_w < 0) ? 18'sd0 : miny_w;
    wire signed [17:0] ymax_w = (maxy_w > 18'sd239) ? 18'sd239 : maxy_w;

    wire signed [17:0] dxa0_w = diff_x_1;
    wire signed [17:0] dya0_w = diff_y_1;
    wire signed [17:0] dxa1_w = diff_x_2;
    wire signed [17:0] dya1_w = diff_y_2;
    wire signed [17:0] dxa2_w = diff_x_min;
    wire signed [17:0] dya2_w = diff_y_min;

    wire signed [35:0] e2_w = (r_dxa2 * r_a2) - (r_dya2 * r_b2);
    wire inside_w = (e0 <= 0) && (e1 <= 0) && (e2 <= 0);
    wire [15:0] tri_addr = (py[7:0] * 16'd160) + {7'd0, px[8:1]};

    assign z_raddr = tri_addr;

    wire signed [31:0] z_sh = z_fixed >>> 16;
    wire [7:0] z_byte_w = (z_sh < 0) ? 8'd0 :
                          (z_sh > 32'sd255) ? 8'd255 : z_sh[7:0];

    // 光照组合
    wire signed [15:0] nx16 = {{8{fnx[7]}}, fnx};
    wire signed [15:0] ny16 = {{8{fny[7]}}, fny};
    wire signed [15:0] nz16 = {{8{fnz[7]}}, fnz};
    wire signed [31:0] dot_w = nx16 * light_x + ny16 * light_y + nz16 * light_z;

    wire signed [31:0] dot_pos = (dot_r > 32'sd0) ? dot_r : 32'sd0;
    wire signed [31:0] diff_b  = dot_pos >>> 10;
    wire signed [31:0] bright_t = {{26{1'b0}}, ambient} + diff_b;
    wire [5:0] bright_w = (bright_t > 32'sd32) ? 6'd32 :
                          (bright_t < 0) ? 6'd0 : bright_t[5:0];

    // 颜色除法与基色相乘分开两拍, 避免 dot_r 到 tri_color 的组合长链
    wire [4:0] base_r_c = base_color[15:11];
    wire [5:0] base_g_c = base_color[10:5];
    wire [4:0] base_b_c = base_color[4:0];
    wire [10:0] r_mul_c = base_r_c * tri_bright;
    wire [11:0] g_mul_c = base_g_c * tri_bright;
    wire [10:0] b_mul_c = base_b_c * tri_bright;
    wire [4:0] out_r_c = r_mul_c[9:5];
    wire [5:0] out_g_c = g_mul_c[10:5];
    wire [4:0] out_b_c = b_mul_c[9:5];

    // 命令握手
    assign cmd_consume = cmd_valid &&
                         ((state == S_IDLE) || (state == S_ARG));

    assign busy = (state != S_IDLE) || !cmd_empty || cmd_valid ||
                  pend_valid || (|fb_we) || (|z_we);

    initial begin
        state = S_IDLE;
        cur_op = 8'd0;
        arg_idx = 5'd0;
        arg_need = 5'd0;
        arg0 = 32'd0; arg1 = 32'd0; arg2 = 32'd0; arg3 = 32'd0;
        clr_color = 16'd0; clr_addr = 16'd0;
        cur_idx = 16'd0; draw_ptr = 16'd0; draw_rem = 16'd0;
        draw_mode = 1'b0; draw_count_lat = 16'd0; base_color = 16'd0;
        idx0 = 16'd0; idx1 = 16'd0; idx2 = 16'd0;
        fnx = 8'sd0; fny = 8'sd0; fnz = 8'sd0; vtx_num = 2'd0;
        light_x = 16'sd0; light_y = 16'sd0; light_z = 16'sd0;
        ambient = 6'd0; dot_r = 32'sd0; tri_bright = 6'd0;
        vx0 = 18'sd0; vy0 = 18'sd0; vx1 = 18'sd0; vy1 = 18'sd0;
        vx2 = 18'sd0; vy2 = 18'sd0;
        vd0 = 8'd0; vd1 = 8'd0; vd2 = 8'd0;
        tri_cull = 1'b0; tri_z_en = 1'b0; tri_color = 16'd0;
        r_x0 = 18'sd0; r_y0 = 18'sd0; r_x1 = 18'sd0; r_y1 = 18'sd0;
        r_x2 = 18'sd0; r_y2 = 18'sd0;
        r_d0 = 8'd0; r_d1 = 8'd0; r_d2 = 8'd0;
        r_a0 = 18'sd0; r_b0 = 18'sd0; r_a1 = 18'sd0; r_b1 = 18'sd0;
        r_a2 = 18'sd0; r_b2 = 18'sd0;
        r_xmin = 18'sd0; r_xmax = 18'sd0; r_ymin = 18'sd0; r_ymax = 18'sd0;
        r_area = 36'sd0; r_A = 32'd0;
        r_dxa0 = 18'sd0; r_dya0 = 18'sd0;
        r_dxa1 = 18'sd0; r_dya1 = 18'sd0; r_dxa2 = 18'sd0; r_dya2 = 18'sd0;
        e0 = 36'sd0; e1 = 36'sd0; e2 = 36'sd0;
        re0 = 36'sd0; re1 = 36'sd0; re2 = 36'sd0;
        px = 18'sd0; py = 18'sd0;
        row_xmin = 18'sd0; row_xmax = 18'sd0; row_ymax = 18'sd0;
        dx1 = 19'sd0; dy1 = 19'sd0; dx2 = 19'sd0; dy2 = 19'sd0;
        dd1 = 10'sd0; dd2 = 10'sd0;
        num_dx = 32'sd0; num_dy = 32'sd0;
        gdx = 32'sd0; gdy = 32'sd0;
        term_x = 50'sd0; term_y = 50'sd0;
        z_fixed = 32'sd0; z_row = 32'sd0;
        gdiv_start = 1'b0; gdiv_dividend = 48'd0; gdiv_divisor = 32'd0;
        gdiv_neg = 1'b0;
        pend_valid = 1'b0; pend_addr = 16'd0; pend_fb_we = 4'd0;
        pend_fb_data = 32'd0; pend_z = 8'd0; pend_z_en = 1'b0; pend_odd = 1'b0;
        drain_cnt = 2'd0;
        mat_we = 1'b0; mat_idx = 4'd0; mat_data = 32'sd0;
        depth_we = 1'b0; depth_scale = 16'sd0; depth_bias = 16'sd0;
        xf_start = 1'b0; xf_vx = 16'sd0; xf_vy = 16'sd0; xf_vz = 16'sd0;
        tri_count = 32'd0; pix_count = 32'd0; cmd_count = 32'd0;
        frame_cycles = 32'd0; present_pulse = 1'b0; fence_done = 32'd0;
        fb_addr = 16'd0; fb_data = 32'd0; fb_we = 4'b0000;
        z_addr = 16'd0; z_wdata = 16'd0; z_we = 2'b00;
    end

    // 跳过当前三角形
    wire [5:0] tri_skip_state = draw_mode ? S_NEXT_TRI : S_IDLE;

    always @(posedge clk) begin
        if (reset) begin
            state <= S_IDLE;
            fb_we <= 4'b0000;
            z_we <= 2'b00;
            present_pulse <= 1'b0;
            frame_cycles <= 32'd0;
            tri_count <= 32'd0;
            pix_count <= 32'd0;
            cmd_count <= 32'd0;
            clr_addr <= 16'd0;
            pend_valid <= 1'b0;
            draw_mode <= 1'b0;
            draw_ptr <= 16'd0;
            draw_rem <= 16'd0;
            mat_we <= 1'b0;
            depth_we <= 1'b0;
            xf_start <= 1'b0;
            gdiv_start <= 1'b0;
        end else begin
            // 默认单拍脉冲和写使能
            present_pulse <= 1'b0;
            fb_we <= 4'b0000;
            z_we <= 2'b00;
            mat_we <= 1'b0;
            depth_we <= 1'b0;
            xf_start <= 1'b0;
            gdiv_start <= 1'b0;

            if (busy)
                frame_cycles <= frame_cycles + 1'b1;

            // 像素写回流水第二级: 使用上一拍锁存的像素和深度读数据
            if (pend_valid) begin
                if (!pend_z_en ||
                    (pend_z > (pend_odd ? z_rdata[15:8] : z_rdata[7:0]))) begin
                    fb_we   <= pend_fb_we;
                    fb_addr <= pend_addr;
                    fb_data <= pend_fb_data;
                    pix_count <= pix_count + 1'b1;
                    if (pend_z_en) begin
                        z_we    <= pend_odd ? 2'b10 : 2'b01;
                        z_addr  <= pend_addr;
                        z_wdata <= {pend_z, pend_z};
                    end
                end
            end

            // 像素发射流水第一级
            if (state == S_TRI) begin
                pend_valid <= inside_w;
                if (inside_w) begin
                    pend_addr    <= tri_addr;
                    pend_fb_we   <= px[0] ? 4'b1100 : 4'b0011;
                    pend_fb_data <= {tri_color, tri_color};
                    pend_z       <= tri_z_en ? z_byte_w : 8'd0;
                    pend_z_en    <= tri_z_en;
                    pend_odd     <= px[0];
                end
            end else begin
                pend_valid <= 1'b0;
            end

            case (state)
                S_IDLE: begin
                    if (cmd_valid) begin
                        cmd_count <= cmd_count + 1'b1;
                        cur_op    <= cmd_data[31:24];
                        case (cmd_data[31:24])
                            CMD_CLEAR:  begin arg_need <= 5'd1;  arg_idx <= 5'd0; state <= S_ARG; end
                            CMD_TRI:    begin arg_need <= 5'd4;  arg_idx <= 5'd0; state <= S_ARG; end
                            CMD_MATRIX: begin arg_need <= 5'd16; arg_idx <= 5'd0; state <= S_ARG; end
                            CMD_LIGHT:  begin arg_need <= 5'd4;  arg_idx <= 5'd0; state <= S_ARG; end
                            CMD_DRAW:   begin arg_need <= 5'd2;  arg_idx <= 5'd0; state <= S_ARG; end
                            CMD_DEPTH:  begin arg_need <= 5'd1;  arg_idx <= 5'd0; state <= S_ARG; end
                            CMD_PRESENT: state <= S_PRESENT;
                            CMD_FENCE:   fence_done <= cmd_data[23:0];
                            default:     state <= S_IDLE;
                        endcase
                    end
                end

                S_ARG: begin
                    if (cmd_valid) begin
                        cmd_count <= cmd_count + 1'b1;
                        case (cur_op)
                            CMD_CLEAR: begin
                                clr_color <= cmd_data[15:0];
                                clr_addr  <= 16'd0;
                                state     <= S_CLR;
                            end
                            CMD_TRI: begin
                                case (arg_idx[1:0])
                                    2'd0: arg0 <= cmd_data;
                                    2'd1: arg1 <= cmd_data;
                                    2'd2: arg2 <= cmd_data;
                                    default: begin
                                        tri_color <= cmd_data[15:0];
                                        vx0 <= cx0; vy0 <= cy0;
                                        vx1 <= cx1; vy1 <= cy1;
                                        vx2 <= cx2; vy2 <= cy2;
                                        vd0 <= 8'd0; vd1 <= 8'd0; vd2 <= 8'd0;
                                        tri_cull <= 1'b0;
                                        tri_z_en <= 1'b0;
                                        draw_mode <= 1'b0;
                                        state <= S_SETUP0;
                                    end
                                endcase
                                if (arg_idx != 5'd3)
                                    arg_idx <= arg_idx + 1'b1;
                            end
                            CMD_MATRIX: begin
                                mat_we   <= 1'b1;
                                mat_idx  <= arg_idx[3:0];
                                mat_data <= cmd_data;
                                if (arg_idx == 5'd15)
                                    state <= S_IDLE;
                                else
                                    arg_idx <= arg_idx + 1'b1;
                            end
                            CMD_LIGHT: begin
                                case (arg_idx[1:0])
                                    2'd0: light_x <= cmd_data[15:0];
                                    2'd1: light_y <= cmd_data[15:0];
                                    2'd2: light_z <= cmd_data[15:0];
                                    default: begin
                                        ambient <= cmd_data[5:0];
                                        state <= S_IDLE;
                                    end
                                endcase
                                if (arg_idx != 5'd3)
                                    arg_idx <= arg_idx + 1'b1;
                            end
                            CMD_DEPTH: begin
                                depth_scale <= cmd_data[15:0];
                                depth_bias  <= cmd_data[31:16];
                                depth_we    <= 1'b1;
                                state <= S_IDLE;
                            end
                            CMD_DRAW: begin
                                if (arg_idx == 5'd0) begin
                                    draw_count_lat <= cmd_data[15:0];
                                    arg_idx <= 5'd1;
                                end else begin
                                    base_color <= cmd_data[15:0];
                                    tri_cull   <= 1'b1;
                                    tri_z_en   <= 1'b1;
                                    draw_mode  <= 1'b1;
                                    draw_ptr   <= 16'd0;
                                    draw_rem   <= draw_count_lat;
                                    state      <= S_NEXT_TRI;
                                end
                            end
                            default: state <= S_IDLE;
                        endcase
                    end
                end

                S_CLR: begin
                    fb_we   <= 4'b1111;
                    fb_addr <= clr_addr;
                    fb_data <= {clr_color, clr_color};
                    z_we    <= 2'b11;
                    z_addr  <= clr_addr;
                    z_wdata <= 16'h0000;
                    if (clr_addr == 16'd38399)
                        state <= S_IDLE;
                    else
                        clr_addr <= clr_addr + 1'b1;
                end

                // ------------------------------------------------
                // 索引三角形循环
                S_NEXT_TRI: begin
                    if (draw_rem == 16'd0) begin
                        draw_mode <= 1'b0;
                        state     <= S_IDLE;
                    end else begin
                        state <= S_TRI_FETCH;
                    end
                end

                S_TRI_FETCH: begin
                    idx0   <= tri_rdata[15:0];
                    idx1   <= tri_rdata[31:16];
                    idx2   <= tri_rdata[47:32];
                    fnx    <= $signed(tri_rdata[71:64]);
                    fny    <= $signed(tri_rdata[79:72]);
                    fnz    <= $signed(tri_rdata[87:80]);
                    cur_idx <= tri_rdata[15:0];
                    vtx_num <= 2'd0;
                    draw_ptr <= draw_ptr + 1'b1;
                    draw_rem <= draw_rem - 1'b1;
                    state  <= S_TRI_SHADE1;
                end

                S_TRI_SHADE1: begin
                    dot_r <= dot_w;
                    state <= S_TRI_SHADE2;
                end

                S_TRI_SHADE2: begin
                    tri_bright <= bright_w;
                    state <= S_TRI_SHADE3;
                end

                S_TRI_SHADE3: begin
                    tri_color <= {out_r_c, out_g_c, out_b_c};
                    state <= S_VTX_ADDR;
                end

                S_VTX_ADDR: begin
                    state <= S_VTX_FETCH;
                end

                S_VTX_FETCH: begin
                    xf_vx <= $signed(vtx_rdata[15:0]);
                    xf_vy <= $signed(vtx_rdata[31:16]);
                    xf_vz <= $signed(vtx_rdata[47:32]);
                    xf_start <= 1'b1;
                    state <= S_VTX_GO;
                end

                S_VTX_GO: begin
                    xf_start <= 1'b0;
                    state <= S_VTX_WAIT;
                end

                S_VTX_WAIT: begin
                    if (xf_done) begin
                        case (vtx_num)
                            2'd0: begin vx0 <= xf_sx; vy0 <= xf_sy; vd0 <= xf_depth; end
                            2'd1: begin vx1 <= xf_sx; vy1 <= xf_sy; vd1 <= xf_depth; end
                            default: begin vx2 <= xf_sx; vy2 <= xf_sy; vd2 <= xf_depth; end
                        endcase
                        if (!xf_valid) begin
                            state <= tri_skip_state;
                        end else if (vtx_num == 2'd2) begin
                            state <= S_SETUP0;
                        end else begin
                            vtx_num <= vtx_num + 1'b1;
                            case (vtx_num)
                                2'd0: cur_idx <= idx1;
                                default: cur_idx <= idx2;
                            endcase
                            state <= S_VTX_ADDR;
                        end
                    end
                end

                // ------------------------------------------------
                // 三角形 setup
                S_SETUP0: begin
                    r_x0 <= clamp_coord({{14{vx0[15]}}, vx0[15:0]});
                    r_y0 <= clamp_coord({{14{vy0[15]}}, vy0[15:0]});
                    r_x1 <= clamp_coord({{14{vx1[15]}}, vx1[15:0]});
                    r_y1 <= clamp_coord({{14{vy1[15]}}, vy1[15:0]});
                    r_x2 <= clamp_coord({{14{vx2[15]}}, vx2[15:0]});
                    r_y2 <= clamp_coord({{14{vy2[15]}}, vy2[15:0]});
                    r_d0 <= vd0;
                    r_d1 <= vd1;
                    r_d2 <= vd2;
                    state <= S_SETUP1;
                end

                S_SETUP1: begin
                    r_area <= area_w;
                    state  <= S_SETUP2;
                end

                S_SETUP2: begin
                    if (tri_cull && (r_area <= 36'sd0)) begin
                        state <= tri_skip_state;
                    end else begin
                        r_x0 <= ux0; r_y0 <= uy0;
                        r_x1 <= ux1; r_y1 <= uy1;
                        r_x2 <= ux2; r_y2 <= uy2;
                        r_d1 <= swap ? r_d2 : r_d1;
                        r_d2 <= swap ? r_d1 : r_d2;
                        state <= S_SETUP2B;
                    end
                end

                S_SETUP2B: begin
                    r_a0 <= aw0; r_b0 <= bw0;
                    r_a1 <= aw1; r_b1 <= bw1;
                    r_a2 <= aw2; r_b2 <= bw2;
                    r_xmin <= xmin_w; r_xmax <= xmax_w;
                    r_ymin <= ymin_w; r_ymax <= ymax_w;
                    r_A <= r_area[31:0];
                    state <= S_SETUP1B;
                end

                S_SETUP1B: begin
                    if (tri_ok_r) begin
                        tri_count <= tri_count + 1'b1;
                        state <= tri_z_en ? S_DEPTH0 : S_SETUP3A;
                    end else begin
                        state <= tri_skip_state;
                    end
                end

                // ------------------------------------------------
                // 深度平面梯度
                S_DEPTH0: begin
                    dx1 <= r_x1 - r_x0;
                    dy1 <= r_y1 - r_y0;
                    dx2 <= r_x2 - r_x0;
                    dy2 <= r_y2 - r_y0;
                    dd1 <= $signed({2'b00, r_d1}) - $signed({2'b00, r_d0});
                    dd2 <= $signed({2'b00, r_d2}) - $signed({2'b00, r_d0});
                    state <= S_DEPTH1;
                end

                S_DEPTH1: begin
                    num_dx <= dd1 * dy2 - dd2 * dy1;
                    num_dy <= dd2 * dx1 - dd1 * dx2;
                    state <= S_DEPTH2;
                end

                S_DEPTH2: begin
                    gdiv_start    <= 1'b1;
                    gdiv_dividend <= {mag_x, 16'd0};
                    gdiv_divisor  <= r_A;
                    gdiv_neg      <= num_dx[31];
                    state <= S_DEPTH2B;
                end

                S_DEPTH2B: begin
                    gdiv_start <= 1'b0;
                    state <= S_DEPTH3;
                end

                S_DEPTH3: begin
                    if (gdiv_done) begin
                        gdx <= gdiv_neg ? -$signed(qmag_g) : $signed(qmag_g);
                        gdiv_dividend <= {mag_y, 16'd0};
                        gdiv_divisor  <= r_A;
                        gdiv_neg      <= num_dy[31];
                        gdiv_start    <= 1'b1;
                        state <= S_DEPTH4B;
                    end
                end

                S_DEPTH4B: begin
                    gdiv_start <= 1'b0;
                    state <= S_DEPTH4;
                end

                S_DEPTH4: begin
                    if (gdiv_done) begin
                        gdy <= gdiv_neg ? -$signed(qmag_g) : $signed(qmag_g);
                        state <= S_DEPTH5;
                    end
                end

                S_DEPTH5: begin
                    term_x <= $signed(gdx) * $signed(diff_x_min);
                    term_y <= $signed(gdy) * $signed(diff_y_min);
                    state <= S_DEPTH6;
                end

                S_DEPTH6: begin
                    z_fixed <= sat32_64(
                        $signed({{56{1'b0}}, r_d0} << 16) +
                        $signed({{14{term_x[49]}}, term_x}) +
                        $signed({{14{term_y[49]}}, term_y}));
                    z_row <= sat32_64(
                        $signed({{56{1'b0}}, r_d0} << 16) +
                        $signed({{14{term_x[49]}}, term_x}) +
                        $signed({{14{term_y[49]}}, term_y}));
                    state <= S_SETUP3A;
                end

                S_SETUP3A: begin
                    r_dxa0 <= dxa0_w;
                    r_dya0 <= dya0_w;
                    r_dxa1 <= dxa1_w;
                    r_dya1 <= dya1_w;
                    r_dxa2 <= dxa2_w;
                    r_dya2 <= dya2_w;
                    state  <= S_SETUP3;
                end

                S_SETUP3: begin
                    e0    <= (r_dxa0 * r_a0) - (r_dya0 * r_b0);
                    state <= S_SETUP4;
                end

                S_SETUP4: begin
                    e1    <= (r_dxa1 * r_a1) - (r_dya1 * r_b1);
                    state <= S_SETUP5;
                end

                S_SETUP5: begin
                    e2        <= e2_w;
                    re0       <= e0;
                    re1       <= e1;
                    re2       <= e2_w;
                    px        <= r_xmin;
                    py        <= r_ymin;
                    row_xmin  <= r_xmin;
                    row_xmax  <= r_xmax;
                    row_ymax  <= r_ymax;
                    if (!tri_z_en) begin
                        z_fixed <= 32'sd0;
                        z_row   <= 32'sd0;
                    end
                    state     <= S_TRI;
                end

                // ------------------------------------------------
                S_TRI: begin
                    if (px == row_xmax) begin
                        px <= row_xmin;
                        if (py == row_ymax) begin
                            state <= S_DRAIN;
                            drain_cnt <= 2'd0;
                        end else begin
                            py <= py + 1'b1;
                            re0 <= re0 - r_b0;
                            re1 <= re1 - r_b1;
                            re2 <= re2 - r_b2;
                            e0 <= re0 - r_b0;
                            e1 <= re1 - r_b1;
                            e2 <= re2 - r_b2;
                            z_row   <= z_row + gdy;
                            z_fixed <= z_row + gdy;
                        end
                    end else begin
                        px <= px + 1'b1;
                        e0 <= e0 + r_a0;
                        e1 <= e1 + r_a1;
                        e2 <= e2 + r_a2;
                        z_fixed <= z_fixed + gdx;
                    end
                end

                S_DRAIN: begin
                    if (drain_cnt == 2'd1)
                        state <= tri_skip_state;
                    else
                        drain_cnt <= drain_cnt + 1'b1;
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

    (* ram_style = "block", ram_decomp = "power" *) reg [31:0] mem [0:38399];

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
