`timescale 1ns / 1ps

// gpu_tb.v : 3D 图形子系统自检
//
// 覆盖:
//   1. GPU_CTRL 打开显示, 状态寄存器读回
//   2. CLEAR 命令把 320x240 RGB444 双缓冲后台页清成背景色
//   3. TRI 实心三角形, 内部像素被写入, 外部保持背景色
//   4. PRESENT 在 VSYNC 翻页后返回 fence, 统计计数器有值
//   5. 扫描输出从前台页读出 RGB444, 相对像素坐标延迟三拍
//
// 100MHz 域与 25MHz 的 CPU/像素域各用独立时钟, 命令通过异步 FIFO 过域.
// 帧缓冲直接用层次化路径读, 避免为了可测性加调试端口.
module gpu_tb;

    reg clk100 = 1'b0;
    reg pclk   = 1'b0;
    reg cclk   = 1'b0;
    always #5  clk100 = ~clk100;   // 100MHz
    always #20 pclk   = ~pclk;     // 25MHz
    always #20 cclk   = ~cclk;     // 25MHz

    reg rst100 = 1'b1;
    reg pclk_rst = 1'b1;
    reg cpu_rst = 1'b1;

    reg  [9:0]  h_addr = 10'd0;
    reg  [9:0]  v_addr = 10'd0;
    reg         vsync  = 1'b0;
    reg  [3:0]  vs_div = 4'd0;
    always @(posedge pclk) begin
        if (pclk_rst) begin
            vs_div <= 4'd0;
            vsync  <= 1'b0;
        end else begin
            vs_div <= vs_div + 1'b1;
            vsync  <= (vs_div[2:0] == 3'd0);
        end
    end

    reg         cmd_wr = 1'b0;
    reg  [31:0] cmd_data = 32'd0;
    reg         fence_wr = 1'b0;
    reg  [31:0] fence_data = 32'd0;
    reg         stats_wr = 1'b0;
    reg  [3:0]  stats_idx = 4'd0;
    reg         ctrl_wr = 1'b0;
    reg  [31:0] ctrl_data = 32'd0;

    wire [31:0] status_val;
    wire [31:0] fence_val;
    wire [31:0] stats_val;
    wire [31:0] vsync_val;
    wire [31:0] frame_cycles_val;
    wire [31:0] ctrl_val;
    wire [11:0] pix_rgb;
    wire        mode;

    integer errors = 0;


    sys_gpu u_dut (
        .clk100        (clk100),
        .reset100      (rst100),
        .pclk          (pclk),
        .pclk_reset    (pclk_rst),
        .h_addr        (h_addr),
        .v_addr        (v_addr),
        .vsync         (vsync),
        .cpu_clk       (cclk),
        .cpu_reset     (cpu_rst),
        .cmd_wr        (cmd_wr),
        .cmd_data      (cmd_data),
        .fence_wr      (fence_wr),
        .fence_data    (fence_data),
        .stats_wr      (stats_wr),
        .stats_idx     (stats_idx),
        .ctrl_wr       (ctrl_wr),
        .ctrl_data     (ctrl_data),
        .status_val    (status_val),
        .fence_val     (fence_val),
        .stats_val     (stats_val),
        .vsync_val     (vsync_val),
        .frame_cycles_val(frame_cycles_val),
        .ctrl_val      (ctrl_val),
        .pix_rgb       (pix_rgb),
        .mode          (mode)
    );

    // ------------------------------------------------------------------
    // 总线任务, 时序与 sys_bus 的写选通一致: 写信号保持一个 CPU 周期
    // ------------------------------------------------------------------

    task bus_write;
        input [31:0] a;
        input [31:0] d;
        reg [31:0] saved;
        begin
            saved = d;
            @(negedge cclk);
            case (a)
                32'h00E0_0000: begin cmd_wr = 1'b1; cmd_data = saved; end
                32'h00E0_0008: begin fence_wr = 1'b1; fence_data = saved; end
                32'h00E0_000C: begin stats_wr = 1'b1; stats_idx = saved[3:0]; end
                32'h00E0_001C: begin ctrl_wr = 1'b1; ctrl_data = saved; end
                default: ;
            endcase
            @(posedge cclk);
            #1;
            cmd_wr = 1'b0;
            fence_wr = 1'b0;
            stats_wr = 1'b0;
            ctrl_wr = 1'b0;
        end
    endtask

    task gpu_cmd;
        input [7:0]  op;
        input [23:0] arg;
        begin
            bus_write(32'h00E0_0000, {op, arg});
        end
    endtask

    task wait_idle;
        integer guard;
        begin
            guard = 0;
            while ((status_val[1] !== 1'b0) && (guard < 200000)) begin
                @(posedge cclk);
                guard = guard + 1;
            end
            if (guard >= 200000) begin
                errors = errors + 1;
                $display("MISMATCH GPU busy timeout, status=%08h", status_val);
            end
        end
    endtask

    task wait_fence;
        input [31:0] id;
        integer guard;
        begin
            guard = 0;
            while ((fence_val !== id) && (guard < 200000)) begin
                @(posedge cclk);
                guard = guard + 1;
            end
            if (guard >= 200000) begin
                errors = errors + 1;
                $display("MISMATCH fence timeout, want %0d, got %0d", id, fence_val);
            end
        end
    endtask

    function [11:0] fb_pix_pg;
        input integer pg;
        input integer x;
        input integer y;
        integer a, off, c, idx;
        reg [8:0] d;
        reg b2, b1, b0;
        begin
            a = y * 320 + x;
            c = a / 4096;
            off = a % 4096;
            if (pg == 0) begin
                case (c)
                    0: d = u_dut.u_fb.g_chunk[0].u_mem.mem[off];
                    1: d = u_dut.u_fb.g_chunk[1].u_mem.mem[off];
                    2: d = u_dut.u_fb.g_chunk[2].u_mem.mem[off];
                    3: d = u_dut.u_fb.g_chunk[3].u_mem.mem[off];
                    4: d = u_dut.u_fb.g_chunk[4].u_mem.mem[off];
                    5: d = u_dut.u_fb.g_chunk[5].u_mem.mem[off];
                    6: d = u_dut.u_fb.g_chunk[6].u_mem.mem[off];
                    7: d = u_dut.u_fb.g_chunk[7].u_mem.mem[off];
                    8: d = u_dut.u_fb.g_chunk[8].u_mem.mem[off];
                    9: d = u_dut.u_fb.g_chunk[9].u_mem.mem[off];
                    10: d = u_dut.u_fb.g_chunk[10].u_mem.mem[off];
                    11: d = u_dut.u_fb.g_chunk[11].u_mem.mem[off];
                    12: d = u_dut.u_fb.g_chunk[12].u_mem.mem[off];
                    13: d = u_dut.u_fb.g_chunk[13].u_mem.mem[off];
                    14: d = u_dut.u_fb.g_chunk[14].u_mem.mem[off];
                    15: d = u_dut.u_fb.g_chunk[15].u_mem.mem[off];
                    16: d = u_dut.u_fb.g_chunk[16].u_mem.mem[off];
                    17: d = u_dut.u_fb.g_chunk[17].u_mem.mem[off];
                    18: d = u_dut.u_fb.g_chunk[18].u_mem.mem[off];
                    default: d = 9'd0;
                endcase
            end else begin
                case (c)
                    0: d = u_dut.u_fb.g_chunk[19].u_mem.mem[off];
                    1: d = u_dut.u_fb.g_chunk[20].u_mem.mem[off];
                    2: d = u_dut.u_fb.g_chunk[21].u_mem.mem[off];
                    3: d = u_dut.u_fb.g_chunk[22].u_mem.mem[off];
                    4: d = u_dut.u_fb.g_chunk[23].u_mem.mem[off];
                    5: d = u_dut.u_fb.g_chunk[24].u_mem.mem[off];
                    6: d = u_dut.u_fb.g_chunk[25].u_mem.mem[off];
                    7: d = u_dut.u_fb.g_chunk[26].u_mem.mem[off];
                    8: d = u_dut.u_fb.g_chunk[27].u_mem.mem[off];
                    9: d = u_dut.u_fb.g_chunk[28].u_mem.mem[off];
                    10: d = u_dut.u_fb.g_chunk[29].u_mem.mem[off];
                    11: d = u_dut.u_fb.g_chunk[30].u_mem.mem[off];
                    12: d = u_dut.u_fb.g_chunk[31].u_mem.mem[off];
                    13: d = u_dut.u_fb.g_chunk[32].u_mem.mem[off];
                    14: d = u_dut.u_fb.g_chunk[33].u_mem.mem[off];
                    15: d = u_dut.u_fb.g_chunk[34].u_mem.mem[off];
                    16: d = u_dut.u_fb.g_chunk[35].u_mem.mem[off];
                    17: d = u_dut.u_fb.g_chunk[36].u_mem.mem[off];
                    18: d = u_dut.u_fb.g_chunk[37].u_mem.mem[off];
                    default: d = 9'd0;
                endcase
            end
            if (a < 65536) begin
                idx = pg * 65536 + a;
                b2 = u_dut.u_fb.mem_bb2_lo[idx];
                b1 = u_dut.u_fb.mem_bb1_lo[idx];
                b0 = u_dut.u_fb.mem_bb0_lo[idx];
            end else begin
                idx = pg * 16384 + (a - 65536);
                b2 = u_dut.u_fb.mem_bb2_hi[idx];
                b1 = u_dut.u_fb.mem_bb1_hi[idx];
                b0 = u_dut.u_fb.mem_bb0_hi[idx];
            end
            fb_pix_pg = {d, b2, b1, b0};
        end
    endfunction

    function [11:0] fb_pix;
        input integer x;
        input integer y;
        begin
            fb_pix = fb_pix_pg(u_dut.render_page, x, y);
        end
    endfunction

    task check_pix;
        input integer x;
        input integer y;
        input [11:0] want;
        input [8*32-1:0] name;
        begin
            if (fb_pix(x, y) !== want) begin
                errors = errors + 1;
                $display("MISMATCH %0s: pix(%0d,%0d)=%03h want %03h",
                         name, x, y, fb_pix(x, y), want);
            end
        end
    endtask

    // ------------------------------------------------------------------
    // 主流程
    // ------------------------------------------------------------------

    localparam [15:0] RED_C   = 16'hF800;
    localparam [15:0] GREEN_C = 16'h07E0;
    localparam [11:0] RED   = 12'hF00;
    localparam [11:0] GREEN = 12'h0F0;
    localparam [11:0] WHITE = 12'hFFF;

    integer guard;

    initial begin
        repeat (20) @(posedge clk100);
        rst100   = 1'b0;
        pclk_rst = 1'b0;
        cpu_rst  = 1'b0;
        repeat (10) @(posedge cclk);

        // ---------------- 1. 打开显示 ----------------
        bus_write(32'h00E0_001C, 32'h0000_0001);
        if (ctrl_val[0] !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH ctrl readback: %08h", ctrl_val);
        end
        repeat (4) @(posedge pclk);
        if (mode !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH gpu mode not enabled");
        end

        // ---------------- 2. 清屏 ----------------
        gpu_cmd(8'h01, 24'd0);
        bus_write(32'h00E0_0000, {16'd0, RED_C});
        bus_write(32'h00E0_0008, 32'd1);
        wait_fence(32'd1);
        check_pix(0,   0,   RED, "clear corner 00");
        check_pix(319, 0,   RED, "clear corner 10");
        check_pix(0,   239, RED, "clear corner 01");
        check_pix(319, 239, RED, "clear corner 11");

        // ---------------- 3. 实心三角形 ----------------
        // (10,10) (100,10) (10,100), 绿色
        gpu_cmd(8'h02, 24'd0);
        bus_write(32'h00E0_0000, {16'd10, 16'd10});      // y0,x0
        bus_write(32'h00E0_0000, {16'd10, 16'd100});     // y1,x1
        bus_write(32'h00E0_0000, {16'd100, 16'd10});     // y2,x2
        bus_write(32'h00E0_0000, {16'd0, GREEN_C});
        bus_write(32'h00E0_0008, 32'd2);
        wait_fence(32'd2);

        check_pix(20,  20,  GREEN, "inside tri");
        check_pix(50,  20,  GREEN, "inside tri 2");
        check_pix(10,  10,  GREEN, "vertex tri");
        check_pix(100, 100, RED,   "outside tri");
        check_pix(0,   0,   RED,   "corner outside tri");

        // ---------------- 4. PRESENT 与统计 ----------------
        gpu_cmd(8'h03, 24'd0);
        bus_write(32'h00E0_0008, 32'd7);
        wait_fence(32'd7);

        bus_write(32'h00E0_000C, 32'd1);
        @(posedge cclk);
        if (stats_val !== 32'd1) begin
            errors = errors + 1;
            $display("MISMATCH triangles=%0d, want 1", stats_val);
        end

        bus_write(32'h00E0_000C, 32'd2);
        @(posedge cclk);
        if ((stats_val == 0) || (stats_val > 32'd9000)) begin
            errors = errors + 1;
            $display("MISMATCH pixels=%0d, out of range", stats_val);
        end

        bus_write(32'h00E0_000C, 32'd4);
        @(posedge cclk);
        if (stats_val != 32'd10) begin
            errors = errors + 1;
            $display("MISMATCH command words=%0d, want 10", stats_val);
        end

        if (frame_cycles_val == 0) begin
            errors = errors + 1;
            $display("MISMATCH frame cycles still zero");
        end

        // ---------------- 5. 扫描输出 ----------------
        // 源像素 (20,20) 映射到屏幕 (40,40), 扫描输出延迟三拍
        h_addr = 10'd40;
        v_addr = 10'd40;
        repeat (5) @(posedge pclk);
        // 帧缓冲 RGB444 0F0
        if (pix_rgb !== 12'h0F0) begin
            errors = errors + 1;
            $display("MISMATCH scanout (20,20): rgb=%03h want 0F0", pix_rgb);
        end

        h_addr = 10'd200;
        v_addr = 10'd200;
        repeat (5) @(posedge pclk);
        // 原点 (100,100) 是背景红 F800 -> F00
        if (pix_rgb !== 12'hF00) begin
            errors = errors + 1;
            $display("MISMATCH scanout (100,100): rgb=%03h want F00", pix_rgb);
        end

        // ---------------- 6. 场同步计数 ----------------
        repeat (64) @(posedge pclk);
        repeat (8) @(posedge cclk);
        if (vsync_val < 32'd2) begin
            errors = errors + 1;
            $display("MISMATCH vsync count=%0d", vsync_val);
        end

        // ---------------- 7. 负屏幕坐标裁剪 ----------------
        // 屏幕外顶点保持负坐标并由光栅正常裁剪.
        gpu_cmd(8'h01, 24'd0);
        bus_write(32'h00E0_0000, {16'd0, RED_C});
        bus_write(32'h00E0_0008, 32'd8);
        wait_fence(32'd8);

        gpu_cmd(8'h02, 24'd0);
        bus_write(32'h00E0_0000, {16'd20,  16'd65136});   // (-100,20)
        bus_write(32'h00E0_0000, {16'd20,  16'd20});
        bus_write(32'h00E0_0000, {16'd120, 16'd20});
        bus_write(32'h00E0_0000, {16'd0,   16'h07E0});
        bus_write(32'h00E0_0008, 32'd9);
        wait_fence(32'd9);
        check_pix(10,  30, GREEN, "negative x vertex inside");
        check_pix(300, 30, RED,   "negative x vertex clipped right");

        gpu_cmd(8'h01, 24'd0);
        bus_write(32'h00E0_0000, {16'd0, RED_C});
        bus_write(32'h00E0_0008, 32'd10);
        wait_fence(32'd10);

        gpu_cmd(8'h02, 24'd0);
        bus_write(32'h00E0_0000, {16'd65436, 16'd160});   // (160,-100)
        bus_write(32'h00E0_0000, {16'd100,   16'd30});
        bus_write(32'h00E0_0000, {16'd100,   16'd160});
        bus_write(32'h00E0_0000, {16'd0,     16'h07E0});
        bus_write(32'h00E0_0008, 32'd11);
        wait_fence(32'd11);
        check_pix(140, 60,  GREEN, "negative y vertex inside");
        check_pix(100, 200, RED,   "negative y vertex clipped bottom");

        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

endmodule
