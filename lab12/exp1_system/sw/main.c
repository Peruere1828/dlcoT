/* main.c : 终端主程序
 * 用 readline 读入一行命令, 按命令分派:
 *   hello         显示 Hello World!
 *   time          显示上电以来的时间, 时:分:秒
 *   fib n         显示斐波那契数列第 n 项
 *   calc <表达式>  整数四则运算, 支持括号和 0x 十六进制
 *   mem <地址> [n] 按字打印数据地址空间的内容, 默认 8 个字
 *   echo <文字>   原样打印参数
 *   led <值>      写 LED, 支持 0x 前缀的十六进制
 *   sw            显示拨动开关的值
 *   mines [种子]  扫雷小游戏, 不带种子就用毫秒计数
 *   gfx <演示>    图形模式: test / plasma / stars / cube / mandel / off
 *   beep [f] [ms] 响一声, 默认 440Hz 200ms
 *   note <f>      持续音, note 0 停止
 *   piano         键盘钢琴, A W S E D F T G Y H U J K, 上下键换八度, Q 退出
 *   music [n]     播放曲谱, 不带参数列出曲目
 *   vol [0-255]   设置音量, 不带参数显示当前值; 复位默认 32
 *   history       列出最近 8 条命令
 *   clear         清屏
 *   help          显示命令列表
 *   其它          显示 Unknown Command
 *
 * 扩展命令:
 *   irq [n]       显示定时器中断次数和中断总次数, 带 n 时等 n 个 tick 再显示一次
 *   mouse         显示最近一次鼠标事件的 dx/dy/按键
 *   bench [n]     整数运算跑分, 默认 200000 次迭代
 *   breakout      打砖块小游戏, breakout test 只跑物理自检
 *   gpu           3D 兔子模型查看器, gpu demo 三个三角形, gpu off 关闭
 *
 * 行编辑由 sys.c 的 readline 负责: 左右键移动光标, 上下键调历史,
 * Home/End/Delete 改行, Tab 补全命令名, Ctrl+A/E/L/C/U 是行首、行尾、
 * 清屏、取消当前行、清空当前行.
 */
#include "sys.h"
#include "gpu.h"

#define FIB_MAX  46u        /* fib(46) = 1836311903, fib(47) 超出 32 位有符号范围 */

static char line[LINE_MAX + 1u];

void entry(void);
int  main(void);

/* 程序入口: 设置栈指针后进入 main, main 不会返回.
 * 单独放进 entry 段, 链接脚本 sections.ld 把它排在 .text 最前面,
 * 保证复位后从地址 0 取到入口指令. -O2 会重排同一个目标文件里的函数,
 * 只把 entry 写在源码最前面已经不够了.
 */
__attribute__((section(".text.entry"))) void entry(void)
{
    __asm__ volatile ("lui sp, 0x110");
    __asm__ volatile ("addi sp, sp, -4");
    main();
}

static char *skip_space(char *p)
{
    while (*p == ' ')
        p++;
    return p;
}

/* 解析无符号十进制数, 成功返回 1 */
static int parse_uint(const char *s, u32 *out)
{
    u32 v = 0;

    if (*s == '\0')
        return 0;

    while (*s != '\0') {
        if (*s < '0' || *s > '9')
            return 0;
        v = v * 10u + (u32)(*s - '0');
        s++;
    }

    *out = v;
    return 1;
}

/* 解析数字: 以 0x 开头按十六进制, 否则按十进制 */
static int parse_num(const char *s, u32 *out)
{
    u32 v = 0;
    u32 d;
    int hex = 0;

    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
        hex = 1;
        s += 2;
    }
    if (*s == '\0')
        return 0;

    while (*s != '\0') {
        if (*s >= '0' && *s <= '9')
            d = (u32)(*s - '0');
        else if (hex && *s >= 'a' && *s <= 'f')
            d = (u32)(*s - 'a') + 10u;
        else if (hex && *s >= 'A' && *s <= 'F')
            d = (u32)(*s - 'A') + 10u;
        else
            return 0;
        v = hex ? (v << 4) | d : v * 10u + d;
        s++;
    }

    *out = v;
    return 1;
}

static u32 fib(u32 n)
{
    u32 a = 0;
    u32 b = 1;
    u32 t;
    u32 i;

    if (n == 0)
        return 0;

    for (i = 1; i < n; i++) {
        t = a + b;
        a = b;
        b = t;
    }
    return b;
}

/* 两位十进制, 不足两位补 0 */
/* 命令表: Tab 补全查这张表, 加新命令时只改这里和 run_command 的分派 */
static const char *const g_cmds[] = {
    "hello", "help", "time", "fib", "calc", "mem",
    "echo", "led", "sw", "mines", "gfx",
    "beep", "note", "piano", "music", "vol",
    "irq", "mouse", "bench", "breakout", "gpu",
    "history", "clear"
};

u32 cmd_count(void)
{
    return (u32)(sizeof(g_cmds) / sizeof(g_cmds[0]));
}

const char *cmd_name(u32 i)
{
    return (i < cmd_count()) ? g_cmds[i] : 0;
}

static void put_2d(u32 v)
{
    putch((char)('0' + (v / 10u) % 10u));
    putch((char)('0' + v % 10u));
}

/* ================= 中断计数、鼠标与跑分 ================= */

#define BENCH_DEFAULT 200000u
#define BENCH_OPS     6u        /* 一次迭代算 6 条运算, 只有乘加异或移位和移位 */

/* 累加结果放 volatile, 防止 -O2 把整个循环优化掉 */
static volatile u32 bench_acc;

static void bench_print(u32 ms, u32 ops)
{
    puts("bench: ");
    put_dec((int)ops);
    puts(" ops ");
    put_dec((int)ms);
    puts(" ms ");
    put_dec((int)(ops / ms));
    puts(" kop/s sum=0x");
    put_hex(bench_acc, 8);
    putch('\n');
}

/* 整数负载: 乘、异或、循环移位, 每 16 次再做一次除法和取余.
 * 除法多周期, 放在循环里每次做会让默认的 20 万次迭代拖到一秒钟以上.
 */
static void bench_run(u32 n)
{
    u32 i;
    u32 a = 12345u;
    u32 t0;
    u32 ms;

    if (n == 0u)
        n = BENCH_DEFAULT;
    if (n > 50000000u)
        n = 50000000u;

    t0 = millis();
    for (i = 0; i < n; i++) {
        a = a * 1664525u + 1013904223u;
        a ^= a >> 13;
        a = (a << 7) | (a >> 25);
        if ((i & 15u) == 0u)
            a = a / 3u + a % 7u;
        bench_acc = a;
    }
    ms = millis() - t0;
    if (ms == 0u)
        ms = 1u;

    bench_print(ms, n * BENCH_OPS);
}

/* 中断计数. 带参数时等 n 个定时器 tick 再打印一次, 等不到就退出,
 * 屏幕上能看出中断没有在走.
 */
static void cmd_irq(const char *arg)
{
    u32 n;
    u32 t0;
    u32 m0;

    puts("irq: ticks=");
    put_dec((int)irq_ticks_get());
    puts(" count=");
    put_dec((int)irq_count_get());
    puts(" trap=");
    put_dec((int)irq_trap_count());
    putch('\n');

    if (*arg == '\0')
        return;
    if (!parse_uint(arg, &n)) {
        puts("irq: bad count\n");
        return;
    }

    t0 = irq_ticks_get();
    m0 = millis();
    while ((irq_ticks_get() - t0) < n) {
        if ((millis() - m0) > (n + 1000u))
            break;
    }

    puts("irq: ticks=");
    put_dec((int)irq_ticks_get());
    puts(" count=");
    put_dec((int)irq_count_get());
    puts(" trap=");
    put_dec((int)irq_trap_count());
    putch('\n');
}

static void cmd_mouse(void)
{
    int dx = 0;
    int dy = 0;
    u32 btn = 0;

    if (!mouse_read(&dx, &dy, &btn)) {
        puts("mouse: no event\n");
        return;
    }

    puts("mouse: dx=");
    put_dec(dx);
    puts(" dy=");
    put_dec(dy);
    puts(" btn=");
    put_hex(btn, 1);
    putch('\n');
}

/* ================= 整数表达式计算 =================
 * 文法: expr := term {(+|-) term};  term := unary {(*|/|%) unary};
 *       unary := ('+'|'-') unary | primary;  primary := 数字 | '(' expr ')'
 * 数字支持十进制和 0x 十六进制, 32 位补码运算.
 */

static const char *calc_p;

static void calc_skip(void)
{
    while (*calc_p == ' ')
        calc_p++;
}

static int calc_expr(int *v, int *err);

/* 读一个数字, 成功返回 1 */
static int calc_number(int *v)
{
    u32 x = 0;
    u32 d;
    int hex = 0;
    int nd = 0;
    char c;

    if (calc_p[0] == '0' && (calc_p[1] == 'x' || calc_p[1] == 'X')) {
        hex = 1;
        calc_p += 2;
    }

    for (;;) {
        c = *calc_p;
        if (c >= '0' && c <= '9')
            d = (u32)(c - '0');
        else if (hex && c >= 'a' && c <= 'f')
            d = (u32)(c - 'a') + 10u;
        else if (hex && c >= 'A' && c <= 'F')
            d = (u32)(c - 'A') + 10u;
        else
            break;
        x = hex ? ((x << 4) | d) : (x * 10u + d);
        calc_p++;
        nd++;
    }

    if (nd == 0)
        return 0;
    *v = (int)x;
    return 1;
}

static int calc_primary(int *v, int *err)
{
    calc_skip();

    if (*calc_p == '(') {
        calc_p++;
        if (!calc_expr(v, err))
            return 0;
        calc_skip();
        if (*calc_p != ')')
            return 0;
        calc_p++;
        return 1;
    }

    return calc_number(v);
}

static int calc_unary(int *v, int *err)
{
    calc_skip();

    if (*calc_p == '-') {
        calc_p++;
        if (!calc_unary(v, err))
            return 0;
        *v = (int)(0u - (u32)*v);
        return 1;
    }
    if (*calc_p == '+') {
        calc_p++;
        return calc_unary(v, err);
    }

    return calc_primary(v, err);
}

static int calc_term(int *v, int *err)
{
    int rhs;
    char op;

    if (!calc_unary(v, err))
        return 0;

    for (;;) {
        calc_skip();
        op = *calc_p;
        if (op != '*' && op != '/' && op != '%')
            return 1;
        calc_p++;
        if (!calc_unary(&rhs, err))
            return 0;
        if (op == '*') {
            *v = (int)((u32)*v * (u32)rhs);
        } else if (rhs == 0) {
            *err = 2;
            return 0;
        } else if (op == '/') {
            *v = *v / rhs;
        } else {
            *v = *v % rhs;
        }
    }
}

static int calc_expr(int *v, int *err)
{
    int rhs;
    char op;

    if (!calc_term(v, err))
        return 0;

    for (;;) {
        calc_skip();
        op = *calc_p;
        if (op != '+' && op != '-')
            return 1;
        calc_p++;
        if (!calc_term(&rhs, err))
            return 0;
        if (op == '+')
            *v = (int)((u32)*v + (u32)rhs);
        else
            *v = (int)((u32)*v - (u32)rhs);
    }
}

/* 计算整个表达式, 成功返回 1 */
static int eval_calc(const char *s, int *v, int *err)
{
    calc_p = s;
    *err = 0;

    if (!calc_expr(v, err))
        return 0;
    calc_skip();
    return (*calc_p == '\0') ? 1 : 0;
}

/* 把命令行拆成命令名与参数, 去掉首尾空格 */
static void run_command(char *s)
{
    char *name;
    char *arg;
    char *p;
    char *end;
    u32  n;

    name = skip_space(s);

    p = name;
    while (*p != '\0' && *p != ' ')
        p++;
    if (*p == ' ') {
        *p = '\0';
        arg = skip_space(p + 1);
    } else {
        arg = p;
    }

    end = arg;
    while (*end != '\0')
        end++;
    while (end > arg && end[-1] == ' ')
        end--;
    *end = '\0';

    if (*name == '\0')
        return;

    if (streq(name, "hello")) {
        puts("Hello World!\n");
    } else if (streq(name, "time")) {
        u32 sec = millis() / 1000u;
        puts("time: ");
        put_2d((sec / 3600u) % 100u);
        putch(':');
        put_2d((sec / 60u) % 60u);
        putch(':');
        put_2d(sec % 60u);
        putch('\n');
    } else if (streq(name, "calc")) {
        int v;
        int err;

        if (*arg == '\0') {
            puts("calc: missing expression\n");
        } else if (!eval_calc(arg, &v, &err)) {
            if (err == 2)
                puts("calc: divide by zero\n");
            else
                puts("calc: syntax error\n");
        } else {
            put_dec(v);
            putch('\n');
        }
    } else if (streq(name, "mem")) {
        char *p2 = arg;
        char *cs;
        u32 addr;
        u32 cnt;
        u32 i;
        u32 j;

        while (*p2 != '\0' && *p2 != ' ')
            p2++;
        if (*p2 == ' ') {
            *p2 = '\0';
            cs = skip_space(p2 + 1);
        } else {
            cs = p2;
        }

        if (*arg == '\0') {
            puts("mem: missing address\n");
        } else if (!parse_num(arg, &addr)) {
            puts("mem: bad address\n");
        } else if ((*cs != '\0') && !parse_num(cs, &cnt)) {
            puts("mem: bad count\n");
        } else {
            if (*cs == '\0')
                cnt = 8u;
            if (cnt > 32u)
                cnt = 32u;
            addr &= 0xfffffffcu;
            for (i = 0; i < cnt; i += 4u) {
                put_hex(addr + i * 4u, 8);
                putch(':');
                for (j = 0; (j < 4u) && ((i + j) < cnt); j++) {
                    putch(' ');
                    put_hex(*(volatile u32 *)(addr + (i + j) * 4u), 8);
                }
                putch('\n');
            }
        }
    } else if (streq(name, "fib")) {
        if (*arg == '\0') {
            puts("fib: missing n\n");
        } else if (!parse_uint(arg, &n)) {
            puts("fib: bad number\n");
        } else if (n > FIB_MAX) {
            puts("fib: n too large, max 46\n");
        } else {
            put_dec((int)fib(n));
            putch('\n');
        }
    } else if (streq(name, "help")) {
        puts("cmds: hello time fib irq mouse bench breakout calc mem echo led sw\n");
        puts("mines gfx gpu history clear help; audio: beep note piano music vol\n");
    } else if (streq(name, "irq")) {
        cmd_irq(arg);
    } else if (streq(name, "mouse")) {
        cmd_mouse();
    } else if (streq(name, "bench")) {
        u32 bn = BENCH_DEFAULT;

        if ((*arg != '\0') && !parse_uint(arg, &bn))
            puts("bench: bad count\n");
        else
            bench_run(bn);
    } else if (streq(name, "gpu")) {
        if ((*arg == '\0') || streq(arg, "bunny"))
            gpu_bunny_demo();
        else if (streq(arg, "demo"))
            gpu_demo();
        else if (streq(arg, "off")) {
            gpu_disable();
            vga_init();
        } else {
            puts("gpu: bunny|demo|off\n");
        }
    } else if (streq(name, "breakout")) {
        if (streq(arg, "test"))
            game_breakout_test();
        else if (*arg == '\0')
            game_breakout();
        else
            puts("breakout: test\n");
    } else if (streq(name, "echo")) {
        puts(arg);
        putch('\n');
    } else if (streq(name, "sw")) {
        puts("sw: 0x");
        put_hex((u32)(REG32(SW_REG) & 0xffffu), 4);
        putch('\n');
    } else if (streq(name, "led")) {
        if (*arg == '\0') {
            puts("led: missing value\n");
        } else if (!parse_num(arg, &n)) {
            puts("led: bad value\n");
        } else {
            n &= 0x7fffu;                       /* LED[14:0] */
            REG32(LED_REG) = n;
            puts("led: 0x");
            put_hex(n, 4);
            putch('\n');
        }
    } else if (streq(name, "gfx")) {
        if ((*arg == '\0') || streq(arg, "test")) {
            gfx_demo();
            gfx_mode_off();
            vga_init();
        } else if (streq(arg, "plasma")) {
            gfx_plasma();
            gfx_mode_off();
            vga_init();
        } else if (streq(arg, "stars")) {
            gfx_stars();
            gfx_mode_off();
            vga_init();
        } else if (streq(arg, "cube")) {
            gfx_cube();
            gfx_mode_off();
            vga_init();
        } else if (streq(arg, "mandel")) {
            gfx_mandel();
            gfx_mode_off();
            vga_init();
        } else if (streq(arg, "off")) {
            gfx_mode_off();
        } else {
            puts("gfx: test|plasma|stars|cube|mandel|off\n");
        }
    } else if (streq(name, "beep")) {
        u32 f = BEEP_DEFAULT_HZ;
        u32 d = BEEP_DEFAULT_MS;
        char *a2 = arg;

        while ((*a2 != '\0') && (*a2 != ' '))
            a2++;
        if (*a2 == ' ') {
            *a2 = '\0';
            a2 = skip_space(a2 + 1);
        } else {
            a2 = 0;
        }

        if ((*arg != '\0') && !parse_uint(arg, &f)) {
            puts("beep: bad frequency\n");
        } else if ((a2 != 0) && (*a2 != '\0') && !parse_uint(a2, &d)) {
            puts("beep: bad duration\n");
        } else {
            if (f < AUD_MIN_HZ)
                f = AUD_MIN_HZ;
            if (f > AUD_MAX_HZ)
                f = AUD_MAX_HZ;
            if (d == 0u)
                d = 1u;
            if (d > BEEP_MAX_MS)
                d = BEEP_MAX_MS;
            audio_beep(f, d);
            puts("beep: ");
            put_dec((int)f);
            puts(" Hz ");
            put_dec((int)d);
            puts(" ms\n");
        }
    } else if (streq(name, "note")) {
        u32 f;

        if (*arg == '\0') {
            puts("note: missing frequency, 0 stops\n");
        } else if (!parse_uint(arg, &f)) {
            puts("note: bad frequency\n");
        } else if (f > AUD_MAX_HZ) {
            puts("note: frequency too high, max 20000\n");
        } else {
            audio_note(f);
            if (f == 0u)
                puts("note: off\n");
            else {
                puts("note: ");
                put_dec((int)f);
                puts(" Hz\n");
            }
        }
    } else if (streq(name, "piano")) {
        audio_piano();
    } else if (streq(name, "music")) {
        u32 n;

        if (*arg == '\0') {
            puts("music:\n");
            for (n = 0; n < audio_song_count(); n++) {
                putch(' ');
                put_dec((int)(n + 1u));
                putch(' ');
                puts(audio_song_name(n));
                putch('\n');
            }
        } else if (!parse_uint(arg, &n) || (n < 1u) || (n > audio_song_count())) {
            puts("music: bad song\n");
        } else {
            audio_music(n);
        }
    } else if (streq(name, "vol")) {
        u32 v;

        if (*arg == '\0') {
            puts("vol: ");
            put_dec((int)audio_volume_get());
            putch('\n');
        } else if (!parse_uint(arg, &v)) {
            puts("vol: bad value\n");
        } else {
            audio_volume(v);
            puts("vol: ");
            put_dec((int)(v > AUD_VOL_MAX ? AUD_VOL_MAX : v));
            putch('\n');
        }
    } else if (streq(name, "history")) {
        if (streq(arg, "clear"))
            history_clear();
        else
            history_dump();
    } else if (streq(name, "mines")) {
        u32 sd = millis() | 1u;
        u32 ser = 0u;
        char *ma = arg;

        /* mines s [seed] / mines serial [seed]: 把棋盘镜像到串口 */
        if (streq(ma, "s") || streq(ma, "serial")) {
            ser = 1u;
            while (*ma != '\0')            /* 指向末尾, 下面按不带种子处理 */
                ma++;
        } else if ((ma[0] == 's') && (ma[1] == ' ')) {
            ser = 1u;
            ma  = skip_space(ma + 1);
        }
        if ((*ma != '\0') && !parse_num(ma, &sd))
            puts("mines: bad seed\n");
        else
            mines_run(sd, ser);
    } else if (streq(name, "clear")) {
        vga_init();
    } else {
        puts("Unknown Command\n");
    }
}

int main(void)
{
    int n;

    irq_init();
    vga_init();
    audio_init();

    REG32(LED_REG) = 0x0001u;
    puts("RV32I System  lab12\n");
    puts("hello | time | fib n | help\n");

    for (;;) {
        n = readline(line, LINE_MAX);
        line[n] = '\0';
        run_command(line);
    }

    return 0;
}
