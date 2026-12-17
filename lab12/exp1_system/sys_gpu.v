`timescale 1ns / 1ps

// ----------------------------------------------------------------------
// 3D 图形子系统 M3: 命令 FIFO、顶点变换、裁剪、光照、纹理、雾与双缓冲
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
// 帧缓冲是 320x240 RGB444 双缓冲, 每像素一个地址, 扫描输出 2 倍放大到
// 640x480. GPU 渲染后台页, PRESENT 后在下一个 VSYNC 上升沿交换前后台.
// 深度缓冲是 320x240 8 位, 16 位一字放两个像素, 0 最远, 255 最近.
// 顶点 U 存 17 位连续坐标以消除圆柱 UV 接缝; 亮度与纹理坐标一样按
// (B*D)/D 做像素级透视校正.
// ----------------------------------------------------------------------
module sys_gpu #(
    parameter [8*255:0] VTX_FILE = "bunny_vtx.hex",
    parameter [8*255:0] TRI_FILE = "bunny_tri.hex",
    parameter [8*255:0] TEX_FILE = "tex_atlas.hex"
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

    wire [16:0] fb_waddr;
    wire [11:0] fb_wdata;
    wire        fb_we;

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

    // 双缓冲翻页: clk100 域 PRESENT 触发请求, pclk 域在 VSYNC 上升沿交换
    // 前后台并把新前台页同步回 clk100 域. pres_tog 同时作为翻页请求.
    reg        pres_tog;
    reg        front_page;
    (* ASYNC_REG = "TRUE" *) reg [1:0] req_sync_p;
    (* ASYNC_REG = "TRUE" *) reg [1:0] front_sync100;
    wire       render_page = ~front_sync100[1];
    wire       present_ack = (front_sync100[1] == pres_tog);

    // 矩阵/深度参数写口, 顶点变换接口
    wire               mat_we;
    wire [3:0]         mat_idx;
    wire signed [31:0] mat_data;
    wire               depth_we;
    wire signed [15:0] depth_scale;
    wire signed [15:0] depth_bias;
    wire               xf_start;
    wire               xf_mode_proj;
    wire signed [15:0] xf_vx, xf_vy, xf_vz;
    wire signed [31:0] xf_px, xf_py, xf_pz, xf_pw;
    wire               xf_done;
    wire               xf_valid;
    wire signed [31:0] xf_clip_x, xf_clip_y, xf_clip_z, xf_clip_w;
    wire signed [17:0] xf_sx, xf_sy;
    wire [7:0]         xf_depth;
    wire [15:0]        xf_invw;

    gpu_core #(
        .VTX_FILE (VTX_FILE),
        .TRI_FILE (TRI_FILE),
        .TEX_FILE (TEX_FILE)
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
        .present_ack   (present_ack),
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
        .xf_mode_proj  (xf_mode_proj),
        .xf_vx         (xf_vx),
        .xf_vy         (xf_vy),
        .xf_vz         (xf_vz),
        .xf_px         (xf_px),
        .xf_py         (xf_py),
        .xf_pz         (xf_pz),
        .xf_pw         (xf_pw),
        .xf_done       (xf_done),
        .xf_valid      (xf_valid),
        .xf_clip_x     (xf_clip_x),
        .xf_clip_y     (xf_clip_y),
        .xf_clip_z     (xf_clip_z),
        .xf_clip_w     (xf_clip_w),
        .xf_sx         (xf_sx),
        .xf_sy         (xf_sy),
        .xf_depth      (xf_depth),
        .xf_invw       (xf_invw),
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
        .mode_proj    (xf_mode_proj),
        .vx_in        (xf_vx),
        .vy_in        (xf_vy),
        .vz_in        (xf_vz),
        .pin_x        (xf_px),
        .pin_y        (xf_py),
        .pin_z        (xf_pz),
        .pin_w        (xf_pw),
        .done         (xf_done),
        .valid        (xf_valid),
        .clip_x       (xf_clip_x),
        .clip_y       (xf_clip_y),
        .clip_z       (xf_clip_z),
        .clip_w       (xf_clip_w),
        .sx           (xf_sx),
        .sy           (xf_sy),
        .depth        (xf_depth),
        .invw         (xf_invw)
    );

    // ------------------------------------------------------------------
    // 帧缓冲: RGB444 双缓冲, 写口 clk100 写后台页, 读口 pclk 读前台页
    // ------------------------------------------------------------------

    wire [11:0] fb_rdata;

    wire [8:0]  scan_x = h_addr[9:1];
    wire [7:0]  scan_y = v_addr[8:1];
    wire [16:0] scan_addr = ({9'd0, scan_y} * 17'd320) + {8'd0, scan_x};

    gpu_fb u_fb (
        .wr_clk  (clk100),
        .wr_page (render_page),
        .wr_addr (fb_waddr),
        .wr_rgb  (fb_wdata),
        .wr_en   (fb_we),
        .rd_clk  (pclk),
        .rd_page (front_page),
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
    // 扫描输出: RGB444 相对像素坐标延迟三拍
    // ------------------------------------------------------------------

    reg [11:0] scan_pix;
    reg [11:0] scan_rgb;

    always @(posedge pclk) begin
        if (pclk_reset) begin
            scan_pix <= 12'd0;
            scan_rgb <= 12'd0;
        end else begin
            scan_pix <= fb_rdata;
            scan_rgb <= scan_pix;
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

    // clk100 域同步前台页, 并检测 PRESENT 翻页完成
    initial front_sync100 = 2'b00;
    always @(posedge clk100) begin
        if (rst100)
            front_sync100 <= 2'b00;
        else
            front_sync100 <= {front_sync100[0], front_page};
    end

    // 场同步计数在 pclk 域, 每个上升沿翻转一次, 再同步到 cpu 域计数;
    // 有未完成的 PRESENT 请求时同时交换前后台页.
    reg vs_d;
    reg vs_tog;
    initial begin
        front_page = 1'b0;
        req_sync_p = 2'b00;
    end
    always @(posedge pclk) begin
        if (pclk_reset) begin
            vs_d       <= 1'b0;
            vs_tog     <= 1'b0;
            req_sync_p <= 2'b00;
            front_page <= 1'b0;
        end else begin
            req_sync_p <= {req_sync_p[0], pres_tog};
            vs_d <= vsync;
            if (vsync && !vs_d) begin
                vs_tog <= ~vs_tog;
                if (req_sync_p[1] != front_page)
                    front_page <= req_sync_p[1];
            end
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

    reg rempty_r;
    assign wfull  = wfull_r;
    assign rempty = rempty_r;
    assign rvalid = !rempty_r;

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

    // 读口. 16 项深度很小, 用分布式 RAM 加一拍输出寄存器,
    // 寄存器放在 rclk 域, 预取下一项, 保证 rdata 与当前 rbin 对齐.
    reg [31:0] rdata_r;
    assign rdata = rdata_r;
    always @(posedge rclk) begin
        if (rrst)
            rdata_r <= 32'd0;
        else
            rdata_r <= mem[rbin_nxt[3:0]];
    end

    always @(posedge rclk) begin
        if (rrst) begin
            rbin      <= 5'd0;
            rgray     <= 5'd0;
            rq1_wgray <= 5'd0;
            rq2_wgray <= 5'd0;
            rempty_r  <= 1'b1;
        end else begin
            rbin  <= rbin_nxt;
            rgray <= rgray_nxt;
            rq1_wgray <= wgray;
            rq2_wgray <= rq1_wgray;
            rempty_r  <= (rgray_nxt == rq1_wgray);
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
// 56 位除 32 位无符号逐位除法器, 用于三角形属性平面梯度
// ----------------------------------------------------------------------
module gpu_udiv56 (
    input  wire        clk,
    input  wire        reset,
    input  wire        start,
    input  wire [55:0] dividend,
    input  wire [31:0] divisor,
    output reg         busy,
    output reg         done,
    output reg  [55:0] quotient
);

    reg [55:0] dvd;
    reg [55:0] q;
    reg [31:0] dvs;
    reg [32:0] rem;
    reg [5:0]  cnt;

    wire [32:0] rem_sh = {rem[31:0], dvd[55]};
    wire        ge     = (rem_sh >= {1'b0, dvs});
    wire [32:0] rem_nx = ge ? (rem_sh - {1'b0, dvs}) : rem_sh;
    wire [55:0] q_nx   = {q[54:0], ge};

    always @(posedge clk) begin
        if (reset) begin
            busy     <= 1'b0;
            done     <= 1'b0;
            quotient <= 56'd0;
            dvd      <= 56'd0;
            q        <= 56'd0;
            dvs      <= 32'd0;
            rem      <= 33'd0;
            cnt      <= 6'd0;
        end else begin
            done <= 1'b0;
            if (start) begin
                dvd   <= dividend;
                dvs   <= divisor;
                rem   <= 33'd0;
                q     <= 56'd0;
                cnt   <= 6'd56;
                busy  <= 1'b1;
            end else if (busy) begin
                dvd <= {dvd[54:0], 1'b0};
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
// 24 位分子除 16 位分母, 每拍一位共 10 拍, 用于纹理坐标 u/v 和亮度.
// 被除数小于除数 * 1024, 纹理坐标取低 8 位做环绕, 亮度取结果再缩小.
// ----------------------------------------------------------------------
module gpu_udiv_pix (
    input  wire        clk,
    input  wire        reset,
    input  wire        start,
    input  wire [23:0] dividend,
    input  wire [15:0] divisor,
    output reg         busy,
    output reg         done,
    output reg  [15:0] quotient
);

    reg [26:0] rem;
    reg [26:0] dsh;
    reg [9:0]  q;
    reg [3:0]  cnt;

    wire       ge       = (rem >= dsh);
    wire [9:0] qbit     = 10'd1 << (cnt - 4'd1);
    wire [9:0] q_nx     = ge ? (q | qbit) : q;
    wire [26:0] rem_nx  = ge ? (rem - dsh) : rem;

    always @(posedge clk) begin
        if (reset) begin
            busy     <= 1'b0;
            done     <= 1'b0;
            quotient <= 16'd0;
            rem      <= 27'd0;
            dsh      <= 27'd0;
            q        <= 10'd0;
            cnt      <= 4'd0;
        end else begin
            done <= 1'b0;
            if (start) begin
                rem  <= {3'b000, dividend};
                dsh  <= {2'b00, divisor, 9'd0};
                q    <= 10'd0;
                cnt  <= 4'd10;
                busy <= 1'b1;
            end else if (busy) begin
                rem <= rem_nx;
                dsh <= dsh >> 1;
                q   <= q_nx;
                if (cnt == 4'd1) begin
                    busy     <= 1'b0;
                    done     <= 1'b1;
                    quotient <= {6'd0, q_nx};
                    cnt      <= 4'd0;
                end else begin
                    cnt <= cnt - 1'b1;
                end
            end
        end
    end

endmodule


// ----------------------------------------------------------------------
// 顶点变换: 4x4 Q16.16 矩阵乘 [x,y,z,1] 输出裁剪坐标;
// 第二模式把裁剪坐标做透视除法, 输出屏幕坐标、8 位深度和 1/w.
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
    input  wire        mode_proj,
    input  wire signed [15:0] vx_in,
    input  wire signed [15:0] vy_in,
    input  wire signed [15:0] vz_in,
    input  wire signed [31:0] pin_x,
    input  wire signed [31:0] pin_y,
    input  wire signed [31:0] pin_z,
    input  wire signed [31:0] pin_w,
    output reg         done,
    output reg         valid,
    output wire signed [31:0] clip_x,
    output wire signed [31:0] clip_y,
    output wire signed [31:0] clip_z,
    output wire signed [31:0] clip_w,
    output reg  signed [17:0] sx,
    output reg  signed [17:0] sy,
    output reg  [7:0]  depth,
    output reg  [15:0] invw
);
    assign clip_x = clip0;
    assign clip_y = clip1;
    assign clip_z = clip2;
    assign clip_w = clip3;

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
    reg       mode_proj_r;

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
        mode_proj_r = 1'b0;
        done = 1'b0;
        valid = 1'b0;
        sx = 18'sd0;
        sy = 18'sd0;
        depth = 8'd0;
        invw = 16'd0;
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
                        mode_proj_r <= mode_proj;
                        done <= 1'b0;
                        valid <= 1'b0;
                        if (mode_proj) begin
                            clip0 <= pin_x;
                            clip1 <= pin_y;
                            clip2 <= pin_z;
                            clip3 <= pin_w;
                            if (pin_w > 32'sd0) begin
                                xs <= X_DIVREQ;
                            end else begin
                                done <= 1'b1;
                                xs <= X_IDLE;
                            end
                        end else begin
                            vx <= vx_in;
                            vy <= vy_in;
                            vz <= vz_in;
                            xs <= X_K0;
                        end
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
                    if (mode_proj_r) begin
                        if (sum3 > 54'sd0) begin
                            xs <= X_DIVREQ;
                        end else begin
                            valid <= 1'b0;
                            done <= 1'b1;
                            xs <= X_IDLE;
                        end
                    end else begin
                        clip0 <= sat32_54(sum0);
                        clip1 <= sat32_54(sum1);
                        clip2 <= sat32_54(sum2);
                        clip3 <= sat32_54(sum3);
                        valid <= 1'b1;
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
                    invw <= r_short_r;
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
    output wire [15:0] rd_data
);

    // 38400 字拆成 32768 和 5632 两个存储体, 避免深度向上取整到 65536.
    // 每个存储体单独一个写进程, 读口无条件寄存后再按 bank 选通,
    // 保证 Vivado 推断 Block RAM 而非分布式 RAM.
    (* ram_style = "block" *) reg [7:0] mem_lo0 [0:32767];
    (* ram_style = "block" *) reg [7:0] mem_hi0 [0:32767];
    (* ram_style = "block" *) reg [7:0] mem_lo1 [0:5631];
    (* ram_style = "block" *) reg [7:0] mem_hi1 [0:5631];

    always @(posedge wr_clk)
        if (wr_we[0] && !wr_addr[15])
            mem_lo0[wr_addr[14:0]] <= wr_data[7:0];
    always @(posedge wr_clk)
        if (wr_we[1] && !wr_addr[15])
            mem_hi0[wr_addr[14:0]] <= wr_data[15:8];
    always @(posedge wr_clk)
        if (wr_we[0] && wr_addr[15])
            mem_lo1[wr_addr[14:0]] <= wr_data[7:0];
    always @(posedge wr_clk)
        if (wr_we[1] && wr_addr[15])
            mem_hi1[wr_addr[14:0]] <= wr_data[15:8];

    reg [7:0] rd_lo0, rd_hi0, rd_lo1, rd_hi1;
    reg       rd_bank;

    always @(posedge wr_clk) begin
        rd_lo0  <= mem_lo0[rd_addr[14:0]];
        rd_hi0  <= mem_hi0[rd_addr[14:0]];
        rd_lo1  <= mem_lo1[rd_addr[14:0]];
        rd_hi1  <= mem_hi1[rd_addr[14:0]];
        rd_bank <= rd_addr[15];
    end

    assign rd_data = rd_bank ? {rd_hi1, rd_lo1} : {rd_hi0, rd_lo0};

endmodule


// ----------------------------------------------------------------------
// 命令处理、清屏、三角形 setup、深度测试与光栅
// ----------------------------------------------------------------------
module gpu_core #(
    parameter [8*255:0] VTX_FILE = "bunny_vtx.hex",
    parameter [8*255:0] TRI_FILE = "bunny_tri.hex",
    parameter [8*255:0] TEX_FILE = "tex_atlas.hex"
) (
    input  wire        clk,
    input  wire        reset,
    input  wire [31:0] cmd_data,
    input  wire        cmd_valid,
    input  wire        cmd_empty,
    output wire        cmd_consume,
    output wire        busy,
    output reg  [16:0] fb_addr,
    output reg  [11:0] fb_data,
    output reg         fb_we,
    input  wire        present_ack,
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
    output reg         xf_mode_proj,
    output reg  signed [15:0] xf_vx, xf_vy, xf_vz,
    output reg  signed [31:0] xf_px, xf_py, xf_pz, xf_pw,
    input  wire        xf_done,
    input  wire        xf_valid,
    input  wire signed [31:0] xf_clip_x, xf_clip_y, xf_clip_z, xf_clip_w,
    input  wire signed [17:0] xf_sx, xf_sy,
    input  wire [7:0]  xf_depth,
    input  wire [15:0] xf_invw,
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
                     CMD_DEPTH   = 8'h08,
                     CMD_TEX     = 8'h09,
                     CMD_FOG     = 8'h0A;

    localparam [5:0] S_IDLE       = 6'd0,
                     S_ARG        = 6'd1,
                     S_CLR        = 6'd2,
                     S_NEXT_TRI   = 6'd3,
                     S_TRI_FETCH  = 6'd4,
                     S_VTX_ADDR   = 6'd5,
                     S_VTX_FETCH  = 6'd6,
                     S_VTX_GO     = 6'd7,
                     S_VTX_WAIT   = 6'd8,
                     S_CLIP_SETUP = 6'd9,
                     S_CLIP_EDGE_LOAD = 6'd10,
                     S_CLIP_DIV_START = 6'd11,
                     S_CLIP_DIV_OFF   = 6'd12,
                     S_CLIP_WAIT      = 6'd13,
                     S_CLIP_INTERP    = 6'd14,
                     S_PROJ_INIT      = 6'd15,
                     S_PROJ_START     = 6'd16,
                     S_PROJ_GO        = 6'd17,
                     S_PROJ_WAIT      = 6'd18,
                     S_TRI_LOAD       = 6'd19,
                     S_SETUP0         = 6'd20,
                     S_SETUP1         = 6'd21,
                     S_SETUP2         = 6'd22,
                     S_SETUP2B        = 6'd23,
                     S_SETUP1B        = 6'd24,
                     S_ATTR_LOAD      = 6'd25,
                     S_ATTR_OFF       = 6'd26,
                     S_ATTR_WAIT      = 6'd27,
                     S_INIT_LOAD      = 6'd28,
                     S_INIT_STORE     = 6'd29,
                     S_SETUP3A        = 6'd36,
                     S_SETUP3         = 6'd37,
                     S_SETUP4         = 6'd38,
                     S_SETUP5         = 6'd39,
                     S_TRI            = 6'd40,
                     S_TRI_ADV        = 6'd41,
                     S_FRAG_Z         = 6'd42,
                     S_FRAG_DIV       = 6'd43,
                     S_FRAG_TEX       = 6'd44,
                     S_FRAG_SOLID     = 6'd51,
                     S_FRAG_BRIGHT    = 6'd52,
                     S_DRAIN          = 6'd45,
                     S_PRESENT        = 6'd46,
                     S_PRESENT2       = 6'd47,
                     S_FOG_START      = 6'd48,
                     S_FOG_OFF        = 6'd49,
                     S_FOG_WAIT       = 6'd50,
                     S_CLIP_MUL       = 6'd53,
                     S_CLIP_STORE     = 6'd54,
                     S_FRAG_SOLID2    = 6'd55,
                     S_FRAG_TEX2      = 6'd56,
                     S_ATTR_MUL       = 6'd57,
                     S_ATTR_ABS       = 6'd58,
                     S_FRAG_SOLID3    = 6'd59,
                     S_FRAG_DEPTH     = 6'd60,
                     S_CLIP_ADD       = 6'd61,
                     S_VTX_GO2        = 6'd62,
                     S_INIT_SUM1      = 6'd30,
                     S_INIT_SUM2      = 6'd31;

    localparam signed [31:0] W_NEAR = 32'sd4096;

    reg [5:0]  state;
    reg [7:0]  cur_op;
    reg [4:0]  arg_idx;
    reg [4:0]  arg_need;

    reg [31:0] arg0, arg1, arg2, arg3;

    reg [15:0] clr_color;
    reg [16:0] clr_addr;

    // 顶点/三角形/纹理 ROM
    (* rom_style = "block" *) reg [127:0] vtx_mem [0:1023];
    (* rom_style = "block" *) reg [127:0] tri_mem [0:2047];
    (* rom_style = "block" *) reg [7:0]   tex_mem [0:65535];
    initial begin
        $readmemh(VTX_FILE, vtx_mem);
        $readmemh(TRI_FILE, tri_mem);
        $readmemh(TEX_FILE, tex_mem);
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

    // 当前三角形的索引、面法线和顶点状态
    reg [15:0] idx0, idx1, idx2;
    reg signed [7:0] fnx, fny, fnz;
    reg [1:0]  vtx_num;

    // 光照与纹理/雾设置
    reg signed [15:0] light_x, light_y, light_z;
    reg [5:0]  ambient;
    reg        tex_enable;
    reg        fog_en;
    reg [15:0] fog_near_w, fog_far_w, fog_color_w, fog_slope;

    // 顶点取指与顶点光照
    reg [16:0] vu_lat;
    reg [15:0] vv_lat;
    reg signed [7:0] vnx_lat, vny_lat, vnz_lat;
    reg signed [31:0] vdot_r;

    // 原始三个顶点的裁剪坐标和属性
    reg signed [31:0] v0x, v0y, v0z, v0w;
    reg signed [31:0] v1x, v1y, v1z, v1w;
    reg signed [31:0] v2x, v2y, v2z, v2w;
    reg [16:0] v0u, v1u, v2u;
    reg [15:0] v0v, v1v, v2v;
    reg [15:0] v0b, v1b, v2b;

    // 裁剪后的多边形顶点缓存, 最多四个
    reg signed [31:0] b0x, b0y, b0z, b0w;
    reg signed [31:0] b1x, b1y, b1z, b1w;
    reg signed [31:0] b2x, b2y, b2z, b2w;
    reg signed [31:0] b3x, b3y, b3z, b3w;
    reg [16:0] b0u, b1u, b2u, b3u;
    reg [15:0] b0v, b1v, b2v, b3v;
    reg [15:0] b0b, b1b, b2b, b3b;
    reg signed [17:0] b0sx, b0sy, b1sx, b1sy, b2sx, b2sy, b3sx, b3sy;
    reg [7:0]  b0d, b1d, b2d, b3d;
    reg [15:0] b0iw, b1iw, b2iw, b3iw;
    reg [15:0] b0D, b1D, b2D, b3D;
    reg [23:0] b0nu, b1nu, b2nu, b3nu;
    reg [23:0] b0nv, b1nv, b2nv, b3nv;
    reg [23:0] b0nb, b1nb, b2nb, b3nb;

    reg [2:0] poly_n;
    reg [1:0] proj_idx;
    reg       sub_draw;

    // 裁剪控制
    reg       clip_step;
    reg [1:0] edge0_a, edge0_b, edge1_a, edge1_b;
    reg [1:0] tgt0, tgt1, clip_tgt;
    reg signed [31:0] ca_x, ca_y, ca_z, ca_w, cb_x, cb_y, cb_z, cb_w;
    reg signed [31:0] ca_u, ca_v, ca_b, cb_u, cb_v, cb_b;
    reg [15:0] clip_t;
    reg [2:0]  clip_comp;
    reg [1:0]  init_idx;

    // 三角形顶点寄存(投影后, 进入 setup)
    reg signed [17:0] vx0, vy0, vx1, vy1, vx2, vy2;
    reg [7:0]  vd0, vd1, vd2;
    reg [15:0] vD0, vD1, vD2;
    reg [23:0] vnu0, vnu1, vnu2, vnv0, vnv1, vnv2;
    reg [23:0] vb0, vb1, vb2;

    // 三角形参数
    reg               tri_cull;
    reg               tri_z_en;
    reg               tri_lit;
    reg               tri_tex_en;
    reg [15:0]        tri_color;

    // setup 寄存器
    reg signed [17:0] r_x0, r_y0, r_x1, r_y1, r_x2, r_y2;
    reg signed [17:0] r_a0, r_b0, r_a1, r_b1, r_a2, r_b2;
    reg signed [17:0] r_xmin, r_xmax, r_ymin, r_ymax;
    reg signed [35:0] r_area;
    reg [31:0]        r_A;
    reg [23:0] r_D0, r_D1, r_D2;
    reg [23:0] r_nu0, r_nu1, r_nu2;
    reg [23:0] r_nv0, r_nv1, r_nv2;
    reg [23:0] r_br0, r_br1, r_br2;

    reg signed [17:0] r_dxa0, r_dya0, r_dxa1, r_dya1, r_dxa2, r_dya2;
    reg signed [35:0] e0, e1, e2;
    reg signed [35:0] re0, re1, re2;
    reg signed [17:0] px, py, row_xmin, row_xmax, row_ymax;

    // 属性平面梯度和扫描累加器
    reg [1:0] attr_sel;
    reg signed [47:0] gd_dx, gd_dy;
    reg signed [47:0] gnu_dx, gnu_dy;
    reg signed [47:0] gnv_dx, gnv_dy;
    reg signed [47:0] gb_dx, gb_dy;
    reg signed [47:0] f_d, f_nu, f_nv, f_b;
    reg signed [47:0] row_d, row_nu, row_nv, row_b;
    reg signed [63:0] init_tx, init_ty;
    reg signed [63:0] init_sum_r;

    // 深度映射参数
    reg signed [15:0] depth_scale_r, depth_bias_r;

    // 裁剪坐标插值用 48/32 除法器
    reg         cdiv_start;
    reg  [47:0] cdiv_dividend;
    reg  [31:0] cdiv_divisor;
    wire        cdiv_busy;
    wire        cdiv_done;
    wire [47:0] cdiv_q;

    gpu_udiv48 u_cdiv (
        .clk      (clk),
        .reset    (reset),
        .start    (cdiv_start),
        .dividend (cdiv_dividend),
        .divisor  (cdiv_divisor),
        .busy     (cdiv_busy),
        .done     (cdiv_done),
        .quotient (cdiv_q)
    );

    // 属性平面梯度: 两个 56 位除法器并行算 x/y 方向
    reg         xdiv_start, ydiv_start;
    reg  [55:0] xdiv_dividend, ydiv_dividend;
    reg  [31:0] xdiv_divisor, ydiv_divisor;
    reg         xdiv_neg, ydiv_neg;
    wire        xdiv_busy, ydiv_busy;
    wire        xdiv_done, ydiv_done;
    wire [55:0] xdiv_q, ydiv_q;

    gpu_udiv56 u_gdivx (
        .clk      (clk),
        .reset    (reset),
        .start    (xdiv_start),
        .dividend (xdiv_dividend),
        .divisor  (xdiv_divisor),
        .busy     (xdiv_busy),
        .done     (xdiv_done),
        .quotient (xdiv_q)
    );

    gpu_udiv56 u_gdivy (
        .clk      (clk),
        .reset    (reset),
        .start    (ydiv_start),
        .dividend (ydiv_dividend),
        .divisor  (ydiv_divisor),
        .busy     (ydiv_busy),
        .done     (ydiv_done),
        .quotient (ydiv_q)
    );

    // 像素纹理坐标与亮度除法: u/v/亮度三路并行, 各 10 拍
    reg         pu_start, pv_start, pb_start;
    reg  [23:0] pu_dividend, pv_dividend, pb_dividend;
    reg  [15:0] pu_divisor, pv_divisor, pb_divisor;
    wire        pu_busy, pv_busy, pb_busy;
    wire        pu_done, pv_done, pb_done;
    wire [15:0] pu_q, pv_q, pb_q;

    gpu_udiv_pix u_pdivu (
        .clk      (clk),
        .reset    (reset),
        .start    (pu_start),
        .dividend (pu_dividend),
        .divisor  (pu_divisor),
        .busy     (pu_busy),
        .done     (pu_done),
        .quotient (pu_q)
    );

    gpu_udiv_pix u_pdivv (
        .clk      (clk),
        .reset    (reset),
        .start    (pv_start),
        .dividend (pv_dividend),
        .divisor  (pv_divisor),
        .busy     (pv_busy),
        .done     (pv_done),
        .quotient (pv_q)
    );

    gpu_udiv_pix u_pdivb (
        .clk      (clk),
        .reset    (reset),
        .start    (pb_start),
        .dividend (pb_dividend),
        .divisor  (pb_divisor),
        .busy     (pb_busy),
        .done     (pb_done),
        .quotient (pb_q)
    );

    wire [15:0] tex_addr = {pv_q[7:0], pu_q[7:0]};
    wire [16:0] pb_sum = {1'b0, pb_q} + 17'd2;
    wire [5:0] bright_corr_w = (pb_sum[7:2] > 6'd32) ? 6'd32 : pb_sum[7:2];
    reg  [7:0]  tex_rdata;
    always @(posedge clk)
        tex_rdata <= tex_mem[tex_addr];

    // 像素流水与写回
    reg [16:0] pix_addr;
    reg        pix_odd;
    reg [7:0]  pix_z;
    reg [15:0] d_int_r;
    reg [23:0] nu_int_r, nv_int_r, nb_int_r;
    reg [5:0]  bright_r;
    reg [5:0]  fog_amt_r;
    reg [8:0]  fog_diff_r;
    reg        fog_full_r;
    reg [15:0] tex_lit_r;
    reg [15:0] solid_lit_r;
    reg [1:0]  drain_cnt;

    // ------------------------------------------------------------------
    // 组合辅助函数与线网
    // ------------------------------------------------------------------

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

    function signed [47:0] sat48_64;
        input signed [63:0] v;
        begin
            if (v > 64'sd140737488355327)
                sat48_64 = 48'sh7fff_ffff_ffff;
            else if (v < -64'sd140737488355328)
                sat48_64 = 48'sh8000_0000_0000;
            else
                sat48_64 = v[47:0];
        end
    endfunction

    function signed [47:0] q48_sat;
        input [55:0] qv;
        input        neg;
        reg signed [47:0] r;
        begin
            if (qv > 56'd140737488355327)
                r = 48'sh7fff_ffff_ffff;
            else
                r = {1'b0, qv[46:0]};
            if (neg)
                r = -r;
            q48_sat = r;
        end
    endfunction

    function signed [61:0] mul48x14;
        input signed [47:0] a;
        input signed [13:0] b;
        begin
            mul48x14 = a * b;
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

    function signed [31:0] lerp32;
        input signed [31:0] a;
        input signed [31:0] b;
        input [15:0] t;
        reg signed [33:0] da;
        reg signed [16:0] ts;
        reg signed [50:0] p;
        reg signed [35:0] psh;
        reg signed [35:0] r;
        begin
            da = $signed({{2{b[31]}}, b}) - $signed({{2{a[31]}}, a});
            ts = $signed({1'b0, t});
            p = da * ts;
            psh = p >>> 16;
            r = $signed({{4{a[31]}}, a}) + psh;
            if (r > 36'sd2147483647)
                lerp32 = 32'sh7fff_ffff;
            else if (r < -36'sd2147483648)
                lerp32 = 32'sh8000_0000;
            else
                lerp32 = r[31:0];
        end
    endfunction

    function [15:0] sat_u16;
        input signed [31:0] v;
        begin
            if (v < 0)
                sat_u16 = 16'd0;
            else if (v > 32'sd65535)
                sat_u16 = 16'hffff;
            else
                sat_u16 = v[15:0];
        end
    endfunction

    function [16:0] sat_u17;
        input signed [31:0] v;
        begin
            if (v < 0)
                sat_u17 = 17'd0;
            else if (v > 32'sd131071)
                sat_u17 = 17'h1ffff;
            else
                sat_u17 = v[16:0];
        end
    endfunction

    function [15:0] lit_color;
        input [15:0] base;
        input [5:0]  bright;
        reg [4:0] br;
        reg [5:0] bg;
        reg [4:0] bb;
        reg [10:0] rm;
        reg [11:0] gm;
        reg [10:0] bm;
        begin
            br = base[15:11];
            bg = base[10:5];
            bb = base[4:0];
            rm = br * bright;
            gm = bg * bright;
            bm = bb * bright;
            lit_color = {rm[9:5], gm[10:5], bm[9:5]};
        end
    endfunction

    function [15:0] blend_fog;
        input [15:0] c;
        input [5:0]  amt;
        input [15:0] fc;
        reg [4:0] cr, cb, fr, fb;
        reg [5:0] cg, fg;
        reg [5:0] inv;
        reg [11:0] rsum, gsum, bsum;
        begin
            inv = 6'd32 - amt;
            cr = c[15:11]; cg = c[10:5]; cb = c[4:0];
            fr = fc[15:11]; fg = fc[10:5]; fb = fc[4:0];
            rsum = cr * inv + fr * amt;
            gsum = cg * inv + fg * amt;
            bsum = cb * inv + fb * amt;
            blend_fog = {rsum[9:5], gsum[10:5], bsum[9:5]};
        end
    endfunction

    // CMD_TRI 的屏幕坐标来自 arg0..arg2
    wire signed [17:0] cx0 = clamp_coord({{16{arg0[15]}}, arg0[15:0]});
    wire signed [17:0] cy0 = clamp_coord({{16{arg0[31]}}, arg0[31:16]});
    wire signed [17:0] cx1 = clamp_coord({{16{arg1[15]}}, arg1[15:0]});
    wire signed [17:0] cy1 = clamp_coord({{16{arg1[31]}}, arg1[31:16]});
    wire signed [17:0] cx2 = clamp_coord({{16{arg2[15]}}, arg2[15:0]});
    wire signed [17:0] cy2 = clamp_coord({{16{arg2[31]}}, arg2[31:16]});

    // 面积与绕向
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

    wire signed [17:0] diff_x_min = r_xmin - r_x0;
    wire signed [17:0] diff_x_1   = r_xmin - r_x1;
    wire signed [17:0] diff_x_2   = r_xmin - r_x2;
    wire signed [17:0] diff_y_min = r_ymin - r_y0;
    wire signed [17:0] diff_y_1   = r_ymin - r_y1;
    wire signed [17:0] diff_y_2   = r_ymin - r_y2;

    wire signed [17:0] dxa0_w = diff_x_1;
    wire signed [17:0] dya0_w = diff_y_1;
    wire signed [17:0] dxa1_w = diff_x_2;
    wire signed [17:0] dya1_w = diff_y_2;
    wire signed [17:0] dxa2_w = diff_x_min;
    wire signed [17:0] dya2_w = diff_y_min;

    wire signed [35:0] e2_w = (r_dxa2 * r_a2) - (r_dya2 * r_b2);
    wire inside_w = (e0 <= 0) && (e1 <= 0) && (e2 <= 0);
    wire [16:0] tri_addr = ({9'd0, py[7:0]} * 17'd320) + {8'd0, px[8:0]};
    assign z_raddr = tri_addr[16:1];

    // 顶点光照组合: 顶点法线为零时退回面法线
    wire signed [7:0] cnx_w = (vnx_lat == 8'sd0 && vny_lat == 8'sd0 && vnz_lat == 8'sd0) ? fnx : vnx_lat;
    wire signed [7:0] cny_w = (vnx_lat == 8'sd0 && vny_lat == 8'sd0 && vnz_lat == 8'sd0) ? fny : vny_lat;
    wire signed [7:0] cnz_w = (vnx_lat == 8'sd0 && vny_lat == 8'sd0 && vnz_lat == 8'sd0) ? fnz : vnz_lat;
    wire signed [15:0] cnx16 = {{8{cnx_w[7]}}, cnx_w};
    wire signed [15:0] cny16 = {{8{cny_w[7]}}, cny_w};
    wire signed [15:0] cnz16 = {{8{cnz_w[7]}}, cnz_w};
    wire signed [31:0] dot_x_w = cnx16 * light_x;
    wire signed [31:0] dot_y_w = cny16 * light_y;
    wire signed [31:0] dot_z_w = cnz16 * light_z;
    reg  signed [31:0] dot_x_r, dot_y_r, dot_z_r;

    wire signed [31:0] vdot_pos = (vdot_r > 32'sd0) ? vdot_r : 32'sd0;
    wire signed [31:0] vdiff_b  = vdot_pos >>> 10;
    wire signed [31:0] vbright_t = {{26{1'b0}}, ambient} + vdiff_b;
    wire [5:0] vbright_w = (vbright_t > 32'sd32) ? 6'd32 :
                           (vbright_t < 32'sd0) ? 6'd0 : vbright_t[5:0];

    // 裁剪: 三个顶点的近平面内测试
    wire in0_w = (v0w >= W_NEAR);
    wire in1_w = (v1w >= W_NEAR);
    wire in2_w = (v2w >= W_NEAR);
    wire [2:0] clip_mask_w = {in2_w, in1_w, in0_w};

    // 当前裁剪边选择
    wire [1:0] cur_edge_a = clip_step ? edge1_a : edge0_a;
    wire [1:0] cur_edge_b = clip_step ? edge1_b : edge0_b;
    wire [1:0] cur_tgt    = clip_step ? tgt1 : tgt0;

    wire signed [31:0] sva_x = (cur_edge_a == 2'd0) ? v0x : (cur_edge_a == 2'd1) ? v1x : v2x;
    wire signed [31:0] sva_y = (cur_edge_a == 2'd0) ? v0y : (cur_edge_a == 2'd1) ? v1y : v2y;
    wire signed [31:0] sva_z = (cur_edge_a == 2'd0) ? v0z : (cur_edge_a == 2'd1) ? v1z : v2z;
    wire signed [31:0] sva_w = (cur_edge_a == 2'd0) ? v0w : (cur_edge_a == 2'd1) ? v1w : v2w;
    wire signed [31:0] sva_u = (cur_edge_a == 2'd0) ? {15'd0, v0u} : (cur_edge_a == 2'd1) ? {15'd0, v1u} : {15'd0, v2u};
    wire signed [31:0] sva_v = (cur_edge_a == 2'd0) ? {16'd0, v0v} : (cur_edge_a == 2'd1) ? {16'd0, v1v} : {16'd0, v2v};
    wire signed [31:0] sva_b = (cur_edge_a == 2'd0) ? {16'd0, v0b} : (cur_edge_a == 2'd1) ? {16'd0, v1b} : {16'd0, v2b};

    wire signed [31:0] svb_x = (cur_edge_b == 2'd0) ? v0x : (cur_edge_b == 2'd1) ? v1x : v2x;
    wire signed [31:0] svb_y = (cur_edge_b == 2'd0) ? v0y : (cur_edge_b == 2'd1) ? v1y : v2y;
    wire signed [31:0] svb_z = (cur_edge_b == 2'd0) ? v0z : (cur_edge_b == 2'd1) ? v1z : v2z;
    wire signed [31:0] svb_w = (cur_edge_b == 2'd0) ? v0w : (cur_edge_b == 2'd1) ? v1w : v2w;
    wire signed [31:0] svb_u = (cur_edge_b == 2'd0) ? {15'd0, v0u} : (cur_edge_b == 2'd1) ? {15'd0, v1u} : {15'd0, v2u};
    wire signed [31:0] svb_v = (cur_edge_b == 2'd0) ? {16'd0, v0v} : (cur_edge_b == 2'd1) ? {16'd0, v1v} : {16'd0, v2v};
    wire signed [31:0] svb_b = (cur_edge_b == 2'd0) ? {16'd0, v0b} : (cur_edge_b == 2'd1) ? {16'd0, v1b} : {16'd0, v2b};

    wire signed [31:0] clip_win_minus_near = sva_w - W_NEAR;
    wire signed [31:0] clip_wdiff = sva_w - svb_w;

    // 裁剪边插值: 一次算一个分量, 复用同一个乘法器
    reg signed [31:0] cl_a_sel, cl_b_sel;
    always @(*) begin
        case (clip_comp)
            3'd0: begin cl_a_sel = ca_x; cl_b_sel = cb_x; end
            3'd1: begin cl_a_sel = ca_y; cl_b_sel = cb_y; end
            3'd2: begin cl_a_sel = ca_z; cl_b_sel = cb_z; end
            3'd3: begin cl_a_sel = ca_w; cl_b_sel = cb_w; end
            3'd4: begin cl_a_sel = ca_u; cl_b_sel = cb_u; end
            3'd5: begin cl_a_sel = ca_v; cl_b_sel = cb_v; end
            default: begin cl_a_sel = ca_b; cl_b_sel = cb_b; end
        endcase
    end
    // 裁剪插值拆成两级: 先算差值和源值, 再做乘法和饱和, 避免一条路径串两个 DSP
    wire signed [33:0] cl_da = $signed({{2{cl_b_sel[31]}}, cl_b_sel}) -
                               $signed({{2{cl_a_sel[31]}}, cl_a_sel});
    reg  signed [33:0] cl_da_r;
    reg  signed [31:0] cl_a_r;
    wire signed [50:0] cl_p = cl_da_r * $signed({1'b0, clip_t});
    wire signed [35:0] cl_psh = cl_p >>> 16;
    reg  signed [35:0] cl_psh_r;
    wire signed [35:0] cl_r = $signed({{4{cl_a_r[31]}}, cl_a_r}) + cl_psh_r;
    wire signed [31:0] cl_val_w = (cl_r > 36'sd2147483647) ? 32'sh7fff_ffff :
                                  (cl_r < -36'sd2147483648) ? 32'sh8000_0000 :
                                  cl_r[31:0];
    reg  signed [31:0] cl_val_r;
    wire [16:0] cl_val_u17_w = sat_u17(cl_val_r);
    wire [15:0] cl_val_u16_w = sat_u16(cl_val_r);

    // 投影顶点选择
    wire signed [31:0] psel_x = (proj_idx == 2'd0) ? b0x : (proj_idx == 2'd1) ? b1x : (proj_idx == 2'd2) ? b2x : b3x;
    wire signed [31:0] psel_y = (proj_idx == 2'd0) ? b0y : (proj_idx == 2'd1) ? b1y : (proj_idx == 2'd2) ? b2y : b3y;
    wire signed [31:0] psel_z = (proj_idx == 2'd0) ? b0z : (proj_idx == 2'd1) ? b1z : (proj_idx == 2'd2) ? b2z : b3z;
    wire signed [31:0] psel_w = (proj_idx == 2'd0) ? b0w : (proj_idx == 2'd1) ? b1w : (proj_idx == 2'd2) ? b2w : b3w;
    wire [16:0] psel_u = (proj_idx == 2'd0) ? b0u : (proj_idx == 2'd1) ? b1u : (proj_idx == 2'd2) ? b2u : b3u;
    wire [15:0] psel_v = (proj_idx == 2'd0) ? b0v : (proj_idx == 2'd1) ? b1v : (proj_idx == 2'd2) ? b2v : b3v;
    wire [15:0] psel_b = (proj_idx == 2'd0) ? b0b : (proj_idx == 2'd1) ? b1b : (proj_idx == 2'd2) ? b2b : b3b;

    wire [31:0] pD_tmp = ({16'd0, xf_invw}) << 2;
    wire [15:0] pD_w = (pD_tmp > 32'd65535) ? 16'hffff : pD_tmp[15:0];
    wire [31:0] psel_u32 = {15'd0, psel_u};
    wire [31:0] pD_w32 = {16'd0, pD_w};
    wire [31:0] pnu_prod = psel_u32 * pD_w32;
    wire [31:0] pnv_prod = psel_v * pD_w;
    wire [31:0] pnb_prod = psel_b * pD_w;
    wire [23:0] pnu_w = pnu_prod[31:8];
    wire [23:0] pnv_w = pnv_prod[31:8];
    wire [23:0] pnb_w = pnb_prod[31:8];

    // 属性平面梯度用的顶点差
    wire signed [13:0] rx0s = $signed(r_x0[13:0]);
    wire signed [13:0] rx1s = $signed(r_x1[13:0]);
    wire signed [13:0] rx2s = $signed(r_x2[13:0]);
    wire signed [13:0] ry0s = $signed(r_y0[13:0]);
    wire signed [13:0] ry1s = $signed(r_y1[13:0]);
    wire signed [13:0] ry2s = $signed(r_y2[13:0]);
    wire signed [13:0] rxmin_s = $signed(r_xmin[13:0]);
    wire signed [13:0] rymin_s = $signed(r_ymin[13:0]);
    wire signed [13:0] gdx1 = rx1s - rx0s;
    wire signed [13:0] gdy1 = ry1s - ry0s;
    wire signed [13:0] gdx2 = rx2s - rx0s;
    wire signed [13:0] gdy2 = ry2s - ry0s;
    wire signed [13:0] gdxmin = rxmin_s - rx0s;
    wire signed [13:0] gdymin = rymin_s - ry0s;

    wire [23:0] ga0 = (attr_sel == 2'd0) ? r_D0 : (attr_sel == 2'd1) ? r_nu0 : (attr_sel == 2'd2) ? r_nv0 : r_br0;
    wire [23:0] ga1 = (attr_sel == 2'd0) ? r_D1 : (attr_sel == 2'd1) ? r_nu1 : (attr_sel == 2'd2) ? r_nv1 : r_br1;
    wire [23:0] ga2 = (attr_sel == 2'd0) ? r_D2 : (attr_sel == 2'd1) ? r_nu2 : (attr_sel == 2'd2) ? r_nv2 : r_br2;

    wire signed [47:0] igx = (init_idx == 2'd0) ? gd_dx : (init_idx == 2'd1) ? gnu_dx : (init_idx == 2'd2) ? gnv_dx : gb_dx;
    wire signed [47:0] igy = (init_idx == 2'd0) ? gd_dy : (init_idx == 2'd1) ? gnu_dy : (init_idx == 2'd2) ? gnv_dy : gb_dy;
    wire [23:0] iattr0 = (init_idx == 2'd0) ? r_D0 : (init_idx == 2'd1) ? r_nu0 : (init_idx == 2'd2) ? r_nv0 : r_br0;

    // 属性梯度分两级计算: 先寄存顶点属性和屏幕边差, 再乘加求分子
    reg [23:0] ga0_r, ga1_r, ga2_r;
    reg signed [13:0] gdx1_r, gdy1_r, gdx2_r, gdy2_r;
    reg signed [39:0] gnumx_r, gnumy_r;

    wire signed [24:0] pdu1 = $signed({1'b0, ga1_r}) - $signed({1'b0, ga0_r});
    wire signed [24:0] pdu2 = $signed({1'b0, ga2_r}) - $signed({1'b0, ga0_r});

    wire signed [38:0] ppx1 = pdu1 * gdy2_r;
    wire signed [38:0] ppx2 = pdu2 * gdy1_r;
    wire signed [38:0] ppy1 = pdu2 * gdx1_r;
    wire signed [38:0] ppy2 = pdu1 * gdx2_r;

    wire signed [39:0] pnumx = $signed({ppx1[38], ppx1}) - $signed({ppx2[38], ppx2});
    wire signed [39:0] pnumy = $signed({ppy1[38], ppy1}) - $signed({ppy2[38], ppy2});
    wire [39:0] pmagx = gnumx_r[39] ? (~gnumx_r + 40'd1) : gnumx_r;
    wire [39:0] pmagy = gnumy_r[39] ? (~gnumy_r + 40'd1) : gnumy_r;

    // 当前像素的深度、纹理分子、亮度和雾
    wire signed [47:0] d_sh = f_d >>> 16;
    wire [15:0] d_int_w = (d_sh < 0) ? 16'd0 : (d_sh > 48'sd65535) ? 16'hffff : d_sh[15:0];
    wire [15:0] rshort_w = d_int_r >> 2;
    wire signed [16:0] rshort_s = {1'b0, rshort_w};
    wire signed [32:0] dpix_prod = rshort_s * depth_scale_r;
    wire signed [32:0] dpix_sh = dpix_prod >>> 8;
    wire signed [34:0] dpix_sum = {{2{dpix_sh[32]}}, dpix_sh} + {{19{depth_bias_r[15]}}, depth_bias_r};
    wire [7:0] z_byte_w = (dpix_sum < 0) ? 8'd0 : (dpix_sum > 35'sd255) ? 8'd255 : dpix_sum[7:0];

    wire signed [47:0] nu_sh = f_nu >>> 16;
    wire [23:0] nu_int_w = (nu_sh < 0) ? 24'd0 : (nu_sh > 48'sd16777215) ? 24'hffffff : nu_sh[23:0];
    wire signed [47:0] nv_sh = f_nv >>> 16;
    wire [23:0] nv_int_w = (nv_sh < 0) ? 24'd0 : (nv_sh > 48'sd16777215) ? 24'hffffff : nv_sh[23:0];

    wire signed [47:0] nb_sh = f_b >>> 16;
    wire [23:0] nb_int_w = (nb_sh < 0) ? 24'd0 : (nb_sh > 48'sd16777215) ? 24'hffffff : nb_sh[23:0];

    wire [15:0] tex_color_w = {tex_rdata[7:5], tex_rdata[7:6],
                               tex_rdata[4:2], tex_rdata[4:2],
                               tex_rdata[1:0], tex_rdata[1:0], tex_rdata[1]};

    wire [7:0] frag_fog_depth = pix_z;
    wire fog_full_w = (frag_fog_depth <= fog_far_w[7:0]);
    wire [8:0] fog_diff_w = (frag_fog_depth < fog_near_w[7:0]) ?
                            ({1'b0, fog_near_w[7:0]} - {1'b0, frag_fog_depth}) : 9'd0;
    wire [24:0] fog_mul_w = fog_diff_w * fog_slope;
    wire [5:0] fog_amt_w = (!fog_en) ? 6'd0 :
                           (frag_fog_depth >= fog_near_w[7:0]) ? 6'd0 :
                           fog_full_w ? 6'd32 :
                           (fog_mul_w >= 25'd8192) ? 6'd32 : fog_mul_w[13:8];
    wire [24:0] fog_mul_d = fog_diff_r * fog_slope;
    wire [5:0] fog_amt_d = (fog_diff_r == 9'd0) ? 6'd0 :
                           fog_full_r ? 6'd32 :
                           (fog_mul_d >= 25'd8192) ? 6'd32 : fog_mul_d[13:8];

    wire [15:0] solid_pre_w = tri_lit ? lit_color(base_color, bright_r) : tri_color;
    wire [15:0] tex_pre_w = lit_color(tex_color_w, bright_r);
    wire [15:0] solid_final_w = blend_fog(solid_lit_r, fog_amt_r, fog_color_w);
    wire [15:0] tex_final_w = blend_fog(tex_lit_r, fog_amt_r, fog_color_w);

    // 命令握手
    assign cmd_consume = cmd_valid &&
                         ((state == S_IDLE) || (state == S_ARG));

    assign busy = (state != S_IDLE) || !cmd_empty || cmd_valid ||
                  fb_we || (|z_we);

    // 流水默认控制
    initial begin
        state = S_IDLE;
        cur_op = 8'd0;
        arg_idx = 5'd0;
        arg_need = 5'd0;
        arg0 = 32'd0; arg1 = 32'd0; arg2 = 32'd0; arg3 = 32'd0;
        clr_color = 16'd0; clr_addr = 17'd0;
        cur_idx = 16'd0; draw_ptr = 16'd0; draw_rem = 16'd0;
        draw_mode = 1'b0; draw_count_lat = 16'd0; base_color = 16'd0;
        idx0 = 16'd0; idx1 = 16'd0; idx2 = 16'd0;
        fnx = 8'sd0; fny = 8'sd0; fnz = 8'sd0; vtx_num = 2'd0;
        light_x = 16'sd0; light_y = 16'sd0; light_z = 16'sd0;
        ambient = 6'd0;
        tex_enable = 1'b0;
        fog_en = 1'b0; fog_near_w = 16'd0; fog_far_w = 16'd0;
        fog_color_w = 16'd0; fog_slope = 16'd0;
        vu_lat = 17'd0; vv_lat = 16'd0;
        vnx_lat = 8'sd0; vny_lat = 8'sd0; vnz_lat = 8'sd0; vdot_r = 32'sd0;
        dot_x_r = 32'sd0; dot_y_r = 32'sd0; dot_z_r = 32'sd0;
        v0x = 32'sd0; v0y = 32'sd0; v0z = 32'sd0; v0w = 32'sd0;
        v1x = 32'sd0; v1y = 32'sd0; v1z = 32'sd0; v1w = 32'sd0;
        v2x = 32'sd0; v2y = 32'sd0; v2z = 32'sd0; v2w = 32'sd0;
        v0u = 17'd0; v0v = 16'd0; v1u = 17'd0; v1v = 16'd0; v2u = 17'd0; v2v = 16'd0;
        v0b = 16'd0; v1b = 16'd0; v2b = 16'd0;
        b0x = 32'sd0; b0y = 32'sd0; b0z = 32'sd0; b0w = 32'sd0;
        b1x = 32'sd0; b1y = 32'sd0; b1z = 32'sd0; b1w = 32'sd0;
        b2x = 32'sd0; b2y = 32'sd0; b2z = 32'sd0; b2w = 32'sd0;
        b3x = 32'sd0; b3y = 32'sd0; b3z = 32'sd0; b3w = 32'sd0;
        b0u = 17'd0; b0v = 16'd0; b1u = 17'd0; b1v = 16'd0;
        b2u = 17'd0; b2v = 16'd0; b3u = 17'd0; b3v = 16'd0;
        b0b = 16'd0; b1b = 16'd0; b2b = 16'd0; b3b = 16'd0;
        b0sx = 18'sd0; b0sy = 18'sd0; b1sx = 18'sd0; b1sy = 18'sd0;
        b2sx = 18'sd0; b2sy = 18'sd0; b3sx = 18'sd0; b3sy = 18'sd0;
        b0d = 8'd0; b1d = 8'd0; b2d = 8'd0; b3d = 8'd0;
        b0iw = 16'd0; b1iw = 16'd0; b2iw = 16'd0; b3iw = 16'd0;
        b0D = 16'd0; b1D = 16'd0; b2D = 16'd0; b3D = 16'd0;
        b0nu = 24'd0; b1nu = 24'd0; b2nu = 24'd0; b3nu = 24'd0;
        b0nv = 24'd0; b1nv = 24'd0; b2nv = 24'd0; b3nv = 24'd0;
        b0nb = 24'd0; b1nb = 24'd0; b2nb = 24'd0; b3nb = 24'd0;
        poly_n = 3'd3; proj_idx = 2'd0; sub_draw = 1'b0;
        clip_step = 1'b0;
        edge0_a = 2'd0; edge0_b = 2'd0; edge1_a = 2'd0; edge1_b = 2'd0;
        tgt0 = 2'd0; tgt1 = 2'd0; clip_tgt = 2'd0;
        ca_x = 32'sd0; ca_y = 32'sd0; ca_z = 32'sd0; ca_w = 32'sd0;
        cl_da_r = 34'sd0; cl_a_r = 32'sd0; cl_val_r = 32'sd0; cl_psh_r = 36'sd0;
        cb_x = 32'sd0; cb_y = 32'sd0; cb_z = 32'sd0; cb_w = 32'sd0;
        ca_u = 32'sd0; ca_v = 32'sd0; ca_b = 32'sd0;
        cb_u = 32'sd0; cb_v = 32'sd0; cb_b = 32'sd0;
        clip_t = 16'd0;
        clip_comp = 3'd0; init_idx = 2'd0;
        vx0 = 18'sd0; vy0 = 18'sd0; vx1 = 18'sd0; vy1 = 18'sd0; vx2 = 18'sd0; vy2 = 18'sd0;
        vd0 = 8'd0; vd1 = 8'd0; vd2 = 8'd0;
        vD0 = 16'd0; vD1 = 16'd0; vD2 = 16'd0;
        vnu0 = 24'd0; vnu1 = 24'd0; vnu2 = 24'd0;
        vnv0 = 24'd0; vnv1 = 24'd0; vnv2 = 24'd0;
        vb0 = 24'd0; vb1 = 24'd0; vb2 = 24'd0;
        tri_cull = 1'b0; tri_z_en = 1'b0; tri_lit = 1'b0; tri_tex_en = 1'b0; tri_color = 16'd0;
        r_x0 = 18'sd0; r_y0 = 18'sd0; r_x1 = 18'sd0; r_y1 = 18'sd0; r_x2 = 18'sd0; r_y2 = 18'sd0;
        r_a0 = 18'sd0; r_b0 = 18'sd0; r_a1 = 18'sd0; r_b1 = 18'sd0; r_a2 = 18'sd0; r_b2 = 18'sd0;
        r_xmin = 18'sd0; r_xmax = 18'sd0; r_ymin = 18'sd0; r_ymax = 18'sd0;
        r_area = 36'sd0; r_A = 32'd0;
        r_D0 = 24'd0; r_D1 = 24'd0; r_D2 = 24'd0;
        r_nu0 = 24'd0; r_nu1 = 24'd0; r_nu2 = 24'd0;
        r_nv0 = 24'd0; r_nv1 = 24'd0; r_nv2 = 24'd0;
        r_br0 = 24'd0; r_br1 = 24'd0; r_br2 = 24'd0;
        r_dxa0 = 18'sd0; r_dya0 = 18'sd0; r_dxa1 = 18'sd0; r_dya1 = 18'sd0; r_dxa2 = 18'sd0; r_dya2 = 18'sd0;
        e0 = 36'sd0; e1 = 36'sd0; e2 = 36'sd0;
        re0 = 36'sd0; re1 = 36'sd0; re2 = 36'sd0;
        px = 18'sd0; py = 18'sd0;
        row_xmin = 18'sd0; row_xmax = 18'sd0; row_ymax = 18'sd0;
        attr_sel = 2'd0;
        gd_dx = 48'sd0; gd_dy = 48'sd0; gnu_dx = 48'sd0; gnu_dy = 48'sd0;
        ga0_r = 24'd0; ga1_r = 24'd0; ga2_r = 24'd0;
        gdx1_r = 14'sd0; gdy1_r = 14'sd0; gdx2_r = 14'sd0; gdy2_r = 14'sd0;
        gnumx_r = 40'sd0; gnumy_r = 40'sd0;
        gnv_dx = 48'sd0; gnv_dy = 48'sd0; gb_dx = 48'sd0; gb_dy = 48'sd0;
        f_d = 48'sd0; f_nu = 48'sd0; f_nv = 48'sd0; f_b = 48'sd0;
        row_d = 48'sd0; row_nu = 48'sd0; row_nv = 48'sd0; row_b = 48'sd0;
        init_tx = 64'sd0; init_ty = 64'sd0; init_sum_r = 64'sd0;
        depth_scale_r = 16'sd0; depth_bias_r = 16'sd0;
        cdiv_start = 1'b0; cdiv_dividend = 48'd0; cdiv_divisor = 32'd0;
        xdiv_start = 1'b0; ydiv_start = 1'b0;
        xdiv_dividend = 56'd0; ydiv_dividend = 56'd0;
        xdiv_divisor = 32'd0; ydiv_divisor = 32'd0;
        xdiv_neg = 1'b0; ydiv_neg = 1'b0;
        pu_start = 1'b0; pv_start = 1'b0; pb_start = 1'b0;
        pu_dividend = 24'd0; pv_dividend = 24'd0; pb_dividend = 24'd0;
        pu_divisor = 16'd1; pv_divisor = 16'd1; pb_divisor = 16'd1;
        pix_addr = 16'd0; pix_odd = 1'b0; pix_z = 8'd0; drain_cnt = 2'd0;
        d_int_r = 16'd0; nu_int_r = 24'd0; nv_int_r = 24'd0; nb_int_r = 24'd0; bright_r = 6'd0;
        fog_amt_r = 6'd0;
        fog_diff_r = 9'd0;
        fog_full_r = 1'b0;
        tex_lit_r = 16'd0;
        solid_lit_r = 16'd0;
        mat_we = 1'b0; mat_idx = 4'd0; mat_data = 32'sd0;
        depth_we = 1'b0; depth_scale = 16'sd0; depth_bias = 16'sd0;
        xf_start = 1'b0; xf_mode_proj = 1'b0;
        xf_vx = 16'sd0; xf_vy = 16'sd0; xf_vz = 16'sd0;
        xf_px = 32'sd0; xf_py = 32'sd0; xf_pz = 32'sd0; xf_pw = 32'sd0;
        tri_count = 32'd0; pix_count = 32'd0; cmd_count = 32'd0;
        frame_cycles = 32'd0; present_pulse = 1'b0; fence_done = 32'd0;
        fb_addr = 17'd0; fb_data = 12'd0; fb_we = 1'b0;
        z_addr = 16'd0; z_wdata = 16'd0; z_we = 2'b00;
    end

    // 跳过当前三角形
    wire [5:0] tri_skip_state = draw_mode ? S_NEXT_TRI : S_IDLE;

    always @(posedge clk) begin
        if (reset) begin
            state <= S_IDLE;
            fb_we <= 1'b0;
            z_we <= 2'b00;
            present_pulse <= 1'b0;
            frame_cycles <= 32'd0;
            tri_count <= 32'd0;
            pix_count <= 32'd0;
            cmd_count <= 32'd0;
            clr_addr <= 17'd0;
            draw_mode <= 1'b0;
            draw_ptr <= 16'd0;
            draw_rem <= 16'd0;
            mat_we <= 1'b0;
            depth_we <= 1'b0;
            xf_start <= 1'b0;
            xf_mode_proj <= 1'b0;
            cdiv_start <= 1'b0;
            xdiv_start <= 1'b0;
            ydiv_start <= 1'b0;
            pu_start <= 1'b0;
            pv_start <= 1'b0;
            pb_start <= 1'b0;
            sub_draw <= 1'b0;
            poly_n <= 3'd3;
            tex_enable <= 1'b0;
            fog_en <= 1'b0;
        end else begin
            // 默认单拍脉冲和写使能
            present_pulse <= 1'b0;
            fb_we <= 1'b0;
            z_we <= 2'b00;
            mat_we <= 1'b0;
            depth_we <= 1'b0;
            xf_start <= 1'b0;
            cdiv_start <= 1'b0;
            xdiv_start <= 1'b0;
            ydiv_start <= 1'b0;
            pu_start <= 1'b0;
            pv_start <= 1'b0;
            pb_start <= 1'b0;

            if (busy)
                frame_cycles <= frame_cycles + 1'b1;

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
                            CMD_TEX:    begin arg_need <= 5'd1;  arg_idx <= 5'd0; state <= S_ARG; end
                            CMD_FOG:    begin arg_need <= 5'd3;  arg_idx <= 5'd0; state <= S_ARG; end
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
                                clr_addr  <= 17'd0;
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
                                        tri_lit <= 1'b0;
                                        tri_tex_en <= 1'b0;
                                        draw_mode <= 1'b0;
                                        poly_n <= 3'd3;
                                        sub_draw <= 1'b0;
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
                                depth_scale_r <= cmd_data[15:0];
                                depth_bias_r  <= cmd_data[31:16];
                                depth_scale   <= cmd_data[15:0];
                                depth_bias    <= cmd_data[31:16];
                                depth_we      <= 1'b1;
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
                                    tri_lit    <= 1'b1;
                                    tri_tex_en <= tex_enable;
                                    draw_mode  <= 1'b1;
                                    draw_ptr   <= 16'd0;
                                    draw_rem   <= draw_count_lat;
                                    poly_n     <= 3'd3;
                                    sub_draw   <= 1'b0;
                                    state      <= S_NEXT_TRI;
                                end
                            end
                            CMD_TEX: begin
                                tex_enable <= cmd_data[0];
                                state <= S_IDLE;
                            end
                            CMD_FOG: begin
                                case (arg_idx[1:0])
                                    2'd0: begin fog_near_w <= {8'd0, cmd_data[7:0]}; arg_idx <= 5'd1; end
                                    2'd1: begin fog_far_w  <= {8'd0, cmd_data[7:0]}; arg_idx <= 5'd2; end
                                    default: begin
                                        fog_color_w <= cmd_data[15:0];
                                        fog_en <= 1'b1;
                                        arg_idx <= 5'd0;
                                        state <= S_FOG_START;
                                    end
                                endcase
                            end
                            default: state <= S_IDLE;
                        endcase
                    end
                end

                S_CLR: begin
                    fb_we   <= 1'b1;
                    fb_addr <= clr_addr;
                    fb_data <= {clr_color[15:12], clr_color[10:7], clr_color[4:1]};
                    if (!clr_addr[0]) begin
                        z_we    <= 2'b11;
                        z_addr  <= clr_addr[16:1];
                        z_wdata <= 16'h0000;
                    end
                    if (clr_addr == 17'd76799)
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
                    state  <= S_VTX_ADDR;
                end

                // ------------------------------------------------
                // 顶点取指、矩阵变换和逐顶点光照
                S_VTX_ADDR: begin
                    state <= S_VTX_FETCH;
                end

                S_VTX_FETCH: begin
                    xf_vx <= $signed(vtx_rdata[15:0]);
                    xf_vy <= $signed(vtx_rdata[31:16]);
                    xf_vz <= $signed(vtx_rdata[47:32]);
                    vu_lat <= {vtx_rdata[48], vtx_rdata[79:64]};
                    vv_lat <= vtx_rdata[95:80];
                    vnx_lat <= $signed(vtx_rdata[103:96]);
                    vny_lat <= $signed(vtx_rdata[111:104]);
                    vnz_lat <= $signed(vtx_rdata[119:112]);
                    xf_mode_proj <= 1'b0;
                    xf_start <= 1'b1;
                    state <= S_VTX_GO;
                end

                S_VTX_GO: begin
                    xf_start <= 1'b0;
                    dot_x_r <= dot_x_w;
                    dot_y_r <= dot_y_w;
                    dot_z_r <= dot_z_w;
                    state   <= S_VTX_GO2;
                end

                S_VTX_GO2: begin
                    vdot_r <= dot_x_r + dot_y_r + dot_z_r;
                    state  <= S_VTX_WAIT;
                end

                S_VTX_WAIT: begin
                    if (xf_done) begin
                        case (vtx_num)
                            2'd0: begin
                                v0x <= xf_clip_x; v0y <= xf_clip_y;
                                v0z <= xf_clip_z; v0w <= xf_clip_w;
                                v0u <= vu_lat; v0v <= vv_lat;
                                v0b <= {vbright_w, 10'd0};
                            end
                            2'd1: begin
                                v1x <= xf_clip_x; v1y <= xf_clip_y;
                                v1z <= xf_clip_z; v1w <= xf_clip_w;
                                v1u <= vu_lat; v1v <= vv_lat;
                                v1b <= {vbright_w, 10'd0};
                            end
                            default: begin
                                v2x <= xf_clip_x; v2y <= xf_clip_y;
                                v2z <= xf_clip_z; v2w <= xf_clip_w;
                                v2u <= vu_lat; v2v <= vv_lat;
                                v2b <= {vbright_w, 10'd0};
                            end
                        endcase
                        if (vtx_num == 2'd2) begin
                            state <= S_CLIP_SETUP;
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
                // 近平面裁剪: W >= W_NEAR
                S_CLIP_SETUP: begin
                    clip_step <= 1'b0;
                    case (clip_mask_w)
                        3'b111: begin
                            b0x <= v0x; b0y <= v0y; b0z <= v0z; b0w <= v0w;
                            b1x <= v1x; b1y <= v1y; b1z <= v1z; b1w <= v1w;
                            b2x <= v2x; b2y <= v2y; b2z <= v2z; b2w <= v2w;
                            b0u <= v0u; b0v <= v0v; b0b <= v0b;
                            b1u <= v1u; b1v <= v1v; b1b <= v1b;
                            b2u <= v2u; b2v <= v2v; b2b <= v2b;
                            poly_n <= 3'd3;
                            state <= S_PROJ_INIT;
                        end
                        3'b000: begin
                            state <= tri_skip_state;
                        end
                        3'b001: begin
                            b0x <= v0x; b0y <= v0y; b0z <= v0z; b0w <= v0w;
                            b0u <= v0u; b0v <= v0v; b0b <= v0b;
                            edge0_a <= 2'd0; edge0_b <= 2'd1; tgt0 <= 2'd1;
                            edge1_a <= 2'd0; edge1_b <= 2'd2; tgt1 <= 2'd2;
                            poly_n <= 3'd3;
                            state <= S_CLIP_EDGE_LOAD;
                        end
                        3'b010: begin
                            b0x <= v1x; b0y <= v1y; b0z <= v1z; b0w <= v1w;
                            b0u <= v1u; b0v <= v1v; b0b <= v1b;
                            edge0_a <= 2'd1; edge0_b <= 2'd2; tgt0 <= 2'd1;
                            edge1_a <= 2'd1; edge1_b <= 2'd0; tgt1 <= 2'd2;
                            poly_n <= 3'd3;
                            state <= S_CLIP_EDGE_LOAD;
                        end
                        3'b100: begin
                            b0x <= v2x; b0y <= v2y; b0z <= v2z; b0w <= v2w;
                            b0u <= v2u; b0v <= v2v; b0b <= v2b;
                            edge0_a <= 2'd2; edge0_b <= 2'd0; tgt0 <= 2'd1;
                            edge1_a <= 2'd2; edge1_b <= 2'd1; tgt1 <= 2'd2;
                            poly_n <= 3'd3;
                            state <= S_CLIP_EDGE_LOAD;
                        end
                        3'b011: begin
                            b0x <= v0x; b0y <= v0y; b0z <= v0z; b0w <= v0w;
                            b0u <= v0u; b0v <= v0v; b0b <= v0b;
                            b1x <= v1x; b1y <= v1y; b1z <= v1z; b1w <= v1w;
                            b1u <= v1u; b1v <= v1v; b1b <= v1b;
                            edge0_a <= 2'd1; edge0_b <= 2'd2; tgt0 <= 2'd2;
                            edge1_a <= 2'd0; edge1_b <= 2'd2; tgt1 <= 2'd3;
                            poly_n <= 3'd4;
                            state <= S_CLIP_EDGE_LOAD;
                        end
                        3'b110: begin
                            b0x <= v1x; b0y <= v1y; b0z <= v1z; b0w <= v1w;
                            b0u <= v1u; b0v <= v1v; b0b <= v1b;
                            b1x <= v2x; b1y <= v2y; b1z <= v2z; b1w <= v2w;
                            b1u <= v2u; b1v <= v2v; b1b <= v2b;
                            edge0_a <= 2'd2; edge0_b <= 2'd0; tgt0 <= 2'd2;
                            edge1_a <= 2'd1; edge1_b <= 2'd0; tgt1 <= 2'd3;
                            poly_n <= 3'd4;
                            state <= S_CLIP_EDGE_LOAD;
                        end
                        default: begin // 3'b101, v0 和 v2 在内
                            b0x <= v2x; b0y <= v2y; b0z <= v2z; b0w <= v2w;
                            b0u <= v2u; b0v <= v2v; b0b <= v2b;
                            b1x <= v0x; b1y <= v0y; b1z <= v0z; b1w <= v0w;
                            b1u <= v0u; b1v <= v0v; b1b <= v0b;
                            edge0_a <= 2'd0; edge0_b <= 2'd1; tgt0 <= 2'd2;
                            edge1_a <= 2'd2; edge1_b <= 2'd1; tgt1 <= 2'd3;
                            poly_n <= 3'd4;
                            state <= S_CLIP_EDGE_LOAD;
                        end
                    endcase
                end

                S_CLIP_EDGE_LOAD: begin
                    ca_x <= sva_x; ca_y <= sva_y; ca_z <= sva_z; ca_w <= sva_w;
                    ca_u <= sva_u; ca_v <= sva_v; ca_b <= sva_b;
                    cb_x <= svb_x; cb_y <= svb_y; cb_z <= svb_z; cb_w <= svb_w;
                    cb_u <= svb_u; cb_v <= svb_v; cb_b <= svb_b;
                    clip_tgt <= cur_tgt;
                    cdiv_dividend <= {clip_win_minus_near, 16'd0};
                    cdiv_divisor  <= clip_wdiff;
                    state <= S_CLIP_DIV_START;
                end

                S_CLIP_DIV_START: begin
                    cdiv_start <= 1'b1;
                    state <= S_CLIP_DIV_OFF;
                end

                S_CLIP_DIV_OFF: begin
                    cdiv_start <= 1'b0;
                    state <= S_CLIP_WAIT;
                end

                S_CLIP_WAIT: begin
                    if (cdiv_done) begin
                        clip_t <= cdiv_q[15:0];
                        clip_comp <= 3'd0;
                        state <= S_CLIP_INTERP;
                    end
                end

                S_CLIP_INTERP: begin
                    cl_da_r <= cl_da;
                    cl_a_r  <= cl_a_sel;
                    state   <= S_CLIP_MUL;
                end

                S_CLIP_MUL: begin
                    cl_psh_r <= cl_psh;
                    state    <= S_CLIP_ADD;
                end

                S_CLIP_ADD: begin
                    cl_val_r <= cl_val_w;
                    state    <= S_CLIP_STORE;
                end

                S_CLIP_STORE: begin
                    case (clip_tgt)
                        2'd0: begin
                            case (clip_comp)
                                3'd0: b0x <= cl_val_r;
                                3'd1: b0y <= cl_val_r;
                                3'd2: b0z <= cl_val_r;
                                3'd3: b0w <= cl_val_r;
                                3'd4: b0u <= cl_val_u17_w;
                                3'd5: b0v <= cl_val_u16_w;
                                default: b0b <= cl_val_u16_w;
                            endcase
                        end
                        2'd1: begin
                            case (clip_comp)
                                3'd0: b1x <= cl_val_r;
                                3'd1: b1y <= cl_val_r;
                                3'd2: b1z <= cl_val_r;
                                3'd3: b1w <= cl_val_r;
                                3'd4: b1u <= cl_val_u17_w;
                                3'd5: b1v <= cl_val_u16_w;
                                default: b1b <= cl_val_u16_w;
                            endcase
                        end
                        2'd2: begin
                            case (clip_comp)
                                3'd0: b2x <= cl_val_r;
                                3'd1: b2y <= cl_val_r;
                                3'd2: b2z <= cl_val_r;
                                3'd3: b2w <= cl_val_r;
                                3'd4: b2u <= cl_val_u17_w;
                                3'd5: b2v <= cl_val_u16_w;
                                default: b2b <= cl_val_u16_w;
                            endcase
                        end
                        default: begin
                            case (clip_comp)
                                3'd0: b3x <= cl_val_r;
                                3'd1: b3y <= cl_val_r;
                                3'd2: b3z <= cl_val_r;
                                3'd3: b3w <= cl_val_r;
                                3'd4: b3u <= cl_val_u17_w;
                                3'd5: b3v <= cl_val_u16_w;
                                default: b3b <= cl_val_u16_w;
                            endcase
                        end
                    endcase
                    if (clip_comp != 3'd6) begin
                        clip_comp <= clip_comp + 1'b1;
                        state <= S_CLIP_INTERP;
                    end else begin
                        if (!clip_step) begin
                            clip_step <= 1'b1;
                            state <= S_CLIP_EDGE_LOAD;
                        end else begin
                            state <= S_PROJ_INIT;
                        end
                    end
                end

                // ------------------------------------------------
                // 透视除法和屏幕映射
                S_PROJ_INIT: begin
                    proj_idx <= 2'd0;
                    state <= S_PROJ_START;
                end

                S_PROJ_START: begin
                    xf_mode_proj <= 1'b1;
                    xf_px <= psel_x; xf_py <= psel_y;
                    xf_pz <= psel_z; xf_pw <= psel_w;
                    xf_start <= 1'b1;
                    state <= S_PROJ_GO;
                end

                S_PROJ_GO: begin
                    xf_start <= 1'b0;
                    state <= S_PROJ_WAIT;
                end

                S_PROJ_WAIT: begin
                    if (xf_done) begin
                        if (!xf_valid) begin
                            sub_draw <= 1'b0;
                            state <= tri_skip_state;
                        end else begin
                            case (proj_idx)
                                2'd0: begin
                                    b0sx <= xf_sx; b0sy <= xf_sy; b0d <= xf_depth; b0iw <= xf_invw;
                                    b0D <= pD_w; b0nu <= pnu_w; b0nv <= pnv_w; b0nb <= pnb_w;
                                end
                                2'd1: begin
                                    b1sx <= xf_sx; b1sy <= xf_sy; b1d <= xf_depth; b1iw <= xf_invw;
                                    b1D <= pD_w; b1nu <= pnu_w; b1nv <= pnv_w; b1nb <= pnb_w;
                                end
                                2'd2: begin
                                    b2sx <= xf_sx; b2sy <= xf_sy; b2d <= xf_depth; b2iw <= xf_invw;
                                    b2D <= pD_w; b2nu <= pnu_w; b2nv <= pnv_w; b2nb <= pnb_w;
                                end
                                default: begin
                                    b3sx <= xf_sx; b3sy <= xf_sy; b3d <= xf_depth; b3iw <= xf_invw;
                                    b3D <= pD_w; b3nu <= pnu_w; b3nv <= pnv_w; b3nb <= pnb_w;
                                end
                            endcase
                            if ((poly_n == 3'd3 && proj_idx == 2'd2) || (poly_n == 3'd4 && proj_idx == 2'd3)) begin
                                proj_idx <= 2'd0;
                                sub_draw <= 1'b0;
                                state <= S_TRI_LOAD;
                            end else begin
                                proj_idx <= proj_idx + 1'b1;
                                state <= S_PROJ_START;
                            end
                        end
                    end
                end

                S_TRI_LOAD: begin
                    if (!sub_draw) begin
                        vx0 <= b0sx; vy0 <= b0sy; vd0 <= b0d;
                        vD0 <= b0D; vnu0 <= b0nu; vnv0 <= b0nv; vb0 <= b0nb;
                        vx1 <= b1sx; vy1 <= b1sy; vd1 <= b1d;
                        vD1 <= b1D; vnu1 <= b1nu; vnv1 <= b1nv; vb1 <= b1nb;
                        vx2 <= b2sx; vy2 <= b2sy; vd2 <= b2d;
                        vD2 <= b2D; vnu2 <= b2nu; vnv2 <= b2nv; vb2 <= b2nb;
                    end else begin
                        vx0 <= b0sx; vy0 <= b0sy; vd0 <= b0d;
                        vD0 <= b0D; vnu0 <= b0nu; vnv0 <= b0nv; vb0 <= b0nb;
                        vx1 <= b2sx; vy1 <= b2sy; vd1 <= b2d;
                        vD1 <= b2D; vnu1 <= b2nu; vnv1 <= b2nv; vb1 <= b2nb;
                        vx2 <= b3sx; vy2 <= b3sy; vd2 <= b3d;
                        vD2 <= b3D; vnu2 <= b3nu; vnv2 <= b3nv; vb2 <= b3nb;
                    end
                    state <= S_SETUP0;
                end

                // ------------------------------------------------
                // 三角形 setup
                S_SETUP0: begin
                    r_x0 <= clamp_coord({{14{vx0[17]}}, vx0});
                    r_y0 <= clamp_coord({{14{vy0[17]}}, vy0});
                    r_x1 <= clamp_coord({{14{vx1[17]}}, vx1});
                    r_y1 <= clamp_coord({{14{vy1[17]}}, vy1});
                    r_x2 <= clamp_coord({{14{vx2[17]}}, vx2});
                    r_y2 <= clamp_coord({{14{vy2[17]}}, vy2});
                    r_D0 <= {8'd0, vD0}; r_D1 <= {8'd0, vD1}; r_D2 <= {8'd0, vD2};
                    r_nu0 <= vnu0; r_nu1 <= vnu1; r_nu2 <= vnu2;
                    r_nv0 <= vnv0; r_nv1 <= vnv1; r_nv2 <= vnv2;
                    r_br0 <= vb0; r_br1 <= vb1; r_br2 <= vb2;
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
                        r_D1 <= swap ? r_D2 : r_D1;
                        r_D2 <= swap ? r_D1 : r_D2;
                        r_nu1 <= swap ? r_nu2 : r_nu1;
                        r_nu2 <= swap ? r_nu1 : r_nu2;
                        r_nv1 <= swap ? r_nv2 : r_nv1;
                        r_nv2 <= swap ? r_nv1 : r_nv2;
                        r_br1 <= swap ? r_br2 : r_br1;
                        r_br2 <= swap ? r_br1 : r_br2;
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
                        if (tri_lit) begin
                            attr_sel <= 2'd0;
                            state <= S_ATTR_LOAD;
                        end else begin
                            state <= S_SETUP3A;
                        end
                    end else begin
                        state <= tri_skip_state;
                    end
                end

                // ------------------------------------------------
                // 属性平面梯度: D, N_u, N_v, B
                S_ATTR_LOAD: begin
                    ga0_r  <= ga0;
                    ga1_r  <= ga1;
                    ga2_r  <= ga2;
                    gdx1_r <= gdx1;
                    gdy1_r <= gdy1;
                    gdx2_r <= gdx2;
                    gdy2_r <= gdy2;
                    state  <= S_ATTR_MUL;
                end

                S_ATTR_MUL: begin
                    gnumx_r <= pnumx;
                    gnumy_r <= pnumy;
                    state   <= S_ATTR_ABS;
                end

                S_ATTR_ABS: begin
                    xdiv_dividend <= {pmagx, 16'd0};
                    ydiv_dividend <= {pmagy, 16'd0};
                    xdiv_divisor  <= r_A;
                    ydiv_divisor  <= r_A;
                    xdiv_neg      <= gnumx_r[39];
                    ydiv_neg      <= gnumy_r[39];
                    xdiv_start    <= 1'b1;
                    ydiv_start    <= 1'b1;
                    state         <= S_ATTR_OFF;
                end

                S_ATTR_OFF: begin
                    xdiv_start <= 1'b0;
                    ydiv_start <= 1'b0;
                    state <= S_ATTR_WAIT;
                end

                S_ATTR_WAIT: begin
                    if (xdiv_done && ydiv_done) begin
                        case (attr_sel)
                            2'd0: begin gd_dx  <= q48_sat(xdiv_q, xdiv_neg); gd_dy  <= q48_sat(ydiv_q, ydiv_neg); end
                            2'd1: begin gnu_dx <= q48_sat(xdiv_q, xdiv_neg); gnu_dy <= q48_sat(ydiv_q, ydiv_neg); end
                            2'd2: begin gnv_dx <= q48_sat(xdiv_q, xdiv_neg); gnv_dy <= q48_sat(ydiv_q, ydiv_neg); end
                            default: begin gb_dx <= q48_sat(xdiv_q, xdiv_neg); gb_dy <= q48_sat(ydiv_q, ydiv_neg); end
                        endcase
                        if (attr_sel == 2'd3) begin
                            init_idx <= 2'd0;
                            state <= S_INIT_LOAD;
                        end else begin
                            attr_sel <= attr_sel + 1'b1;
                            state <= S_ATTR_LOAD;
                        end
                    end
                end

                S_INIT_LOAD: begin
                    init_tx <= mul48x14(igx, gdxmin);
                    init_ty <= mul48x14(igy, gdymin);
                    state <= S_INIT_SUM1;
                end

                S_INIT_SUM1: begin
                    init_sum_r <= init_tx + init_ty;
                    state <= S_INIT_SUM2;
                end

                S_INIT_SUM2: begin
                    init_sum_r <= init_sum_r + ($signed({40'd0, iattr0}) <<< 16);
                    state <= S_INIT_STORE;
                end

                S_INIT_STORE: begin
                    case (init_idx)
                        2'd0: begin
                            f_d   <= sat48_64(init_sum_r);
                            row_d <= sat48_64(init_sum_r);
                        end
                        2'd1: begin
                            f_nu   <= sat48_64(init_sum_r);
                            row_nu <= sat48_64(init_sum_r);
                        end
                        2'd2: begin
                            f_nv   <= sat48_64(init_sum_r);
                            row_nv <= sat48_64(init_sum_r);
                        end
                        default: begin
                            f_b   <= sat48_64(init_sum_r);
                            row_b <= sat48_64(init_sum_r);
                        end
                    endcase
                    if (init_idx == 2'd3) begin
                        state <= S_SETUP3A;
                    end else begin
                        init_idx <= init_idx + 1'b1;
                        state <= S_INIT_LOAD;
                    end
                end

                // ------------------------------------------------
                // 边函数和光栅初始化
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
                    state     <= S_TRI;
                end

                // ------------------------------------------------
                // 光栅循环
                S_TRI: begin
                    if (inside_w) begin
                        d_int_r  <= d_int_w;
                        nu_int_r <= nu_int_w;
                        nv_int_r <= nv_int_w;
                        nb_int_r <= nb_int_w;
                        state    <= S_FRAG_DEPTH;
                    end else begin
                        state <= S_TRI_ADV;
                    end
                end

                S_TRI_ADV: begin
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
                            row_d  <= row_d + gd_dy;
                            f_d    <= row_d + gd_dy;
                            row_nu <= row_nu + gnu_dy;
                            f_nu   <= row_nu + gnu_dy;
                            row_nv <= row_nv + gnv_dy;
                            f_nv   <= row_nv + gnv_dy;
                            row_b  <= row_b + gb_dy;
                            f_b    <= row_b + gb_dy;
                            state <= S_TRI;
                        end
                    end else begin
                        px <= px + 1'b1;
                        e0 <= e0 + r_a0;
                        e1 <= e1 + r_a1;
                        e2 <= e2 + r_a2;
                        f_d  <= f_d + gd_dx;
                        f_nu <= f_nu + gnu_dx;
                        f_nv <= f_nv + gnv_dx;
                        f_b  <= f_b + gb_dx;
                        state <= S_TRI;
                    end
                end

                S_FRAG_DEPTH: begin
                    pix_z <= z_byte_w;
                    state <= S_FRAG_Z;
                end

                S_FRAG_Z: begin
                    if (!tri_z_en ||
                        (pix_z > (px[0] ? z_rdata[15:8] : z_rdata[7:0]))) begin
                        pix_addr <= tri_addr;
                        pix_odd  <= px[0];
                        if (tri_lit || tri_tex_en) begin
                            pb_dividend <= nb_int_r;
                            pb_divisor  <= (d_int_r == 16'd0) ? 16'd1 : d_int_r;
                            pb_start    <= 1'b1;
                        end
                        if (tri_tex_en) begin
                            pu_dividend <= nu_int_r;
                            pv_dividend <= nv_int_r;
                            pu_divisor  <= (d_int_r == 16'd0) ? 16'd1 : d_int_r;
                            pv_divisor  <= (d_int_r == 16'd0) ? 16'd1 : d_int_r;
                            pu_start    <= 1'b1;
                            pv_start    <= 1'b1;
                            state       <= S_FRAG_DIV;
                        end else if (tri_lit) begin
                            state <= S_FRAG_BRIGHT;
                        end else begin
                            state <= S_FRAG_SOLID;
                        end
                    end else begin
                        state <= S_TRI_ADV;
                    end
                end

                // 实心像素先等透视校正亮度除法完成, 再进入混合
                S_FRAG_BRIGHT: begin
                    if (pb_done) begin
                        bright_r <= bright_corr_w;
                        state    <= S_FRAG_SOLID;
                    end
                end

                // 实心像素分两拍: 先算雾量, 再混合写回
                S_FRAG_SOLID: begin
                    solid_lit_r <= solid_pre_w;
                    fog_diff_r  <= fog_diff_w;
                    fog_full_r  <= (pix_z <= fog_far_w[7:0]);
                    state       <= S_FRAG_SOLID2;
                end

                S_FRAG_SOLID2: begin
                    fog_amt_r <= fog_en ? fog_amt_d : 6'd0;
                    state     <= S_FRAG_SOLID3;
                end

                S_FRAG_SOLID3: begin
                    fb_we   <= 1'b1;
                    fb_addr <= pix_addr;
                    fb_data <= {solid_final_w[15:12], solid_final_w[10:7], solid_final_w[4:1]};
                    if (tri_z_en) begin
                        z_we    <= pix_odd ? 2'b10 : 2'b01;
                        z_addr  <= pix_addr[16:1];
                        z_wdata <= {pix_z, pix_z};
                    end
                    pix_count <= pix_count + 1'b1;
                    state     <= S_TRI_ADV;
                end

                S_FRAG_DIV: begin
                    fog_diff_r <= fog_diff_w;
                    fog_full_r <= (pix_z <= fog_far_w[7:0]);
                    fog_amt_r  <= fog_en ? fog_amt_d : 6'd0;
                    if (pu_done && pv_done && pb_done) begin
                        bright_r <= bright_corr_w;
                        state    <= S_FRAG_TEX;
                    end
                end

                S_FRAG_TEX: begin
                    tex_lit_r <= tex_pre_w;
                    state     <= S_FRAG_TEX2;
                end

                S_FRAG_TEX2: begin
                    fb_we   <= 1'b1;
                    fb_addr <= pix_addr;
                    fb_data <= {tex_final_w[15:12], tex_final_w[10:7], tex_final_w[4:1]};
                    if (tri_z_en) begin
                        z_we    <= pix_odd ? 2'b10 : 2'b01;
                        z_addr  <= pix_addr[16:1];
                        z_wdata <= {pix_z, pix_z};
                    end
                    pix_count <= pix_count + 1'b1;
                    state     <= S_TRI_ADV;
                end

                S_DRAIN: begin
                    if (drain_cnt == 2'd1) begin
                        if ((poly_n == 3'd4) && !sub_draw) begin
                            sub_draw <= 1'b1;
                            state <= S_TRI_LOAD;
                        end else begin
                            sub_draw <= 1'b0;
                            poly_n <= 3'd3;
                            state <= tri_skip_state;
                        end
                    end else begin
                        drain_cnt <= drain_cnt + 1'b1;
                    end
                end

                // ------------------------------------------------
                S_PRESENT: begin
                    present_pulse <= 1'b1;
                    state         <= S_PRESENT2;
                end

                S_PRESENT2: begin
                    // 等 pclk 域在 VSYNC 上升沿交换前后台页后再结束 PRESENT,
                    // 这样紧随其后的 FENCE 和下一帧命令都看到翻页已完成.
                    if (!present_pulse && present_ack) begin
                        frame_cycles <= 32'd0;
                        tri_count    <= 32'd0;
                        pix_count    <= 32'd0;
                        cmd_count    <= 32'd0;
                        state        <= S_IDLE;
                    end
                end

                S_FOG_START: begin
                    if (fog_near_w[7:0] <= fog_far_w[7:0]) begin
                        fog_en <= 1'b0;
                        state <= S_IDLE;
                    end else begin
                        xdiv_dividend <= 56'd8192;
                        xdiv_divisor  <= {24'd0, (fog_near_w[7:0] - fog_far_w[7:0])};
                        xdiv_neg      <= 1'b0;
                        xdiv_start    <= 1'b1;
                        state <= S_FOG_OFF;
                    end
                end

                S_FOG_OFF: begin
                    xdiv_start <= 1'b0;
                    state <= S_FOG_WAIT;
                end

                S_FOG_WAIT: begin
                    if (xdiv_done) begin
                        fog_slope <= xdiv_q[15:0];
                        state <= S_IDLE;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule


module gpu_fb (
    input  wire        wr_clk,
    input  wire        wr_page,
    input  wire [16:0] wr_addr,
    input  wire [11:0] wr_rgb,
    input  wire        wr_en,
    input  wire        rd_clk,
    input  wire        rd_page,
    input  wire [16:0] rd_addr,
    output wire [11:0] rd_data
);

    // 两个页面, 每像素 12 位 RGB444. 高位 9 位 {R,G,B[3]} 按 4096 像素
    // 一段分成 19 段/页, 每段 4096x9 正好占 1 个 RAMB36 (4096x9 配置),
    // 两页共 38 个 RAMB36. 剩余 B[2:0] 用三个 1 位存储体, 每个存储体把
    // 两页 65536 字低段合成 131072 字 (4 个 RAMB36), 高段两页合成
    // 32768 字 (1 个 RAMB36), 每个蓝位 5 个, 共 15 个.
    // 帧缓冲合计 53 个 RAMB36. 每个存储体独立写 always, 读口无条件寄存
    // 后再按页面和段选通.

    (* ram_style = "block" *) reg mem_bb2_lo [0:131071];
    (* ram_style = "block" *) reg mem_bb2_hi [0:32767];
    (* ram_style = "block" *) reg mem_bb1_lo [0:131071];
    (* ram_style = "block" *) reg mem_bb1_hi [0:32767];
    (* ram_style = "block" *) reg mem_bb0_lo [0:131071];
    (* ram_style = "block" *) reg mem_bb0_hi [0:32767];

    wire wr_lo = !wr_addr[16];
    wire wr_hi =  wr_addr[16];

    always @(posedge wr_clk)
        if (wr_en && wr_lo)
            mem_bb2_lo[{wr_page, wr_addr[15:0]}] <= wr_rgb[2];
    always @(posedge wr_clk)
        if (wr_en && wr_hi)
            mem_bb2_hi[{wr_page, wr_addr[13:0]}] <= wr_rgb[2];
    always @(posedge wr_clk)
        if (wr_en && wr_lo)
            mem_bb1_lo[{wr_page, wr_addr[15:0]}] <= wr_rgb[1];
    always @(posedge wr_clk)
        if (wr_en && wr_hi)
            mem_bb1_hi[{wr_page, wr_addr[13:0]}] <= wr_rgb[1];
    always @(posedge wr_clk)
        if (wr_en && wr_lo)
            mem_bb0_lo[{wr_page, wr_addr[15:0]}] <= wr_rgb[0];
    always @(posedge wr_clk)
        if (wr_en && wr_hi)
            mem_bb0_hi[{wr_page, wr_addr[13:0]}] <= wr_rgb[0];

    // 9 位高位部分: 每页 19 段, 段号 = 像素地址[16:12], 段内偏移 [11:0]
    wire [8:0] rd_c9 [0:37];
    genvar gi;
    generate
        for (gi = 0; gi < 38; gi = gi + 1) begin : g_chunk
            localparam        PG = (gi >= 19) ? 1'b1 : 1'b0;
            localparam [4:0]  CI = (gi >= 19) ? (gi - 19) : gi;
            wire wsel = wr_en && (wr_page == PG) &&
                        (wr_addr[16:12] == CI);
            gpu_fb_chunk9 u_mem (
                .wr_clk  (wr_clk),
                .wr_en   (wsel),
                .wr_addr (wr_addr[11:0]),
                .wr_data (wr_rgb[11:3]),
                .rd_clk  (rd_clk),
                .rd_addr (rd_addr[11:0]),
                .rd_data (rd_c9[gi])
            );
        end
    endgenerate

    reg       rd_bb2_lo, rd_bb2_hi, rd_bb1_lo, rd_bb1_hi;
    reg       rd_bb0_lo, rd_bb0_hi;
    reg       rd_hi_r;
    reg [5:0] rd_cidx_r;
    wire [5:0] rd_cidx_w = rd_page ? (6'd19 + {1'b0, rd_addr[16:12]})
                                   : {1'b0, rd_addr[16:12]};
    always @(posedge rd_clk) begin
        rd_bb2_lo <= mem_bb2_lo[{rd_page, rd_addr[15:0]}];
        rd_bb2_hi <= mem_bb2_hi[{rd_page, rd_addr[13:0]}];
        rd_bb1_lo <= mem_bb1_lo[{rd_page, rd_addr[15:0]}];
        rd_bb1_hi <= mem_bb1_hi[{rd_page, rd_addr[13:0]}];
        rd_bb0_lo <= mem_bb0_lo[{rd_page, rd_addr[15:0]}];
        rd_bb0_hi <= mem_bb0_hi[{rd_page, rd_addr[13:0]}];
        rd_hi_r   <= rd_addr[16];
        rd_cidx_r <= rd_cidx_w;
    end

    reg [8:0] rd_d_chunk;
    always @(*) begin
        case (rd_cidx_r)
            6'd0: rd_d_chunk = rd_c9[0];
            6'd1: rd_d_chunk = rd_c9[1];
            6'd2: rd_d_chunk = rd_c9[2];
            6'd3: rd_d_chunk = rd_c9[3];
            6'd4: rd_d_chunk = rd_c9[4];
            6'd5: rd_d_chunk = rd_c9[5];
            6'd6: rd_d_chunk = rd_c9[6];
            6'd7: rd_d_chunk = rd_c9[7];
            6'd8: rd_d_chunk = rd_c9[8];
            6'd9: rd_d_chunk = rd_c9[9];
            6'd10: rd_d_chunk = rd_c9[10];
            6'd11: rd_d_chunk = rd_c9[11];
            6'd12: rd_d_chunk = rd_c9[12];
            6'd13: rd_d_chunk = rd_c9[13];
            6'd14: rd_d_chunk = rd_c9[14];
            6'd15: rd_d_chunk = rd_c9[15];
            6'd16: rd_d_chunk = rd_c9[16];
            6'd17: rd_d_chunk = rd_c9[17];
            6'd18: rd_d_chunk = rd_c9[18];
            6'd19: rd_d_chunk = rd_c9[19];
            6'd20: rd_d_chunk = rd_c9[20];
            6'd21: rd_d_chunk = rd_c9[21];
            6'd22: rd_d_chunk = rd_c9[22];
            6'd23: rd_d_chunk = rd_c9[23];
            6'd24: rd_d_chunk = rd_c9[24];
            6'd25: rd_d_chunk = rd_c9[25];
            6'd26: rd_d_chunk = rd_c9[26];
            6'd27: rd_d_chunk = rd_c9[27];
            6'd28: rd_d_chunk = rd_c9[28];
            6'd29: rd_d_chunk = rd_c9[29];
            6'd30: rd_d_chunk = rd_c9[30];
            6'd31: rd_d_chunk = rd_c9[31];
            6'd32: rd_d_chunk = rd_c9[32];
            6'd33: rd_d_chunk = rd_c9[33];
            6'd34: rd_d_chunk = rd_c9[34];
            6'd35: rd_d_chunk = rd_c9[35];
            6'd36: rd_d_chunk = rd_c9[36];
            6'd37: rd_d_chunk = rd_c9[37];
            default: rd_d_chunk = 9'd0;
        endcase
    end
    wire rd_bb2 = rd_hi_r ? rd_bb2_hi : rd_bb2_lo;
    wire rd_bb1 = rd_hi_r ? rd_bb1_hi : rd_bb1_lo;
    wire rd_bb0 = rd_hi_r ? rd_bb0_hi : rd_bb0_lo;
    assign rd_data = {rd_d_chunk, rd_bb2, rd_bb1, rd_bb0};

endmodule


// 帧缓冲 9 位高位部分的一段: 4096x9 正好一个 RAMB36E1
module gpu_fb_chunk9 (
    input  wire        wr_clk,
    input  wire        wr_en,
    input  wire [11:0] wr_addr,
    input  wire [8:0]  wr_data,
    input  wire        rd_clk,
    input  wire [11:0] rd_addr,
    output reg  [8:0]  rd_data
);

    (* ram_style = "block" *) reg [8:0] mem [0:4095];

    always @(posedge wr_clk)
        if (wr_en)
            mem[wr_addr] <= wr_data;
    always @(posedge rd_clk)
        rd_data <= mem[rd_addr];

endmodule
