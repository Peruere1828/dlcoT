#!/usr/bin/env python3
"""serial_mouse.py : 把主机鼠标的移动转成串口鼠标报文, 送给 FPGA 上的系统

FPGA 的串口鼠标协议固定 6 字节:

    0x1B 0x5B 0x4D btn dx dy

btn 是位图, bit0 左键, bit1 右键, bit2 中键; dx、dy 是 8 位补码增量,
dy 为正表示向下. 硬件解析这 6 个字节后就从键盘 FIFO 的输入流里把它们吃掉,
所以鼠标报文不会出现在命令行里.

事件来源默认是 Linux 的 /dev/input/mice, 每次 3 字节: 按键、dx、dy,
dy 按 Linux 的约定正数表示向上, 脚本默认把它翻成屏幕的向下为正, 需要
保留 Linux 方向时加 --invert-y. 连续的小幅移动按 2ms 一次发出, 不再攒到
10ms 才发, 否则 60Hz 游戏会看到一批一批的位移, 显得卡顿; 按键状态变化时
立即补发一个报文.

Windows 用光标位置轮询, 不依赖 /dev/input/mice:
    python tools\\serial_mouse.py --port COM6
    python tools\\serial_mouse.py --port COM6 --scale 2

用法:
    python3 tools/serial_mouse.py --port /dev/ttyUSB0
    python3 tools/serial_mouse.py --port /dev/ttyUSB0 --scale 2 --invert-y
    python3 tools/serial_mouse.py --port /dev/ttyUSB0 --dry-run
    python3 tools/serial_mouse.py --selftest

--selftest 不需要串口和鼠标设备, 只用固定的事件表检查编码结果.
"""

import argparse
import os
import select
import struct
import sys
import time

HEAD = b"\x1b[M"
DELTA_MIN = -128
DELTA_MAX = 127
IDLE_FLUSH = 0.002          # 没有新事件时最多积压 2ms 就发出去
READ_CHUNK = 3 * 64


def encode(btn, dx, dy):
    """拼一个 6 字节报文, 增量为 0 时也要发, 表示按键状态."""
    btn &= 0x07
    dx = max(DELTA_MIN, min(DELTA_MAX, int(dx)))
    dy = max(DELTA_MIN, min(DELTA_MAX, int(dy)))
    return HEAD + bytes((btn, dx & 0xFF, dy & 0xFF))


class Packetizer:
    """把相对移动事件合并成报文. push/flush 返回要发送的报文列表."""

    def __init__(self, scale=1.0, invert_y=False):
        self.scale = float(scale)
        self.invert_y = bool(invert_y)
        self.btn = 0
        self.ax = 0.0
        self.ay = 0.0
        self.dirty = False      # 有还没发出去的增量

    def _convert(self, dx, dy):
        ax = dx * self.scale
        ay = -dy * self.scale          # Linux 向上为正, 协议向下为正
        if self.invert_y:
            ay = -ay
        return ax, ay

    def _take(self):
        """取出当前累积量并清空, 返回一个报文."""
        dx = int(round(self.ax))
        dy = int(round(self.ay))
        self.ax = 0.0
        self.ay = 0.0
        self.dirty = False
        return encode(self.btn, dx, dy)

    def push(self, btn, dx, dy):
        btn &= 0x07
        out = []

        ax, ay = self._convert(dx, dy)

        # 按键状态变了: 先把旧按键下累积的移动发出去, 新按键跟这次的增量一起发
        if (btn != self.btn) and self.dirty:
            out.append(self._take())
        if btn != self.btn:
            self.btn = btn
            self.dirty = True       # 按键状态本身也要报一次

        self.ax += ax
        self.ay += ay
        if (ax != 0.0) or (ay != 0.0):
            self.dirty = True

        # 超出报文范围就先发, 剩下的丢掉, 不让增量无限堆积
        if (abs(self.ax) > DELTA_MAX) or (abs(self.ay) > DELTA_MAX):
            out.append(self._take())

        return out

    def flush(self):
        if not self.dirty:
            return []
        return [self._take()]


# ----------------------------------------------------------------------
# 自检: 固定的事件表 -> 固定的字节流
# ----------------------------------------------------------------------

def selftest():
    cases = [
        ("single move", [(0, 5, -5)], {}, b"\x1b[M\x00\x05\x05"),
        ("button down", [(1, 0, 0)], {}, b"\x1b[M\x01\x00\x00"),
        ("clamp high", [(0, 300, 0)], {}, b"\x1b[M\x00\x7f\x00"),
        ("clamp low", [(0, -300, 0)], {}, b"\x1b[M\x00\x80\x00"),
        ("coalesce", [(0, 3, 4), (0, 5, 6)], {}, b"\x1b[M\x00\x08\xf6"),
        ("button change", [(0, 3, 0), (1, 2, 0)], {},
         b"\x1b[M\x00\x03\x00\x1b[M\x01\x02\x00"),
        ("scale", [(0, 10, -10)], {"scale": 2.0}, b"\x1b[M\x00\x14\x14"),
        ("invert y", [(0, 4, 6)], {"invert_y": True}, b"\x1b[M\x00\x04\x06"),
        ("scale clamp", [(0, 20, 0)], {"scale": 10.0}, b"\x1b[M\x00\x7f\x00"),
        ("button mask", [(0xFF, 0, 0)], {}, b"\x1b[M\x07\x00\x00"),
        ("no event", [], {}, b""),
    ]

    bad = 0
    for name, events, opts, want in cases:
        pk = Packetizer(**opts)
        got = b""
        for btn, dx, dy in events:
            got += b"".join(pk.push(btn, dx, dy))
        got += b"".join(pk.flush())
        if got != want:
            bad += 1
            print("SELFTEST FAILED: %s: got %s, want %s"
                  % (name, got.hex(" "), want.hex(" ")))

    if bad:
        print("SELFTEST FAILED: %d case(s)" % bad)
        return 1

    print("SELFTEST PASSED")
    return 0


# ----------------------------------------------------------------------
# 正式运行: /dev/input/mice -> 串口
# ----------------------------------------------------------------------

def emit(pkt, args, ser):
    if args.dry_run or ser is None:
        print(" ".join("%02X" % b for b in pkt))
    else:
        ser.write(pkt)


def run_windows(args, ser, pk):
    """Windows: 用 GetCursorPos 轮询相对位移, 用 GetAsyncKeyState 取按键.

    先取绝对坐标再和上一次相减, 把 y 轴翻成向上为正, 再交给 Packetizer.
    串口终端和鼠标脚本不能同时占用同一个 COM 口, 玩鼠标时先关掉终端.
    """
    import ctypes
    from ctypes import wintypes

    user32 = ctypes.windll.user32

    class POINT(ctypes.Structure):
        _fields_ = [("x", wintypes.LONG), ("y", wintypes.LONG)]

    pt = POINT()
    if not user32.GetCursorPos(ctypes.byref(pt)):
        print("serial_mouse: GetCursorPos 失败", file=sys.stderr)
        return 1

    last_x, last_y = pt.x, pt.y
    print("serial_mouse: Windows 光标 -> %s%s @115200, scale=%g%s"
          % (args.port, " (dry run)" if args.dry_run else "",
             args.scale, ", invert-y" if args.invert_y else ""))

    try:
        ctypes.windll.winmm.timeBeginPeriod(1)
    except Exception:
        pass

    try:
        while True:
            time.sleep(0.002)
            if not user32.GetCursorPos(ctypes.byref(pt)):
                continue
            dx = pt.x - last_x
            dy = last_y - pt.y          # Windows 向下为正, 翻成向上为正
            last_x, last_y = pt.x, pt.y

            btn = 0
            if int(user32.GetAsyncKeyState(0x01)) & 0x8000:
                btn |= 1                     # 左键
            if int(user32.GetAsyncKeyState(0x02)) & 0x8000:
                btn |= 2                     # 右键
            if int(user32.GetAsyncKeyState(0x04)) & 0x8000:
                btn |= 4                     # 中键

            if (dx != 0) or (dy != 0) or (btn != pk.btn):
                for pkt in pk.push(btn, dx, dy):
                    emit(pkt, args, ser)
            # 每 2ms 把累计位移发出去, 不再等 10ms 空闲, 减少输入延迟
            for pkt in pk.flush():
                emit(pkt, args, ser)
    except KeyboardInterrupt:
        pass
    finally:
        try:
            ctypes.windll.winmm.timeEndPeriod(1)
        except Exception:
            pass

    return 0


def run(args):
    if args.scale <= 0.0:
        print("serial_mouse: --scale 必须大于 0", file=sys.stderr)
        return 1
    if (not args.port) and (not args.dry_run):
        print("serial_mouse: 需要 --port, 例如 --port /dev/ttyUSB0", file=sys.stderr)
        return 1

    ser = None
    if not args.dry_run:
        try:
            import serial
        except ImportError:
            print("serial_mouse: 需要 pyserial: pip install pyserial", file=sys.stderr)
            return 1
        try:
            ser = serial.Serial(args.port, 115200, timeout=0)
        except Exception as exc:
            print("serial_mouse: 打不开 %s: %s" % (args.port, exc), file=sys.stderr)
            print("serial_mouse: 串口终端可能还占着这个口, 先关闭终端再试",
                  file=sys.stderr)
            return 1

    pk = Packetizer(scale=args.scale, invert_y=args.invert_y)

    backend = args.backend
    if backend == "auto":
        backend = "windows" if os.name == "nt" else "linux"
    if (backend == "windows") and (os.name != "nt"):
        print("serial_mouse: --backend windows 只能在 Windows 上运行",
              file=sys.stderr)
        if ser is not None:
            ser.close()
        return 1
    if backend == "windows":
        try:
            return run_windows(args, ser, pk)
        finally:
            if ser is not None:
                ser.close()

    try:
        fd = os.open(args.device, os.O_RDONLY | os.O_NONBLOCK)
    except OSError as exc:
        print("serial_mouse: 打不开 %s: %s" % (args.device, exc), file=sys.stderr)
        if ser is not None:
            ser.close()
        return 1

    print("serial_mouse: %s -> %s%s @115200, scale=%g%s"
          % (args.device, args.port, " (dry run)" if args.dry_run else "",
             args.scale, ", invert-y" if args.invert_y else ""))

    leftover = b""

    try:
        while True:
            ready, _, _ = select.select([fd], [], [], IDLE_FLUSH)
            if ready:
                data = leftover + os.read(fd, READ_CHUNK)
                n = len(data) - len(data) % 3
                leftover = data[n:]
                for i in range(0, n, 3):
                    btn, dx, dy = struct.unpack("bbb", data[i:i + 3])
                    for pkt in pk.push(btn, dx, dy):
                        emit(pkt, args, ser)
                # 每读一批就发出去, 不等到空闲, 否则 60Hz 游戏会看到
                # 一串按 10ms 分批的位移.
                for pkt in pk.flush():
                    emit(pkt, args, ser)
            else:
                for pkt in pk.flush():
                    emit(pkt, args, ser)
    except KeyboardInterrupt:
        pass
    finally:
        os.close(fd)
        if ser is not None:
            ser.close()

    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="把主机鼠标转成 FPGA 串口鼠标报文 1B 5B 4D btn dx dy")
    ap.add_argument("--port", help="串口设备, 例如 /dev/ttyUSB0 或 COM3")
    ap.add_argument("--backend", choices=["auto", "linux", "windows"],
                    default="auto",
                    help="事件来源: Linux /dev/input/mice 或 Windows 光标轮询, 默认自动")
    ap.add_argument("--device", default="/dev/input/mice",
                    help="Linux 相对鼠标事件设备, 默认 /dev/input/mice")
    ap.add_argument("--scale", type=float, default=1.0,
                    help="灵敏度倍数, 默认 1.0")
    ap.add_argument("--invert-y", action="store_true",
                    help="翻转竖直方向")
    ap.add_argument("--dry-run", action="store_true",
                    help="不打开串口, 只打印报文")
    ap.add_argument("--selftest", action="store_true",
                    help="跑编码自检, 不需要串口和鼠标设备")
    args = ap.parse_args(argv)

    if args.selftest:
        return selftest()
    return run(args)


if __name__ == "__main__":
    sys.exit(main())
