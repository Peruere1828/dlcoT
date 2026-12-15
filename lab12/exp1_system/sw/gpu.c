/* gpu.c : 3D 图形子系统 M2 演示
 *
 * M2 硬件支持 4x4 矩阵顶点变换、透视除法、屏幕空间背面剔除、8 位 Z-buffer
 * 和平面光照. gpu 命令进入兔子模型查看器, 鼠标拖动旋转, 任意键退出;
 * gpu demo 保留 M1 的三个旋转屏幕空间三角形演示.
 */
#include "gpu.h"
#include "bunny_scene.h"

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

void gpu_matrix(const int *m)
{
    int i;

    gpu_push(((u32)GPU_OP_MATRIX) << 24);
    for (i = 0; i < 16; i++)
        gpu_push((u32)m[i]);
}

void gpu_light(int lx, int ly, int lz, int ambient)
{
    gpu_push(((u32)GPU_OP_LIGHT) << 24);
    gpu_push((u32)(u16)lx);
    gpu_push((u32)(u16)ly);
    gpu_push((u32)(u16)lz);
    gpu_push((u32)(ambient & 0x3f));
}

void gpu_depth(int scale, int bias)
{
    gpu_push(((u32)GPU_OP_DEPTH) << 24);
    gpu_push(((u32)(u16)bias << 16) | (u32)(u16)scale);
}

void gpu_draw(u16 count, u16 color)
{
    gpu_push(((u32)GPU_OP_DRAW) << 24);
    gpu_push((u32)count);
    gpu_push((u32)color);
}

/* ------------------------------------------------------------------
 * M1 演示: 三个绕中心旋转的屏幕空间三角形
 * ------------------------------------------------------------------ */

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
    put_dec((int)(gpu_stat(GPU_STAT_FRAME_CYCLES) / 10000u));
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

/* ------------------------------------------------------------------
 * M2 兔子查看器: 顶点变换、背面剔除、Z-buffer、平面光照
 *
 * 场景参数和 RTL 测试基准一致: 模型坐标先乘 0.001 再旋转, 相机在 +z
 * 1.6 处, 透视矩阵 fx=2, fy=8/3. 深度映射把 1/w 的 16 位定点右移 8 位
 * 后线性拉伸到 1..255, scale=784, bias=-391.
 * ------------------------------------------------------------------ */

#define FIX_ONE 65536
#define MODEL_SCALE 66        /* 0.001007 倍, 把 1000 单位模型缩到 1.0 */
#define CAM_DIST 104858       /* 1.6 * 65536 */
#define PROJ_FX 131072        /* 2.0 * 65536 */
#define PROJ_FY 174763        /* 2.6667 * 65536 */
#define DEPTH_SCALE 784
#define DEPTH_BIAS (-391)

static int sin_q16(u32 ang)
{
    u32 idx = (ang >> 10) & 63u;
    u32 frac = ang & 1023u;
    int v0 = g_sin[idx];
    int v1 = g_sin[(idx + 1u) & 63u];
    int v = v0 + (((v1 - v0) * (int)frac) >> 10);

    return v * 256;       /* Q8 -> Q16.16 */
}

static int cos_q16(u32 ang)
{
    return sin_q16(ang + 16384u);
}

static void mat4_mul(const int *a, const int *b, int *c)
{
    int r, col, k;
    long long s;

    for (r = 0; r < 4; r++) {
        for (col = 0; col < 4; col++) {
            s = 0;
            for (k = 0; k < 4; k++)
                s += (long long)a[r * 4 + k] * (long long)b[k * 4 + col];
            c[r * 4 + col] = (int)(s >> 16);
        }
    }
}

static void build_mvp(int yaw, int pitch, int *mvp, int *r_out)
{
    int ry[16], rx[16], r[16], sm[16], m[16];
    int p[16], v[16], pv[16];
    int cy = cos_q16((u32)yaw);
    int sy = sin_q16((u32)yaw);
    int cp = cos_q16((u32)pitch);
    int sp = sin_q16((u32)pitch);
    int i;

    for (i = 0; i < 16; i++)
        ry[i] = rx[i] = sm[i] = p[i] = v[i] = 0;

    ry[0] = cy;  ry[2] = sy;  ry[5] = FIX_ONE;
    ry[8] = -sy; ry[10] = cy; ry[15] = FIX_ONE;

    rx[0] = FIX_ONE; rx[5] = cp;  rx[6] = -sp;
    rx[9] = sp;      rx[10] = cp; rx[15] = FIX_ONE;

    mat4_mul(rx, ry, r);
    for (i = 0; i < 16; i++)
        r_out[i] = r[i];

    sm[0] = MODEL_SCALE;
    sm[5] = MODEL_SCALE;
    sm[10] = MODEL_SCALE;
    sm[15] = FIX_ONE;
    mat4_mul(sm, r, m);

    p[0] = PROJ_FX;
    p[5] = PROJ_FY;
    p[14] = FIX_ONE;
    v[0] = FIX_ONE; v[5] = FIX_ONE;
    v[10] = FIX_ONE; v[15] = FIX_ONE;
    v[11] = CAM_DIST;
    mat4_mul(p, v, pv);
    mat4_mul(pv, m, mvp);
}

static void light_obj_q8(const int *r, int *out)
{
    static const int lv[3] = { 19860, 33101, -52961 }; /* 世界光 Q16.16 */
    int i, k;
    long long s;
    int q, v;

    for (i = 0; i < 3; i++) {
        s = 0;
        for (k = 0; k < 3; k++)
            s += (long long)r[k * 4 + i] * (long long)lv[k];
        q = (int)(s >> 16);
        v = q >> 8;
        if (v > 32767)
            v = 32767;
        if (v < -32768)
            v = -32768;
        out[i] = v;
    }
}

void gpu_bunny_demo(void)
{
    const u16 bg = RGB565(2, 4, 12);
    const u16 base = RGB565(28, 56, 28);
    int yaw = 6258;       /* 0.6 rad */
    int pitch = -2608;    /* -0.25 rad, 从略高处看 */
    int mvp[16], r[16], lobj[3];
    u32 frames = 0, fid = 0, t0, elapsed;
    int key = -1;
    int running = 1;
    u32 idle = 120;

    vga_init();
    vga_set_cursor(31, 0);       /* 把光标放到不可见行 */
    gpu_enable();
    gpu_clear(bg);
    gpu_present();
    gpu_fence(++fid);
    gpu_wait_fence(fid, 100);
    gpu_depth(DEPTH_SCALE, DEPTH_BIAS);

    t0 = REG32(TIMER_MS);

    while (running) {
        u32 vs;
        int dx, dy;
        u32 btn;

        key = getchar();
        if (key >= 0)
            break;

        if (mouse_read(&dx, &dy, &btn)) {
            yaw = (yaw + dx * 96) & 0xFFFF;
            pitch -= dy * 96;
            if (pitch > 8192)
                pitch = 8192;
            if (pitch < -8192)
                pitch = -8192;
            idle = 0;
        } else {
            if (idle < 120u)
                idle++;
            else
                yaw = (yaw + 48) & 0xFFFF;
        }

        build_mvp(yaw, pitch, mvp, r);
        light_obj_q8(r, lobj);

        gpu_clear(bg);
        gpu_matrix(mvp);
        gpu_light(lobj[0], lobj[1], lobj[2], 4);
        gpu_draw(BUNNY_TRI_COUNT, base);
        gpu_present();
        gpu_fence(++fid);
        if (!gpu_wait_fence(fid, 100)) {
            puts("gpu: fence timeout\n");
            break;
        }
        frames++;

        vs = REG32(GPU_VSYNC);
        while (REG32(GPU_VSYNC) == vs) {
            key = getchar();
            if (key >= 0) {
                running = 0;
                break;
            }
        }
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
    put_dec((int)(gpu_stat(GPU_STAT_FRAME_CYCLES) / 10000u));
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

    gpu_disable();
    vga_init();
}
