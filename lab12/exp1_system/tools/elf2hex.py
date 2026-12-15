#!/usr/bin/env python3
"""elf2hex.py : 把 ELF32 转成 main.hex / main_d.hex

无 RISC-V GCC 的 objcopy -O verilog 时, 用 clang/lld 生成 ELF 后用本脚本
生成和 Makefile 相同格式的指令/数据初始化文件.

用法:
  python3 ../tools/elf2hex.py main.elf ../main.hex ../main_d.hex
"""
import struct
import sys


def main():
    if len(sys.argv) != 4:
        raise SystemExit("usage: elf2hex.py <in.elf> <main.hex> <main_d.hex>")
    elf_path, code_path, data_path = sys.argv[1:4]
    b = open(elf_path, "rb").read()
    if b[:4] != b"\x7fELF" or b[4] != 1:
        raise SystemExit("not ELF32")
    e_shoff = struct.unpack_from("<I", b, 0x20)[0]
    e_shentsize = struct.unpack_from("<H", b, 0x2e)[0]
    e_shnum = struct.unpack_from("<H", b, 0x30)[0]
    sections = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size = struct.unpack_from(
            "<IIIIII", b, off)
        if (sh_flags & 0x2) and sh_type == 1 and sh_size > 0:
            sections.append((sh_addr, sh_offset, sh_size))
    sections.sort()

    code = {}
    data = {}
    for addr, off, size in sections:
        raw = b[off:off + size]
        for i in range(0, size, 4):
            word = raw[i:i + 4]
            if len(word) < 4:
                word = word + b"\x00" * (4 - len(word))
            val = struct.unpack("<I", word)[0]
            a = addr + i
            if a < 0x00100000:
                code[a // 4] = val
            elif a < 0x00110000:
                data[(a - 0x00100000) // 4] = val
            else:
                raise SystemExit("address out of range: %08x" % a)

    if code:
        maxw = max(code) + 1
        with open(code_path, "w") as f:
            f.write("@%08x\n" % 0)
            for w in range(maxw):
                f.write("%08X\n" % code.get(w, 0))
    if data:
        with open(data_path, "w") as f:
            f.write("@%08x\n" % 0)
            for w in range(16384):
                f.write("%08X\n" % data.get(w, 0))


if __name__ == "__main__":
    main()
