#!/usr/bin/env python3
"""make_texture.py : 生成 256x256 RGB332 纹理图集 tex_atlas.hex

图案是棕黄色双色棋盘格，每格 16x16 纹素，用来观察透视校正和坐标环绕。
输出每行一个字节的十六进制数。
"""
import os

W = 256
H = 256

def rgb332(r, g, b):
    return ((r & 7) << 5) | ((g & 7) << 2) | (b & 3)

# 双色毛皮棋盘格，带一点按行变化的明暗
C_A = [(7, 5, 2), (6, 4, 1), (7, 4, 1), (6, 5, 2)]
C_B = [(5, 3, 1), (4, 2, 0), (5, 2, 0), (4, 3, 1)]

def texel(x, y):
    cell = ((x // 16) + (y // 16)) & 1
    band = ((x // 32) + (y // 64)) & 3
    r, g, b = (C_A if cell == 0 else C_B)[band]
    # 细网格线稍微压暗，边缘更清楚
    if x % 16 == 0 or y % 16 == 0:
        r, g, b = max(0, r - 2), max(0, g - 1), max(0, b - 1)
    return rgb332(r, g, b)

def main():
    here = os.path.dirname(os.path.abspath(__file__))
    out = os.path.join(os.path.dirname(here), "tex_atlas.hex")
    with open(out, "w") as f:
        for y in range(H):
            for x in range(W):
                f.write("%02x\n" % texel(x, y))
    print("texture: %dx%d RGB332 -> %s" % (W, H, out))

if __name__ == "__main__":
    main()
