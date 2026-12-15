#!/usr/bin/env python3
"""obj2scene.py : Stanford Bunny PLY -> GPU 顶点与三角形数据

输入: tools/bunny.ply (trimesh 提供的 8171 顶点 / 16301 面 ASCII PLY)
输出:
  bunny_vtx.hex   1024 个 128 位顶点, 每行一个 32 位十六进制数
  bunny_tri.hex   2048 个 128 位三角形描述, 每行一个 32 位十六进制数
  sw/bunny_scene.h 顶点数和三角形数

顶点 16 字节:
  w0 = {y[15:0], x[15:0]}
  w1 = {16'h0, z[15:0]}
  w2 = {v[15:0], u[15:0]}           (M2 暂不使用)
  w3 = {8'h0, nz[7:0], ny[7:0], nx[7:0]}  (M2 暂不使用)
三角形 16 字节:
  w0 = {idx1[15:0], idx0[15:0]}
  w1 = {16'h0, idx2[15:0]}
  w2 = {8'h0, nz[7:0], ny[7:0], nx[7:0]}  (面法线, 已归一化到 127)
  w3 = 32'h0

减面用顶点聚类: 模型最长边缩放到 1000 个单位, 网格边长 56, 合并同一
格子里的顶点, 去掉退化面和重复面. 941 个顶点, 1893 个三角形.
"""
import os
import sys
import numpy as np

GRID = 56.0
VTX_CAP = 1024
TRI_CAP = 2048


def parse_ply(path):
    with open(path, "r") as f:
        lines = f.readlines()
    i = 0
    while not lines[i].startswith("end_header"):
        i += 1
    header = lines[:i + 1]
    nv = nf = None
    for line in header:
        p = line.split()
        if len(p) == 3 and p[0] == "element":
            if p[1] == "vertex":
                nv = int(p[2])
            elif p[1] == "face":
                nf = int(p[2])
    body = lines[i + 1:]
    v = np.array([[float(x) for x in l.split()[:3]] for l in body[:nv]], dtype=np.float64)
    faces = []
    for l in body[nv:nv + nf]:
        p = l.split()
        if len(p) >= 4:
            faces.append([int(p[1]), int(p[2]), int(p[3])])
    return v, np.array(faces, dtype=np.int64)


def cluster(vs, faces, grid):
    q = np.floor((vs - vs.min(0)) / grid).astype(np.int64)
    keys = q[:, 0] * 1000000 + q[:, 1] * 1000 + q[:, 2]
    uniq, inv = np.unique(keys, return_inverse=True)
    nv = np.zeros((len(uniq), 3), dtype=np.float64)
    cnt = np.zeros(len(uniq), dtype=np.float64)
    for idx in range(len(vs)):
        nv[inv[idx]] += vs[idx]
        cnt[inv[idx]] += 1.0
    nv /= cnt[:, None]
    nf = inv[faces]
    keep = (nf[:, 0] != nf[:, 1]) & (nf[:, 1] != nf[:, 2]) & (nf[:, 0] != nf[:, 2])
    nf = nf[keep]
    srt = np.sort(nf, axis=1)
    _, ui = np.unique(srt, axis=0, return_index=True)
    nf = nf[np.sort(ui)]
    return nv, nf


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    root = os.path.dirname(here)
    ply = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "bunny.ply")
    v, faces = parse_ply(ply)

    center = (v.min(0) + v.max(0)) / 2.0
    scale = 1000.0 / float((v.max(0) - v.min(0)).max())
    vs = (v - center) * scale
    nv, nf = cluster(vs, faces, GRID)

    vi = np.round(nv).astype(np.int32)
    tri = vi[nf]
    keep = ~(np.all(tri[:, 0] == tri[:, 1], axis=1) |
             np.all(tri[:, 1] == tri[:, 2], axis=1) |
             np.all(tri[:, 0] == tri[:, 2], axis=1))
    nf = nf[keep]
    srt = np.sort(nf, axis=1)
    _, ui = np.unique(srt, axis=0, return_index=True)
    nf = nf[np.sort(ui)]

    if len(vi) > VTX_CAP or len(nf) > TRI_CAP:
        raise SystemExit("model too large: %d vertices, %d triangles" % (len(vi), len(nf)))

    tri = vi[nf]
    e1 = (tri[:, 1] - tri[:, 0]).astype(np.float64)
    e2 = (tri[:, 2] - tri[:, 0]).astype(np.float64)
    n = np.cross(e1, e2)
    ln = np.linalg.norm(n, axis=1)
    ln[ln == 0] = 1.0
    nrm = np.round(n / ln[:, None] * 127.0).astype(np.int64)
    nrm = np.clip(nrm, -127, 127)

    vtx_lines = []
    for x, y, z in vi:
        w0 = (int(y) & 0xFFFF) << 16 | (int(x) & 0xFFFF)
        w1 = int(z) & 0xFFFF
        w2 = 0
        w3 = 0
        val = (w3 << 96) | (w2 << 64) | (w1 << 32) | w0
        vtx_lines.append("%032x" % val)
    vtx_lines += ["00000000000000000000000000000000"] * (VTX_CAP - len(vtx_lines))

    tri_lines = []
    for i, (a, b, c) in enumerate(nf):
        nx, ny, nz = [int(t) & 0xFF for t in nrm[i]]
        w0 = (int(b) & 0xFFFF) << 16 | (int(a) & 0xFFFF)
        w1 = int(c) & 0xFFFF
        w2 = (nz << 16) | (ny << 8) | nx
        w3 = 0
        val = (w3 << 96) | (w2 << 64) | (w1 << 32) | w0
        tri_lines.append("%032x" % val)
    tri_lines += ["00000000000000000000000000000000"] * (TRI_CAP - len(tri_lines))

    with open(os.path.join(root, "bunny_vtx.hex"), "w") as f:
        f.write("\n".join(vtx_lines) + "\n")
    with open(os.path.join(root, "bunny_tri.hex"), "w") as f:
        f.write("\n".join(tri_lines) + "\n")
    with open(os.path.join(root, "sw", "bunny_scene.h"), "w") as f:
        f.write("#ifndef BUNNY_SCENE_H\n#define BUNNY_SCENE_H\n")
        f.write("#define BUNNY_VTX_COUNT %d\n" % len(vi))
        f.write("#define BUNNY_TRI_COUNT %d\n" % len(nf))
        f.write("#endif\n")
    print("bunny: %d vertices, %d triangles" % (len(vi), len(nf)))


if __name__ == "__main__":
    main()
