/* gpu.c : 3D 图形子系统 M1 演示
 *
 * 这一阶段硬件只有清屏和屏幕空间实心三角形, 所以演示是两个绕中心旋转的
 * 三角形, 用来验证命令 FIFO、清屏、光栅、帧缓冲和扫描输出整条通路.
 * 每帧结束后用 GPU_FENCE 等硬件空闲, 再等场同步, 帧率由 GPU_VSYNC 和
 * GPU_FRAME_CYCLES 给出. 下一阶段把顶点变换和 Z-buffer 接上后, 这里换成
 * 兔子模型查看器.
 */
#include "gpu.h"

#define GPU_LCD_W 320
#define GPU_LCD_H 240

/* 64 项正弦表, 缩放 256, 覆盖一个周期 */
static const short g_sin[64] = {
       0,   25,   50,   74,   98,  121,  142,  162,
     181,  198,  213,  226,  237,  245,  251,  255,
     256,  255,  251,  245,  237,  226,  213,  198,
     181,  162,  142,  121,   98,   74,   50,   25,
       0,  -25,  -50,  -74,  -98, -121, -142, -162,
    -181, -198, -213, -226, -237, -245, -251, -255,
    -256, -255, -251, -245, -237, -226, -213, -198,
    -181, -162, -142, -121,  -98,  -74,  -50,  -25
};

/* 三角形局部坐标, 朝上 */
static const short g_tri[3][2] = {
    {   0, -70 },
    {  78,  40 },
    { -78,  40 }
};

static void gpu_push(u32 w)
{
    while (REG32(GPU_STATUS) & GPU_ST_FULL)
        ;
    REG32(GPU_CMD) = w;
}

void gpu_enable(void)
{
    REG32(GFX_CTRL) = 0;                 /* 关掉旧图形层, 避免两个帧缓冲抢显示 */
    REG32(GPU_CTRL) = GPU_CTRL_EN;
}

void gpu_disable(void)
{
    REG32(GPU_CTRL) = 0;
}

void gpu_clear(u16 color)
{
    gpu_push(((u32)GPU_OP_CLEAR) << 24);
    gpu_push((u32)color);
}

void gpu_tri(int x0, int y0, int x1, int y1, int x2, int y2, u16 color)
{
    gpu_push(((u32)GPU_OP_TRI) << 24);
    gpu_push((((u32)(u16)y0) << 16) | ((u32)(u16)x0));
    gpu_push((((u32)(u16)y1) << 16) | ((u32)(u16)x1));
    gpu_push((((u32)(u16)y2) << 16) | ((u32)(u16)x2));
    gpu_push((u32)color);
}

void gpu_present(void)
{
    gpu_push(((u32)GPU_OP_PRESENT) << 24);
}

void gpu_fence(u32 id)
{
    while (REG32(GPU_STATUS) & GPU_ST_FULL)
        ;
    REG32(GPU_FENCE) = id;
}

u32 gpu_wait_fence(u32 id, u32 timeout_ms)
{
    u32 t0 = REG32(TIMER_MS);

    while (REG32(GPU_FENCE) != id) {
        if ((REG32(TIMER_MS) - t0) > timeout_ms)
            return 0;
    }
    return 1;
}

u32 gpu_status(void)
{
    return REG32(GPU_STATUS);
}

u32 gpu_stat(u32 idx)
{
    REG32(GPU_STATS_IDX) = idx;
    return REG32(GPU_STATS_DAT);
}

static void gpu_rot_vertex(u32 angle, u32 i, int *ox, int *oy)
{
    int s = g_sin[angle & 63u];
    int c = g_sin[(angle + 16u) & 63u];
    int x = g_tri[i][0];
    int y = g_tri[i][1];

    *ox = (x * c - y * s) >> 8;
    *oy = (x * s + y * c) >> 8;
}

static void gpu_draw_rotated(u32 angle, int cx, int cy, u16 color)
{
    int x0, y0, x1, y1, x2, y2;

    gpu_rot_vertex(angle, 0, &x0, &y0);
    gpu_rot_vertex(angle, 1, &x1, &y1);
    gpu_rot_vertex(angle, 2, &x2, &y2);
    gpu_tri(cx + x0, cy + y0, cx + x1, cy + y1, cx + x2, cy + y2, color);
}

void gpu_demo(void)
{
    const u16 bg = RGB565(2, 4, 12);
    u32 angle = 0;
    u32 frames = 0;
    u32 t0, elapsed;
    u32 fid = 0;
    int key = -1;
    int running = 1;

    gpu_enable();
    gpu_clear(bg);
    gpu_present();
    gpu_fence(++fid);
    gpu_wait_fence(fid, 100);

    t0 = REG32(TIMER_MS);

    while (running) {
        u32 vs;

        gpu_clear(bg);
        gpu_draw_rotated(angle,       160, 120, RGB565(31, 8, 4));
        gpu_draw_rotated(angle + 21u, 120, 120, RGB565(4, 40, 8));
        gpu_draw_rotated(angle + 42u, 200, 120, RGB565(4, 12, 31));
        gpu_present();
        gpu_fence(++fid);
        if (!gpu_wait_fence(fid, 100)) {
            puts("gpu: fence timeout\n");
            break;
        }
        frames++;
        angle = (angle + 2u) & 63u;

        /* 等下一帧场同步, 把动画限制在 60fps, 顺便检查键盘 */
        vs = REG32(GPU_VSYNC);
        while (REG32(GPU_VSYNC) == vs) {
            key = getchar();
            if (key >= 0)
                break;
            if ((REG32(TIMER_MS) - t0) >= 5000u) {
                running = 0;
                break;
            }
        }
        if (key >= 0)
            running = 0;
        if ((REG32(TIMER_MS) - t0) >= 5000u)
            running = 0;
    }

    elapsed = REG32(TIMER_MS) - t0;
    if (elapsed == 0)
        elapsed = 1;

    puts("gpu: frames ");
    put_dec((int)frames);
    puts(", ms ");
    put_dec((int)elapsed);
    puts(", fps ");
    put_dec((int)(frames * 1000u / elapsed));
    putch('\n');

    puts("gpu: frame cycles ");
    put_dec((int)(gpu_stat(GPU_STAT_FRAME_CYCLES) / 100000u));
    puts(" x100us, tri ");
    put_dec((int)gpu_stat(GPU_STAT_TRIANGLES));
    puts(", pix ");
    put_dec((int)gpu_stat(GPU_STAT_PIXELS));
    putch('\n');

    if (gpu_stat(GPU_STAT_FIFO_DROP) != 0) {
        puts("gpu: fifo drops ");
        put_dec((int)gpu_stat(GPU_STAT_FIFO_DROP));
        putch('\n');
    }

    puts("gpu: press any key\n");
    while (getchar() < 0)
        ;

    gpu_disable();
    vga_init();
}
