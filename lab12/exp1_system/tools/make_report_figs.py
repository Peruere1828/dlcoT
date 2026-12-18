#!/usr/bin/env python3
"""Generate lab12 report figures from VCD and build reports.

输出到 lab12/assets/：
  fig_mouse_wave.png       uart_tb 串口鼠标报文解析波形
  exp1_simulation.png      sys_mmio_tb 鼠标寄存器累加与挂起位波形
  fig_system.png           系统总体结构框图
  fig_gpu_pipeline.png     GPU 渲染管线与存储框图
  fig_double_buffer.png    双缓冲翻页时序
  exp1_schematic.png       系统综合层次与资源占用
"""
from pathlib import Path
import math

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager
from matplotlib.patches import FancyBboxPatch, FancyArrowPatch, Rectangle, Polygon

REPO = Path(__file__).resolve().parents[3]
SYS = REPO / "lab12" / "exp1_system"
ASSETS = REPO / "lab12" / "assets"
ASSETS.mkdir(parents=True, exist_ok=True)

# 中文字体：WSL 下直接使用 Windows 字体
for _f in ("/mnt/c/Windows/Fonts/msyh.ttc",
           "/mnt/c/Windows/Fonts/Deng.ttf",
           "/mnt/c/Windows/Fonts/simhei.ttf"):
    if Path(_f).exists():
        font_manager.fontManager.addfont(_f)
        CN_FONT = font_manager.FontProperties(fname=_f).get_name()
        break
else:
    CN_FONT = "DejaVu Sans"

plt.rcParams["font.family"] = "sans-serif"
plt.rcParams["font.sans-serif"] = [CN_FONT, "DejaVu Sans"]
plt.rcParams["axes.unicode_minus"] = False

# 配色
C_BG = "#ffffff"
C_GRID = "#d9dde3"
C_DIG = "#1f5fa8"
C_BUS = "#2f8f5b"
C_EVT = "#c0392b"
C_TXT = "#1a1a1a"
C_BOX = "#eef4fb"
C_BOX2 = "#e9f6ee"
C_BOX3 = "#fdf2e3"
C_EDGE = "#3b4a5a"


# ----------------------------------------------------------------------
# VCD 解析
# ----------------------------------------------------------------------
def read_vcd(path, wanted):
    """读取 VCD，返回 {full_name: [(t_ps, value_str), ...]}。"""
    scope = []
    full2id = {}
    with open(path, errors="ignore") as f:
        for line in f:
            line = line.strip()
            if line.startswith("$scope"):
                scope.append(line.split()[2])
            elif line.startswith("$upscope"):
                scope.pop()
            elif line.startswith("$var"):
                p = line.split()
                if len(p) >= 5:
                    ident = p[3]
                    name = p[4]
                    full = ".".join(scope + [name])
                    full2id[full] = ident
            elif line.startswith("$enddefinitions"):
                break

    id2names = {}
    for full in wanted:
        ident = full2id.get(full)
        if ident is not None:
            id2names.setdefault(ident, []).append(full)
    out = {full: [] for full in wanted}

    def record(ident, t, val):
        for full in id2names.get(ident, ()):
            out[full].append((t, val))

    t = 0
    with open(path, errors="ignore") as f:
        for line in f:
            if line.startswith("$enddefinitions"):
                break
        for line in f:
            line = line.strip()
            if not line:
                continue
            c = line[0]
            if c == "#":
                t = int(line[1:])
            elif c in "01xzXZ":
                record(line[1:], t, c.lower())
            elif c in "bB":
                p = line.split()
                if len(p) == 2 and p[1] in id2names:
                    val = p[0][1:].lower()
                    record(p[1], t, val)
    return out


def to_int(val):
    try:
        if any(ch in val for ch in "xz"):
            return None
        return int(val, 2)
    except Exception:
        return None


def state_at(trans, t, default="0"):
    v = default
    for tt, vv in trans:
        if tt <= t:
            v = vv
        else:
            break
    return v


def slice_trans(trans, t0, t1):
    """返回窗口内的 (时间, 值) 变化，含窗口起点的当前值。"""
    cur = state_at(trans, t0)
    res = [(t0, cur)]
    for tt, vv in trans:
        if t0 < tt < t1 and vv != cur:
            cur = vv
            res.append((tt, cur))
    return res


def draw_digital(ax, trans, t0, t1, y, h=0.7, color=C_DIG, lw=1.8, pulses=None):
    """画数字信号，y 为低电平基线，h 为高电平高度。"""
    segs = slice_trans(trans, t0, t1)
    xs = [s[0] / 1e6 for s in segs] + [t1 / 1e6]
    vals = [s[1] for s in segs] + [segs[-1][1]]
    ys = [y + h if v == "1" else y for v in vals]
    ax.plot(xs, ys, drawstyle="steps-post", color=color, lw=lw,
            solid_capstyle="butt", clip_on=False)


def draw_bus(ax, trans, t0, t1, y, h=0.8, fmt=None, color="#2f8f5b", min_len_us=0.0):
    """画总线：矩形段 + 边界线 + 中央文本。fmt(value_str)->text。"""
    segs = slice_trans(trans, t0, t1)
    segs.append((t1, segs[-1][1]))
    if fmt is None:
        fmt = lambda v: v
    merged = []
    for tt, vv in segs:
        if merged and merged[-1][1] == vv:
            continue
        merged.append([tt, vv])
    for i, (tt, vv) in enumerate(merged):
        tn = merged[i + 1][0] if i + 1 < len(merged) else t1
        if tn <= tt:
            continue
        a, b = tt / 1e6, tn / 1e6
        ax.plot([a, a, b, b], [y, y + h, y + h, y], color=color, lw=1.15)
        lab = fmt(vv)
        if lab and (tn - tt) / 1e6 >= min_len_us:
            ax.text((a + b) / 2, y + h / 2, lab, ha="center", va="center",
                    fontsize=8.2, color=C_TXT,
                    bbox=dict(boxstyle="round,pad=0.12", fc="white", ec="none", alpha=0.88))


# ----------------------------------------------------------------------
# 波形图：串口鼠标报文解析 (uart_tb)
# ----------------------------------------------------------------------
def fig_mouse_wave():
    fn = SYS / "uart_tb.vcd"
    names = [
        "uart_tb.ser_rx",
        "uart_tb.u_serial.rx_valid",
        "uart_tb.u_serial.rx_data",
        "uart_tb.u_serial.mouse_swallow",
        "uart_tb.u_serial.mouse_event",
        "uart_tb.u_serial.mouse_btn",
        "uart_tb.u_serial.mouse_dx",
        "uart_tb.u_serial.mouse_dy",
        "uart_tb.u_serial.key_push",
    ]
    v = read_vcd(fn, names)
    t0, t1 = 780_000_000, 1_335_000_000  # ps

    fig, ax = plt.subplots(figsize=(13.0, 7.4), dpi=160)
    fig.patch.set_facecolor(C_BG)
    ax.set_facecolor(C_BG)

    rows = [
        ("ser_rx", "ser_rx (UART 输入)"),
        ("rx_valid", "rx_valid"),
        ("rx_data", "rx_data"),
        ("mouse_swallow", "mouse_swallow"),
        ("mouse_event", "mouse_event"),
        ("mouse_btn", "mouse_btn"),
        ("mouse_dx", "mouse_dx"),
        ("mouse_dy", "mouse_dy"),
        ("key_push", "key_push"),
    ]
    keys = [
        "uart_tb.ser_rx", "uart_tb.u_serial.rx_valid", "uart_tb.u_serial.rx_data",
        "uart_tb.u_serial.mouse_swallow", "uart_tb.u_serial.mouse_event",
        "uart_tb.u_serial.mouse_btn", "uart_tb.u_serial.mouse_dx",
        "uart_tb.u_serial.mouse_dy", "uart_tb.u_serial.key_push",
    ]
    sig = dict(zip([r[0] for r in rows], [v[k] for k in keys]))
    n = len(rows)
    sp = 1.55
    row_y = {name: (n - 1 - i) * sp for i, (name, _) in enumerate(rows)}

    for t_us in range(800, 1340, 50):
        ax.axvline(t_us, color=C_GRID, lw=0.55, zorder=0)

    def sx9(s):
        x = to_int(s)
        if x is None:
            return s
        if x & 0x100:
            x -= 0x200
        return x

    draw_digital(ax, sig["ser_rx"], t0, t1, row_y["ser_rx"], 0.65, C_DIG)
    draw_digital(ax, sig["rx_valid"], t0, t1, row_y["rx_valid"], 0.65, C_DIG)
    draw_bus(ax, sig["rx_data"], t0, t1, row_y["rx_data"], 0.78,
             fmt=lambda s: (f"0x{to_int(s):02X}" if to_int(s) is not None else s),
             color=C_BUS, min_len_us=15)
    draw_digital(ax, sig["mouse_swallow"], t0, t1, row_y["mouse_swallow"], 0.65, C_DIG)
    draw_digital(ax, sig["mouse_event"], t0, t1, row_y["mouse_event"], 0.65, C_EVT)
    draw_bus(ax, sig["mouse_btn"], t0, t1, row_y["mouse_btn"], 0.75,
             fmt=lambda s: (f"0x{to_int(s):X}" if to_int(s) is not None else s),
             color=C_BUS, min_len_us=15)
    draw_bus(ax, sig["mouse_dx"], t0, t1, row_y["mouse_dx"], 0.78,
             fmt=lambda s: (f"{sx9(s)} (0x{to_int(s):03X})" if to_int(s) is not None else s),
             color=C_BUS, min_len_us=15)
    draw_bus(ax, sig["mouse_dy"], t0, t1, row_y["mouse_dy"], 0.78,
             fmt=lambda s: (f"{sx9(s)} (0x{to_int(s):03X})" if to_int(s) is not None else s),
             color=C_BUS, min_len_us=15)
    draw_digital(ax, sig["key_push"], t0, t1, row_y["key_push"], 0.65, C_DIG)

    ax.set_xlim(t0 / 1e6, t1 / 1e6)
    ax.set_ylim(-0.45, (n - 1) * sp + 2.05)
    for name, label in rows:
        ax.text(t0 / 1e6 - 2.0, row_y[name] + 0.35, label, ha="right", va="center",
                fontsize=9.4, color=C_TXT)

    bytes_info = [
        (791.40, 878.20, "1B", "ESC"),
        (878.20, 964.96, "5B", "["),
        (964.96, 1051.76, "4D", "M"),
        (1051.76, 1138.56, "01", "btn"),
        (1138.56, 1225.36, "FB", "dx=-5"),
        (1225.36, 1312.16, "05", "dy=+5"),
    ]
    top_y = row_y["ser_rx"] + 1.18
    for a, b, hx, note in bytes_info:
        ax.add_patch(Rectangle((a, top_y - 0.36), b - a, 0.58,
                               fc="#eaf2fb", ec=C_BUS, lw=0.8, alpha=0.95, zorder=2))
        ax.text((a + b) / 2, top_y - 0.07, f"{hx} {note}", ha="center", va="center",
                fontsize=8.2, color=C_TXT, zorder=3)

    # 标注放在行间空白处，避免覆盖波形
    ax.annotate("包头后置位 mouse_swallow\n屏蔽 01 FB 05 负载字节",
                xy=(1047.42, row_y["mouse_swallow"] + 0.65),
                xytext=(840, row_y["mouse_swallow"] + 0.98),
                fontsize=8.4, color="#8a4b08", va="center",
                arrowprops=dict(arrowstyle="->", color="#8a4b08", lw=1.0))
    ax.annotate("mouse_event 单周期脉冲\n输出 btn=1, dx=-5, dy=+5",
                xy=(1307.82, row_y["mouse_event"] + 0.65),
                xytext=(1035, row_y["mouse_event"] + 1.00),
                fontsize=8.4, color=C_EVT, va="center",
                arrowprops=dict(arrowstyle="->", color=C_EVT, lw=1.0))
    ax.text(1000, row_y["key_push"] + 0.95, "保持 0：鼠标负载不进入键盘通路",
            fontsize=8.4, color="#4a5a6a", va="center")

    ax.set_xlabel("仿真时间 (µs)", fontsize=10)
    ax.set_title("串口鼠标六字节报文解析（uart_tb 仿真）", fontsize=12.5, pad=10)
    ax.tick_params(axis="x", labelsize=9)
    ax.set_yticks([])
    for spn in ("top", "right", "left"):
        ax.spines[spn].set_visible(False)
    ax.spines["bottom"].set_color("#8892a0")
    ax.grid(axis="x", color=C_GRID, lw=0.5, alpha=0.7)
    ax.set_axisbelow(True)
    fig.subplots_adjust(left=0.17, right=0.99, top=0.92, bottom=0.10)
    out = ASSETS / "fig_mouse_wave.png"
    fig.savefig(out)
    plt.close(fig)
    print("wrote", out)


# ----------------------------------------------------------------------
# 波形图：鼠标寄存器累加 (sys_mmio_tb)
# ----------------------------------------------------------------------
def fig_mmio_wave():
    fn = SYS / "sys_mmio_tb.vcd"
    names = [
        "sys_mmio_tb.u_bus.mouse_event",
        "sys_mmio_tb.u_bus.mouse_btn_r",
        "sys_mmio_tb.u_bus.mouse_dx_r",
        "sys_mmio_tb.u_bus.mouse_dy_r",
        "sys_mmio_tb.u_bus.mouse_pend",
    ]
    v = read_vcd(fn, names)
    t0, t1 = 2_409_950_000, 2_410_540_000  # ps

    fig, ax = plt.subplots(figsize=(12.8, 5.4), dpi=160)
    fig.patch.set_facecolor(C_BG)
    ax.set_facecolor(C_BG)

    rows = [
        ("mouse_event", "mouse_event"),
        ("mouse_btn_r", "MOUSE_BTN"),
        ("mouse_dx_r", "MOUSE_DX"),
        ("mouse_dy_r", "MOUSE_DY"),
        ("mouse_pend", "MOUSE_ST"),
    ]
    sig = dict(zip([r[0] for r in rows], [v[k] for k in names]))
    n = len(rows)
    sp = 1.45
    row_y = {name: (n - 1 - i) * sp for i, (name, _) in enumerate(rows)}

    for t_us in [2410.0, 2410.1, 2410.2, 2410.3, 2410.4, 2410.5]:
        ax.axvline(t_us, color=C_GRID, lw=0.55, zorder=0)

    draw_digital(ax, sig["mouse_event"], t0, t1, row_y["mouse_event"], 0.65, C_EVT)
    draw_bus(ax, sig["mouse_btn_r"], t0, t1, row_y["mouse_btn_r"], 0.75,
             fmt=lambda s: (f"0b{int(to_int(s)):03b}" if to_int(s) is not None else s),
             color=C_BUS, min_len_us=0.02)
    def fmt16(s):
        x = to_int(s)
        if x is None:
            return s
        if x & 0x8000:
            x -= 0x10000
        return str(x)
    draw_bus(ax, sig["mouse_dx_r"], t0, t1, row_y["mouse_dx_r"], 0.78,
             fmt=fmt16, color=C_BUS, min_len_us=0.02)
    draw_bus(ax, sig["mouse_dy_r"], t0, t1, row_y["mouse_dy_r"], 0.78,
             fmt=fmt16, color=C_BUS, min_len_us=0.02)
    draw_digital(ax, sig["mouse_pend"], t0, t1, row_y["mouse_pend"], 0.65, C_DIG)

    ax.set_xlim(t0 / 1e6, t1 / 1e6)
    ax.set_ylim(-0.45, (n - 1) * sp + 2.15)
    for name, label in rows:
        ax.text(t0 / 1e6 - 0.006, row_y[name] + 0.36, label, ha="right", va="center",
                fontsize=9.4, color=C_TXT)

    ax.annotate("第 1 个事件：btn=1, dx=+5, dy=-3\n写入寄存器，待处理位置 1",
                xy=(2410.02, row_y["mouse_event"] + 0.65),
                xytext=(2409.956, row_y["mouse_event"] + 1.15),
                fontsize=8.0, color=C_EVT, va="center",
                arrowprops=dict(arrowstyle="->", color=C_EVT, lw=1.0))
    ax.annotate("第 2 个事件：btn=2, dx=+2, dy=+4\n未应答时累加为 dx=+7, dy=+1",
                xy=(2410.455, row_y["mouse_event"] + 0.65),
                xytext=(2410.205, row_y["mouse_event"] + 1.15),
                fontsize=8.0, color="#8a4b08", va="center",
                arrowprops=dict(arrowstyle="->", color="#8a4b08", lw=1.0))
    ax.annotate("MOUSE_ST 保持 1，等待 MOUSE_ACK",
                xy=(2410.15, row_y["mouse_pend"] + 0.65),
                xytext=(2409.956, row_y["mouse_pend"] + 0.94),
                fontsize=8.3, color=C_DIG, va="center",
                arrowprops=dict(arrowstyle="->", color=C_DIG, lw=1.0))

    ax.set_xticks([2410.0, 2410.1, 2410.2, 2410.3, 2410.4, 2410.5])
    ax.set_xticklabels(["2410.0", "2410.1", "2410.2", "2410.3", "2410.4", "2410.5"])
    ax.set_xlabel("仿真时间 (µs)", fontsize=10)
    ax.set_title("鼠标寄存器事件累加与待处理位（sys_mmio_tb 仿真）", fontsize=12.5, pad=10)
    ax.tick_params(axis="x", labelsize=9)
    ax.set_yticks([])
    for spn in ("top", "right", "left"):
        ax.spines[spn].set_visible(False)
    ax.spines["bottom"].set_color("#8892a0")
    ax.grid(axis="x", color=C_GRID, lw=0.5, alpha=0.7)
    ax.set_axisbelow(True)
    fig.subplots_adjust(left=0.16, right=0.99, top=0.89, bottom=0.13)
    out = ASSETS / "exp1_simulation.png"
    fig.savefig(out)
    plt.close(fig)
    print("wrote", out)


# ----------------------------------------------------------------------
# 框图绘制工具
# ----------------------------------------------------------------------
def box(ax, x, y, w, h, text, fc=C_BOX, ec=C_EDGE, fs=9.5, bold=False, lw=1.2):
    p = FancyBboxPatch((x, y), w, h, boxstyle="round,pad=0.25,rounding_size=1.2",
                       fc=fc, ec=ec, lw=lw, zorder=2)
    ax.add_patch(p)
    ax.text(x + w / 2, y + h / 2, text, ha="center", va="center", fontsize=fs,
            color=C_TXT, fontweight="bold" if bold else "normal", zorder=3,
            linespacing=1.35)


def arrow(ax, p1, p2, color=C_EDGE, lw=1.3, style="-|>", dashed=False, rad=0.0, label=None, fs=8):
    a = FancyArrowPatch(p1, p2, arrowstyle=style, mutation_scale=12,
                        color=color, lw=lw, connectionstyle=f"arc3,rad={rad}",
                        linestyle="--" if dashed else "-", zorder=1)
    ax.add_patch(a)
    if label:
        mx, my = (p1[0] + p2[0]) / 2, (p1[1] + p2[1]) / 2
        ax.text(mx, my + 1.1, label, ha="center", va="bottom", fontsize=fs, color=color)


# ----------------------------------------------------------------------
# 图：系统总体结构
# ----------------------------------------------------------------------
def fig_system():
    fig, ax = plt.subplots(figsize=(14, 8.2), dpi=160)
    fig.patch.set_facecolor(C_BG)
    ax.set_facecolor(C_BG)
    ax.set_xlim(0, 122)
    ax.set_ylim(0, 78)
    ax.axis("off")

    ax.add_patch(Rectangle((27, 2.0), 93.5, 63.0, fc="#fbfcfd", ec="#8a97a5",
                           lw=1.0, ls="--", zorder=0))
    ax.text(29, 63.5, "Nexys A7-100T / sys_top", fontsize=10, color="#4b5b6b",
            fontweight="bold")

    # PC / UART
    box(ax, 2, 47, 21, 13, "PC 主机\nserial_mouse.py\n鼠标读取与报文封装", fc=C_BOX3, fs=8.6)
    box(ax, 31, 47, 19, 13, "J6 USB-UART\n115200 8N1\nFT2232 串口通道", fc=C_BOX3, fs=8.6)
    arrow(ax, (23, 53.5), (31, 53.5), label="六字节报文")

    box(ax, 55, 49, 14, 11, "uart_rx\n25MHz\n多数表决采样", fc=C_BOX, fs=8.5)
    arrow(ax, (50, 53.5), (55, 53.5))
    box(ax, 74, 55, 20, 10, "uart_mouse\n识别 1B 5B 4D 包头", fc=C_BOX2, fs=8.4)
    box(ax, 74, 43, 20, 10, "uart_keymap\n字符 → 键盘控制码", fc=C_BOX, fs=8.4)
    arrow(ax, (63, 55.5), (74, 60), rad=-0.08)
    arrow(ax, (63, 53), (74, 48), rad=0.08)
    box(ax, 99, 54, 18, 12, "鼠标寄存器\nMOUSE_DX/DY\nBTN/ST/ACK", fc=C_BOX2, fs=8.4)
    arrow(ax, (94, 60), (99, 60), label="鼠标事件")

    # CPU / bus / memory
    box(ax, 8, 29, 23, 12, "64KB 指令 BRAM\n64KB 数据 BRAM", fc=C_BOX, fs=8.4)
    box(ax, 39, 26, 25, 12, "RV32IM CPU (rv32ip)\n25MHz 五段流水 / CSR / M 扩展", fc=C_BOX3, fs=8.4)
    arrow(ax, (39, 35.5), (31, 35.5))
    arrow(ax, (31, 31.5), (39, 31.5))
    ax.text(35, 38.6, "指令/数据", ha="center", va="bottom", fontsize=7.8, color=C_EDGE)

    box(ax, 72, 28, 24, 13, "sys_bus\n地址译码 / 键盘 FIFO\nMMIO 寄存器 / PIC", fc=C_BOX, fs=8.3)
    arrow(ax, (64, 33), (72, 34.5), label="MMIO 总线", fs=7.8)
    # uart_keymap -> sys_bus
    arrow(ax, (84, 43), (84, 41))
    # mouse regs <-> sys_bus
    arrow(ax, (99, 59), (94, 41), color=C_EVT, rad=-0.05)
    arrow(ax, (89, 41), (99, 56), color="#7f8c8d", dashed=True, rad=0.05)
    ax.text(95.8, 47.3, "MMIO 读写\nPending / IRQ", ha="left", va="center",
            fontsize=7.4, color=C_EVT,
            bbox=dict(boxstyle="round,pad=0.2", fc="white", ec="none", alpha=0.85))

    # GPU / VGA
    box(ax, 64, 11, 16, 10, "GPU 命令 FIFO\n16 项异步\nGray 码指针", fc=C_BOX, fs=8.3)
    arrow(ax, (78, 28), (72, 21), label="MMIO 写", fs=7.8)
    box(ax, 83, 11, 16, 10, "GPU 固定管线\n顶点/裁剪/setup\n光栅/片元", fc=C_BOX2, fs=8.3)
    arrow(ax, (80, 16), (83, 16))
    box(ax, 102, 11, 16, 10, "双缓冲帧缓冲\n320×240 RGB444\n+ 深度缓冲", fc=C_BOX2, fs=8.2)
    arrow(ax, (99, 16), (102, 16))
    ax.text(100.5, 18.0, "写后台页", ha="center", va="bottom", fontsize=7.2, color=C_EDGE)

    box(ax, 102, 2.3, 16, 7.2, "扫描输出 / 2× 放大\nVGA 640×480 时序", fc=C_BOX, fs=7.9)
    arrow(ax, (110, 11), (110, 9.5))
    ax.text(108.8, 10.25, "PRESENT / VSYNC", ha="right", va="center", fontsize=7.0, color=C_EVT)
    box(ax, 84, 2.3, 12, 7.2, "VGA 接口\n640×480", fc=C_BOX3, fs=8.0)
    arrow(ax, (102, 5.9), (96, 5.9))

    ax.text(40, 23.8, "CPU 25MHz", fontsize=7.8, color="#5d6d7e", style="italic")
    ax.text(64, 9.4, "GPU 100MHz", fontsize=7.8, color="#5d6d7e", style="italic")
    ax.text(119.5, 1.1, "像素时钟 pclk 25MHz", fontsize=7.5, color="#5d6d7e", style="italic", ha="right")

    ax.text(2, 31, "主机下发\n六字节鼠标包\n\n命令行终端与\n鼠标事件并存", fontsize=8.3,
            color="#4b5b6b", va="top", linespacing=1.5,
            bbox=dict(boxstyle="round,pad=0.45", fc="#f7f9fb", ec="#c5cfd9", lw=0.8))
    ax.text(2, 13, "字符层 / 2D 图形层\n与 GPU 画面叠加\n由 sys_video 合成", fontsize=8.3,
            color="#4b5b6b", va="top", linespacing=1.5,
            bbox=dict(boxstyle="round,pad=0.45", fc="#f7f9fb", ec="#c5cfd9", lw=0.8))

    ax.set_title("系统总体结构：串口鼠标 → CPU → GPU → VGA", fontsize=13.5, pad=8)
    fig.tight_layout(pad=0.5)
    out = ASSETS / "fig_system.png"
    fig.savefig(out)
    plt.close(fig)
    print("wrote", out)


# ----------------------------------------------------------------------
# 图：GPU 管线与存储
# ----------------------------------------------------------------------
def fig_gpu_pipeline():
    fig, ax = plt.subplots(figsize=(13.5, 8.2), dpi=160)
    fig.patch.set_facecolor(C_BG)
    ax.set_facecolor(C_BG)
    ax.set_xlim(0, 122)
    ax.set_ylim(0, 86)
    ax.axis("off")

    # 100MHz 渲染域
    ax.add_patch(Rectangle((0.5, 36.5), 118.5, 47.0, fc="none", ec="#8a97a5",
                           lw=0.9, ls="--", zorder=0))
    ax.text(1.8, 81.8, "GPU 渲染时钟域 100MHz（命令消费、顶点处理、裁剪、光栅化、片元写回）",
            fontsize=8.5, color="#4b5b6b")

    # Row 1
    box(ax, 2, 65, 18, 14, "命令 FIFO\n16 项异步\nGray 码指针\nCPU 25→100MHz", fc=C_BOX3, fs=8.4)
    box(ax, 25, 65, 22, 14, "gpu_xform\nMVP 矩阵乘法\nQ16.16 / 4 行并行\n48 拍除法求 1/W", fc=C_BOX, fs=8.3)
    box(ax, 52, 65, 23, 14, "近平面裁剪\nW ≥ 4096 (1/16)\nSutherland-Hodgman\n1→1 或 4→2 三角形", fc=C_BOX, fs=8.2)
    box(ax, 80, 65, 22, 14, "Setup\n背面剔除 / 包围盒\n属性梯度 ∂x, ∂y\n56 位并行除法", fc=C_BOX, fs=8.2)
    arrow(ax, (20, 72), (25, 72))
    arrow(ax, (47, 72), (52, 72))
    arrow(ax, (75, 72), (80, 72))
    arrow(ax, (91, 65), (91, 53))

    # Row 2 (right -> left)
    box(ax, 80, 39, 22, 14, "光栅化\n边函数增量 / 包围盒\n8 位深度比较\n像素级透视除法", fc=C_BOX, fs=8.2)
    box(ax, 52, 39, 23, 14, "片元处理\n透视校正 u, v, B\nRGB565 光照 / 纹理 / 雾\n3×24/16 并行除法", fc=C_BOX, fs=8.1)
    box(ax, 2, 39, 42, 14, "双缓冲帧缓冲 + 深度缓冲\n前后两页：320×240 RGB444 × 2\n深度：320×240 × 8 位\n共 53 个 RAMB36E1", fc=C_BOX2, fs=8.3)
    arrow(ax, (80, 46), (75, 46))
    arrow(ax, (52, 46), (44, 46), label="片元写后页")

    # 存储体
    box(ax, 52, 55.0, 23, 7.5, "顶点 ROM 995 / 三角形 ROM 1904", fc=C_BOX3, fs=7.6)
    arrow(ax, (58, 62.5), (40, 65), dashed=True)
    box(ax, 25, 55.0, 22, 7.5, "纹理 ROM 256×256 RGB332\n棋盘格最近邻采样", fc=C_BOX3, fs=7.6)
    arrow(ax, (42, 55.0), (56, 53.0), dashed=True)

    # 像素时钟域 Row 3
    ax.add_patch(Rectangle((0.5, 4.5), 82.0, 23.0, fc="none", ec="#8a97a5",
                           lw=0.9, ls="--", zorder=0))
    ax.text(1.8, 26.2, "VGA 像素时钟域 25MHz（前台页扫描、2× 放大、字符层叠加）",
            fontsize=8.5, color="#4b5b6b")

    box(ax, 2, 8, 38, 14, "VGA 扫描输出\n640×480 60Hz / 25MHz pclk\n2× 最近邻放大\n字符层白色叠加", fc=C_BOX, fs=8.3)
    arrow(ax, (21, 39), (21, 22), label="前台页")
    box(ax, 46, 8, 32, 14, "VGA 显示器\n640×480 60fps\n320×240 内部渲染画面", fc=C_BOX3, fs=8.5)
    arrow(ax, (40, 15), (46, 15))

    # PRESENT 在命令序列中运行，等待 VSYNC 后交换前后台页
    box(ax, 89, 8, 29, 14, "PRESENT 命令\n锁存统计\n等待 VSYNC 上升沿交换 A/B\n交换完成后再放行 FENCE", fc=C_BOX3, fs=8.1)
    # 折线箭头：PRESENT -> 双缓冲帧缓冲
    ax.plot([103.5, 103.5, 10, 10], [22, 32.5, 32.5, 39], color=C_EVT, lw=1.4, zorder=1)
    ax.annotate("", xy=(10, 39), xytext=(10, 36),
                arrowprops=dict(arrowstyle="-|>", color=C_EVT, lw=1.4, mutation_scale=12))
    ax.text(60, 33.4, "VSYNC 上升沿交换前后台页", ha="center", va="bottom",
            fontsize=8.0, color=C_EVT)

    ax.set_title("GPU 固定渲染管线与存储体划分", fontsize=13.5, pad=6)
    fig.tight_layout(pad=0.5)
    out = ASSETS / "fig_gpu_pipeline.png"
    fig.savefig(out)
    plt.close(fig)
    print("wrote", out)


# ----------------------------------------------------------------------
# 图：双缓冲时序
# ----------------------------------------------------------------------
def fig_double_buffer():
    fig, ax = plt.subplots(figsize=(12.8, 5.6), dpi=160)
    fig.patch.set_facecolor(C_BG)
    ax.set_facecolor(C_BG)
    ax.set_xlim(-0.5, 35.5)
    ax.set_ylim(-0.6, 5.4)
    ax.axis("off")

    y_vsync = 4.45
    y_scan = 3.35
    y_render = 2.05
    y_present = 0.95
    frame = 16.7

    # 网格/时间轴
    for t in [0, frame, 2 * frame]:
        ax.axvline(t, color="#c8d0d9", lw=0.8, ls=":")
    for t in [0, 5, 10, 15, 20, 25, 30, 35]:
        ax.text(t, -0.18, f"{t}", ha="center", va="top", fontsize=8.5, color="#5d6d7e")
    ax.text(35.3, -0.18, "ms", ha="left", va="top", fontsize=8.5, color="#5d6d7e")

    # VSYNC
    ax.text(-0.8, y_vsync + 0.28, "VSYNC", ha="right", va="center", fontsize=9.5)
    ax.plot([0, 35.4], [y_vsync, y_vsync], color="#9aa6b2", lw=0.8)
    for t in [0, frame, 2 * frame]:
        ax.plot([t, t, t + 0.45, t + 0.45], [y_vsync, y_vsync + 0.5, y_vsync + 0.5, y_vsync],
                color=C_DIG, lw=1.8)
        ax.text(t, y_vsync + 0.62, "上升沿", ha="center", va="bottom", fontsize=7.8, color=C_DIG)

    # 前台扫描
    ax.text(-0.8, y_scan + 0.28, "VGA 扫描\n前台页", ha="right", va="center", fontsize=9.0)
    scan_segs = [(0, frame, "前台页 A", C_BOX),
                 (frame, 2 * frame, "前台页 B", C_BOX2),
                 (2 * frame, 35.4, "前台页 A", C_BOX)]
    for a, b, lab, col in scan_segs:
        ax.add_patch(Rectangle((a, y_scan), b - a, 0.58, fc=col, ec="#6b7a89", lw=1.0))
        ax.text((a + b) / 2, y_scan + 0.29, lab, ha="center", va="center", fontsize=8.8)

    # GPU 渲染
    ax.text(-0.8, y_render + 0.42, "GPU 渲染\n后台页", ha="right", va="center", fontsize=9.0)
    renders = [
        (0.4, 0.4 + 11.9, "帧 N：渲染后台页 B  ≈11.9ms", C_BOX2),
        (frame + 0.3, frame + 0.3 + 11.9, "帧 N+1：渲染后台页 A  ≈11.9ms", C_BOX),
        (2 * frame + 0.3, 2 * frame + 0.3 + 11.9, "帧 N+2：渲染后台页 B", C_BOX2),
    ]
    for a, b, lab, col in renders:
        ax.add_patch(Rectangle((a, y_render), min(b, 35.4) - a, 0.66, fc=col, ec="#2f7d52", lw=1.1))
        if a < 32:
            ax.text((a + min(b, 35.4)) / 2, y_render + 0.33, lab, ha="center", va="center", fontsize=8.0)
    # 等待 PRESENT 空格
    for a, b in [(0.4 + 11.9, frame), (frame + 0.3 + 11.9, 2 * frame),
                 (2 * frame + 0.3 + 11.9, 35.4)]:
        if b > a:
            ax.add_patch(Rectangle((a, y_render), b - a, 0.66, fc="#f4f4f4",
                                   ec="#b0b8c2", lw=0.9, hatch="///"))
            ax.text((a + b) / 2, y_render + 0.33, "空闲", ha="center", va="center",
                    fontsize=7.8, color="#5d6d7e")

    # PRESENT
    ax.text(-0.8, y_present + 0.28, "PRESENT", ha="right", va="center", fontsize=9.5)
    ax.plot([0, 35.4], [y_present, y_present], color="#9aa6b2", lw=0.8)
    for idx, t in enumerate([frame, 2 * frame]):
        ax.annotate("", xy=(t, y_present + 0.02), xytext=(t, y_render - 0.05),
                    arrowprops=dict(arrowstyle="->", color=C_EVT, lw=1.6))
        if idx == 0:
            ax.text(t + 0.35, y_present + 0.22,
                    "等待 VSYNC 后交换 A/B\nFENCE 在交换后放行",
                    ha="left", va="bottom", fontsize=7.7, color=C_EVT)
        else:
            ax.text(t - 0.35, y_present + 0.22,
                    "等待 VSYNC 后交换 A/B\nFENCE 在交换后放行",
                    ha="right", va="bottom", fontsize=7.7, color=C_EVT)

    ax.text(-0.8, 0.1, "帧预算 16.7ms；渲染 11.9ms < 16.7ms，前后台并行，画面连续无撕裂",
            fontsize=8.8, color="#4b5b6b", ha="left", va="bottom")

    ax.set_title("双缓冲帧缓冲、PRESENT 翻页与 VGA 扫描时序", fontsize=13.5, pad=8)
    fig.subplots_adjust(left=0.14, right=0.99, top=0.90, bottom=0.06)
    out = ASSETS / "fig_double_buffer.png"
    fig.savefig(out)
    plt.close(fig)
    print("wrote", out)


# ----------------------------------------------------------------------
# 图：综合层次与资源利用
# ----------------------------------------------------------------------
def fig_schematic():
    fig = plt.figure(figsize=(13.5, 7.2), dpi=160)
    fig.patch.set_facecolor(C_BG)
    gs = fig.add_gridspec(1, 2, width_ratios=[1.15, 1.0], wspace=0.08)

    # 左侧：系统层次
    ax = fig.add_subplot(gs[0, 0])
    ax.set_xlim(0, 100)
    ax.set_ylim(0, 100)
    ax.axis("off")
    ax.set_facecolor(C_BG)
    box(ax, 30, 84, 40, 10, "sys_top\nNexys A7-100T 顶层", fc=C_BOX3, fs=10, bold=True)

    mods = [
        ("u_serial\nsys_serial", 3, 62),
        ("u_cpu\nrv32ip", 27, 62),
        ("u_bus\nsys_bus", 51, 62),
        ("u_video\nsys_video", 75, 62),
        ("u_imem\nsys_imem", 3, 38),
        ("u_gpu\nsys_gpu", 27, 38),
        ("u_audio\nsys_audio", 51, 38),
        ("u_ps2\nps2_ascii", 75, 38),
        ("u_bufg_cpu\nBUFG", 3, 14),
        ("u_tick\ntick_ms", 27, 14),
        ("u_seg7\nseg7", 51, 14),
        ("u_bufg_pclk\nBUFG", 75, 14),
    ]
    for text, x, y in mods:
        box(ax, x, y, 21, 10, text, fc=C_BOX, fs=8.5)
        # 连线到顶层底部或垂直干线
        ax.plot([x + 10.5, x + 10.5], [y + 10, 76 if y < 60 else 76],
                color="#b5c0cc", lw=0.9, zorder=0)
    ax.plot([3 + 10.5, 75 + 10.5], [76, 76], color="#b5c0cc", lw=0.9, zorder=0)
    ax.plot([50, 50], [76, 84], color="#b5c0cc", lw=0.9, zorder=0)
    ax.text(0, 97, "系统 RTL 层次（顶层实例）", fontsize=11.5, color=C_TXT, va="top")
    ax.text(0, 3, "数据来自 sys_top.v；综合后模块层次按实际网表展开", fontsize=8, color="#5d6d7e")

    # 右侧：资源利用率
    ax2 = fig.add_subplot(gs[0, 1])
    ax2.set_facecolor(C_BG)
    items = [
        ("LUT", 44.38, "28139 / 63400"),
        ("LUT as Memory", 68.32, "12980 / 19000"),
        ("寄存器", 8.16, "10350 / 126800"),
        ("Block RAM Tile", 97.41, "131.5 / 135"),
        ("DSP", 22.50, "54 / 240"),
    ]
    names = [x[0] for x in items]
    vals = [x[1] for x in items]
    labels = [x[2] for x in items]
    y = list(range(len(items)))[::-1]
    colors = ["#3b7dd8", "#3b7dd8", "#3b7dd8", "#c0392b", "#2f8f5b"]
    ax2.barh(y, vals, height=0.48, color=colors, alpha=0.88, edgecolor="#31424f", lw=0.6)
    for yi, val, lab in zip(y, vals, labels):
        ax2.text(val + 1.5, yi, f"{val:.2f}%  ({lab})", va="center", ha="left",
                 fontsize=8.8, color=C_TXT)
    ax2.set_yticks(y)
    ax2.set_yticklabels(names, fontsize=9.5)
    ax2.set_xlim(0, 128)
    ax2.set_xticks([0, 20, 40, 60, 80, 100])
    ax2.set_xticklabels(["0", "20%", "40%", "60%", "80%", "100%"], fontsize=8.5)
    ax2.xaxis.grid(True, color=C_GRID, lw=0.6)
    ax2.set_axisbelow(True)
    for s in ("top", "right", "left"):
        ax2.spines[s].set_visible(False)
    ax2.spines["bottom"].set_color("#8892a0")
    ax2.set_title("综合后资源占用（XC7A100T-1）", fontsize=11.5, pad=8)
    ax2.text(0.0, -0.29,
             "时序：WNS = +0.172 ns，WHS = +0.053 ns，TNS = 0，0 Errors\n"
             "Vivado 2022.1，布局 ExtraTimingOpt，布线 Explore",
             transform=ax2.transAxes, fontsize=8.5, color="#4b5b6b", va="top")

    fig.suptitle("系统综合层次与资源利用", fontsize=13.5, y=0.98)
    fig.subplots_adjust(left=0.04, right=0.97, top=0.86, bottom=0.15)
    out = ASSETS / "exp1_schematic.png"
    fig.savefig(out)
    plt.close(fig)
    print("wrote", out)


def main():
    fig_mouse_wave()
    fig_mmio_wave()
    fig_system()
    fig_gpu_pipeline()
    fig_double_buffer()
    fig_schematic()


if __name__ == "__main__":
    main()
