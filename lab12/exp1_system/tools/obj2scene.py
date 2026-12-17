#!/usr/bin/env python3
"""obj2scene.py : Stanford Bunny PLY -> GPU 顶点与三角形数据

输入: tools/bunny.ply (trimesh 提供的 8171 顶点 / 16301 面 ASCII PLY)
输出:
  bunny_vtx.hex   1024 个 128 位顶点, 每行一个 32 位十六进制数
  bunny_tri.hex   2048 个 128 位三角形描述, 每行一个 32 位十六进制数
  sw/bunny_scene.h 顶点数和三角形数

顶点 16 字节:
  w0 = {y[15:0], x[15:0]}
  w1 = {15'h0, u[16], z[15:0]}      (u[16] 为 17 位展开 U 的最高位)
  w2 = {v[15:0], u[15:0]}           (Q8.8, 256 纹素对应 65536)
  w3 = {8'h0, nz[7:0], ny[7:0], nx[7:0]}  (平滑顶点法线, 长度约 127)
三角形 16 字节:
  w0 = {idx1[15:0], idx0[15:0]}
  w1 = {16'h0, idx2[15:0]}
  w2 = {8'h0, nz[7:0], ny[7:0], nx[7:0]}  (面法线, 已归一化到 127)
  w3 = 32'h0

减面用顶点聚类: 模型最长边缩放到 1000 个单位, 网格边长 56, 合并同一
格子里的顶点, 去掉退化面和重复面. 聚类后按有向边平衡做拓扑修复:
去掉与邻面绕向冲突的折叠面, 用已有顶点扇形封住剩余边界环, 再去掉
正反重叠的重复面, 分裂非流形顶点并二次补洞, 得到闭合流形网格.
圆柱 UV 在接缝处把 U 展开为 17 位连续值并复制接缝顶点, 避免跨接缝
三角形里 U 从 65535 跳回 0. 995 个顶点, 1904 个三角形.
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


def _cycles_of(faces):
    """按有向边缺口分解出需要补齐的边界环."""
    net = {}
    for a, b, c in faces:
        for u, v in ((a, b), (b, c), (c, a)):
            if u == v:
                continue
            if u < v:
                net[(u, v)] = net.get((u, v), 0) + 1
            else:
                net[(v, u)] = net.get((v, u), 0) - 1
    arcs = []
    for (u, v), d in net.items():
        if d > 0:
            arcs.extend([(v, u)] * d)
        elif d < 0:
            arcs.extend([(u, v)] * (-d))
    if not arcs:
        return []
    rem = [True] * len(arcs)
    cycles = []
    while any(rem):
        nxt = {}
        for i, (u, v) in enumerate(arcs):
            if rem[i]:
                nxt.setdefault(u, []).append(i)
        if not nxt:
            break
        start = next(i for i, r in enumerate(rem) if r)
        cur = arcs[start][0]
        used_e = []
        idx_of = {}
        vc = [cur]
        while cur not in idx_of:
            idx_of[cur] = len(vc) - 1
            cand = [j for j in nxt.get(cur, []) if j not in used_e]
            if not cand:
                break
            e = cand[0]
            used_e.append(e)
            cur = arcs[e][1]
            if cur in idx_of:
                break
            vc.append(cur)
        if cur not in idx_of:
            break
        k = idx_of[cur]
        for e in used_e[k:]:
            rem[e] = False
        cycles.append(vc[k:])
    return cycles


def repair_mesh(nf, vi):
    """清理聚类产生的折叠面、边界环和非流形边, 使网格闭合且边流形."""
    faces = [tuple(map(int, t)) for t in nf]

    # 第一步: 删掉被邻面绕向孤立的折叠面, 再扇形补洞.
    removed = 0
    while True:
        cycles = _cycles_of(faces)
        tri_map = {}
        for i, t in enumerate(faces):
            tri_map.setdefault(tuple(sorted(t)), []).append(i)
        drop = set()
        for cyc in cycles:
            if len(cyc) == 3:
                for idx in tri_map.get(tuple(sorted(cyc)), []):
                    drop.add(idx)
        if not drop:
            break
        faces = [t for i, t in enumerate(faces) if i not in drop]
        removed += len(drop)

    added = []
    for cyc in _cycles_of(faces):
        v0 = cyc[0]
        for i in range(1, len(cyc) - 1):
            t = (v0, cyc[i], cyc[i + 1])
            if len(set(t)) == 3:
                added.append(t)
    faces.extend(added)

    groups = {}
    for t in faces:
        groups.setdefault(tuple(sorted(t)), []).append(t)
    n_before = len(faces)
    faces = [t for t in faces if len(groups[tuple(sorted(t))]) == 1]
    dropped_dup = n_before - len(faces)

    # 第二步: 围绕每个顶点按 2 度边的面扇分裂非流形顶点.
    ef = {}
    for fi, (a, b, c) in enumerate(faces):
        for u, v in ((a, b), (b, c), (c, a)):
            ef.setdefault(tuple(sorted((u, v))), []).append(fi)
    vfaces = {}
    for fi, t in enumerate(faces):
        for v in t:
            vfaces.setdefault(v, []).append(fi)
    new_id = {}
    new_vi = [tuple(row) for row in vi]
    next_id = len(new_vi)
    split_verts = 0
    for v in sorted(vfaces):
        fis = vfaces[v]
        adj = {fi: set() for fi in fis}
        for fi in fis:
            a, b, c = faces[fi]
            for x, y in ((a, b), (b, c), (c, a)):
                if x == v or y == v:
                    e = tuple(sorted((x, y)))
                    if len(ef[e]) <= 2:
                        for fj in ef[e]:
                            if fj != fi:
                                adj[fi].add(fj)
                                adj[fj].add(fi)
        seen = set()
        comps = []
        for fi in fis:
            if fi in seen:
                continue
            comp = []
            st = [fi]
            seen.add(fi)
            while st:
                x = st.pop()
                comp.append(x)
                for y in adj[x]:
                    if y not in seen:
                        seen.add(y)
                        st.append(y)
            comps.append(comp)
        comps.sort(key=min)
        for ci, comp in enumerate(comps):
            if ci == 0:
                vid = v
            else:
                vid = next_id
                next_id += 1
                split_verts += 1
                new_vi.append(tuple(vi[v]))
            for fi in comp:
                new_id[(fi, v)] = vid
    faces = [tuple(new_id[(fi, v)] for v in t) for fi, t in enumerate(faces)]

    # 第三步: 顶点分裂后沿新边界再补一次洞, 最后删掉正反重叠面.
    added2 = []
    for cyc in _cycles_of(faces):
        v0 = cyc[0]
        for i in range(1, len(cyc) - 1):
            t = (v0, cyc[i], cyc[i + 1])
            if len(set(t)) == 3:
                added2.append(t)
    faces.extend(added2)
    groups = {}
    for t in faces:
        groups.setdefault(tuple(sorted(t)), []).append(t)
    n_before = len(faces)
    faces = [t for t in faces if len(groups[tuple(sorted(t))]) == 1]
    dropped_dup2 = n_before - len(faces)

    print("mesh repair: removed %d folded, added %d+%d cap, dropped %d+%d duplicate, split %d vert" %
          (removed, len(added), len(added2), dropped_dup, dropped_dup2, split_verts))
    return np.array(faces, dtype=np.int64), np.array(new_vi, dtype=np.int64)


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

    nf, vi = repair_mesh(nf, vi)
    if len(vi) > VTX_CAP or len(nf) > TRI_CAP:
        raise SystemExit("repaired model too large: %d vertices, %d triangles" %
                         (len(vi), len(nf)))

    tri = vi[nf]
    e1 = (tri[:, 1] - tri[:, 0]).astype(np.float64)
    e2 = (tri[:, 2] - tri[:, 0]).astype(np.float64)
    n = np.cross(e1, e2)
    ln = np.linalg.norm(n, axis=1)
    ln[ln == 0] = 1.0
    nrm = np.round(n / ln[:, None] * 127.0).astype(np.int64)
    nrm = np.clip(nrm, -127, 127)

    # 平滑顶点法线: 按面积加权累加相邻面法线
    vn = np.zeros((len(vi), 3), dtype=np.float64)
    fc = n / 2.0
    for fi, (a, b, c) in enumerate(nf):
        vn[a] += fc[fi]
        vn[b] += fc[fi]
        vn[c] += fc[fi]
    vl = np.linalg.norm(vn, axis=1)
    vl[vl == 0] = 1.0
    vn = vn / vl[:, None]
    vn8 = np.clip(np.round(vn * 127.0).astype(np.int64), -127, 127)

    # 圆柱 UV: 绕 y 轴一圈映射 u, 高度映射 v.
    # 为避免接缝三角形里 U 从 65535 直接插值到 0, 接缝附近的三角形把 U
    # 展开为 17 位连续坐标, 并按需复制接缝顶点. 选择 323.2 度作为切线,
    # 使复制后的顶点总数 995 仍不超过 1024 的顶点 ROM 容量.
    cx = (vi[:, 0].min() + vi[:, 0].max()) / 2.0
    cz = (vi[:, 2].min() + vi[:, 2].max()) / 2.0
    ymin = float(vi[:, 1].min())
    ymax = float(vi[:, 1].max())
    ang = np.arctan2(vi[:, 2] - cz, vi[:, 0] - cx)
    cut = np.deg2rad(323.2)
    turn = np.mod(ang - cut, 2.0 * np.pi) / (2.0 * np.pi)
    ubase = np.floor(turn * 65536.0 + 0.5).astype(np.int64) % 65536
    vf = (vi[:, 1] - ymin) / max(1.0, (ymax - ymin)) * 65536.0
    v16 = np.clip(np.round(vf), 0, 65535).astype(np.int64)

    nf2 = []
    extra_vert = []
    vid_map = {}
    seam_count = 0
    for a, b, c in nf:
        ids = [int(a), int(b), int(c)]
        us = [int(ubase[i]) for i in ids]
        if max(us) - min(us) > 32768:
            # 绕切线展开: 把低 U 一侧加上 65536, 使三点连续.
            seam_count += 1
            ref = us[0]
            adj = [ref + ((x - ref + 32768) % 65536 - 32768) for x in us]
            if min(adj) < 0:
                adj = [x + 65536 for x in adj]
        else:
            adj = us
        out_ids = []
        for old, uval in zip(ids, adj):
            if uval == int(ubase[old]):
                out_ids.append(old)
            else:
                key = (old, int(uval))
                if key not in vid_map:
                    vid_map[key] = len(vi) + len(extra_vert)
                    extra_vert.append((old, int(uval)))
                out_ids.append(vid_map[key])
        nf2.append(out_ids)
    nf = np.array(nf2, dtype=np.int64)
    n_vert = len(vi) + len(extra_vert)
    if n_vert > VTX_CAP:
        raise SystemExit("UV seam split too large: %d vertices" % n_vert)

    vtx_lines = []
    for j in range(n_vert):
        if j < len(vi):
            old = j
            x, y, z = vi[old]
            uval = int(ubase[old])
        else:
            old, uval = extra_vert[j - len(vi)]
            x, y, z = vi[old]
        nx_, ny_, nz_ = [int(t) & 0xFF for t in vn8[old]]
        w0 = (int(y) & 0xFFFF) << 16 | (int(x) & 0xFFFF)
        # w1 低位存 z, bit16 存 U 的第 17 位; 旧格式该位恒为 0.
        w1 = int(z) & 0xFFFF | ((uval >> 16) & 1) << 16
        w2 = (int(v16[old]) & 0xFFFF) << 16 | (uval & 0xFFFF)
        w3 = (nz_ << 16) | (ny_ << 8) | nx_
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
        f.write("#define BUNNY_VTX_COUNT %d\n" % n_vert)
        f.write("#define BUNNY_TRI_COUNT %d\n" % len(nf))
        f.write("#endif\n")
    print("uv seam: %d triangles, %d duplicate vertices" % (seam_count, len(extra_vert)))
    print("bunny: %d vertices, %d triangles" % (n_vert, len(nf)))


if __name__ == "__main__":
    main()
