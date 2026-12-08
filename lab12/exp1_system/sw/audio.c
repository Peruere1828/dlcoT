/* audio.c : PWM 音频与乐谱解码
 *
 * 硬件是双通道正弦波加包络, 软件只负责把频率换成相位步长、开关门控.
 * 相位步长按 step = f * 2^32 / 48000 计算, 用 89478 近似:
 *   step = f * 89478, 440Hz 时误差约 5ppm, 远小于 0.2%.
 * 32 位无符号乘法在 20kHz 以内不会溢出 (20000 * 89478 < 2^32).
 *
 * music 的曲谱是一串 "音名[#]八度:毫秒" 记号, 例如
 *   "C4:300 E4:300 G4:600 R:200"
 * 解析器把音名解码成频率, 再交给硬件发声. 小写 r 也可以表示休止.
 */
#include "sys.h"

#define AUD_STEP_PER_HZ 89478u   /* 2^32 / 48000, A4 误差约 5ppm */
#define PIANO_NOTE_MS   180u
#define PIANO_RELEASE_MS 15u
#define MUSIC_GAP_MS    10u
#define MUSIC_MAX_MS    10000u
#define AUD_RELEASE_MS  20u

/* 音名到八度 4 的频率, 十二平均律取整. C4=262, A4=440. */
static const u32 note_base[12] = {
    262u, 277u, 294u, 311u, 330u, 349u,
    370u, 392u, 415u, 440u, 466u, 494u
};

static u32 g_ctrl;              /* AUD_CTRL 的影子, 只改需要改的位 */
static int g_wait_key = -1;     /* 等待期间最近一次按下的键 */

static void ctrl_write(void)
{
    REG32(AUD_CTRL) = g_ctrl;
}

static void wait_ms(u32 ms)
{
    u32 t0 = millis();

    while ((millis() - t0) < ms)
        ;
}

/* 等待 ms 毫秒, 期间轮询键盘; 收到 Ctrl+C 返回 1.
 * 播放音乐时按其它键会被丢弃, 只保留停止功能.
 */
static int wait_ms_key(u32 ms)
{
    u32 t0 = millis();
    int c;

    while ((millis() - t0) < ms) {
        c = getchar();
        if (c >= 0) {
            g_wait_key = c;
            if (c == K_CTRL_C)
                return 1;
        }
    }
    return 0;
}

static void audio_silence(void)
{
    g_ctrl &= ~(AUD_EN | AUD_GATE0 | AUD_GATE1);
    ctrl_write();
}

void audio_init(void)
{
    g_ctrl = AUD_VOL(AUD_DEFAULT_VOL);
    ctrl_write();
    REG32(AUD_STEP0) = 0;
    REG32(AUD_STEP1) = 0;
}

void audio_volume(u32 v)
{
    if (v > AUD_VOL_MAX)
        v = AUD_VOL_MAX;
    g_ctrl = (g_ctrl & ~0x0000ff00u) | AUD_VOL(v);
    ctrl_write();
}

u32 audio_volume_get(void)
{
    return (g_ctrl >> 8) & AUD_VOL_MAX;
}

/* 设通道 0 的频率并打开门控, 不等待 */
static void tone_on(u32 freq)
{
    REG32(AUD_STEP0) = freq * AUD_STEP_PER_HZ;
    g_ctrl |= AUD_EN | AUD_GATE0;
    ctrl_write();
}

static void tone_off(void)
{
    g_ctrl &= ~AUD_GATE0;
    ctrl_write();
}

/* 响一声, 结束后关闭音频, 让 AUD_PWM 回到高阻 */
void audio_beep(u32 freq, u32 ms)
{
    tone_on(freq);
    (void)wait_ms_key(ms);
    tone_off();
    wait_ms(AUD_RELEASE_MS);               /* 等包络降到 0, 避免收尾爆音 */
    audio_silence();
}

/* 持续音, freq = 0 停止. 指令立即返回, 声音在硬件里保持 */
void audio_note(u32 freq)
{
    if (freq == 0u)
        tone_off();
    else
        tone_on(freq);
}

static u32 note_freq(u32 semi, u32 oct)
{
    u32 f = note_base[semi % 12u];

    while (oct > 4u) {
        f *= 2u;
        oct--;
    }
    while (oct < 4u) {
        f = (f + 1u) / 2u;
        oct++;
    }
    return f;
}

/* 短音: 开包络, 等 ms, 关包络, 留一点释放时间 */
static int pluck(u32 freq, u32 ms)
{
    int stop;

    tone_on(freq);
    g_wait_key = -1;
    stop = wait_ms_key(ms);
    tone_off();
    wait_ms(PIANO_RELEASE_MS);
    return stop;
}

/* ------------------------------------------------------------------
 * 曲谱解码
 * ------------------------------------------------------------------ */

static const char *skip_ws(const char *p)
{
    while (*p == ' ')
        p++;
    return p;
}

/* 解析一个记号: 音名[#]八度:毫秒, 或 R:毫秒.
 * 成功返回下一个字符的位置, 失败返回 0. 休止符时 *semi 为 -1.
 */
static const char *parse_note(const char *p, int *semi, u32 *oct, u32 *ms)
{
    int s;
    u32 o = 4u;
    u32 d = 0u;

    if (*p == 'R' || *p == 'r') {
        s = -1;
        p++;
    } else {
        switch (*p) {
            case 'C': case 'c': s = 0;  break;
            case 'D': case 'd': s = 2;  break;
            case 'E': case 'e': s = 4;  break;
            case 'F': case 'f': s = 5;  break;
            case 'G': case 'g': s = 7;  break;
            case 'A': case 'a': s = 9;  break;
            case 'B': case 'b': s = 11; break;
            default: return 0;
        }
        p++;
        if (*p == '#') {
            s++;
            p++;
        }
        if ((*p >= '0') && (*p <= '8')) {
            o = (u32)(*p - '0');
            p++;
        }
    }

    if (*p != ':')
        return 0;
    p++;

    if ((*p < '0') || (*p > '9'))
        return 0;
    while ((*p >= '0') && (*p <= '9')) {
        d = d * 10u + (u32)(*p - '0');
        p++;
    }
    if ((d == 0u) || (d > MUSIC_MAX_MS))
        return 0;

    *semi = s;
    *oct  = o;
    *ms   = d;
    return p;
}

/* 曲谱: 音名[#]八度:毫秒, 空格分隔. R:毫秒 是休止符. */
static const char *const song_names[] = {
    "twinkle", "ode", "tigers"
};

static const char *const song_scores[] = {
    "C4:200 C4:200 G4:200 G4:200 A4:200 A4:200 G4:400 "
    "F4:200 F4:200 E4:200 E4:200 D4:200 D4:200 C4:400 "
    "G4:200 G4:200 F4:200 F4:200 E4:200 E4:200 D4:400 "
    "G4:200 G4:200 F4:200 F4:200 E4:200 E4:200 D4:400 "
    "C4:200 C4:200 G4:200 G4:200 A4:200 A4:200 G4:400 "
    "F4:200 F4:200 E4:200 E4:200 D4:200 D4:200 C4:400",

    "E4:250 E4:250 F4:250 G4:250 G4:250 F4:250 E4:250 D4:250 "
    "C4:250 C4:250 D4:250 E4:250 E4:375 D4:125 E4:500 "
    "F4:250 F4:250 G4:250 E4:250 F4:375 G4:125 A4:500 "
    "G4:250 F4:250 E4:250 D4:250 C4:500 R:250 "
    "E4:250 E4:250 F4:250 G4:250 G4:250 F4:250 E4:250 D4:250 "
    "C4:250 C4:250 D4:250 E4:250 D4:375 C4:125 D4:500",

    "C4:250 D4:250 E4:250 C4:250 C4:250 D4:250 E4:250 C4:250 "
    "E4:250 F4:250 G4:500 E4:250 F4:250 G4:500 "
    "G4:125 A4:125 G4:125 F4:125 E4:250 C4:250 "
    "G4:125 A4:125 G4:125 F4:125 E4:250 C4:250 "
    "D4:250 G3:250 C4:500"
};

u32 audio_song_count(void)
{
    return (u32)(sizeof(song_names) / sizeof(song_names[0]));
}

const char *audio_song_name(u32 i)
{
    return (i < audio_song_count()) ? song_names[i] : 0;
}

void audio_music(u32 n)
{
    const char *p;
    int semi;
    u32 oct;
    u32 ms;
    u32 freq;

    if ((n == 0u) || (n > audio_song_count()))
        return;

    puts("music: ");
    puts(song_names[n - 1u]);
    putch('\n');

    p = song_scores[n - 1u];
    for (;;) {
        p = skip_ws(p);
        if (*p == '\0')
            break;

        p = parse_note(p, &semi, &oct, &ms);
        if (p == 0) {
            puts("music: bad score\n");
            audio_silence();
            return;
        }

        if (semi < 0) {
            tone_off();
            if (wait_ms_key(ms)) {
                puts("music: stopped\n");
                audio_silence();
                return;
            }
        } else {
            freq = note_freq((u32)semi, oct);
            tone_on(freq);
            if (wait_ms_key(ms)) {
                puts("music: stopped\n");
                audio_silence();
                return;
            }
            tone_off();
            wait_ms(MUSIC_GAP_MS);
        }
    }

    audio_silence();
    puts("music: done\n");
}

/* ------------------------------------------------------------------
 * 键盘钢琴
 * ------------------------------------------------------------------ */

void audio_piano(void)
{
    static const char keys[13] = {
        'a', 'w', 's', 'e', 'd', 'f', 't',
        'g', 'y', 'h', 'u', 'j', 'k'
    };
    u32 oct = 4u;
    u32 i;
    int c;
    int hit;

    puts("piano: A W S E D F T G Y H U J K\n");
    puts("keys: Up/Down octave, Q quit\n");

    for (;;) {
        c = getchar();
        if (c < 0)
            continue;

        if ((c == 'q') || (c == 'Q') || (c == K_CTRL_C))
            break;

        if (c == K_UP) {
            if (oct < 6u)
                oct++;
            puts("octave: ");
            put_dec((int)oct);
            putch('\n');
            continue;
        }
        if (c == K_DOWN) {
            if (oct > 2u)
                oct--;
            puts("octave: ");
            put_dec((int)oct);
            putch('\n');
            continue;
        }

        if ((c >= 'A') && (c <= 'Z'))
            c += 'a' - 'A';

        hit = -1;
        for (i = 0; i < 13u; i++) {
            if (c == keys[i]) {
                hit = (int)i;
                break;
            }
        }
        if (hit >= 0) {
            if (pluck(note_freq((u32)hit, oct), PIANO_NOTE_MS) ||
                (g_wait_key == 'q') || (g_wait_key == 'Q'))
                break;
        }
    }

    audio_silence();
    puts("piano: bye\n");
}
