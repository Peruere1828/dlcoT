/* gpu.h : 3D 图形子系统驱动
 *
 * GPU 挂在 0x00E0_0000. 命令字从 GPU_CMD 写入异步 FIFO, 硬件在 100MHz
 * 域消费. 帧缓冲是 320x240 RGB444 双缓冲, 内部颜色仍按 RGB565 计算,
 * 写回后台页时截成 RGB444; PRESENT 在下一个 VSYNC 交换前后台页, fence
 * 返回时翻页已完成. 扫描输出 2 倍放大到 640x480.
 */
#ifndef GPU_H
#define GPU_H

#include "sys.h"

#define GPU_CMD       0x00E00000u  /* 写 32 位命令字 */
#define GPU_STATUS    0x00E00004u  /* bit0 FIFO 满, bit1 忙碌, bit2 帧结束, bit3 阴影 */
#define GPU_FENCE     0x00E00008u  /* 写帧号, 读回表示该帧已完成 */
#define GPU_STATS_IDX 0x00E0000Cu  /* 写统计项编号 */
#define GPU_STATS_DAT 0x00E00010u  /* 读统计值 */
#define GPU_VSYNC     0x00E00014u  /* 场同步计数, 60Hz 递增 */
#define GPU_FRAME_CYC 0x00E00018u  /* 上一帧 GPU 忙碌周期数, 100MHz */
#define GPU_CTRL      0x00E0001Cu  /* bit0 显示使能 */

#define GPU_ST_FULL        0x1u
#define GPU_ST_BUSY        0x2u
#define GPU_ST_FRAME_DONE  0x4u
#define GPU_ST_SHADOW      0x8u

#define GPU_CTRL_EN        0x1u

/* 命令字: 高 8 位 opcode */
#define GPU_OP_CLEAR   0x01u
#define GPU_OP_TRI     0x02u
#define GPU_OP_PRESENT 0x03u
#define GPU_OP_FENCE   0x04u
#define GPU_OP_MATRIX  0x05u
#define GPU_OP_LIGHT   0x06u
#define GPU_OP_DRAW    0x07u
#define GPU_OP_DEPTH   0x08u
#define GPU_OP_TEX     0x09u
#define GPU_OP_FOG     0x0Au

/* 统计项 */
#define GPU_STAT_FRAME_CYCLES 0u
#define GPU_STAT_TRIANGLES    1u
#define GPU_STAT_PIXELS       2u
#define GPU_STAT_FIFO_DROP    3u
#define GPU_STAT_CMD_WORDS    4u

/* 命令颜色字仍按 RGB565 给出 */
#define RGB565(r, g, b) ((u16)((((r) & 0x1fu) << 11) | (((g) & 0x3fu) << 5) | ((b) & 0x1fu)))

void gpu_enable(void);
void gpu_disable(void);
void gpu_clear(u16 color);
void gpu_tri(int x0, int y0, int x1, int y1, int x2, int y2, u16 color);
void gpu_present(void);
void gpu_fence(u32 id);
u32  gpu_wait_fence(u32 id, u32 timeout_ms);
u32  gpu_status(void);
u32  gpu_stat(u32 idx);
void gpu_matrix(const int *m);
void gpu_light(int lx, int ly, int lz, int ambient);
void gpu_depth(int scale, int bias);
void gpu_draw(u16 count, u16 color);
void gpu_tex(int enable);
void gpu_fog(int near, int far, u16 color);
void gpu_demo(void);
void gpu_bunny_demo(void);

#endif
