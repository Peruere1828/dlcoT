`timescale 1ns / 1ps

// gpu3d_tb.v : M2 顶点变换、背面剔除、Z-buffer 和光照自检
//
// 小模型 6 个顶点 3 个三角形:
//   tri0 近处 z=-1, 正面, 法线 (0,0,-127)
//   tri1 远处 z=+1, 正面, 法线 (0,0,-63), 与 tri0 局部重叠
//   tri2 近处 z=-1, 反向绕向, 应被背面剔除
// 矩阵: x,w 透视, 屏幕坐标 x=160+(x/w)*160, y=120-(y/w)*120
module gpu3d_tb;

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

    sys_gpu #(
        .VTX_FILE ("tests/gpu3d_vtx.hex"),
        .TRI_FILE ("tests/gpu3d_tri.hex")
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
            while ((status_val[1] !== 1'b0) && (guard < 400000)) begin
                @(posedge cclk);
                guard = guard + 1;
            end
            if (guard >= 400000) begin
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
            while ((fence_val !== id) && (guard < 400000)) begin
                @(posedge cclk);
                guard = guard + 1;
            end
            if (guard >= 400000) begin
                errors = errors + 1;
                $display("MISMATCH fence timeout, want %0d, got %0d", id, fence_val);
            end
        end
    endtask

    reg [31:0] sync_id = 32'd0;

    task sync_gpu;
        begin
            sync_id = sync_id + 1'b1;
            bus_write(32'h00E0_0008, sync_id);
            wait_fence(sync_id);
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

    task send_matrix;
        integer k;
        begin
            gpu_cmd(8'h05, 24'd0);
            for (k = 0; k < 16; k = k + 1) begin
                case (k)
                    0:  bus_write(32'h00E0_0000, 32'd65536);
                    5:  bus_write(32'h00E0_0000, 32'd65536);
                    14: bus_write(32'h00E0_0000, 32'd65536);
                    15: bus_write(32'h00E0_0000, 32'd196608);
                    default: bus_write(32'h00E0_0000, 32'd0);
                endcase
            end
        end
    endtask

    task send_light;
        input signed [15:0] lx, ly, lz;
        input [5:0] amb;
        begin
            gpu_cmd(8'h06, 24'd0);
            bus_write(32'h00E0_0000, {16'd0, lx});
            bus_write(32'h00E0_0000, {16'd0, ly});
            bus_write(32'h00E0_0000, {16'd0, lz});
            bus_write(32'h00E0_0000, {26'd0, amb});
        end
    endtask

    task send_depth;
        input signed [15:0] scale;
        input signed [15:0] bias;
        begin
            gpu_cmd(8'h08, 24'd0);
            bus_write(32'h00E0_0000, {bias, scale});
        end
    endtask

    task send_draw;
        input [15:0] count;
        input [15:0] color;
        begin
            gpu_cmd(8'h07, 24'd0);
            bus_write(32'h00E0_0000, {16'd0, count});
            bus_write(32'h00E0_0000, {16'd0, color});
        end
    endtask

    task send_clear;
        input [15:0] color;
        begin
            gpu_cmd(8'h01, 24'd0);
            bus_write(32'h00E0_0000, {16'd0, color});
        end
    endtask

    reg [31:0] pf_id = 32'd100;
    task present_and_read;
        output [31:0] tri_n;
        output [31:0] pix_n;
        begin
            gpu_cmd(8'h03, 24'd0);
            pf_id = pf_id + 1'b1;
            bus_write(32'h00E0_0008, pf_id);
            wait_fence(pf_id);
            bus_write(32'h00E0_000C, 32'd1);
            @(posedge cclk);
            tri_n = stats_val;
            bus_write(32'h00E0_000C, 32'd2);
            @(posedge cclk);
            pix_n = stats_val;
        end
    endtask

    localparam [15:0] BG_C    = 16'h001F;
    localparam [15:0] RED_C   = 16'hF800;
    localparam [11:0] BG    = 12'h00F;
    localparam [11:0] RED   = 12'hF00;
    localparam [11:0] NEAR_C = 12'hF00;  // bright 31, base red 31
    localparam [11:0] FAR_C  = 12'h700;  // bright 15, base red 31

    reg [31:0] tri_n, pix_n, pix_n2;
    integer k;

    initial begin
        repeat (20) @(posedge clk100);
        rst100   = 1'b0;
        pclk_rst = 1'b0;
        cpu_rst  = 1'b0;
        repeat (10) @(posedge cclk);

        bus_write(32'h00E0_001C, 32'h0000_0001);

        // 场景: 深蓝背景, 红光从 -z 打过来, 近处亮, 远处暗
        send_clear(BG_C);
        send_matrix;
        send_depth(16'sd1024, -16'sd255);
        send_light(16'sd0, 16'sd0, -16'sd256, 6'd0);
        send_draw(16'd2, RED_C);
        sync_gpu;

        check_pix(100, 110, NEAR_C, "near only");
        check_pix(220, 110, NEAR_C, "overlap z test");
        check_pix(260, 110, FAR_C,  "far only");
        check_pix(50,  120, BG,     "outside left");
        check_pix(300, 120, BG,     "outside right");

        present_and_read(tri_n, pix_n);
        if (tri_n !== 32'd2) begin
            errors = errors + 1;
            $display("MISMATCH tri count=%0d want 2", tri_n);
        end
        if (pix_n == 0) begin
            errors = errors + 1;
            $display("MISMATCH pix count zero");
        end

        // 三个三角形, 第三个反向绕向, 应被背面剔除
        send_clear(BG_C);
        send_draw(16'd3, RED_C);
        sync_gpu;
        check_pix(100, 110, NEAR_C, "cull keeps near");
        present_and_read(tri_n, pix_n2);
        if (tri_n !== 32'd2) begin
            errors = errors + 1;
            $display("MISMATCH backface cull tri count=%0d want 2", tri_n);
        end
        if (pix_n2 !== pix_n) begin
            errors = errors + 1;
            $display("MISMATCH culled pix count=%0d want %0d", pix_n2, pix_n);
        end

        // CLEAR 后重画 count=1, 验证深度缓冲也被清掉, 且环境光撑满颜色
        send_clear(BG_C);
        send_light(16'sd0, 16'sd0, 16'sd0, 6'd32);
        send_draw(16'd1, RED_C);
        sync_gpu;
        check_pix(100, 110, RED, "depth cleared and ambient");
        check_pix(220, 110, RED, "depth cleared near");
        check_pix(260, 110, BG,  "far not drawn");

        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);
        $finish;
    end

endmodule
