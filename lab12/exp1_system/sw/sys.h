/* sys.h : MMIO 地址与终端库函数声明
 * 地址与 sys_top.v 中 sys_bus 的译码一一对应
 */
#ifndef SYS_H
#define SYS_H

/* 内存映射外设 */
#define VGA_MEM     0x00200000u   /* 字符显存 32 行 x 128 列, 按字节访问 */
#define VGA_TOP     0x00210000u   /* 显示起始行 top_row */
#define VGA_CURSOR  0x00210004u   /* 光标 {物理行[4:0], 列[6:0]}, 硬件再换算成屏幕行 */
#define KBD_DATA    0x00300000u   /* 键盘数据, 低 8 位 ASCII, 读不出队 */
#define KBD_STATUS  0x00300004u   /* bit0 有数据, bit1 溢出 */
#define KBD_POP     0x00300008u   /* 写任意值弹出队首 */
#define TIMER_MS    0x00400000u   /* 毫秒计数 */
#define SW_REG      0x00500000u   /* SW[15:0] */
#define LED_REG     0x00600000u   /* LED[14:0] */
#define DBG_REG     0x00600004u   /* 数码管调试值 */

/* 串口控制台, 115200 8N1, 接 FT2232 的 J6 口
 * 接收字节直接并入键盘 FIFO, 所以 getchar 不需要区分来源.
 */
#define UART_DATA    0x00700000u  /* 写低 8 位发送; 读低 8 位是最近收到的原始字节 */
#define UART_STATUS  0x00700004u  /* 只读, 无副作用 */
#define UART_CTRL    0x00700008u  /* 写控制 */

#define UART_RX_VALID  0x01u      /* bit0 键盘 FIFO 有数据 */
#define UART_TX_FULL   0x02u      /* bit1 发送 FIFO 满 */
#define UART_RX_OVF    0x04u      /* bit2 键盘 FIFO 溢出 */
#define UART_FRAME_ERR 0x08u      /* bit3 接收帧错误, 粘滞 */
#define UART_RX_SEEN   0x10u      /* bit4 收到过字节, 粘滞 */

#define UART_ENABLE    0x01u      /* bit0 UART 并入键盘 FIFO 使能, 复位为 1 */
#define UART_TX_FLUSH  0x02u      /* bit1 清空发送 FIFO, 自清除 */
#define UART_FLAG_CLEAR 0x04u     /* bit2 清 RX_SEEN/FRAME_ERR/OVF, 自清除 */

#define KBD_VALID   0x1u
#define KBD_OVF     0x2u

/* 音频: 双通道正弦波, 48kHz 采样, 8 位 PWM
 * 相位步长 step = f * 2^32 / 48000, 用 step = f * 89478 近似, 误差约 5ppm.
 */
#define AUD_CTRL    0x00800000u   /* bit0 使能, bit1 通道 0, bit2 通道 1, bit[15:8] 音量 */
#define AUD_STEP0   0x00800004u   /* 通道 0 相位步长 */
#define AUD_STEP1   0x00800008u   /* 通道 1 相位步长 */
#define AUD_STATUS  0x0080000Cu   /* 只读: {env1[7:0], env0[7:0]} */

#define AUD_EN      0x01u
#define AUD_GATE0   0x02u
#define AUD_GATE1   0x04u
#define AUD_VOL(s)  (((u32)(s) & 0xffu) << 8)

#define AUD_MIN_HZ      20u
#define AUD_MAX_HZ      20000u
#define AUD_VOL_MAX     255u
#define AUD_DEFAULT_VOL 32u       /* 与 sys_top 的 AUD_DEFAULT_VOL 保持一致 */
#define BEEP_DEFAULT_HZ 440u
#define BEEP_DEFAULT_MS 200u
#define BEEP_MAX_MS     5000u

/* 图形层: 320x240, 8 位索引色, 帧缓冲地址 y*320 + x */
#define GFX_CTRL    0x00A00000u   /* bit0 图形模式, bit1 清屏(自清), bit[15:8] 调色板地址 */
#define GFX_PAL     0x00A00004u   /* 调色板数据, 低 12 位 RGB444 */
#define GFX_STATUS  0x00A00008u   /* 只读: bit0 清屏忙, bit1 场消隐 */
#define GFX_FB      0x00B00000u   /* 帧缓冲, 按字节写 */

#define GFX_MODE    0x01u
#define GFX_CLEAR   0x02u
#define GFX_BUSY    0x01u
#define GFX_VBLANK  0x02u

#define GFX_W       320u
#define GFX_H       240u

/* 串口鼠标: 主机发 1B 5B 4D btn dx dy 六字节, 硬件解析后只把增量放进寄存器,
 * 输入报告不会进入键盘 FIFO.
 */
#define MOUSE_DX    0x00300010u   /* 有符号 16 位, 上次应答以来的水平累计增量 */
#define MOUSE_DY    0x00300014u   /* 有符号 16 位, 向下为正 */
#define MOUSE_BTN   0x00300018u   /* bit0 左键, bit1 右键, bit2 中键 */
#define MOUSE_ST    0x0030001Cu   /* bit0 有待处理数据 */
#define MOUSE_ACK   0x00300020u   /* 写任意值清 pending 和 dx/dy, 按键保持 */

#define MOUSE_PENDING  0x1u
#define MOUSE_BTN_LEFT  0x1u
#define MOUSE_BTN_RIGHT 0x2u
#define MOUSE_BTN_MID   0x4u

/* ==================================================================
 * 中断控制器与中断模型
 *
 * CPU 是 RV32IM, 带 M 模式 CSR. 上电后 irq_init 把 mtvec 指向汇编陷阱入口,
 * 打开 mstatus.MIE 和 mie.MEIE, 机器外部中断在指令边界上进入 trap,
 * mcause = 0x8000_000B, mepc 指向还没执行的那条指令, 中断返回时不加 4.
 *
 * 中断控制器在 0x00D0_0000, 三个寄存器:
 *   PEND  只读. bit0 毫秒定时器, 粘滞, 写 ACK 清; bit1 键盘 FIFO 非空, 电平;
 *         bit2 鼠标有待处理数据, 电平; bit3 串口收到字节, 粘滞, 写 ACK 清.
 *   MASK  写. irq_ext = PEND & MASK, 只有被放行的位才会产生中断.
 *   ACK   写 1 清对应的粘滞位. 键盘没有粘滞位, 把 FIFO 掏空就自然消失;
 *         鼠标同样写在 MOUSE_ACK 上.
 *
 * 中断服务程序 trap_c 在 irq.c: 定时器只累加计数, 键盘把硬件 FIFO 搬进
 * 256 字节软件环形缓冲, 鼠标把 dx/dy/btn 累加到软件状态. getchar 先取
 * 软件环形缓冲, 空了才查硬件 FIFO, 所以命令行的字符顺序不受影响.
 * ================================================================== */
#define PIC_PEND    0x00D00000u   /* 只读 */
#define PIC_MASK    0x00D00004u   /* 写 */
#define PIC_ACK     0x00D00008u   /* 写 1 清粘滞位 */

#define PIC_IRQ_TIMER  0x1u
#define PIC_IRQ_KBD    0x2u
#define PIC_IRQ_MOUSE  0x4u
#define PIC_IRQ_UART   0x8u

/* 键盘送来的特殊键: 硬件在 ps2_ascii 里把扫描码映射成这些控制字节.
 * 取值都小于 0x20 或等于 0x7F, 不会和可打印字符冲突.
 */
#define K_HOME      0x01          /* Home,   E0 6C */
#define K_END       0x05          /* End,    E0 69 */
#define K_BS        0x08          /* 退格,   66 */
#define K_TAB       0x09          /* Tab,    0D */
#define K_ENTER     0x0A          /* 回车,   5A */
#define K_UP        0x11          /* 上,     E0 75 */
#define K_DOWN      0x12          /* 下,     E0 72 */
#define K_RIGHT     0x13          /* 右,     E0 74 */
#define K_LEFT      0x14          /* 左,     E0 6B */
#define K_DEL       0x7F          /* Delete, E0 71 */

/* Ctrl + 字母: 硬件送 0x80 | 字母序号, a 是 1, z 是 26 */
#define K_CTRL_A    0x81          /* 行首 */
#define K_CTRL_C    0x83          /* 取消当前行 */
#define K_CTRL_E    0x85          /* 行尾 */
#define K_CTRL_L    0x8C          /* 清屏 */
#define K_CTRL_U    0x95          /* 清空当前行 */

/* 字符屏幕参数 */
#define VGA_MAXROW  30u           /* 屏幕显示 30 行 */
#define VGA_MAXCOL  70u           /* 屏幕显示 70 列 */
#define VGA_STRIDE  128u          /* 显存行步长 */
#define VGA_ROWS    32u           /* 显存环形缓冲 32 行 */

/* 命令行最大字符数, 屏上一行 70 列减去提示符 2 列后最多两行 */
#define LINE_MAX    79u

typedef unsigned int  u32;
typedef unsigned short u16;
typedef unsigned char u8;

/* 所有 MMIO 访问必须经过 volatile, 否则 -O2 下轮询会被优化掉 */
#define REG32(addr) (*(volatile unsigned int *)(addr))

void vga_init(void);
void vga_put(u32 row, u32 col, char ch);
void vga_set_cursor(u32 row, u32 col);
void putch(char c);
void puts(const char *s);
void put_dec(int v);
void put_hex(u32 v, u32 digits);

/* 串口输出: 只发字节, 不经过 putch/显存, 内部使用不会递归 */
void uart_putc(char c);

/* 打印最近 8 条历史命令, 以及清空历史 */
void history_dump(void);
void history_clear(void);

/* 读入一行命令, 返回字符数. 自己打印提示符 "> ", 支持左右方向键、
 * 上下方向键调历史、Home/End/Delete 和 Tab 补全.
 * buf 至少要有 LINE_MAX + 1 字节.
 */
int  readline(char *buf, u32 max);

/* 命令表, 定义在 main.c, Tab 补全查这张表 */
u32         cmd_count(void);
const char *cmd_name(u32 i);

/* 扫雷小游戏 */
void mines_run(u32 seed, u32 serial);

/* 音频: 乐谱解码、单音、钢琴与音乐播放 */
void audio_init(void);
void audio_volume(u32 v);
u32  audio_volume_get(void);
void audio_beep(u32 freq, u32 ms);
void audio_note(u32 freq);
void audio_piano(void);
u32  audio_song_count(void);
const char *audio_song_name(u32 i);
void audio_music(u32 n);

/* 图形层 */
void gfx_init(void);
void gfx_mode_off(void);
void gfx_clear(void);
void gfx_wait_frame(void);
void gfx_set_pal(u32 i, u32 rgb);
u32  gfx_get_pal(u32 i);
void gfx_pixel(int x, int y, u32 c);
void gfx_line(int x0, int y0, int x1, int y1, u32 c);
void gfx_rect(int x0, int y0, int x1, int y1, u32 c);
void gfx_fill(int x0, int y0, int x1, int y1, u32 c);
void gfx_circle(int cx, int cy, int r, u32 c);
void gfx_demo(void);
void gfx_plasma(void);
void gfx_stars(void);
void gfx_cube(void);
void gfx_mandel(void);

/* 打砖块小游戏, 实现见 game.c; test 只跑物理, 不开图形 */
void game_breakout(void);
void game_breakout_test(void);

/* 中断与陷阱, 实现见 irq.c */
void irq_init(void);
u32  irq_ticks_get(void);          /* 定时器中断次数, 约等于毫秒 */
u32  irq_count_get(void);          /* 进入中断的总次数 */
u32  irq_trap_count(void);         /* 同步异常次数, 正常为 0 */
int  irq_ring_pop(void);           /* 软件键盘环形缓冲取一字节, 空返回 -1 */
u32  irq_lock(void);               /* 关中断并返回原来的 mstatus.MIE */
void irq_unlock(u32 m);            /* 恢复 irq_lock 之前的中断状态 */
int  mouse_read(int *dx, int *dy, u32 *btn);   /* 有事件返回 1 并清零 */

int  getchar(void);
u32  millis(void);
int  streq(const char *a, const char *b);

#endif
