/* game.c : 320x240 打砖块
 *
 * 图形层是 8 位索引色, 一行 320 字节 = 80 个字. 全屏重画走 32 位写口,
 * 一次写 4 个同色像素, 一屏 19200 个字, 25MHz 下约 2.5ms, 60Hz 刷新够用,
 * 所以每帧先清屏再画, 不做脏矩形. 文字用 3x5 点阵直接画进帧缓冲, 不依赖
 * 字符层.
 *
 * 输入: 键盘左右键、空格、P、Q, 以及串口鼠标的 dx 和左键. 鼠标事件由
 * irq.c 的中断服务程序收集, 这里每帧 mouse_read 取一次.
 *
 * 物理全部是整数: 球心 g_bx/g_by, 速度 g_vx/g_vy, 单位都是像素. 一帧走
 * 一步, 速度有上界, 砖块打掉后略微加速.
 */
#include "sys.h"

#define GW          320
#define GH          240
#define GFB_WORDS   80

#define GB_R        2       /* 球的半径 */
#define GB_PW       40      /* 挡板宽 */
#define GB_PH       6       /* 挡板高 */
#define GB_PADDLE_Y 220     /* 挡板上沿 */

#define GB_COLS     10
#define GB_ROWS     5
#define GB_NBRICK   (GB_COLS * GB_ROWS)
#define GB_CELL_W   32      /* 每格 32 像素, 砖块画 30 像素, 留 2 像素缝 */
#define GB_CELL_H   12
#define GB_BRICK_W  30
#define GB_BRICK_H  9
#define GB_BRICK_X0 1
#define GB_BRICK_Y0 30

#define GB_VXMAX    3       /* 球的水平速度上界 */
#define GB_VYMAX    6       /* 球的竖直速度上界 */
#define GB_FRAME_MS 16u     /* 60Hz 一帧 16ms */

#define GB_READY    0
#define GB_RUN      1
#define GB_PAUSE    2
#define GB_OVER     3
#define GB_WIN      4

#define GB_C_BG     0u
#define GB_C_BALL   4u
#define GB_C_PAD    7u
#define GB_C_TEXT   7u

#define FB_B ((volatile unsigned char *)GFX_FB)
#define FB_W ((volatile u32 *)GFX_FB)

/* ------------------------------------------------------------------
 * 游戏状态, 全部是静态数据: 栈只有 64KB, 游戏状态不能放栈上
 * ------------------------------------------------------------------ */
/* 每行砖块的颜色, 都是调色板里固定的高亮色 */
static const unsigned char g_brick_col[GB_ROWS] = { 1u, 2u, 3u, 4u, 5u };

static u32 g_brick[GB_NBRICK];      /* 1 表示这块砖还在 */
static int g_bremain;               /* 剩余砖数 */
static int g_score;
static int g_lives;
static int g_speed;                 /* 打掉砖块后的加速档位 0~2 */
static int g_state;
static int g_px;                    /* 挡板左端 x */
static int g_bx, g_by;              /* 球心 */
static int g_vx, g_vy;
static u32 g_use_irq;               /* 1 表示用中断的毫秒计数对帧 */
static int g_need_exit;

/* ------------------------------------------------------------------
 * 帧缓冲: 32 位写口, 一次 4 个像素
 * ------------------------------------------------------------------ */

/* 填一个矩形, 只要求 x0<=x1, y0<=y1, 越界部分自动裁掉 */
static void gfill(int x0, int y0, int x1, int y1, u32 c)
{
    int y;
    int x;
    u32 base;
    u32 xa;
    u32 xb;
    u32 i;
    u32 w;

    if (x0 < 0)
        x0 = 0;
    if (y0 < 0)
        y0 = 0;
    if (x1 > GW - 1)
        x1 = GW - 1;
    if (y1 > GH - 1)
        y1 = GH - 1;
    if ((x0 > x1) || (y0 > y1))
        return;

    w  = c * 0x01010101u;           /* 四个字节都填同一个索引色 */
    xa = (u32)(x0 + 3) & ~3u;       /* 第一个整字的起点 */
    xb = (u32)(x1 + 1) & ~3u;       /* 最后一个整字后面 */
    if (xa > (u32)x1 + 1u)
        xa = (u32)x1 + 1u;
    if (xb > (u32)x1 + 1u)
        xb = (u32)x1 + 1u;
    if (xb < xa)
        xb = xa;

    for (y = y0; y <= y1; y++) {
        base = (u32)y * GW;
        for (x = x0; x < (int)xa; x++)
            FB_B[base + (u32)x] = (unsigned char)c;
        for (i = xa; i < xb; i += 4u)
            FB_W[(base >> 2) + (i >> 2)] = w;
        if ((int)xb <= x1)
            for (x = (int)xb; x <= x1; x++)
                FB_B[base + (u32)x] = (unsigned char)c;
    }
}

/* ------------------------------------------------------------------
 * 3x5 点阵文字
 * ------------------------------------------------------------------ */
static const unsigned char g_font[][5] = {
    /* 0 */ { 7, 5, 5, 5, 7 },
    /* 1 */ { 2, 6, 2, 2, 7 },
    /* 2 */ { 7, 1, 7, 4, 7 },
    /* 3 */ { 7, 1, 7, 1, 7 },
    /* 4 */ { 5, 5, 7, 1, 1 },
    /* 5 */ { 7, 4, 7, 1, 7 },
    /* 6 */ { 7, 4, 7, 5, 7 },
    /* 7 */ { 7, 1, 1, 1, 1 },
    /* 8 */ { 7, 5, 7, 5, 7 },
    /* 9 */ { 7, 5, 7, 1, 7 },
    /* A */ { 2, 5, 7, 5, 5 },
    /* B */ { 6, 5, 6, 5, 6 },
    /* C */ { 3, 4, 4, 4, 3 },
    /* D */ { 6, 5, 5, 5, 6 },
    /* E */ { 7, 4, 6, 4, 7 },
    /* F */ { 7, 4, 6, 4, 4 },
    /* G */ { 3, 4, 5, 5, 3 },
    /* H */ { 5, 5, 7, 5, 5 },
    /* I */ { 7, 2, 2, 2, 7 },
    /* J */ { 1, 1, 1, 5, 2 },
    /* K */ { 5, 5, 6, 5, 5 },
    /* L */ { 4, 4, 4, 4, 7 },
    /* M */ { 5, 7, 7, 5, 5 },
    /* N */ { 6, 5, 5, 5, 5 },
    /* O */ { 2, 5, 5, 5, 2 },
    /* P */ { 6, 5, 6, 4, 4 },
    /* Q */ { 2, 5, 5, 6, 3 },
    /* R */ { 6, 5, 6, 5, 5 },
    /* S */ { 3, 4, 2, 1, 6 },
    /* T */ { 7, 2, 2, 2, 2 },
    /* U */ { 5, 5, 5, 5, 7 },
    /* V */ { 5, 5, 5, 5, 2 },
    /* W */ { 5, 5, 7, 7, 5 },
    /* X */ { 5, 5, 2, 5, 5 },
    /* Y */ { 5, 5, 2, 2, 2 },
    /* Z */ { 7, 1, 2, 4, 7 },
    /* ' ' */ { 0, 0, 0, 0, 0 },
    /* ':' */ { 0, 2, 0, 2, 0 },
    /* '-' */ { 0, 0, 7, 0, 0 },
    /* '!' */ { 2, 2, 2, 0, 2 },
    /* '.' */ { 0, 0, 0, 0, 2 }
};

static u32 font_idx(char c)
{
    if ((c >= '0') && (c <= '9'))
        return (u32)(c - '0');
    if ((c >= 'A') && (c <= 'Z'))
        return 10u + (u32)(c - 'A');
    if ((c >= 'a') && (c <= 'z'))
        return 10u + (u32)(c - 'a');
    if (c == ' ')
        return 36u;
    if (c == ':')
        return 37u;
    if (c == '-')
        return 38u;
    if (c == '!')
        return 39u;
    return 40u;
}

static void gchar(int x, int y, char c, u32 col, int sc)
{
    u32 idx = font_idx(c);
    u32 bits;
    int r;
    int b;

    for (r = 0; r < 5; r++) {
        bits = g_font[idx][r];
        for (b = 0; b < 3; b++)
            if (((bits >> (2 - b)) & 1u) != 0u)
                gfill(x + b * sc, y + r * sc,
                      x + b * sc + sc - 1, y + r * sc + sc - 1, col);
    }
}

static void gtext(int x, int y, const char *s, u32 col, int sc)
{
    while (*s != '\0') {
        gchar(x, y, *s, col, sc);
        x += 4 * sc;
        s++;
    }
}

/* 打印非负整数, 不足 digits 位补 0 */
static void gnum(int x, int y, int v, int digits, u32 col, int sc)
{
    char b[12];
    int n = 0;
    int i;
    u32 u;

    u = (v < 0) ? 0u : (u32)v;
    do {
        b[n++] = (char)('0' + (int)(u % 10u));
        u /= 10u;
    } while ((u != 0u) && (n < 11));
    while (n < digits)
        b[n++] = '0';

    for (i = n - 1; i >= 0; i--)
        gchar(x + (n - 1 - i) * 4 * sc, y, b[i], col, sc);
}

/* ------------------------------------------------------------------
 * 游戏逻辑
 * ------------------------------------------------------------------ */

static int iabs(int v)
{
    return (v < 0) ? -v : v;
}

/* 第 r 行第 c 列砖块的左上角. 不用 i / GB_COLS 反推行列, 那会在每一步物理里
 * 做几十次除法, 除法在这个 CPU 上是多周期阻塞的.
 */
static void brick_rect(u32 r, u32 c, int *x0, int *y0)
{
    *x0 = GB_BRICK_X0 + (int)c * GB_CELL_W;
    *y0 = GB_BRICK_Y0 + (int)r * GB_CELL_H;
}

/* 球放回挡板上, 等发球 */
static void ball_hold(void)
{
    g_bx = g_px + GB_PW / 2;
    g_by = GB_PADDLE_Y - GB_R - 1;
    g_vx = 0;
    g_vy = 0;
    g_speed = 0;
}

static void game_reset(void)
{
    u32 i;

    for (i = 0; i < GB_NBRICK; i++)
        g_brick[i] = 1u;

    g_bremain = GB_NBRICK;
    g_score   = 0;
    g_lives   = 3;
    g_px      = (GW - GB_PW) / 2;
    ball_hold();
    g_state   = GB_READY;
}

static void paddle_move(int dx)
{
    g_px += dx;
    if (g_px < 0)
        g_px = 0;
    if (g_px > GW - GB_PW)
        g_px = GW - GB_PW;
}

static void ball_launch(void)
{
    if (g_state != GB_READY)
        return;

    g_bx = g_px + GB_PW / 2;
    g_by = GB_PADDLE_Y - GB_R - 1;
    g_vx = 2;
    g_vy = -4;
    g_speed = 0;
    g_state = GB_RUN;
}

/* 打到挡板: 按命中位置决定水平速度, 中间偏上, 两边偏侧 */
static void paddle_bounce(void)
{
    int off = g_bx - (g_px + GB_PW / 2);
    int sp;

    g_vx = off / 8;
    if (g_vx > GB_VXMAX)
        g_vx = GB_VXMAX;
    if (g_vx < -GB_VXMAX)
        g_vx = -GB_VXMAX;
    if (g_vx == 0)
        g_vx = (off < 0) ? -1 : 1;

    sp = 4 + g_speed;
    if (sp > GB_VYMAX)
        sp = GB_VYMAX;
    g_vy = -sp;
}

static void ball_lost(void)
{
    g_lives--;
    if (g_lives <= 0) {
        g_lives = 0;
        ball_hold();
        g_state = GB_OVER;
    } else {
        ball_hold();
        g_state = GB_READY;
    }
}

/* 球与砖块的碰撞, 一步最多打掉一块. 返回 1 表示打中了.
 * 先按行筛掉不重叠的整行, 再逐列判断, 循环里没有除法和取余.
 */
static int brick_hit(int prev_x, int prev_y)
{
    u32 r;
    u32 c;
    u32 i;
    int bx0;
    int by0;
    int bl, br, bt, bb;
    int vertical;

    bl = g_bx - GB_R;
    br = g_bx + GB_R;
    bt = g_by - GB_R;
    bb = g_by + GB_R;

    for (r = 0; r < GB_ROWS; r++) {
        by0 = GB_BRICK_Y0 + (int)r * GB_CELL_H;
        if ((bb < by0) || (bt > by0 + GB_BRICK_H - 1))
            continue;

        for (c = 0; c < GB_COLS; c++) {
            i = r * GB_COLS + c;
            if (g_brick[i] == 0u)
                continue;

            bx0 = GB_BRICK_X0 + (int)c * GB_CELL_W;
            if ((br < bx0) || (bl > bx0 + GB_BRICK_W - 1))
                continue;

            g_brick[i] = 0u;
            g_bremain--;
            g_score += 10;

            /* 上一帧球心在砖块上下方就竖直反弹, 在左右方就水平反弹 */
            if ((prev_y + GB_R <= by0) || (prev_y - GB_R >= by0 + GB_BRICK_H - 1)) {
                vertical = 1;
            } else if ((prev_x + GB_R <= bx0) || (prev_x - GB_R >= bx0 + GB_BRICK_W - 1)) {
                vertical = 0;
            } else {
                vertical = 1;
            }

            if (vertical != 0) {
                g_vy = (g_vy == 0) ? -3 : -g_vy;
            } else {
                g_vx = -g_vx;
            }

            /* 打掉砖块后略微加速, 有上界 */
            if (g_speed < 2)
                g_speed++;
            if (g_vy > 0) {
                g_vy++;
                if (g_vy > GB_VYMAX)
                    g_vy = GB_VYMAX;
            } else if (g_vy < 0) {
                g_vy--;
                if (g_vy < -GB_VYMAX)
                    g_vy = -GB_VYMAX;
            } else {
                g_vy = -1;
            }

            if (g_bremain == 0)
                g_state = GB_WIN;
            return 1;
        }
    }

    return 0;
}

/* 一步物理, 一帧调用一次 */
static void game_update(void)
{
    int prev_x;
    int prev_y;

    if (g_state != GB_RUN)
        return;

    prev_x = g_bx;
    prev_y = g_by;

    g_bx += g_vx;
    g_by += g_vy;

    /* 左右墙与上墙: 先把球心钳回墙内再反向, 避免贴着墙连续触发 */
    if (g_bx < GB_R) {
        g_bx = GB_R;
        if (g_vx < 0)
            g_vx = -g_vx;
    } else if (g_bx > GW - 1 - GB_R) {
        g_bx = GW - 1 - GB_R;
        if (g_vx > 0)
            g_vx = -g_vx;
    }
    if (g_by < GB_R) {
        g_by = GB_R;
        if (g_vy < 0)
            g_vy = -g_vy;
    }

    /* 挡板: 这一帧从上往下穿过挡板上沿, 且水平方向有重叠 */
    if ((g_vy > 0) && ((prev_y + GB_R) < GB_PADDLE_Y) &&
        ((g_by + GB_R) >= GB_PADDLE_Y) &&
        ((g_bx + GB_R) >= g_px) && ((g_bx - GB_R) <= g_px + GB_PW - 1)) {
        paddle_bounce();
        g_by = GB_PADDLE_Y - GB_R;
    }

    (void)brick_hit(prev_x, prev_y);

    if ((g_by - GB_R) > (GH - 1))
        ball_lost();
}

/* ------------------------------------------------------------------
 * 画一帧
 * ------------------------------------------------------------------ */
static void game_draw(void)
{
    u32 r;
    u32 c;
    int x0;
    int y0;

    gfill(0, 0, GW - 1, GH - 1, GB_C_BG);

    for (r = 0; r < GB_ROWS; r++) {
        for (c = 0; c < GB_COLS; c++) {
            if (g_brick[r * GB_COLS + c] == 0u)
                continue;
            brick_rect(r, c, &x0, &y0);
            gfill(x0, y0, x0 + GB_BRICK_W - 1, y0 + GB_BRICK_H - 1,
                  g_brick_col[r]);
        }
    }

    gfill(g_px, GB_PADDLE_Y, g_px + GB_PW - 1, GB_PADDLE_Y + GB_PH - 1, GB_C_PAD);
    gfill(g_bx - GB_R, g_by - GB_R, g_bx + GB_R, g_by + GB_R, GB_C_BALL);

    gtext(4, 4, "SCORE", GB_C_TEXT, 1);
    gnum(34, 4, g_score, 3, GB_C_TEXT, 1);
    gtext(80, 4, "LIVES", GB_C_TEXT, 1);
    gnum(112, 4, g_lives, 1, GB_C_TEXT, 1);

    if (g_state == GB_READY)
        gtext(126, 140, "SPACE", GB_C_TEXT, 2);
    else if (g_state == GB_PAUSE)
        gtext(118, 120, "PAUSED", GB_C_TEXT, 2);
    else if (g_state == GB_OVER) {
        gtext(106, 108, "GAME OVER", GB_C_TEXT, 3);
        gtext(134, 132, "PRESS KEY", GB_C_TEXT, 1);
    } else if (g_state == GB_WIN) {
        gtext(118, 108, "YOU WIN", GB_C_TEXT, 3);
        gtext(134, 132, "PRESS KEY", GB_C_TEXT, 1);
    }
}

/* ------------------------------------------------------------------
 * 输入与主循环
 * ------------------------------------------------------------------ */

static u32 game_now(void)
{
    if (g_use_irq != 0u)
        return irq_ticks_get();
    return millis();
}

/* 键盘事件. 结束画面下任意键退出 */
static void game_key(int k)
{
    if ((g_state == GB_OVER) || (g_state == GB_WIN)) {
        g_need_exit = 1;
        return;
    }

    if ((k == 'q') || (k == 'Q') || (k == K_CTRL_C) || (k == 0x1b)) {
        g_need_exit = 1;
        return;
    }

    if (k == K_LEFT) {
        paddle_move(-6);
    } else if (k == K_RIGHT) {
        paddle_move(6);
    } else if (k == ' ') {
        if (g_state == GB_READY)
            ball_launch();
        else if (g_state == GB_PAUSE)
            g_state = GB_RUN;
    } else if ((k == 'p') || (k == 'P')) {
        if (g_state == GB_RUN)
            g_state = GB_PAUSE;
        else if (g_state == GB_PAUSE)
            g_state = GB_RUN;
    } else {
        /* 其它键忽略 */
    }
}

void game_breakout(void)
{
    u32 next;
    u32 now;
    int k;
    int dx;
    int dy;
    u32 btn;

    gfx_init();
    game_reset();
    g_need_exit = 0;
    g_use_irq = (irq_ticks_get() != 0u) ? 1u : 0u;

    game_draw();

    now  = game_now();
    next = now + GB_FRAME_MS;

    while (g_need_exit == 0) {
        for (;;) {
            k = getchar();
            if (k < 0)
                break;
            game_key(k);
        }
        if (g_need_exit != 0)
            break;

        if (mouse_read(&dx, &dy, &btn)) {
            paddle_move(dx);
            if ((btn & MOUSE_BTN_LEFT) != 0u)
                ball_launch();
        }

        now = game_now();
        if ((int)(now - next) < 0)
            continue;

        next += GB_FRAME_MS;
        if ((int)(now - next) > 200)        /* 落后太多就跳帧, 不追 */
            next = now + GB_FRAME_MS;

        if (g_state == GB_READY) {
            g_bx = g_px + GB_PW / 2;
            g_by = GB_PADDLE_Y - GB_R - 1;
        }
        game_update();
        game_draw();
    }

    gfx_mode_off();
    vga_init();
}

/* ------------------------------------------------------------------
 * 自检: 不开图形, 不等按键, 不依赖中断
 *
 * 前几步用脚本把球摆到墙边、挡板上、砖块下、底线外, 每步检查一次;
 * 剩下的步数让挡板跟着球跑, 用真实的物理把砖块打掉, 期间每一步都检查
 * 速度上界和砖块计数, 200 步全部确定性.
 * ------------------------------------------------------------------ */
static void gtest_fail(const char *why)
{
    puts("GAME TEST FAILED: ");
    puts(why);
    putch('\n');
}

#define GCHECK(cond, why) do {          \
        if (!(cond)) {                  \
            gtest_fail(why);            \
            return;                     \
        }                               \
    } while (0)

void game_breakout_test(void)
{
    u32 i;
    int x;
    int y;
    int px0;

    /* (a) 挡板跟鼠标走, 两边都能钳住 */
    game_reset();
    px0 = g_px;
    paddle_move(20);
    GCHECK(g_px == px0 + 20, "paddle moves with mouse delta");
    paddle_move(-2000);
    GCHECK(g_px == 0, "paddle clamps at left edge");
    paddle_move(2000);
    GCHECK(g_px == GW - GB_PW, "paddle clamps at right edge");
    paddle_move(-(GW / 2));
    y = g_px;
    GCHECK((y > 0) && (y < GW - GB_PW), "paddle moves back inside");

    for (i = 0; i < 200u; i++) {
        switch (i) {
        case 0:                             /* (b) 左墙 */
            game_reset();
            g_state = GB_RUN;
            g_bx = GB_R + 1;
            g_by = 100;
            g_vx = -3;
            g_vy = 0;
            break;

        case 1:                             /* (b) 右墙 */
            GCHECK(g_vx > 0, "bounce off left wall");
            g_bx = GW - 1 - GB_R - 1;
            g_vx = 3;
            break;

        case 2:                             /* (b) 上墙 */
            GCHECK(g_vx < 0, "bounce off right wall");
            g_bx = 160;
            g_vx = 0;
            g_by = GB_R + 1;
            g_vy = -3;
            break;

        case 3:                             /* (c) 挡板 */
            GCHECK(g_vy > 0, "bounce off top wall");
            g_bx = g_px + GB_PW / 2;
            g_by = GB_PADDLE_Y - GB_R - 2;
            g_vx = 1;
            g_vy = 4;
            break;

        case 4:                             /* (d) 砖块: 从下方打最后一行第一块 */
            GCHECK(g_vy < 0, "bounce off paddle");
            x = GB_BRICK_X0 + GB_BRICK_W / 2;
            y = GB_BRICK_Y0 + (GB_ROWS - 1) * GB_CELL_H;
            g_bx = x;
            g_by = y + GB_BRICK_H + GB_R + 2;
            g_vx = 0;
            g_vy = -3;
            break;

        case 5:                             /* (e) 掉出底线 */
            GCHECK(g_brick[(GB_ROWS - 1) * GB_COLS] == 0u, "brick removed");
            GCHECK(g_score == 10, "score increased by 10");
            GCHECK(g_vy > 0, "bounce off brick bottom");
            g_bx = 160;
            g_by = GH - 2;
            g_vx = 0;
            g_vy = 4;
            break;

        case 6:
            GCHECK(g_lives == 2, "losing the ball costs one life");
            GCHECK(g_state == GB_READY, "ball reset after losing a life");
            GCHECK(g_by < GB_PADDLE_Y, "ball back on paddle after life lost");
            break;

        default:
            /* 脚本输入: 挡板大致跟着球, 掉了就重新发球, 让剩下的步数都是真实物理 */
            paddle_move((g_bx - (g_px + GB_PW / 2)) / 2);
            if (g_state == GB_READY)
                ball_launch();
            break;
        }

        game_update();

        /* (f) 速度有上界, 球心在屏幕内, 砖块计数不越界 */
        GCHECK(iabs(g_vx) <= GB_VXMAX, "ball vx within bound");
        GCHECK(iabs(g_vy) <= GB_VYMAX, "ball vy within bound");
        GCHECK((g_bremain >= 0) && (g_bremain <= GB_NBRICK), "brick count sane");
        GCHECK((g_bx >= 0) && (g_bx < GW) && (g_by >= 0) && (g_by < GH),
               "ball inside screen");
    }

    puts("GAME TEST PASSED\n");
}
