/* gfx.c : 320x240 8 位图形层
 *
 * 硬件把每个像素放大成 2x2 显示, 软件只按 320x240 坐标写.
 * 调色板 256 项, RGB444. 帧缓冲 76800 字节, 地址 y*320 + x.
 *
 * 清屏用硬件清屏引擎, 19200 个周期 (约 0.8ms), 比逐字节写快得多; 动画
 * 每帧先清屏再重画. 场消隐状态用来对齐帧, 避免撕裂.
 */
#include "sys.h"

#define FB ((volatile unsigned char *)GFX_FB)

/* 64 项正弦表, 值域 1~127, 用做三角波和旋转矩阵 */
static const unsigned char g_sin[64] = {
     64,  70,  76,  82,  88,  94,  99, 104,
    109, 113, 116, 120, 122, 124, 126, 127,
    127, 127, 126, 124, 122, 120, 116, 113,
    109, 104,  99,  94,  88,  82,  76,  70,
     64,  58,  52,  46,  40,  34,  29,  24,
     19,  15,  12,   8,   6,   4,   2,   1,
      1,   1,   2,   4,   6,   8,  12,  15,
     19,  24,  29,  34,  40,  46,  52,  58
};

static u32 g_on;        /* 1 表示当前在图形模式 */

/* ------------------------------------------------------------------ */
/* 模式与调色板                                                       */
/* ------------------------------------------------------------------ */

void gfx_mode_off(void)
{
    g_on = 0u;
    REG32(GFX_CTRL) = 0u;
}

/* 三角波, 用来生成彩虹调色板 */
static u32 tri8(u32 x)
{
    x &= 0xffu;
    return (x < 128u) ? (x * 2u) : ((255u - x) * 2u);
}

/* 0~16 是固定颜色, 画图时按序号取, 保证相邻序号颜色一定不同.
 * 之前整条色带都用三角波生成, 1~8 号几乎同色, 8 条彩条看起来只剩 4 条.
 */
static const unsigned short g_pal_fixed[17] = {
    0x000,                              /* 0  黑 */
    0xF00, 0x0F0, 0x00F,                /* 1~3 红 绿 蓝 */
    0xFF0, 0xF0F, 0x0FF,                /* 4~6 黄 品红 青 */
    0xFFF,                              /* 7  白 */
    0x888,                              /* 8  中灰 */
    0x400, 0x040, 0x004,                /* 9~11 暗红 暗绿 暗蓝 */
    0x666, 0x999, 0xBBB, 0xDDD, 0xFFF   /* 12~16 灰阶, 星星用 */
};

/* 17 以后是循环彩虹, 三项相位差 120 度, 任意时刻不会三项同时为 0,
 * 所以这一段的颜色都不会是黑色
 */
static u32 pal_of(u32 i)
{
    u32 x = ((i - 17u) << 1) & 0xffu;
    u32 r = tri8(x) >> 4;
    u32 g = tri8(x + 85u) >> 4;
    u32 b = tri8(x + 170u) >> 4;
    return (r << 8) | (g << 4) | b;
}

void gfx_set_pal(u32 i, u32 rgb)
{
    REG32(GFX_CTRL) = (i & 0xffu) << 8;
    REG32(GFX_PAL)  = rgb & 0xfffu;
}

u32 gfx_get_pal(u32 i)
{
    REG32(GFX_CTRL) = (i & 0xffu) << 8;
    return REG32(GFX_PAL) & 0xfffu;
}

void gfx_clear(void)
{
    REG32(GFX_CTRL) = g_on | GFX_CLEAR;
    while ((REG32(GFX_STATUS) & GFX_BUSY) != 0u)
        ;
}

void gfx_init(void)
{
    u32 i;

    for (i = 0u; i < 17u; i++)
        gfx_set_pal(i, g_pal_fixed[i]);
    for (i = 17u; i < 256u; i++)
        gfx_set_pal(i, pal_of(i));

    g_on = 1u;
    REG32(GFX_CTRL) = GFX_MODE | GFX_CLEAR;
    while ((REG32(GFX_STATUS) & GFX_BUSY) != 0u)
        ;
}

/* 等一次场消隐开始, 用于动画对帧 */
void gfx_wait_frame(void)
{
    u32 t0 = millis();

    /* 先等消隐结束, 再等下一次消隐开始, 保证真的跳过了一帧 */
    while ((REG32(GFX_STATUS) & GFX_VBLANK) != 0u) {
        if ((millis() - t0) > 40u)
            return;
    }
    while ((REG32(GFX_STATUS) & GFX_VBLANK) == 0u) {
        if ((millis() - t0) > 40u)
            return;
    }
}

/* 有按键返回 1 并吃掉, 没有返回 0. 图形演示里任意键退出 */
static int gfx_key(void)
{
    if ((REG32(KBD_STATUS) & KBD_VALID) != 0u) {
        (void)REG32(KBD_DATA);
        REG32(KBD_POP) = 1u;
        return 1;
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* 绘图                                                               */
/* ------------------------------------------------------------------ */

void gfx_pixel(int x, int y, u32 c)
{
    if (((u32)x >= GFX_W) || ((u32)y >= GFX_H))
        return;
    FB[((u32)y << 8) + ((u32)y << 6) + (u32)x] = (unsigned char)c;
}

/* Bresenham 直线 */
void gfx_line(int x0, int y0, int x1, int y1, u32 c)
{
    int dx = (x1 > x0) ? (x1 - x0) : (x0 - x1);
    int dy = (y1 > y0) ? (y1 - y0) : (y0 - y1);
    int sx = (x0 < x1) ? 1 : -1;
    int sy = (y0 < y1) ? 1 : -1;
    int err = dx - dy;
    int e2;

    for (;;) {
        gfx_pixel(x0, y0, c);
        if ((x0 == x1) && (y0 == y1))
            break;
        e2 = err * 2;
        if (e2 > -dy) {
            err -= dy;
            x0  += sx;
        }
        if (e2 < dx) {
            err += dx;
            y0  += sy;
        }
    }
}

void gfx_rect(int x0, int y0, int x1, int y1, u32 c)
{
    gfx_line(x0, y0, x1, y0, c);
    gfx_line(x0, y1, x1, y1, c);
    gfx_line(x0, y0, x0, y1, c);
    gfx_line(x1, y0, x1, y1, c);
}

void gfx_fill(int x0, int y0, int x1, int y1, u32 c)
{
    int x, y;
    volatile unsigned char *p;

    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > (int)GFX_W - 1) x1 = (int)GFX_W - 1;
    if (y1 > (int)GFX_H - 1) y1 = (int)GFX_H - 1;
    if ((x0 > x1) || (y0 > y1))
        return;

    for (y = y0; y <= y1; y++) {
        p = FB + ((u32)y << 8) + ((u32)y << 6) + (u32)x0;
        for (x = x0; x <= x1; x++)
            *p++ = (unsigned char)c;
    }
}

/* 中点画圆, 只画轮廓 */
void gfx_circle(int cx, int cy, int r, u32 c)
{
    int x = r;
    int y = 0;
    int err = 1 - r;

    while (x >= y) {
        gfx_pixel(cx + x, cy + y, c);
        gfx_pixel(cx + y, cy + x, c);
        gfx_pixel(cx - y, cy + x, c);
        gfx_pixel(cx - x, cy + y, c);
        gfx_pixel(cx - x, cy - y, c);
        gfx_pixel(cx - y, cy - x, c);
        gfx_pixel(cx + y, cy - x, c);
        gfx_pixel(cx + x, cy - y, c);
        y++;
        if (err < 0) {
            err += 2 * y + 1;
        } else {
            x--;
            err += 2 * (y - x) + 1;
        }
    }
}

/* 状态栏: 走字符层, 白字叠在图形上 */
static void gfx_status(const char *s)
{
    u32 i = 0u;

    while ((i < 69u) && (s[i] != '\0')) {
        vga_put(29u, i, s[i]);
        i++;
    }
    for (; i < 69u; i++)
        vga_put(29u, i, ' ');
}

/* ------------------------------------------------------------------ */
/* 演示程序                                                           */
/* ------------------------------------------------------------------ */

/* 静态测试图: 彩条、色块、圆、斜线 */
void gfx_demo(void)
{
    u32 x, y;

    gfx_init();
    gfx_clear();

    /* 上 2/3 画 8 条竖彩条, 每条 40 像素宽 */
    for (x = 0u; x < 8u; x++)
        gfx_fill((int)(x * 40u), 0, (int)(x * 40u + 39u), 159, x + 1u);

    /* 下半屏: 渐变方块 + 圆 + 斜线 */
    for (y = 160u; y < 240u; y++) {
        for (x = 0u; x < 320u; x++)
            FB[(y << 8) + (y << 6) + x] = (unsigned char)(32u + ((x + y) & 0x7fu));
    }
    gfx_circle(240, 200, 34, 15u);
    gfx_circle(240, 200, 20, 12u);
    gfx_line(170, 168, 310, 232, 15u);
    gfx_line(170, 232, 310, 168, 15u);
    gfx_rect(168, 166, 312, 234, 15u);

    gfx_status("gfx test: color bars / gradient / circle / line   any key to exit");
    while (!gfx_key())
        ;
}

/* 动态等离子: 160x120 计算, 每像素写 2x2 */
void gfx_plasma(void)
{
    u32 t, x, y, v, c;
    volatile unsigned char *p;

    gfx_init();
    gfx_status("plasma   any key to exit");

    for (;;) {
        if (gfx_key())
            break;

        t = millis() >> 3;
        for (y = 0u; y < 120u; y++) {
            p = FB + (y << 9) + (y << 7);
            for (x = 0u; x < 160u; x++) {
                v = (u32)g_sin[(x + t) & 63u]
                  + (u32)g_sin[(y + (t >> 1) + (x >> 1)) & 63u]
                  + (u32)g_sin[(x + y + (t >> 2)) & 63u];
                /* 0 号是黑色, 加 32 偏到彩虹段, 否则会出现移动的黑点 */
                c = 32u + (v & 0x7fu);
                *p       = (unsigned char)c;
                p[1]     = (unsigned char)c;
                p[320]   = (unsigned char)c;
                p[321]   = (unsigned char)c;
                p += 2;
            }
        }
        gfx_wait_frame();
    }
}

/* 星空: 96 颗星下落, 每帧硬件清屏后重画 */
static unsigned short g_star_x[96];      /* 0~319, 必须 16 位 */
static unsigned char  g_star_y[96];
static unsigned char  g_star_s[96];

void gfx_stars(void)
{
    u32 i, r = 20261206u;

    gfx_init();
    gfx_status("stars   any key to exit");

    for (i = 0u; i < 96u; i++) {
        r = r * 1103515245u + 12345u;
        g_star_x[i] = (unsigned short)((r >> 16) % 320u);
        r = r * 1103515245u + 12345u;
        g_star_y[i] = (unsigned char)((r >> 16) % 240u);
        r = r * 1103515245u + 12345u;
        g_star_s[i] = (unsigned char)(1u + ((r >> 20) & 3u));
    }

    for (;;) {
        if (gfx_key())
            break;

        gfx_clear();

        for (i = 0u; i < 96u; i++) {
            gfx_pixel((int)g_star_x[i], (int)g_star_y[i],
                      (u32)(12u + g_star_s[i]));
            g_star_y[i] = (unsigned char)(g_star_y[i] + g_star_s[i]);
            if (g_star_y[i] >= 240u) {
                g_star_y[i] = 0u;
                g_star_x[i] = (unsigned short)((g_star_x[i] + 37u) % 320u);
            }
        }

        gfx_wait_frame();
    }
}

/* 线框立方体, 方向键不动, 自动旋转 */
static const signed char g_cube_v[8][3] = {
    { -40, -40, -40 }, { 40, -40, -40 }, { 40, 40, -40 }, { -40, 40, -40 },
    { -40, -40,  40 }, { 40, -40,  40 }, { 40, 40,  40 }, { -40, 40,  40 }
};

static const unsigned char g_cube_e[12][2] = {
    { 0, 1 }, { 1, 2 }, { 2, 3 }, { 3, 0 },
    { 4, 5 }, { 5, 6 }, { 6, 7 }, { 7, 4 },
    { 0, 4 }, { 1, 5 }, { 2, 6 }, { 3, 7 }
};

void gfx_cube(void)
{
    int vx[8], vy[8];
    int a, b, ca, sa, cb, sb;
    int i, x1, y1, z1, d;
    u32 t;

    gfx_init();
    gfx_status("cube   any key to exit");

    for (;;) {
        if (gfx_key())
            break;

        t  = millis() >> 5;         /* 约 2 秒转一圈 */
        a  = (int)(t & 63u);
        b  = (int)((t >> 1) & 63u);
        sa = (int)g_sin[a & 63] - 64;
        ca = (int)g_sin[(a + 16) & 63] - 64;
        sb = (int)g_sin[b & 63] - 64;
        cb = (int)g_sin[(b + 16) & 63] - 64;

        for (i = 0; i < 8; i++) {
            /* 绕 Y 轴, 正弦表按 64 定标, 所以要除以 64 */
            x1 = ((int)g_cube_v[i][0] * cb - (int)g_cube_v[i][2] * sb) >> 6;
            z1 = ((int)g_cube_v[i][0] * sb + (int)g_cube_v[i][2] * cb) >> 6;
            /* 绕 X 轴 */
            y1 = ((int)g_cube_v[i][1] * ca - z1 * sa) >> 6;
            z1 = ((int)g_cube_v[i][1] * sa + z1 * ca) >> 6;
            /* 透视投影: 深度偏置要大于顶点坐标, 保证分母是正的 */
            d  = z1 + 240;
            vx[i] = 160 + (x1 * 160) / d;
            vy[i] = 120 + (y1 * 160) / d;
        }

        gfx_clear();
        for (i = 0; i < 12; i++)
            gfx_line(vx[g_cube_e[i][0]], vy[g_cube_e[i][0]],
                     vx[g_cube_e[i][1]], vy[g_cube_e[i][1]],
                     (u32)(32 + i * 6));
        gfx_wait_frame();
    }
}

/* Mandelbrot: 80x60 个 4x4 方块, 1024 定标 */
void gfx_mandel(void)
{
    int bx, by, k, zr, zi, zr2, zi2, cr, ci, px, py;
    u32 c;
    volatile unsigned char *p;

    gfx_init();
    gfx_status("mandelbrot   any key to exit");

    for (by = 0; by < 60; by++) {
        ci = -1536 + by * 51;
        for (bx = 0; bx < 80; bx++) {
            cr = -2048 + bx * 38;
            zr = 0;
            zi = 0;
            k  = 0;
            for (k = 0; k < 32; k++) {
                zr2 = zr * zr;
                zi2 = zi * zi;
                if ((zr2 + zi2) > 4194304)
                    break;
                /* 平方项是 2^20 定标, 要右移 10 位回到 2^10;
                 * 原来漏了这一步, zr 立刻溢出, 画出来不是分形 */
                zi = ((zr * zi) >> 9) + ci;
                zr = ((zr2 - zi2) >> 10) + cr;
            }
            c = (k >= 32) ? 0u : (u32)(32 + k * 7);

            p = FB + (u32)(by * 4) * 320u + (u32)(bx * 4);
            for (py = 0; py < 4; py++) {
                for (px = 0; px < 4; px++)
                    p[px] = (unsigned char)c;
                p += 320;
            }
        }
    }
    while (!gfx_key())
        ;
}
