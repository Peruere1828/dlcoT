/* irq.c : 机器外部中断与陷阱入口
 *
 * 定时器、键盘、鼠标共用一个外部中断源, 进入 trap 后读 PIC 的 PEND 判断是
 * 哪个设备. 键盘中断里把硬件 64 项 FIFO 搬进 256 字节软件环形缓冲, getchar
 * 先取环形缓冲, 所以连续快速输入不会丢字符, 命令行的字符顺序也不变.
 *
 * 陷阱入口是文件作用域的汇编块, mtvec 指向它. 入口把 x1、x3~x31 存到栈上
 * 128 字节的区域, 再用 a0/a1/a2 把 mcause、mepc、mtval 传给 C 函数 trap_c.
 * 中断返回不加 4, 因为 mepc 指向还没执行的指令; ecall/ebreak 是同步异常,
 * 要跳过这条指令才能继续, 所以 trap_c 里把 mepc 加 4 再写回.
 */
#include "sys.h"

#define MCAUSE_INT      0x80000000u
#define MCAUSE_IRQ_EXT  0x8000000Bu
#define MCAUSE_ECALL_M  11u
#define MCAUSE_EBREAK   3u

#define RING_SIZE   256u
#define RING_MASK   (RING_SIZE - 1u)
#define KBD_DRAIN   64u          /* 一次中断最多搬这么多字节, 不长期占着中断 */

#define MSTATUS_MIE 0x00000008u
#define MIE_MEIE    (1u << 11)

/* ------------------------------------------------------------------
 * 陷阱入口
 *
 * 不能写成普通 C 函数: 编译器会在函数头尾加自己的入栈出栈, sp 的位置
 * 就对不上了. 这里直接展开 30 个 sw/lw, 偏移 0~116, 共 120 字节.
 * ------------------------------------------------------------------ */
__asm__(
    "    .text\n"
    "    .globl trap_entry\n"
    "    .type  trap_entry, @function\n"
    "    .align 2\n"
    "trap_entry:\n"
    "    addi sp, sp, -128\n"
    "    sw   x1,    0(sp)\n"
    "    sw   x3,    4(sp)\n"
    "    sw   x4,    8(sp)\n"
    "    sw   x5,   12(sp)\n"
    "    sw   x6,   16(sp)\n"
    "    sw   x7,   20(sp)\n"
    "    sw   x8,   24(sp)\n"
    "    sw   x9,   28(sp)\n"
    "    sw   x10,  32(sp)\n"
    "    sw   x11,  36(sp)\n"
    "    sw   x12,  40(sp)\n"
    "    sw   x13,  44(sp)\n"
    "    sw   x14,  48(sp)\n"
    "    sw   x15,  52(sp)\n"
    "    sw   x16,  56(sp)\n"
    "    sw   x17,  60(sp)\n"
    "    sw   x18,  64(sp)\n"
    "    sw   x19,  68(sp)\n"
    "    sw   x20,  72(sp)\n"
    "    sw   x21,  76(sp)\n"
    "    sw   x22,  80(sp)\n"
    "    sw   x23,  84(sp)\n"
    "    sw   x24,  88(sp)\n"
    "    sw   x25,  92(sp)\n"
    "    sw   x26,  96(sp)\n"
    "    sw   x27, 100(sp)\n"
    "    sw   x28, 104(sp)\n"
    "    sw   x29, 108(sp)\n"
    "    sw   x30, 112(sp)\n"
    "    sw   x31, 116(sp)\n"
    "    csrr a0, mcause\n"
    "    csrr a1, mepc\n"
    "    csrr a2, mtval\n"
    "    call trap_c\n"
    "    lw   x1,    0(sp)\n"
    "    lw   x3,    4(sp)\n"
    "    lw   x4,    8(sp)\n"
    "    lw   x5,   12(sp)\n"
    "    lw   x6,   16(sp)\n"
    "    lw   x7,   20(sp)\n"
    "    lw   x8,   24(sp)\n"
    "    lw   x9,   28(sp)\n"
    "    lw   x10,  32(sp)\n"
    "    lw   x11,  36(sp)\n"
    "    lw   x12,  40(sp)\n"
    "    lw   x13,  44(sp)\n"
    "    lw   x14,  48(sp)\n"
    "    lw   x15,  52(sp)\n"
    "    lw   x16,  56(sp)\n"
    "    lw   x17,  60(sp)\n"
    "    lw   x18,  64(sp)\n"
    "    lw   x19,  68(sp)\n"
    "    lw   x20,  72(sp)\n"
    "    lw   x21,  76(sp)\n"
    "    lw   x22,  80(sp)\n"
    "    lw   x23,  84(sp)\n"
    "    lw   x24,  88(sp)\n"
    "    lw   x25,  92(sp)\n"
    "    lw   x26,  96(sp)\n"
    "    lw   x27, 100(sp)\n"
    "    lw   x28, 104(sp)\n"
    "    lw   x29, 108(sp)\n"
    "    lw   x30, 112(sp)\n"
    "    lw   x31, 116(sp)\n"
    "    addi sp, sp, 128\n"
    "    mret\n"
);

void trap_c(u32 mcause, u32 mepc, u32 mtval);

/* 软件键盘环形缓冲: 中断写 head, getchar 读 tail */
static unsigned char g_ring[RING_SIZE];
static volatile u32  g_ring_head;
static volatile u32  g_ring_tail;

static volatile u32 g_ticks;     /* 定时器中断次数 */
static volatile u32 g_count;     /* 进入中断的总次数 */
static volatile u32 g_trap_count;/* 同步异常次数, 正常应为 0 */

static volatile int g_m_dx;
static volatile int g_m_dy;
static volatile u32 g_m_btn;
static volatile u32 g_m_pending;

/* 关中断并返回原来的 MIE 位. 用 csrrci 一次完成读和清, 中间不会漏一个中断 */
u32 irq_lock(void)
{
    u32 m;

    __asm__ volatile ("csrrci %0, mstatus, 8" : "=r"(m));
    return m;
}

void irq_unlock(u32 m)
{
    if ((m & MSTATUS_MIE) != 0u)
        __asm__ volatile ("csrsi mstatus, 8");
}

void irq_init(void)
{
    /* 软件侧状态清零: 加载器复位 CPU 时 dmem 不重新装载, 旧的中断状态
     * 和环形缓冲里的残留字符必须在这里丢掉, 否则复位后会冒出不存在的按键.
     */
    g_ring_head = 0;
    g_ring_tail = 0;
    g_ticks     = 0;
    g_count      = 0;
    g_trap_count = 0;
    g_m_dx      = 0;
    g_m_dy      = 0;
    g_m_btn     = 0;
    g_m_pending = 0;

    /* 先装陷阱入口, 再开中断.
     * .option nopic 让 la 展开成 auipc+addi; 交叉 GCC 默认按 PIE 生成,
     * 不加这一行 la 会走 GOT, 裸机上没有动态链接器去填 GOT.
     */
    __asm__ volatile (".option push\n"
                      ".option nopic\n"
                      "la t0, trap_entry\n"
                      "csrw mtvec, t0\n"
                      ".option pop" ::: "t0");

    REG32(PIC_MASK) = PIC_IRQ_TIMER | PIC_IRQ_KBD | PIC_IRQ_MOUSE;
    /* 上电时定时器和串口可能有残留的粘滞位, 先清掉 */
    REG32(PIC_ACK) = PIC_IRQ_TIMER | PIC_IRQ_UART;

    __asm__ volatile ("csrs mie, %0" :: "r"(MIE_MEIE));
    __asm__ volatile ("csrs mstatus, %0" :: "r"(MSTATUS_MIE));
}

u32 irq_ticks_get(void)
{
    return g_ticks;
}

u32 irq_count_get(void)
{
    return g_count;
}

u32 irq_trap_count(void)
{
    return g_trap_count;
}

/* 从中断搬过来的环形缓冲取一个字节, 没有返回 -1 */
int irq_ring_pop(void)
{
    u32 m;
    u32 tail;
    int c = -1;

    m = irq_lock();
    tail = g_ring_tail;
    if (tail != g_ring_head) {
        c = (int)g_ring[tail];
        g_ring_tail = (tail + 1u) & RING_MASK;
    }
    irq_unlock(m);

    return c;
}

int mouse_read(int *dx, int *dy, u32 *btn)
{
    u32 m;
    int r;

    m = irq_lock();
    r = (int)g_m_pending;
    if (r != 0) {
        if (dx != 0)
            *dx = g_m_dx;
        if (dy != 0)
            *dy = g_m_dy;
        if (btn != 0)
            *btn = g_m_btn;
        g_m_dx = 0;
        g_m_dy = 0;
        g_m_pending = 0u;
    }
    irq_unlock(m);

    return r;
}

/* 键盘: 把硬件 FIFO 搬进软件环形缓冲. 缓冲满就丢掉新字节, 不覆盖旧数据,
 * 保证已经在排队的字符顺序不变.
 */
static void kbd_drain(void)
{
    u32 n;
    u32 head;
    u32 tail;
    u32 ch;

    head = g_ring_head;
    for (n = 0; n < KBD_DRAIN; n++) {
        if ((REG32(KBD_STATUS) & KBD_VALID) == 0u)
            break;
        ch = REG32(KBD_DATA) & 0xffu;
        REG32(KBD_POP) = 0u;

        tail = g_ring_tail;
        if (((head + 1u) & RING_MASK) != tail) {
            g_ring[head] = (unsigned char)ch;
            head = (head + 1u) & RING_MASK;
        }
    }
    g_ring_head = head;
}

/* 同步异常: 打印一行诊断, 不 halt. ecall/ebreak 跳过这条指令继续跑;
 * 其它异常原样返回, 会在同一条指令上反复进入, 屏幕上能直接看出原因.
 */
static void trap_exception(u32 mcause, u32 mepc)
{
    puts("trap: cause=");
    put_hex(mcause, 8);
    puts(" mepc=");
    put_hex(mepc, 8);
    putch('\n');

    if ((mcause == MCAUSE_ECALL_M) || (mcause == MCAUSE_EBREAK)) {
        mepc += 4u;
        __asm__ volatile ("csrw mepc, %0" :: "r"(mepc));
    }
}

void trap_c(u32 mcause, u32 mepc, u32 mtval)
{
    u32 pend;

    /* 中断的 mepc 指向还没执行的指令, 返回时不能加 4 */
    if ((mcause & MCAUSE_INT) != 0u) {
        g_count++;
        if (mcause != MCAUSE_IRQ_EXT)
            return;

        pend = REG32(PIC_PEND);

        if ((pend & PIC_IRQ_TIMER) != 0u) {
            g_ticks++;
            REG32(PIC_ACK) = PIC_IRQ_TIMER;
        }
        if ((pend & PIC_IRQ_KBD) != 0u) {
            kbd_drain();
        }
        if ((pend & PIC_IRQ_MOUSE) != 0u) {
            g_m_dx += (int)REG32(MOUSE_DX);
            g_m_dy += (int)REG32(MOUSE_DY);
            g_m_btn = REG32(MOUSE_BTN) & 7u;
            REG32(MOUSE_ACK) = 1u;
            g_m_pending = 1u;
        }
        if ((pend & PIC_IRQ_UART) != 0u) {
            REG32(PIC_ACK) = PIC_IRQ_UART;
        }
        return;
    }

    (void)mtval;
    g_trap_count++;
    trap_exception(mcause, mepc);
}
