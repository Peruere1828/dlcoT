#!/usr/bin/env python3
"""生成 sys_audio.v 使用的 256 点 8 位正弦表。

数据格式和 vga_font.txt 一样，每行 "@地址 数据"，十六进制。
正弦值按 s' = floor(sin(2*pi*k/256)*128)+128 计算，1.0 截到 255。
"""

import math
from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "sine256.hex"


def main() -> None:
    lines = []
    for k in range(256):
        v = int(math.floor(math.sin(2.0 * math.pi * k / 256.0) * 128.0)) + 128
        v = max(0, min(255, v))
        lines.append(f"@{k:02x} {v:02x}")

    OUT.write_text("\n".join(lines) + "\n", encoding="ascii")
    print(f"wrote {OUT} ({len(lines)} entries)")


if __name__ == "__main__":
    main()
