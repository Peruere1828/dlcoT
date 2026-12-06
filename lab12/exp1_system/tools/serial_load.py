#!/usr/bin/env python3
"""serial_load.py : 通过串口把 main.hex / main_d.hex 写入 FPGA 的 BRAM 并启动.

硬件加载器一直监听串口: 收到 ESC L 后接管指令和数据存储器, 之后按行处理
#I / #D / #C / @addr / 8 位十六进制字 / #R. 本脚本只负责在主机侧拼出
这套协议, 并把 main_d.hex 末尾为填满数据存储器而补的全零字去掉.

用法:
    python3 tools/serial_load.py [--port /dev/ttyUSB1] [--baud 115200] \
        [--dry-run] [--verbose] main.hex main_d.hex

--dry-run 只统计会发送的字数, 不需要安装 pyserial, 也不打开串口.
正常下载依赖 pyserial: pip install pyserial
"""

import argparse
import re
import sys
import time

ADDR_RE = re.compile(r"^@[0-9a-fA-F]+$")
WORD_RE = re.compile(r"^[0-9a-fA-F]{1,8}$")

# main_d.hex 会被 Makefile 补到整个数据存储器的 32768 字, 发送前截掉尾部的零
TRIM_WORD = "00000000"


class LoaderError(RuntimeError):
    """下载过程中加载器没有按协议回应."""


def parse_hex(path):
    """读入 hex 文本, 返回按顺序排列的 token 列表.

    token 只有两种: "@字地址" 和 8 位十六进制字. 空行、空白、CR/LF 和
    以 # // ; 开头的注释行都忽略.
    """
    tokens = []

    try:
        with open(path, "r", encoding="ascii") as fp:
            lines = fp.readlines()
    except OSError as exc:
        raise LoaderError("cannot read %s: %s" % (path, exc)) from exc

    for lineno, raw in enumerate(lines, 1):
        line = raw.strip()
        if not line:
            continue
        if line[0] in "#;":
            continue
        # 行尾注释
        for mark in ("//", ";"):
            pos = line.find(mark)
            if pos >= 0:
                line = line[:pos].strip()
        if not line:
            continue

        for tok in line.split():
            if ADDR_RE.match(tok):
                tokens.append(tok.lower())
            elif WORD_RE.match(tok):
                # Makefile 的 awk 在段大小不是 4 的倍数时会输出不足 8 位的字,
                # 缺的高位就是段对齐补的 0, 这里补回来再发给加载器.
                tokens.append(tok.lower().zfill(8))
            else:
                raise LoaderError(
                    "%s:%d: bad token %r, expected @address or hex word"
                    % (path, lineno, tok)
                )

    if not tokens:
        raise LoaderError("%s: no @address or data words found" % path)

    return tokens


def trim_trailing_zeros(tokens):
    """去掉末尾连续的全零字, 保留前面所有 @ 段的结构.

    只截最后一段零: 遇到非零字或 @ 地址行就停下, 所以多段 @ 文件里的
    中间零不会被删.
    """
    trimmed = list(tokens)
    while trimmed and trimmed[-1] == TRIM_WORD:
        trimmed.pop()
    return trimmed


def count_words(tokens):
    """token 列表里真正要发送的数据字个数, @ 地址行不计."""
    return sum(1 for tok in tokens if not tok.startswith("@"))


def count_addresses(tokens):
    return sum(1 for tok in tokens if tok.startswith("@"))


def _drain(ser):
    pending = ser.in_waiting
    if pending:
        ser.read(pending)


def _wait_for(ser, needle, timeout):
    """在 timeout 秒内等到 needle 字节串, 返回 (是否等到, 收到的字节)."""
    deadline = time.monotonic() + timeout
    buf = bytearray()

    while time.monotonic() < deadline:
        pending = ser.in_waiting
        chunk = ser.read(pending if pending else 1)
        if chunk:
            buf += chunk
            if needle in buf:
                return True, bytes(buf)

    return False, bytes(buf)


def _command(ser, cmd, ack, timeout, verbose):
    _drain(ser)
    if verbose:
        print("-> %s" % cmd.strip())
    ser.write(cmd.encode("ascii"))
    ser.flush()

    found, resp = _wait_for(ser, ack, timeout)
    if verbose:
        text = resp.decode("ascii", "replace").replace("\r", "\\r")
        text = text.replace("\n", "\\n")
        print("<- %s" % text)
    if not found:
        raise LoaderError(
            "no %r ack for command %r within %.1fs (got %r)"
            % (ack, cmd.strip(), timeout, resp)
        )


def _send_tokens(ser, tokens, label, verbose):
    """按行发送 token, 每 64 行写一次, verbose 时每 256 个字报一次进度."""
    total = count_words(tokens)
    sent = 0
    lines = []
    next_report = 256

    for tok in tokens:
        lines.append(tok)
        if not tok.startswith("@"):
            sent += 1

        if len(lines) >= 64:
            ser.write(("\n".join(lines) + "\n").encode("ascii"))
            lines = []
            if verbose and sent >= next_report:
                print("   %s: %d/%d words" % (label, sent, total))
                next_report = (sent // 256 + 1) * 256

    if lines:
        ser.write(("\n".join(lines) + "\n").encode("ascii"))
    ser.flush()

    if verbose:
        print("   %s: sent %d/%d words" % (label, sent, total))
    return sent


def _hints():
    return (
        "hints:\n"
        "  - board powered on, USB-UART cable on the FT2232 J6 port\n"
        "  - check the port name (ls /dev/ttyUSB*), run with --port\n"
        "  - baud 115200, 8N1, no flow control\n"
        "  - the hardware loader listens for ESC L even while the CPU runs\n"
    )


def run_download(args, code_tokens, data_tokens):
    try:
        import serial
    except ImportError:
        print("error: pyserial is not installed; run: pip install pyserial",
              file=sys.stderr)
        return 1

    started = time.monotonic()

    try:
        ser = serial.Serial(
            port=args.port,
            baudrate=args.baud,
            bytesize=serial.EIGHTBITS,
            parity=serial.PARITY_NONE,
            stopbits=serial.STOPBITS_ONE,
            timeout=0.1,
            write_timeout=5.0,
            rtscts=False,
            xonxoff=False,
            dsrdtr=False,
        )
    except (serial.SerialException, ValueError, OSError) as exc:
        print("error: cannot open %s: %s" % (args.port, exc), file=sys.stderr)
        print(_hints(), file=sys.stderr)
        return 1

    try:
        if args.verbose:
            print("opened %s at %d 8N1" % (args.port, args.baud))

        # 进加载模式. ESC L 不依赖软件状态, CPU 跑飞也能进来.
        _drain(ser)
        if args.verbose:
            print("-> ESC L (enter loader)")
        ser.write(b"\x1bL")
        ser.flush()
        found, resp = _wait_for(ser, b"LOADER", 1.0)
        if args.verbose:
            print("<- %r" % resp)
        if not found:
            print("error: loader did not answer ESC L within 1s",
                  file=sys.stderr)
            print(_hints(), file=sys.stderr)
            return 1

        _drain(ser)

        # 指令存储器
        _command(ser, "#I\n", b"I", 2.0, args.verbose)
        _command(ser, "#C\n", b"C", 2.0, args.verbose)
        code_words = _send_tokens(ser, code_tokens, "imem", args.verbose)

        # 数据存储器
        _command(ser, "#D\n", b"D", 2.0, args.verbose)
        _command(ser, "#C\n", b"C", 2.0, args.verbose)
        data_words = _send_tokens(ser, data_tokens, "dmem", args.verbose)

        # 释放复位, 从 0 开始执行. 这里不要跟换行: 加载器收到 R 就释放 CPU,
        # 紧随其后的 \n 会被串口键盘当成一次 Enter, 在终端里多打一条空命令.
        _command(ser, "#R", b"OK", 2.0, args.verbose)

    except (LoaderError, serial.SerialException, OSError) as exc:
        print("error: %s" % exc, file=sys.stderr)
        if isinstance(exc, LoaderError):
            print(_hints(), file=sys.stderr)
        return 1
    finally:
        try:
            ser.close()
        except Exception:
            pass

    elapsed = time.monotonic() - started
    print("load ok: %d code words + %d data words in %.2fs"
          % (code_words, data_words, elapsed))
    return 0


def build_parser():
    parser = argparse.ArgumentParser(
        description="Load main.hex / main_d.hex into the lab12 FPGA over UART."
    )
    parser.add_argument("--port", default="/dev/ttyUSB1",
                        help="serial device (default: /dev/ttyUSB1)")
    parser.add_argument("--baud", type=int, default=115200,
                        help="baud rate (default: 115200)")
    parser.add_argument("--dry-run", action="store_true",
                        help="only count words, do not open the serial port")
    parser.add_argument("--verbose", "-v", action="store_true",
                        help="print commands, acks and progress")
    parser.add_argument("code_hex", metavar="main.hex",
                        help="instruction memory image")
    parser.add_argument("data_hex", metavar="main_d.hex",
                        help="data memory image, trailing zero padding removed")
    return parser


def main(argv):
    args = build_parser().parse_args(argv)

    try:
        code_tokens = parse_hex(args.code_hex)
        data_tokens = trim_trailing_zeros(parse_hex(args.data_hex))
    except LoaderError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1

    if args.dry_run:
        print("%s: %d words, %d address line(s)"
              % (args.code_hex, count_words(code_tokens),
                 count_addresses(code_tokens)))
        print("%s: %d words, %d address line(s) (trailing zeros trimmed)"
              % (args.data_hex, count_words(data_tokens),
                 count_addresses(data_tokens)))
        return 0

    return run_download(args, code_tokens, data_tokens)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
