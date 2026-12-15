`timescale 1ns / 1ps

// gpu_bunny_tb.v : M2 兔子模型整帧自检
//
// 用和 gpu_bunny_demo 相同的初始视角、矩阵、光照和深度参数渲染一帧:
//   yaw=0.6rad pitch=-0.25rad, 模型缩小 0.001, 相机 z=1.6, 投影 fx=2 fy=8/3
//   depth: scale=784 bias=-391, 光方向世界空间 (0.303,0.505,-0.808), 环境光 4
// 期望统计 tri=776, pix=21991, 并检查几个有代表性的像素.
module gpu_bunny_tb;

    reg clk100 = 1'b0;
    reg pclk   = 1'b0;
    reg cclk   = 1'b0;
    always #5  clk100 = ~clk100;
    always #20 pclk   = ~pclk;
    always #20 cclk   = ~cclk;

    reg rst100 = 1'b1;
    reg pclk_rst = 1'b1;
    reg cpu_rst = 1'b1;

    reg  [9:0]  h_addr = 10'd0;
    reg  [9:0]  v_addr = 10'd0;
    reg         vsync  = 1'b0;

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

    sys_gpu #(
        .VTX_FILE ("bunny_vtx.hex"),
        .TRI_FILE ("bunny_tri.hex")
    ) u_dut (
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

    task bus_write;
        input [31:0] a;
        input [31:0] d;
        reg [31:0] saved;
        begin
            saved = d;
            if ((a == 32'h00E0_0000) || (a == 32'h00E0_0008)) begin
                while (status_val[0] === 1'b1)
                    @(posedge cclk);
            end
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
        input [7:0] op;
        input [23:0] arg;
        begin
            bus_write(32'h00E0_0000, {op, arg});
        end
    endtask

    task wait_fence;
        input [31:0] id;
        integer guard;
        begin
            guard = 0;
            while ((fence_val !== id) && (guard < 4000000)) begin
                @(posedge cclk);
                guard = guard + 1;
            end
            if (guard >= 4000000) begin
                errors = errors + 1;
                $display("MISMATCH fence timeout, want %0d, got %0d", id, fence_val);
            end
        end
    endtask

    function [15:0] fb_pix;
        input integer x;
        input integer y;
        reg [31:0] w;
        begin
            w = u_dut.u_fb.mem[y * 160 + x / 2];
            fb_pix = x[0] ? w[31:16] : w[15:0];
        end
    endfunction

    task check_pix;
        input integer x;
        input integer y;
        input [15:0] want;
        input [8*32-1:0] name;
        begin
            if (fb_pix(x, y) !== want) begin
                errors = errors + 1;
                $display("MISMATCH %0s: pix(%0d,%0d)=%04h want %04h",
                         name, x, y, fb_pix(x, y), want);
            end
        end
    endtask

    /* 与 gpu.c 的 build_mvp 对应的初始视角矩阵 */
    task send_matrix;
        integer k;
        reg [31:0] w;
        begin
            gpu_cmd(8'h05, 24'd0);
            for (k = 0; k < 16; k = k + 1) begin
                case (k)
                    0:  w = 32'd108;
                    2:  w = 32'd74;
                    4:  w = 32'hFFFFFFE5;   /* -27 */
                    5:  w = 32'd168;
                    6:  w = 32'd34;
                    12: w = 32'hFFFFFFDC;   /* -36 */
                    13: w = 32'hFFFFFFEF;   /* -17 */
                    14: w = 32'd52;
                    15: w = 32'd104858;
                    default: w = 32'd0;
                endcase
                bus_write(32'h00E0_0000, w);
            end
        end
    endtask

    integer guard;
    reg [31:0] tri_n, pix_n;

    initial begin
        repeat (20) @(posedge clk100);
        rst100   = 1'b0;
        pclk_rst = 1'b0;
        cpu_rst  = 1'b0;
        repeat (10) @(posedge cclk);

        bus_write(32'h00E0_001C, 32'h0000_0001);

        gpu_cmd(8'h01, 24'd0);
        bus_write(32'h00E0_0000, 32'h0000_108c);   /* 深蓝背景 */

        send_matrix;

        gpu_cmd(8'h06, 24'd0);
        bus_write(32'h00E0_0000, 32'd158);
        bus_write(32'h00E0_0000, 32'd176);
        bus_write(32'h00E0_0000, 32'hFFFFFFA1);    /* -95 */
        bus_write(32'h00E0_0000, 32'd4);

        gpu_cmd(8'h08, 24'd0);
        bus_write(32'h00E0_0000, {16'hFE79, 16'd784}); /* bias -391 */

        gpu_cmd(8'h07, 24'd0);
        bus_write(32'h00E0_0000, 32'd1893);
        bus_write(32'h00E0_0000, 32'h0000E71C);    /* RGB565(28,56,28) */

        gpu_cmd(8'h03, 24'd0);
        bus_write(32'h00E0_0008, 32'd5);
        wait_fence(32'd5);

        bus_write(32'h00E0_000C, 32'd1);
        @(posedge cclk);
        tri_n = stats_val;
        bus_write(32'h00E0_000C, 32'd2);
        @(posedge cclk);
        pix_n = stats_val;

        if (tri_n !== 32'd776) begin
            errors = errors + 1;
            $display("MISMATCH bunny triangles=%0d want 776", tri_n);
        end
        if (pix_n !== 32'd21991) begin
            errors = errors + 1;
            $display("MISMATCH bunny pixels=%0d want 21991", pix_n);
        end

        check_pix(0,   0,   16'h108C, "background");
        check_pix(160, 120, 16'hAD75, "body mid");
        check_pix(160, 150, 16'hDEDB, "body low");
        check_pix(220, 150, 16'hE71C, "lit side");
        check_pix(100, 160, 16'h108C, "outside left");
        check_pix(300, 200, 16'h108C, "outside right");

        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

endmodule
