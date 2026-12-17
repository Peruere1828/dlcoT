# Lab12 计算机系统 — 实施计划

本文件是 lab12 的总入口，供人阅读和 Agent 检索。原始 PDF 保留在 `lab12/lab12.pdf` 和 `lab12/labextend.pdf`；原来的压缩包、docx 已整理成 `lab12/refs/` 下的 Markdown，删除原文件后仍可查。

## 实施状态

基本要求已实现，自检 testbench 在 iverilog 下通过，2026-11-24 上板验收通过。同一天补完了终端的光标和按键：光标在滚屏后不再跑行，Tab、方向键、Home/End/Delete 都能用。2026-12-06 加上串口控制台与硬件加载器，同一天在板上确认；随后把 `sys_top.v` 拆成 5 个 RTL 文件并做出 320×240 图形层，当天上板检查也通过。2026-12-08 加入 PWM 音频与软件乐谱解码，`audio_tb` 和全系统仿真通过。2026-12-09 把 CPU 升级到 RV32IM，加入 M 模式 CSR、同步异常和机器外部中断，做出串口鼠标和图形打砖块；按用户要求只做本地仿真，不上板，以太网相关内容暂时跳过。2026-12-12 按 `PLAN_3D.md` 推进到 M1：字符显存读写统一到 `pclk` 域，字模输出后寄存三级，切断 Path 61；新增 `sys_gpu.v`，命令 FIFO、清屏、实心三角形、RGB565 帧缓冲、扫描输出和统计计数器通过 `gpu_tb`。2026-12-15 完成 M2：GPU 增加 4×4 矩阵顶点变换、透视除法、背面剔除、8 位 Z-buffer 和逐面平面光照，接入 995 顶点/1904 三角形的兔子模型（聚类后做拓扑修复和 UV 接缝拆分）；`gpu` 命令进入兔子查看器，鼠标旋转、自动旋转，上板看到旋转兔子，其它功能正常。随后把 M2 的颜色、边函数和屏幕坐标流水拆开，并把图形帧缓冲、GPU 帧缓冲、深度缓冲拆成独立存储体降低 Block RAM 展开；同一天推进 M3：加入近平面裁剪、逐顶点光照、透视校正纹理和雾，`gpu` 显示带纹理的旋转兔子，16 个 testbench 本地通过，整帧与 Python 定点参考逐像素一致。2026-12-16 将 GPU 帧缓冲改为 RGB444 双缓冲，前台显示和后台渲染在 VSYNC 翻页处交接，`PRESENT` 翻页完成后再放行 fence；修复兔子底座和网格拓扑后，又修复圆柱 UV 接缝处的纹理拉伸，并把亮度改为与纹理坐标相同的透视校正；本地 18 个 testbench 通过，完整构建通过，2026-12-17 上板确认极端视角竖条纹理消失、亮度透视明暗过渡自然、双缓冲旋转正常。

| 项目 | 状态 |
| :--- | :--- |
| 硬件 `exp1_system/` 下 8 个 RTL 文件、`sys_top.xdc` | 已完成，含 64KB 数据存储器、4KB 字符显存、320×240 图形帧缓冲、320×240 RGB444 双缓冲 GPU 帧缓冲与 8 位深度缓冲、顶点/三角形/纹理 Block ROM、VGA、PS/2 键盘、串口控制台与加载器、串口鼠标、双通道 PWM 音频、定时器、数码管 |
| 软件 `exp1_system/sw/` | 已完成，`main.hex`、`main_d.hex` 已生成，含音频与曲谱解码、中断层、打砖块和 `gpu` 兔子查看器 |
| CPU RV32IM | 已完成，单周期 `mul/mulh/mulhsu/mulhu`，32 拍迭代 `div/divu/rem/remu`，软件默认 `-march=rv32im -O2` |
| CSR、trap、中断 | 已完成，`mstatus/mie/mtvec/mscratch/mepc/mcause/mtval/mip`，ecall/ebreak/非法指令/非对齐异常，`irq_ext` 机器外部中断 |
| 中断控制器 | 已完成，`0x00D0_0000` 的 PEND/MASK/ACK，定时器、键盘、鼠标、串口四路 |
| 串口鼠标 | 已完成，主机 `tools/serial_mouse.py` 发六字节包，硬件解析后写鼠标寄存器并产生中断；Linux 读 `/dev/input/mice`，Windows 轮询光标 |
| 串口扫雷 | 已完成，`mines s` 用 ANSI 光标定位把棋盘增量镜像到串口 |
| 打砖块 | 已完成，320×240 图形，鼠标和方向键控制挡板，空格发球，`breakout test` 为确定性物理自检 |
| GPU M1 | 已完成，命令 FIFO、清屏、屏幕空间实心三角形、RGB565 帧缓冲、2 倍扫描输出、统计和 fence；`gpu_tb` 通过，2026-12-12 上板确认 |
| GPU M2 | 已完成，4×4 Q16.16 矩阵顶点变换、透视除法、背面剔除、8 位 Z-buffer、逐面平面光照和兔子模型；`gpu3d_tb`、`gpu_bunny_tb` 通过；2026-12-15 上板看到旋转兔子，边缘锯齿和轻微抖动来自 320×240 最近邻与整数顶点舍入 |
| GPU M3 | 本地仿真和完整构建完成，近平面裁剪、逐顶点平滑光照、256×256 RGB332 透视校正纹理、亮度透视校正、线性雾、RGB444 双缓冲、闭合兔子网格和 17 位连续 U 接缝；`gpu_clip_tb`、`gpu_clip1_tb`、`gpu_bunny_tb`、`gpu_seam_tb`、`gpu_bright_tb` 通过，整帧 76800 像素在旧网格上与 Python 定点参考截断后的 RGB444 一致，网格和接缝修复后 tri=761、pix=21764，GPU 忙碌 1190652 周期；Vivado 构建 WNS +0.172ns、Block RAM 131.5/135、DSP 54/240，2026-12-17 上板确认竖条纹理消失、亮度透视明暗过渡自然 |
| 硬件光标 | 已完成，寄存器存物理行，硬件减 `top_row` 换成屏幕行再比较 |
| Tab、方向键、Home/End/Delete | 已完成，硬件送控制字节，软件在 `readline` 里实现行编辑 |
| Ctrl 组合键 | 已完成，硬件送 `0x80` 加字母序号，软件实现行首、行尾、清屏、取消行、清空行 |
| 命令集 | hello / time / fib / calc / mem / echo / led / sw / mines / gfx / beep / note / piano / music / vol / irq / mouse / bench / breakout / history / clear / help，开关和 LED 通过终端可用 |
| 小游戏 | `mines` 扫雷，9×9 / 10 雷，字符棋盘，方向键 + 回车 + F/R/Q，种子可复现 |
| `sys_mmio_tb.v` 外设级仿真 | `TEST PASSED`，含 Tab 与 `E0` 扩展键的字节映射、串口 MMIO、PIC 与鼠标寄存器 |
| `rv32im_tb.v` CPU 级仿真 | `TEST PASSED`，37 个乘除法结果，含负数、除零和 `INT_MIN / -1` |
| `csr_tb.v` CPU 级仿真 | `TEST PASSED`，CSR 读写、ecall/ebreak、非法指令、非对齐访存、外部中断 |
| `sys_game_tb.v` 全系统仿真 | `TEST PASSED`，串口鼠标、定时器中断、`breakout test`、真实游戏主循环的挡板移动和发球；约 100ms |
| `mines_serial_tb.v` 全系统仿真 | `TEST PASSED`，串口发 `mines s 7`，检查 ANSI 棋盘、状态行和退出；约 125ms |
| `sys_top_tb.v` 全系统仿真 | `TEST PASSED`，覆盖 hello/time/fib/未知命令/退格/滚屏，左右键插入、Tab 补全、历史、滚屏后的光标，以及 `note 523` 的音频 MMIO；约 70ms |
| `gpu_tb.v` GPU 自检 | `TEST PASSED`，清屏、实心三角形、屏幕外负坐标裁剪、统计、fence、翻页与 RGB444 扫描输出 |
| `gpu3d_tb.v` GPU 自检 | `TEST PASSED`，小模型矩阵透视、背面剔除、Z-buffer 和光照 |
| `gpu_clip_tb.v`、`gpu_clip1_tb.v` GPU 自检 | `TEST PASSED`，近平面裁剪两顶点在内拆两个三角形、全在外跳过、单顶点在内 |
| `gpu_bunny_tb.v` GPU 自检 | `TEST PASSED`，纹理兔子整帧 tri=761、pix=21764 和代表像素检查 |
| `gpu_seam_tb.v` UV 接缝自检 | `TEST PASSED`，正对原 U 接缝的整帧 tri=723、pix=24978，中央竖带恢复棋盘格 |
| `gpu_bright_tb.v` 亮度透视自检 | `TEST PASSED`，强深度差三角形中心像素按 (B*D)/D 得到 A00 |
| 串口控制台与加载器 | 已实现；`uart_tb`、`loader_tb`、`sys_uart_tb`、`sys_mmio_tb`、`sys_top_tb` 在 iverilog 下全部 `TEST PASSED`；上板验收通过（2026-12-06，串口与加载器） |
| 代码分层 | 除 `rv32ip.v` 外拆成 7 个 RTL 文件：顶层、总线、视频、GPU、键盘、串口、音频；指令存储器、定时器、数码管留在顶层 |
| 图形模式 | 已实现：320×240 8 位索引色、2 倍放大、256 项 RGB444 调色板、硬件清屏、字符层叠加；`gfx_tb` 与全系统 `sys_top_tb` 通过，2026-12-06 上板确认 |
| 音频输出 | 已实现：双通道正弦波、48kHz 采样、8 位 PWM、开漏 `AUD_PWM`、包络；`beep`、`note`、`piano`、`music`、`vol` 命令；`audio_tb` 与全系统 `sys_top_tb` 通过，上板检查暂时搁置 |
| 上板验收 | 基本要求 2026-11-24 通过（终端命令、LED、Tab 补全、扫雷）；2026-12-06 串口控制台、加载器、图形演示通过；2026-12-12 GPU M1 三三角形与统计通过；2026-12-15 GPU M2 旋转兔子通过；2026-12-17 GPU M3 纹理兔子、亮度透视和双缓冲旋转通过；音频上板检查暂时搁置 |
| 扩展规划 | 已整理到 `EXTEND.md`；用户指定的顺序是串口控制台与加载器 → 图形 → 音频 → RV32IM/中断 → 图形游戏，以太网暂时跳过。3D 图形子系统按 `PLAN_3D.md` 推进，M0/M1/M2/M3 已完成并上板检查 |

构建清单、编译命令、内存映射、串口终端参数、加载器协议、音频命令与常见问题见 `exp1_system/README.md`。报告在 `lab12实验报告.md`，5.3 节已补串口、图形与音频。扩展项按第 7 节顺延。

## 0. 目录与资料状态

```
lab12/
├── lab12.pdf                 保留：实验十二指导书正文
├── labextend.pdf             保留：计算机系统扩展指导书
├── PLAN.md                   本文件：目标、设计决定、实施步骤
├── EXTEND.md                 扩展规划：串口、音频、RV32IM、CSR、图形、以太网
├── PLAN_3D.md                3D 图形子系统：GPU 管线、兔子查看器、里程碑
├── refs/                     从压缩包和 docx 提炼的 Markdown
│   ├── README.md             资料索引与出处
│   ├── 01_串口通信与加密解密.md
│   ├── 02_音频输出实验.md
│   ├── 03_参考板级设计与RTL.md
│   ├── 04_软件工具链与示例程序.md
│   ├── 05_系统扩展指导.md
│   ├── 06_lab12指导书要点.md
│   └── assets/               图：ASCII 表、UART 接线、PWM 波形、参考 Block Design
├── exp1_system/              工程：8 个 RTL 文件（含 rv32ip.v）、sw/、18 个 testbench、README
└── assets/                   报告用截图（仿真波形、综合图等）
```

已删除的原件及去向（压缩包和 docx 已删除，内容已整理到 refs）：

| 原件 | 内容 | 整理到 |
| :--- | :--- | :--- |
| `实验12 串口通信及加密解密.docx` | 串口原理、UART 收发设计、LFSR 加密实验 | `refs/01_串口通信与加密解密.md` |
| `uart_debug.zip` | `serial_tx.v`、`serial_rx.v`、`clkgen.v`、`uart_port.v` | `refs/01_串口通信与加密解密.md` 附录 A |
| `实验11音频输出实验.docx` | PWM 音频原理与实验要求 | `refs/02_音频输出实验.md` |
| `sound_source.zip` | PWM、正弦表、音调选择参考代码 | `refs/02_音频输出实验.md` 附录 A |
| `student-board-design-min.zip` | 旧 n4-riscv 板级 Block Design 与 AXI 外设 | `refs/03_参考板级设计与RTL.md` |
| `software.zip` | RISC-V C 工具链 Makefile、链接脚本、Hello World | `refs/04_软件工具链与示例程序.md` |
| `labextend-ai.zip` | 扩展指导书 Markdown 与 Block Design 图 | `refs/05_系统扩展指导.md`、`refs/assets/design_1.*` |

## 1. 实验目标与验收

在 Nexys A7-100T 上做出一个能跑 C 程序的 RV32I 计算机系统：CPU 通过内存映射访问字符显存和键盘，屏幕上出现可交互的终端。

`lab12.pdf` 第 12.5.1 节要求的必做功能：

1. 接受键盘输入并回显在屏幕上；
2. 支持换行、删除、滚屏；
3. 命令分析，按输入执行子程序并输出结果：
   - `hello` → 显示 `Hello World!`；
   - `time` → 显示时间；
   - `fib n` → 计算斐波那契数列并显示结果；
   - 未知命令 → 输出 `Unknown Command`。

本实验没有在线评测，验收方式为上板演示。扩展项见第 7 节。

**实施策略：先完成基本验收，再做扩展。** 在基本终端通过上板检查之前，不引入串口调试、音频、DDR、总线、中断等功能。基本要求跑通并保留备份后，再按第 7 节选做扩展。

## 2. 已有基础与前提

当前进度：lab01–lab10 均已上板通过，lab11 的字符终端也已上板验证，并在 2026-11-20 更新到支持 Tab、方向键和续行模型的版本。lab12 直接复用 lab09/lab10 的 CPU 和 lab11 的显示、键盘模块；阶段 0 只做一次回归确认，不重新验证 CPU 设计。

可复用的旧实验代码：

| 来源 | 可复用的部分 | 注意事项 |
| :--- | :--- | :--- |
| `lab10/exp2_board/cpu_top.v` | 100MHz 四分频、上电复位、`BTNC` 单步、PC 送 LED、八位数码管扫描 | 4KB dmem、4×256 字 ROM，容量要改 |
| `lab09/exp1_cpu/rv32is.v` | 单周期 RV32I CPU | 与 `rv32ip` 端口相同，可先用来跑通系统 |
| `lab10/exp1_cpu/rv32ip.v` | 五段流水线 RV32I CPU | 已上板，可直接复用 |
| `lab08/exp2_dmem/dmem_top.v` | 里面的 `dmem_128k`：32768×32、`addr[16:2]`、按 `memop` 译码字节使能，已上板 | 没有 `$readmemh` 初始化，要补数据段加载；也可以用下面更简单的读改写方案 |
| `lab09/exp2_board/board_dmem.v` | 4KB 的“上升沿读旧字、下降沿拼新字再写回”结构 | 扩到 16384 字并加 `$readmemh("main_d.hex")`，最省事 |
| `lab11/exp1_charterm/charterm_top.v` | `ps2_keyboard`、`vga_ctrl`、`ascii_of`、字模 ROM、光标、70 列行模型 | 终端状态机不用，换成 MMIO + C 软件；Tab 和方向键的按键解析方式可借鉴 |
| `lab11/exp1_charterm/vga_font.txt` | 256 字符×16 行字模，12 bit 一行 | `$readmemh` 要作为设计源文件加入工程；lab12 已复制现版本，lab11 再改字模时要同步 |
| `lab09/exp2_board/cpu_top.xdc`、`lab10/exp2_board/cpu_top.xdc` | 25MHz 生成时钟约束 `-edges {1 3 9}` | 改分频参数时要同步改 XDC；lab12 的 CPU 时钟和像素时钟各有一条生成时钟 |

- CPU：`lab10/exp1_cpu/rv32ip.v` 流水线 RV32I，端口与 lab09 单周期版一致（`imemaddr`、`dmemaddr`、`dmemop`、`dmemwe`、`dmemrdclk`、`dmemwrclk`、`dbgdata` 等）。也可退回 `lab09/exp1_cpu/rv32is.v` 单周期版，先跑通系统再换流水线。两个版本都已在 25MHz 下上板通过。
- 显示器与键盘：`lab11/exp1_charterm/charterm_top.v` 已验证 PS/2 键盘、640×480 VGA、16×9 字模、30 行×70 列字符显示和滚屏。2026-11-20 的版本又补了 Tab、方向键列号钳位、续行不打提示符、跨行退格，并换成修正后的字模。lab12 只复用 `ps2_keyboard`、`vga_ctrl`、`ascii_of` 和字模，终端逻辑改由 C 软件实现。
- 字模同步：`lab12/exp1_system/vga_font.txt` 与 `lab11/exp1_charterm/vga_font.txt` 目前内容相同，即林同学修正版，0xB0–0xDF 的块元素和制表符右移一像素并对齐，行尾为 LF。lab11 再改字模时要重新复制，否则显示效果会和 lab11 不一致。
- 板上引脚一律从仓库根目录 `ref.xdc` 复制，不自行猜引脚。
- 工具链全部通过 Docker 使用：`iverilog:12` 做编译和行为仿真；`riscv32:12` 提供 RV32 的汇编、链接、反汇编、C 编译和 `qemu-riscv32`，仓库里的 `tools/riscv32/check.sh` 可以自检。`refs/04` 里的 Makefile 与链接脚本可直接改用，编译参数见 4.1。

## 3. 系统总体设计

### 3.1 内存映射（已定稿）

CPU 数据地址 32 位，用高 12 位 `addr[31:20]` 选设备，设备内部再用 `addr[19:0]` 细分。显存和 `0x0021_0000` 的寄存器高 12 位相同，所以显存单独用 `addr[31:16]` 区分。这样译码简单，也不会和指令地址冲突。

| 地址范围 | 大小 | 设备 | CPU 访问 |
| :--- | ---: | :--- | :--- |
| `0x0000_0000`–`0x0000_FFFF` | 64 KiB | 指令存储器，16K 字 | 取指只读 |
| `0x0010_0000`–`0x0010_FFFF` | 64 KiB | 数据存储器，16K 字 | load/store |
| `0x0020_0000`–`0x0020_0FFF` | 4 KiB | 字符显存，32 行×128 列 | 按字节写，读回固定为 0 |
| `0x0021_0000` | 4 B | 显示起始行寄存器 | 写 |
| `0x0021_0004` | 4 B | 光标位置寄存器，可选 | 写 |
| `0x0030_0000` | 4 B | 键盘数据，低 8 位 ASCII | 读 |
| `0x0030_0004` | 4 B | 键盘状态：bit0 有数据，bit1 溢出 | 读 |
| `0x0030_0008` | 4 B | 键盘弹出，写任意值 | 写 |
| `0x0040_0000` | 4 B | 毫秒定时器，只读 | 读 |
| `0x0050_0000` | 4 B | 拨动开关 `SW[15:0]` | 读 |
| `0x0060_0000` | 4 B | LED `LED[15:0]` | 写 |
| `0x0060_0004` | 4 B | 七段数码管调试值，可选 | 写 |
| `0x0070_0000` 起 | — | 串口调试窗口，可选，见 3.7 | 读写 |
| `0x0080_0000` | 4 B | 音频控制：bit0 使能，bit1 通道 0，bit2 通道 1，bit[15:8] 音量 | 读写 |
| `0x0080_0004` | 4 B | 音频通道 0 相位步长 | 读写 |
| `0x0080_0008` | 4 B | 音频通道 1 相位步长 | 读写 |
| `0x0080_000C` | 4 B | 音频包络状态 `{env1, env0}` | 只读，调试 |
| `0x00A0_0000` | 4 B | 图形控制：bit0 模式，bit1 清屏，bit[15:8] 调色板地址 | 读写 |
| `0x00A0_0004` | 4 B | 调色板数据，低 12 位 RGB444 | 读写 |
| `0x00A0_0008` | 4 B | 图形状态：bit0 清屏忙，bit1 场消隐 | 读 |
| `0x00B0_0000`–`0x00B1_2BFF` | 76800 B | 图形帧缓冲 320×240，8 位索引色 | 按字节写 |
| `0x00E0_0000` | 4 B | GPU 命令字，高 8 位 opcode | 写 |
| `0x00E0_0004` | 4 B | GPU 状态：bit0 FIFO 满，bit1 忙碌，bit2 帧结束，bit3 阴影 | 读 |
| `0x00E0_0008` | 4 B | GPU fence 帧号 | 读写 |
| `0x00E0_000C` | 4 B | GPU 统计项编号 | 写 |
| `0x00E0_0010` | 4 B | GPU 统计值 | 读 |
| `0x00E0_0014` | 4 B | GPU 场同步计数 | 读 |
| `0x00E0_0018` | 4 B | GPU 上一帧忙碌周期数 | 读 |
| `0x00E0_001C` | 4 B | GPU 控制：bit0 显示使能 | 读写 |

注意：

- 显示显存的行步长是 128，所以 C 里字符地址为 `(row << 7) + col`，和 `refs/04` 里 `sys.c` 的写法一致；屏幕只显示 30 行×70 列。
- `0x0020_0000` 和 `0x0021_0000` 的高 12 位相同。现实现对显存按 `addr[31:16] == 16'h0020` 译码，对起始行、光标等寄存器按整字地址精确比较，比只比较 `addr[31:20]` 再拆 `addr[16]` 更直接。
- 定时器、开关这些只读寄存器直接返回组合值即可；LED、起始行这类只写寄存器用 `always @(posedge clk)` 锁存。
- 数据存储器必须支持 `sb`、`sh`、`sw`；按 lab08 的教训，FPGA 上 32 位 BRAM 只能整字读写。现实现是 64KB LUTRAM：`DMEM_WORDS=16384`、`dst_idx=addr[15:2]`，上升沿读旧字、下降沿按 `memop` 拼出新字写回，加载器也通过同一个下降沿写端口写入，`$readmemh("main_d.hex", dmem)` 负责上电初始化。64KB 约 8K 个 `RAMD64E`，加上字符显存、字模和串口 FIFO 仍在 7A100T 的 19000 个以内；128KB 会超。

### 3.2 模块划分与文件规划

上板是多文件工程，和 lab09 exp2 一样，在 README 里写明完整构建清单：

```
lab12/exp1_system/
├── sys_top.v          顶层连线、指令 BRAM、毫秒定时器、数码管
├── rv32ip.v           CPU，从 lab10 复制，改 CPU 时两边同步
├── sys_bus.v          数据存储器、总线译码、键盘 FIFO、外设寄存器
├── sys_video.v        VGA 时序、字符显存与字模、图形层与调色板
├── sys_gpu.v          GPU 命令 FIFO、顶点变换、Z-buffer、兔子模型、RGB444 双缓冲帧缓冲与扫描输出
├── sys_keyboard.v     PS/2 帧接收与扫描码转 ASCII
├── sys_serial.v       串口收发、字节转键盘码、硬件加载器
├── sys_audio.v        双通道正弦波、包络、48kHz 采样与 8 位 PWM
├── sys_top.xdc        引脚约束，从 ref.xdc 复制
├── vga_font.txt       16×9 字模，从 lab11 复制
├── sine256.hex        256 点正弦表，tools/make_sine.py 生成
├── bunny_vtx.hex      995 个兔子顶点（含 20 个 UV 接缝复制顶点），tools/obj2scene.py 生成
├── bunny_tri.hex      1904 个兔子三角形，tools/obj2scene.py 生成
├── tex_atlas.hex      256×256 RGB332 纹理图集，tools/make_texture.py 生成
├── main.hex           指令存储器初始化文件，sw/Makefile 或 clang + tools/elf2hex.py 生成
├── main_d.hex         数据存储器初始化文件，同上
├── sw/                软件工程，见第 4 节；irq.c 是中断层，game.c 是打砖块，gpu.c 是兔子查看器
├── tools/             obj2scene.py + bunny.ply、elf2hex.py、board_build.tcl、bisect_synth.tcl 等
├── tests/gfx_tb.v     图形层自检 testbench
├── tests/gpu_tb.v     GPU M1 自检 testbench
├── tests/gpu3d_tb.v   GPU M2 顶点/Z-buffer/剔除/光照自检
├── tests/gpu_clip_tb.v GPU M3 近平面裁剪自检
├── tests/gpu_clip1_tb.v GPU M3 单顶点在内裁剪自检
├── tests/gpu_bunny_tb.v GPU M3 纹理兔子整帧自检
├── tests/gpu_seam_tb.v UV 接缝角度整帧自检
├── tests/gpu_bright_tb.v 亮度透视校正自检
├── rv32im_tb.v        CPU 乘除法自检
├── csr_tb.v           CPU CSR、异常与中断自检
├── sys_game_tb.v      中断、串口鼠标与打砖块全系统自检
├── mines_serial_tb.v  扫雷串口镜像自检
├── audio_tb.v         音频 PWM、音高、包络与静音自检
├── sys_mmio_tb.v      外设与总线的自检 testbench
├── uart_tb.v          串口收发与键映射
├── loader_tb.v        加载器协议
├── sys_uart_tb.v      串口控制台与加载器全系统
├── sys_top_tb.v       全系统 testbench，装入真实 main.hex，用 PS/2 时序敲键
└── README.md          构建文件清单、板上操作、常见问题
```

Vivado 里加入 `sys_top.v`、`rv32ip.v`、`sys_bus.v`、`sys_video.v`、`sys_gpu.v`、`sys_keyboard.v`、`sys_serial.v`、`sys_audio.v`、`main.hex`、`main_d.hex`、`vga_font.txt`、`sine256.hex`、`bunny_vtx.hex`、`bunny_tri.hex`、`tex_atlas.hex`、`sys_top.xdc`，顶层设为 `sys_top`。七个数据文件要被 Vivado 当作设计源文件一起加入，否则 `$readmemh` 找不到文件。

除 CPU 外按功能分成六个 RTL 文件，不再把所有模块塞进 `sys_top.v`。加图形和音频后单文件太长，按键盘、视频、串口、音频分组更好读：

| 文件 | 模块 | 作用 |
| :--- | :--- | :--- |
| `sys_top.v` | `sys_top` | 时钟分频、复位、CPU 与各外设连线 |
| | `sys_imem` | 64KB 指令 BRAM，`$readmemh("main.hex")`，上升沿读，加载器写口 |
| | `tick_ms` | 100MHz 分频出 1ms 脉冲，累加 32 位毫秒计数 |
| | `seg7` | 八位数码管动态扫描 |
| `sys_bus.v` | `sys_bus` | 总线译码、64 项键盘 FIFO、字符显存与图形写选通、外设寄存器、串口控制寄存器、音频影子寄存器 |
| | `sys_dmem` | 64KB 数据 LUTRAM，上升沿读整字，下降沿按 `memop` 读改写 |
| `sys_video.v` | `sys_video` | 字符层与图形层的像素合成，两路都延迟三拍对齐 |
| | `vga_ctrl` | 640×480@60Hz 时序，25MHz 像素时钟，输出字符行列坐标 |
| | `sys_gfx` | 320×240 8 位索引色帧缓冲、256 项调色板、清屏引擎 |
| `sys_keyboard.v` | `ps2_keyboard` | PS/2 同步、奇校验、扫描码 FIFO |
| | `ps2_ascii` | 扫描码转 ASCII，处理 Shift、`F0` 断码、`E0` 扩展码 |
| `sys_serial.v` | `sys_serial` | 串口顶层，合并发送 FIFO、键码映射与加载器 |
| | `uart_rx`、`uart_tx` | 115200 8N1 收发 |
| | `uart_keymap` | 串口字节转键盘控制码 |
| | `uart_loader` | 硬件加载器状态机 |
| `sys_audio.v` | `sys_audio` | 双通道 32 位相位累加器、256 点正弦表、8 位包络、48kHz 采样、8 位 PWM 与开漏输出 |

### 3.3 时钟与复位

- `CLK100MHZ`（E3）是唯一输入时钟。
- CPU 时钟用 100MHz 四分频得到的 25MHz。`div_cnt` 每 10ns 加一，`div_cnt == 3` 时给出一个 10ns 高的脉冲，经 `BUFG` 送到 CPU，周期 40ns，和 lab09/lab10 的 `DIV_BITS=2` 一致。XDC 里对应 `-edges {1 3 9}`。
- VGA 像素时钟取 `div_cnt[1]`，也是 25MHz，但占空比 50%，经另一个 `BUFG` 输出，XDC 里对应 `-edges {5 9 13}`。两个时钟同源，字符显存的读写都在 `pclk` 域，CPU 侧的写电平在 `cpu_clk` 周期内保持稳定，不需要额外的跨时钟握手。
- iverilog 没有 Xilinx 原语，`sys_top.v` 用 `ifdef __ICARUS__` 把两处 `BUFG` 换成直连，仿真和上板共用一份代码。
- 键盘同步、FIFO 都在 CPU 时钟域；PS/2 的 `PS2_CLK`、`PS2_DATA` 先打三拍再采样。
- 复位用 `CPU_RESETN`（C12，低有效），或用 `BTNC`（N17，高有效）加同步复位。上电复位计数器至少 2ms，保证 BRAM 初始化完成。
- 不要用门控时钟做“暂停 CPU”，本实验不需要串口在线调试；如果做，见 3.7 的注意事项。

### 3.4 字符显示

直接沿用 lab11 的结构：

- 640×480@60Hz，行时序 96/48/640/16，场时序 2/33/480/10，像素时钟 25MHz。
- 30 行×70 列字符，每个字符 16 行×9 列像素，字模取 `vga_font.txt` 的 12bit 行数据，bit0 是最左像素。
- 显存 32 行×128 列，多出的 2 行做环形缓冲。VGA 扫描第 `v_row` 行时，实际读 `(top_row + v_row) mod 32`。
- `top_row` 由 CPU 写 `0x0021_0000`，软件滚屏时加一，并负责把新的底行清空。硬件不自动清屏、不自动滚屏。
- 显存写端口由 CPU 的 `sb` 驱动：`addr = {row[4:0], col[6:0]}`，只取 `ddatain[7:0]`。
- 光标由硬件绘制，已实现：软件把 `{物理行[4:0], 列[6:0]}` 写到 `0x0021_0004`，硬件先做 `(物理行 - top_row) mod 32` 换成屏幕行，只在结果小于 30 时在对应字符格的最下面一行画一条 7 像素宽的横线，按约 1.5Hz 闪烁。少写这一步减法，滚屏后光标会整体下移 `top_row` 行，滚过几十行以后直接移出屏幕。

字模与 lab11 一致：地址是 `{chr, v_line}`，每行 12 bit，高 3 bit 为 0，bit0 是最左像素，`pix_col` 取 0 到 8，第 9 列留空。现用版本是 lab11 2026-11-20 的修正版，0xB0–0xDF 的块元素和制表符已经右移对齐。

行模型沿用 lab11 最近定下的约定：提示符只出现在按回车产生的逻辑行行首，行满 70 列自动换行产生的续行从第 0 列接着写，不再打印 `> `。C 软件里主循环在每条命令结束后输出提示符即可满足这一点，`putch` 处理行满换行时不要输出提示符。

显示调试顺序：先显示固定字符串，再验证 CPU 用 `sw`/`sb` 写显存，最后接 C 的 `putch`。

### 3.5 键盘

硬件沿用 lab11：PS/2 帧同步、奇校验、扫描码 FIFO，再用 `ascii_of` 转 ASCII。转换后的 ASCII 进入 64 项 FIFO，并把特殊键映射成控制字符：

| 按键 | 送入 FIFO 的值 |
| :--- | :--- |
| 可打印字符 | 对应 ASCII |
| Enter | `0x0A` |
| Backspace | `0x08` |
| Tab | `0x09` |
| Up / Down / Right / Left | `0x11` / `0x12` / `0x13` / `0x14` |
| Home / End / Delete | `0x01` / `0x05` / `0x7F` |
| Ctrl + 字母 | `0x80` 加字母序号，Ctrl+A 是 `0x81`，Ctrl+L 是 `0x8C` |
| 其它功能键 | 丢弃 |

现版本 `sys_top.v` 的 `ps2_ascii` 在按键解析状态机里先判断 Tab 的扫描码 `8'h0D`，不能靠 `ascii_of` 的输出区分，因为 Enter 的 ASCII 也是 `0x0D`。方向键、Home、End、Delete 在 `E0` 扩展码分支里解析，释放码 `E0 F0 xx` 不产生字节。这些控制字节都小于 `0x20`、等于 `0x7F`，或者最高位为 1，不会和可打印字符冲突，软件按值分派即可。Ctrl 组合键单独占 `0x81` 到 `0x9A` 这一段，避免和 Home、End 的 `0x01`、`0x05` 撞车。

CPU 侧接口：

- 读 `0x0030_0000` 取队首 ASCII，不出队；
- 读 `0x0030_0004` 看 `valid`、`overflow`；
- 写 `0x0030_0008` 任意值，队首出队。

**不要用“读数据寄存器即出队”的写法。** CPU 没有独立的 load 使能信号，`dmemaddr` 在 stall 和连续指令期间会保持多个周期，读副作用会导致一次按键被消费多次。用一次显式 store 出队最稳。

替代方案是 `lab12.pdf` 12.2.3 描述的环形缓冲区：显存之外再开 32 个扫描码槽位，CPU 写 `head`，键盘写 `tail` 和数据。这个方案更贴近指导书，但软件和总线译码都更复杂。实现里用 64 项硬件 FIFO。

### 3.6 定时器、开关、LED

- 定时器：100MHz 计数到 100000 产生 1ms 使能，32 位毫秒计数从 0 累加。`time` 命令把它换算成 `时:分:秒` 或直接显示秒数。
- 开关：`0x0050_0000` 返回 `{16'b0, SW[15:0]}`，可以留作调试选择项，例如选择启动程序。
- LED：`0x0060_0000` 锁存，低 16 位接 `LED[15:0]`。建议把 `LED[15:8]` 接调试状态，`LED[7:0]` 接最近一次键盘 ASCII，方便上板定位。
- 七段数码管：可选，用 lab09 的动态扫描模块显示 PC 或某个调试寄存器。若显示 PC，需要 CPU 输出 `pc` 调试端口，或者从 CPU 内部层次化引用，不建议为了显示 PC 改 CPU 端口。

### 3.7 串口控制台与加载器（已完成）

`lab12.pdf` 12.4 和 `refs/01` 给出了完整方案：`serial_tx`、`serial_rx`、`uart_port` 状态机，通过 `i`/`d`/`r`/`q` 命令加载 `main.hex`、`main_d.hex`，通过拉低 CPU 时钟暂停 CPU。

要点：

- 波特率 115200，8 位数据，奇校验，1 位停止位。`clkgen #(115200)` 产生 16 倍过采样时钟，收发都在位中间采样。
- `uart_port` 的 `clk` 用 CPU 时钟，`clk100m` 用 100MHz 给串口模块。
- 加载时用 `uart_halt` 停 CPU，并切换指令/数据存储器的地址、时钟、写使能；存储器时钟要和 UART 时钟错开半周期。
- 该功能不是验收必需项。实现时先让不带串口的系统跑通，否则调试工具本身会成为新的故障源。
- 实际实现与 `refs/01` 的参考代码有三处不同：帧格式用 8N1 而不是 8O1，PC 终端只配一套参数；接收不做 16 倍过采样，而是每位在 104/108/112 三个偏移采样后多数表决；加载命令用 `#I/#D/#C/@/字/#R`，和 `main.hex` 的 `@字地址` 格式直接对齐，主机脚本只需要加前导命令和后缀。
- 若实现，注意 `lab12.pdf` 的提醒：Verilog 里的缓冲区不是 C 数组，不要在同一周期对同一缓冲区的多个位置读写；输出多个字符要分多个周期写。

### 3.8 音频输出（已完成）

`sys_audio.v` 在 100MHz 域工作，CPU 写脉冲保持 40ns，足够被采样四个周期，不需要跨时钟握手。

- 采样率 48kHz：27 位累加器每周期加 48000，达到 $100000000-48000$ 时减去同一个数，进位即采样使能，长期平均正好 48kHz。
- 音调：32 位相位累加器每采样加一次 `step`，取 `phase[31:24]` 查 256 点正弦表。`step = f * 2^32 / 48000`，软件用 `f * 89478` 近似。
- 包络：门控打开时每采样加一，关闭时减一，约 5.3ms 走完全量程，避免按键爆音。
- 混音：两路按 `env * vol / 256` 加权，再与静音中点 128 做加权平均；两路同时满音量时增益减半，保证不溢出。
- PWM：8 位计数器自由运行，载波 $100\text{MHz}/256=390.6\text{kHz}$，低电平占空比 $1-\text{mix}/256$。`AUD_PWM` 只驱动 0 或 z，板上上拉到模拟 3.3V；`AUD_SD` 恒为 1。
- 软件在 `sw/audio.c`：`beep`、`note`、`piano`、`music`、`vol`。`music` 把 `音名[#]八度:毫秒` 的曲谱字符串解码成频率和时值，Ctrl+C 停止。复位默认音量 32，约为满量程的八分之一，避免第一次接耳机时超过正常交谈的响度；`vol` 不带参数显示当前值。

### 3.9 CPU 升级到 RV32IM

M 扩展的八条指令在 EX 阶段实现。`mul/mulh/mulhsu/mulhu` 用 64 位乘积组合完成，`mulh` 取有符号乘积的高 32 位，`mulhsu` 一个操作数有符号、另一个无符号，`mulhu` 两个都无符号。乘法和原有 ALU 一样单周期。

`div/divu/rem/remu` 用恢复余数法迭代 32 拍。EX 阶段检测到除法指令后拉高 `div_wait`，阻塞 IF/ID/EX、给 EX/MEM 插气泡，除法器每拍左移一位并试减。除零时商为 `0xFFFFFFFF`、余数为被除数；`INT_MIN / -1` 时商为 `INT_MIN`、余数为 0，和 RISC-V 规范一致。除法期间不接受中断，也不判异常，避免用旧操作数下结论。

软件默认 `-march=rv32im -O2`，不链接 `mul.c`。当前固件有 72 条 M 扩展指令，`main.hex` 约 6262 字。`Makefile` 保留 `RV32I=1` 开关，可以把 `ARCH` 换回 `rv32i` 并链上 `mul.c`，用于对比没有硬件乘除法的版本。

### 3.10 CSR、异常与中断

CPU 实现机器模式的 `mstatus`、`misa`、`mie`、`mtvec`、`mscratch`、`mepc`、`mcause`、`mtval`、`mip`。`mstatus` 只保留 MIE bit3 和 MPIE bit7，`mie` 只保留 MEIE bit11，`mip` 的 MEIP bit11 直接跟随 `irq_ext`。CSR 指令在 EX 阶段读旧值、写新值，写 CSR 的指令在 EX 时让 ID 停一拍，保证紧接着的 CSR 读能看到新值。

同步异常在 EX 阶段判定：非法指令、`ecall`、`ebreak`、非对齐 load/store。中断在 ID 阶段接收，要求 `mstatus.MIE`、`mie.MEIE`、`irq_ext` 同时有效，且流水线没有阻塞、EX 没有正在解决的跳转、IF/ID 不是空泡。中断的 `mepc` 指向还没执行的那条指令，`mret` 不加 4；`ecall/ebreak` 在软件里把 `mepc` 加 4。

中断控制器在 `sys_bus.v`，三个寄存器：`0x00D0_0000` PEND、`0x00D0_0004` MASK、`0x00D0_0008` ACK。PEND bit0 定时器、bit1 键盘 FIFO 非空、bit2 鼠标、bit3 串口。定时器和串口是粘滞位，写 ACK 清；键盘和鼠标是电平，弹出 FIFO、写 `MOUSE_ACK` 后自然撤销。`irq_ext = |(PEND & MASK)`。

软件在 `sw/irq.c`。陷阱入口保存 x1、x3 到 x31 共 128 字节，把 `mcause/mepc/mtval` 传给 C 的 `trap_c`。中断处理里定时器只累加计数，键盘把硬件 64 项 FIFO 搬进 256 字节软件环形缓冲，鼠标读走累计位移和按键后应答。`getchar` 先取环形缓冲，空时才关中断查硬件 FIFO，所以命令行输入仍然逐字符正确。

### 3.11 串口鼠标与打砖块

J5 的 USB HOST 同时只能接一个 HID 设备，接鼠标就没了键盘，所以鼠标走 J6 的串口。主机脚本 `tools/serial_mouse.py` 在 Linux 从 `/dev/input/mice` 读相对位移，在 Windows 轮询光标位置，按 115200 发 `1B 5B 4D btn dx dy` 六字节包。`sys_serial.v` 里的 `uart_mouse` 只吞掉包头后的三个 payload，包头 `ESC [ M` 在键映射里本来就是一个被丢弃的完整序列，所以方向键 `ESC [ A` 不受影响。

鼠标寄存器在 `0x0030_0010` 到 `0x0030_0020`：累计 `dx/dy` 是 16 位有符号并饱和，按键三位，状态 bit0 表示有待处理事件，写 `MOUSE_ACK` 清位移和状态、保留按键。鼠标事件同时送 PIC bit2。

打砖块在 `sw/game.c`。320×240 图形，10×5 块砖，三条命，挡板在最下面。鼠标水平位移一比一映射到挡板，左右方向键每次移动 6 像素，空格或鼠标左键发球，`P` 暂停，`Q`/`Esc`/Ctrl+C 退出。

扫雷默认只画 VGA；`mines s [种子]` 会把棋盘用 ANSI 光标定位增量镜像到串口，只发变化的格子和选中标记，状态行带 `sel: 行,列`，适合只用串口玩。打砖块画面用增量重画：第一帧画好砖块和 HUD，之后每帧只清挡板、球和被打掉砖块占过的矩形，再把受影响的活砖块补画回来，单帧只有几百个 32 位写；帧率直接对 VGA 场消隐的上升沿，固定 60Hz，不在 16ms 定时器和 60Hz 之间产生差拍。`breakout test` 不开图形、不等按键，跑 200 步确定性物理，检查挡板限幅、三面墙反弹、挡板反弹、砖块消失、掉命重置和速度上界。

## 4. 软件设计

### 4.1 工具链与编译

使用 `refs/04` 里的 Makefile 和 `sections.ld`。关键点：

- 编译器用 `riscv32:12` 镜像里的 `riscv64-linux-gnu-gcc`，用 `RISCV_PREFIX=riscv64-linux-gnu-` 覆盖 Makefile 的默认前缀。
- 编译参数显式带 `-march=rv32i -mabi=ilp32`。`riscv64-linux-gnu-gcc` 默认生成 RV64，不加这两个参数会得到 CPU 不支持的指令。
- 加 `-Wl,--build-id=none`。Ubuntu 22.04 的交叉 GCC 默认生成 `.note.gnu.build-id`，会被链接到地址 0，把 `.text` 推到 `0x24`，导致 ROM 的第一个字不是入口指令。`refs/04` 的示例 Makefile 没有这个选项，容器里要手动补。
- Makefile 的 hex 生成用了 `strtonum()`，需要 `gawk`。Ubuntu 默认的 `mawk` 会报 `function strtonum never defined`，`riscv32:12` 镜像里已经装了 `gawk`。
- `-static -mcmodel=medany -nostdlib -nolibc -nostartfiles -Tsections.ld`。
- 链接脚本把 `.text` 放在 `0x0000_0000`，`.rodata`、`.data`、`.bss` 放在 `0x0010_0000`，栈顶 `0x0010_fffc`，堆从 `ALIGN(1024)` 开始。
- `entry` 放在 `.text` 最前面，用内联汇编设置 `sp = 0x0010_fffc`，再调用 `main`。`main` 不允许返回，末尾死循环。
- Makefile 用 `objcopy -O verilog` 生成 `main.tmp`，再用两段 awk 分别生成 `main.hex`（代码段）和 `main_d.hex`（数据段），以及 Vivado 用的 `.coe`。
- 没有硬件乘除法时，把 `mul.c` 里的 `__mulsi3`、`__udivsi3`、`__umodsi3` 一起编译链接，否则 `*`、`/`、`%` 会链接失败。

在 `lab12/exp1_system` 目录下用容器编译：

```bash
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work/sw riscv32:12 bash -lc '
    make RISCV_PREFIX=riscv64-linux-gnu- \
         RISCV_GCC_OPTS="-march=rv32i -mabi=ilp32 -static -mcmodel=medany \
         -fvisibility=hidden -Wl,--build-id=none -Tsections.ld \
         -nostdlib -nolibc -nostartfiles"'
```

编译后用 `riscv64-linux-gnu-objdump` 检查 `main.dump`，重点看 `entry` 是否在 `0x0`、第一条是否是 `addi sp,sp,-16` 一类指令，以及 `entry` 里是否有 `lui sp,0x110` 再 `addi sp,sp,-4`。

### 4.2 地址与初始化文件的对齐

这是最容易出错的地方，写代码前先确认：

- `main.hex` 里的 `@` 地址是**字地址**，来自 `(byte_addr % 262144) / 4`。代码段从 `@00000000` 开始，正好对应 `imem[0]`。
- 数据段起始 `0x0010_0000` 经过 `% 262144` 后是 `@00000000`，不是 `@00004000`。`main_d.hex` 是一个从 0 开始的独立数据镜像，必须用 `$readmemh("main_d.hex", mem)` 装入 dmem 的 0 号单元。
- `dmem` 按 16384 字（64 KiB）定义，用 `addr[15:2]` 做索引：`0x0010_0000` 映射到 0，`0x0010_FFFC` 映射到 0x3FFF，正好覆盖 64 KiB。`sel_dmem` 用 `addr[31:16] == 16'h0010` 精确选中这一段，0x0011_xxxx 不再别名到 dmem。栈顶随之改到 `0x0010_FFFC`，`entry` 里 `lui sp,0x110` 再 `addi sp,sp,-4`。
- `imem` 用 `addr[15:2]` 做索引，64 KiB 对应 16384 字。
- 每次改 C 代码后重新 `make`，并检查 `main.dump` 的前几条指令、`main.hex` 的 `@` 行、`main_d.hex` 是否非空。
- BRAM IP 如果用手写 `reg` 数组，综合时确认没有推断出 output register；用 IP 核时务必取消 “output register”，否则读数据晚一个周期（`lab00/实验问题指导.md`）。

### 4.3 软件结构

```
sw/
├── Makefile
├── sections.ld
├── sys.h        MMIO 地址、寄存器位定义、库函数声明
├── sys.c        putch/puts/put_dec/清屏/滚屏/getchar/时钟读取
├── audio.c      音频 MMIO、音名与曲谱解码、钢琴和音乐播放
├── gfx.c        图形绘图函数与五个演示
├── mines.c      扫雷
├── main.c       entry、命令解析、hello/time/fib/help
└── mul.c        软件乘除法
```

已实现的库函数：

| 函数 | 作用 |
| :--- | :--- |
| `void vga_init(void)` | 清空 32×128 显存，起始行写 0，光标归零 |
| `void putch(char c)` | 处理 `\n`、`\b`、普通字符；行满 70 列自动换行；到底部滚屏 |
| `void puts(const char *s)` | 逐字符输出 |
| `void put_dec(int v)` | 十进制输出，支持负数 |
| `int getchar(void)` | 轮询键盘状态，有数据则读数据、写弹出寄存器、返回 ASCII；无数据返回 -1 |
| `int readline(char *buf, u32 max)` | 打印提示符，读入一行并做行编辑，返回字符数 |
| `void put_hex(u32 v, u32 digits)` | 十六进制输出，固定位数补 0 |
| `void history_dump(void)` / `history_clear(void)` | 打印、清空命令历史 |
| `u32 millis(void)` | 读毫秒定时器 |
| `int streq(const char *a, const char *b)` | 字符串比较，代替不存在的 `strcmp` |
| `void audio_beep(u32 freq, u32 ms)` | 响一声，结束后关闭音频 |
| `void audio_note(u32 freq)` | 持续音，频率 0 停止 |
| `void audio_piano(void)` | 键盘钢琴，13 键映射 C4 到 C5，上下键换八度 |
| `void audio_music(u32 n)` | 解码曲谱字符串并逐音符播放，Ctrl+C 停止 |
| `void audio_volume(u32 v)` | 设置音量 0 到 255 |
| `void irq_init(void)` | 装 `mtvec`、开 PIC 定时器/键盘/鼠标、置 `mstatus.MIE` |
| `u32 irq_ticks_get(void)` / `u32 irq_count_get(void)` | 定时器中断次数、中断总次数 |
| `u32 irq_trap_count(void)` | 同步异常次数，正常为 0 |
| `int mouse_read(int *dx, int *dy, u32 *btn)` | 取累计位移和按键，没有事件返回 0 |
| `void game_breakout(void)` / `void game_breakout_test(void)` | 打砖块主循环、确定性物理自检 |
| `u32 irq_lock(void)` / `void irq_unlock(u32)` | 关中断并保存原 MIE，成对使用 |

`readline` 是命令行编辑的核心：

- 缓冲最多 79 个字符，另有一个插入位置。提示符占屏幕偏移 0 和 1，第 k 个字符占偏移 2+k，行号是偏移除以 70，列号是偏移对 70 取余。
- 编辑开始时记下提示符所在行的**物理行**，滚屏只改 `top_row`，物理行不变，所以按键触发的自动滚屏不会打乱重画。
- 在行尾追加、删除行尾字符时只重画一格；其余情况整行重画，重画时按行、列递推显存地址，不对每个字符做除法。
- 上下方向键在 8 条历史里翻找，回到第 0 层时恢复编辑到一半的内容；Tab 只补第一个词，唯一候选补全后加空格，多个候选补到公共前缀。

`scroll` 是 `sys.c` 里的静态函数，由 `newline` 和行满换行调用，不对外暴露。所有 MMIO 指针都加了 `volatile`，否则 `-O2` 下轮询循环会被优化掉。

命令解析的现实现：

1. `main` 循环用 `getchar()` 逐字符读入，遇 `\n` 结束；`\b` 删除缓冲区最后一个字符并回退屏幕光标；行满 70 列时由 `putch` 自动换行，续行不打印提示符。行缓冲 `LINE_MAX = 79`。
2. 去掉行首尾空格，按第一个空格拆成命令名和参数。
3. 分派：
   - `hello`：输出 `Hello World!`；
   - `time`：读毫秒计数，输出 `time: <秒> s`；
   - `fib n`：参数用十进制解析，迭代计算，`n > 46` 时输出 `fib: n too large, max 46`；
   - `beep [f] [ms]`、`note f`、`piano`、`music [n]`、`vol v`：音频命令，频率上限 20000Hz；
   - `irq [n]`：打印定时器中断次数、中断总次数和同步异常次数，带 n 时等 n 个 tick 再打印一次；
   - `mouse`：打印最近一次鼠标事件的 `dx/dy/btn`；
   - `bench [n]`：整数乘加异或移位负载，打印耗时和每秒操作数；
   - `breakout [test]`：图形打砖块，`test` 只跑物理自检；
   - `help`：输出命令列表；
   - 其它：输出 `Unknown Command`。
4. 每条命令结束输出新的提示符 `> `。

### 4.4 板上交互约定

- `CPU_RESETN` 复位系统，屏幕清空并显示提示符。
- 键盘接开发板的 USB HID 口，PS/2 信号由该接口提供；串口调试用的 USB 口与下载线共用，两者是开发板上不同的 USB 接口，不要接错。
- VGA 接显示器，分辨率 640×480。
- 可选：`SW[0]` 选择启动后自动跑自检程序还是进入终端。

## 5. 分阶段实施计划

按顺序做，每一阶段都有独立可观察的结果。不要一次把软硬件全部接起来再上板。

### 阶段 0：确认 CPU 与工具链（已完成）

lab09 和 lab10 的 CPU 已在 25MHz 下上板复核，四个程序的结果与报告一致。lab10 自动模式下 LED 看到的是停机地址 `hang`、`hang+4`、`hang+8` 的按位或，单步模式才是单个地址，这是流水线在 EX 阶段确定跳转后冲刷的正常现象。

- 把要用的 `rv32ip.v` 复制进 `lab12/exp1_system`，保持时钟和存储器时序与 lab10 完全一致，不同时改 CPU 和总线。
- 用 Docker 的 `iverilog:12` 做仿真预检，用 `riscv32:12` 做 RV32 汇编、链接、反汇编和 C 编译；先运行 `tools/riscv32/check.sh`。
- Hello World 已编译出 `main.hex`、`main_d.hex`，`entry` 在 `0x0`，`sp` 初始化正确。
- 产出：CPU 副本、可复现的 Docker 编译命令。

### 阶段 1：显示通路（已完成，仿真通过）

- `sys_top.v` 的 VGA、字模、显存部分已写完，CPU 写显存后屏幕显示固定字符。
- 产出：`sys_top.v` 的显示部分、`sys_mmio_tb.v` 的显存读写用例。

### 阶段 2：键盘通路（已完成，仿真通过）

- 已接入 `ps2_keyboard`、`ascii_of`、64 项 FIFO 和 `0x0030_00xx` 寄存器。
- `sys_mmio_tb.v` 用 PS/2 时序发键，检查 FIFO 的 valid、ASCII 值、读不出队、写弹出寄存器后出队。
- 产出：键盘 FIFO、`sys_mmio_tb.v` 的键盘用例。

### 阶段 3：C 软件与完整终端（已完成，仿真通过）

- `sw/` 下的 `main.c`、`sys.c`、`sys.h`、`mul.c`、`Makefile`、`sections.ld` 已写完，`main.hex`、`main_d.hex` 已生成。
- `putch` 已实现换行、退格、行尾换行、滚屏；命令解析支持 `hello`、`time`、`fib n`、`help` 和未知命令。
- `sys_top_tb.v` 装入真实的 `main.hex`，用 PS/2 时序输入并检查屏幕内容，覆盖 hello、time、fib、未知命令、退格、滚屏，输出 `TEST PASSED`。
- 还需要在板上逐条验证：`hello`、`time`、`fib 10`、`fib 46`、乱输入、连续回车、退格到行首、输入超过 30 行触发滚屏。

### 阶段 4：稳定性与整理（已完成）

- 上板验收已完成，结果记录在报告 5.3 节；长时间运行和连续快速输入留作回归观察。
- 把 CPU 主频从 25MHz 试到 50MHz，记录是否稳定；不稳定就回到 25MHz。
- 清理综合警告，重点检查 `Synth 8-373`（锁存器）、`8-689`（位宽）、`8-6859`（多驱动）、`8-151`（不可达分支）。
- 核对 `README.md` 的构建文件清单、板上操作、编译命令、常见问题。
- 产出：可复现的最终工程。

### 阶段 5：可选扩展

按兴趣选做，不影响基本验收：

1. 串口控制台与加载器，见 3.7，已完成；
2. 硬件乘除法，升级到 RV32IM，已完成，见 3.9；
3. 定时器中断、键盘中断，已完成，见 3.10；
4. 控制 LED、七段数码管，已完成；
5. 图形模式与绘图库，已完成，见 `EXTEND.md` 3.5；
6. PWM 音频、键盘钢琴与曲谱播放，已完成，见 3.8 和 `EXTEND.md` 3.2；
7. 串口鼠标与图形打砖块，已完成，见 3.11；
8. 移植 PA 的 AM、跑 benchmark，未做。

## 6. 验证计划

### 6.1 功能仿真

按 AGENTS.md 的要求，每个上板子实验都要有自检 testbench，只选代表性用例，不穷举。

目前有十六个 testbench，全部在 iverilog 下 `TEST PASSED`：

| testbench | 层次 | 覆盖 |
| :--- | :--- | :--- |
| `uart_tb.v` | 模块级 | 115200 位宽与帧格式、发送 FIFO 满与清空、帧错误、背靠背字节、字节到键码 |
| `loader_tb.v` | 模块级 | `ESC L` 进入、banner、`#I/#D/#C/@/字/#R`、重复地址覆盖、清零写次数 |
| `sys_mmio_tb.v` | 外设级 | 显存、起始行与光标、dmem 四种位宽、栈顶、LED 与开关、PS/2、FIFO 语义、串口 MMIO |
| `gfx_tb.v` | 外设级 | 调色板读回、帧缓冲字节写、清屏引擎周期数、2 倍放大、字符叠加 |
| `gpu_tb.v` | 模块级 | GPU 命令 FIFO、清屏、屏幕空间三角形、屏幕外负坐标裁剪、统计、fence、翻页、RGB444 扫描输出 |
| `gpu3d_tb.v` | 模块级 | GPU M2 矩阵透视、背面剔除、Z-buffer、深度清除、平面光照 |
| `gpu_clip_tb.v` | 模块级 | GPU M3 近平面裁剪成四边形拆两个三角形、全在外跳过 |
| `gpu_clip1_tb.v` | 模块级 | GPU M3 近平面单顶点在内裁剪 |
| `gpu_bunny_tb.v` | 模块级 | GPU M3 纹理兔子整帧统计（tri=761，pix=21764）和代表像素检查 |
| `gpu_seam_tb.v` | 模块级 | 正对圆柱 UV 原接缝的整帧统计（tri=723，pix=24978）和中央像素检查 |
| `gpu_bright_tb.v` | 模块级 | 大深度差三角形的亮度透视校正像素检查 |
| `audio_tb.v` | 外设级 | 48kHz 采样数、A4 音高、包络上升与释放、PWM 载波与中点占空比、高阻静音 |
| `rv32im_tb.v` | CPU 级 | 37 个乘除法结果，含负数、除零、`INT_MIN / -1` |
| `csr_tb.v` | CPU 级 | CSR 读写与冒险、ecall/ebreak、非法指令、非对齐访存、外部中断入口 |
| `sys_uart_tb.v` | 系统级 | 串口上的终端输出、`ESC L` 装载小程序、imem/dmem/`cpu_hold`/PC |
| `sys_game_tb.v` | 全系统 | 串口鼠标包、定时器中断、`breakout test`、真实游戏主循环的挡板与发球 |
| `mines_serial_tb.v` | 全系统 | 串口发 `mines s 7`，检查 ANSI 棋盘标题、`#`、`moves:` 和退出 |
| `sys_top_tb.v` | 全系统 | 真实 C 程序、PS/2 敲键、扫雷、`gfx test`、`note 523` 的音频 MMIO |

**`sys_mmio_tb.v`（外设级，快）**

- 例化显存、键盘 FIFO、定时器与地址译码模块，用 TB 模拟 CPU 总线。
- 用例：
  1. 向显存写字符，读回检查；
  2. 写起始行寄存器，检查显示行计算；
  3. 用 PS/2 时序发 `a`，检查 FIFO `valid`、ASCII 值；
  4. 连续发两个字符，检查读不出队、写弹出寄存器后出队；
  5. 发 Tab、方向键、Home/End/Delete，检查送出的控制字节，并确认释放码不出队；
  6. 定时器在 1ms 后加一。
- 结束打印 `TEST PASSED` / `TEST FAILED`，`$finish`。

**`rv32im_tb.v` 和 `csr_tb.v`（CPU 级，快）**

- 只例化 `rv32ip`，用 `tests/tb_cpu/` 下的汇编程序和 `$readmemh` 装入指令存储器。
- `rv32im_tb` 把 37 个乘除法结果写到数据存储器后逐项比对，含负数、除零和 `INT_MIN / -1`。
- `csr_tb` 检查 CSR 读写与读写冒险、ecall/ebreak、非法指令、非对齐访存；从 testbench 拉高 `irq_ext`，检查中断入口的 `mepc`、`mcause` 和 `mstatus.MIE/MPIE`。

**`sys_game_tb.v`（全系统，慢）**

- 装入真实的 `main.hex`，用 PS/2 敲命令、用 115200 时序发鼠标包。
- 覆盖 `mouse` 命令、`breakout test`、`irq 3` 的 tick 增量。
- 真正进入 `breakout`：右方向键和鼠标把挡板从 140 移到 146、186，空格发球后球向上运动，`Q` 退出后图形模式关闭。
- 仿真约 100ms，内部超时保护 250ms。

**`mines_serial_tb.v`（全系统，慢）**

- 通过 UART 发 `mines s 7`，后台接收 `UART_RXD_OUT`，检查出现 `MINES`、`#` 和 `moves:`。
- 再发 `q`，确认 VGA 提示符回到第 0 行；仿真约 125ms。

**`sys_top_tb.v`（全系统，慢）**

- 例化完整 `sys_top`，装入 `sw/Makefile` 生成的真实 `main.hex`、`main_d.hex`，不另写测试汇编。
- TB 按 PS/2 帧时序敲键，层次化读 `charmem` 逐行比对，覆盖：开机标题与提示符、`hello`、`fib 10`、`fib 46`、`fib 47`、`time`、未知命令、Shift 大小写、退格、行尾自动换行、滚屏。
- 行编辑部分另加：左右方向键在行内插入、Tab 补全、上下键翻历史、Home/Delete/End。
- 光标检查两项：把光标寄存器里的物理行减去 `top_row` 与当前行比较；等 VGA 扫描到光标格时，`cursor_here` 必须为 1。第二项能抓到"物理行直接和扫描行比较"的错误，滚屏后物理行是 30，屏幕上没有第 30 行，光标就画不出来。
- 第二阶段复位后单独测命令与 Ctrl 组合键，复位不会清数据段，历史命令要先 `history clear` 才能算准行号。
- 第三阶段用 `mi` + Tab 补全进入 `mines 7`，按固定种子逐格比对棋盘，覆盖翻开、洪泛、插旗、踩雷、重开、退出。
- 仿真时间约 70ms，Vivado 里不要用默认 1000ns，testbench 内部超时保护 300ms。
- 先在本机用 iverilog 做语法和行为预检：

```bash
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "RTL='sys_top.v rv32ip.v sys_bus.v sys_video.v sys_keyboard.v sys_serial.v sys_audio.v'; \
            iverilog -g2012 -Wall -s sys_top_tb -o /tmp/sim.out $RTL sys_top_tb.v && \
            vvp /tmp/sim.out"
```

  `$readmemh` 的文件要在工作目录里，仿真前把 `main.hex`、`main_d.hex`、`vga_font.txt` 拷过去。也可以用仓库的 `tools/iv.sh <相对目录> <顶层模块>`，它会挂载整个仓库并用容器里的 iverilog 编译该目录下的 `*.v`。testbench 会写 `*.vcd`，仓库根目录的 `.gitignore` 已经忽略这类文件，跑完可以删掉。

### 6.2 上板检查表

| 检查项 | 预期 |
| :--- | :--- |
| 上电/复位 | 屏幕清空，左上角显示 `> ` |
| 普通字符 | 按键立即回显，大小写和 Shift 正确 |
| 行尾 | 输入到第 70 列自动换行，续行不重复输出 `> ` |
| Enter | 光标移到下一行行首，显示新提示符 |
| Backspace | 删除前一个字符，光标回退；行首退格不越界 |
| 左右方向键 | 光标在行内移动，新字符插在光标处，右侧内容不丢 |
| Home / End / Delete | 光标跳到行首、行尾，Delete 删掉光标右边的字符 |
| Tab | `fi` 补全为 `fib `，`he` 只补到 `hel` |
| 上下方向键 | 取回上一条命令，再按下方向键恢复空行 |
| Ctrl+A / Ctrl+E / Ctrl+U | 光标跳到行首、行尾，清空当前行 |
| Ctrl+L / Ctrl+C | 清屏并保留输入；放弃当前行并显示 `^C`，跨两行的输入行也要打在对的行尾 |
| `echo` / `sw` / `led` / `history` / `clear` | 参数原样打印；开关值正确；LED 随 `led` 改变；历史带序号；清屏后只剩提示符 |
| 光标 | 紧跟最后一个字符，滚屏后仍贴着提示符，不跑行、不消失 |
| 滚屏 | 输入超过 30 行后整体上移，最下面一行清空 |
| `hello` | 输出 `Hello World!` |
| `calc 1+2*3` / `calc (1+2)*3` / `calc -7/2` | 输出 `7` / `9` / `-3` |
| `calc 10/0` | 输出 `calc: divide by zero` |
| `mem 0x300004 1` | 输出 `00300004: 00000000` |
| `mines 7` 后按回车 | 左上角洪泛出一片，第 0 行第 3 列是 `1`，第 4 列仍是 `#` |
| 扫雷踩雷 | (4,1) 是雷，翻开后显示 `*`，状态行显示 `BOOM!` |
| 扫雷 `R` / `Q` | 重开回到全 `#`，退出回到 `> ` 提示符 |
| `time` | 输出递增的时间 |
| `fib 10` | 输出 `55` |
| 未知命令 | 输出 `Unknown Command` |
| 连续快速输入 | 不丢字符，FIFO 不溢出 |
| 串口输出 | 115200 8N1 终端与 VGA 显示一致 |
| 串口输入 | 串口敲的命令在两边同时回显，行编辑与 Tab 补全可用 |
| 加载器 | `ESC L` 回 `LOADER`，装载后 `#R` 释放 CPU，程序从头运行 |
| `gfx test` | 8 条等宽彩条、全宽渐变、圆与交叉线，状态栏叠在图形上 |
| `gfx plasma`、`stars`、`cube`、`mandel` | 连续运行流畅，任意键退出后终端正常 |
| `beep 440 500` | 耳机里是 A4，无爆音；默认 32 不吵，`vol 64` 能明显提高响度 |
| `note 523` / `note 0` | 持续音开始和停止，停止后没有残留噪声 |
| `piano` | A W S E D F T G Y H U J K 发出 C4 到 C5，上下键换八度，Q 退出 |
| `music 1` | 小星星旋律完整，Ctrl+C 能立即停止 |
| `irq 5` | 两行 `ticks` 至少相差 5，`trap` 保持 0 |
| `mouse` + 主机鼠标 | 打印的 `dx/dy/btn` 与移动方向、按键一致，鼠标包不出现在命令行 |
| `mines s 7` | 串口出现带 `#` 的 9×9 棋盘和 `sel:` 状态行，方向键移动只更新变化格 |
| `bench 200000` | 打印操作数、毫秒数和每秒操作数，`sum` 每次相同 |
| `breakout` | 图形模式进入，鼠标和方向键都能移动挡板，空格发球，打砖、掉命、`GAME OVER`/`YOU WIN`、`Q` 退出都正常 |
| `breakout test` | 打印 `GAME TEST PASSED` |
| 中断稳定性 | 连续玩几分钟不丢键、不死机，`irq` 的 `trap` 仍为 0 |
| 长时间运行 | 不花屏、不死机 |

### 6.3 常见故障定位

- **黑屏**：先确认 bitstream 下载后显示器是否闪一下；再检查 VGA 引脚、像素时钟、行场时序；把 RGB 在消隐期间清零。
- **有显示但字符错**：检查 `vga_font.txt` 的高低bit顺序、字符行列地址步长 128、字模地址 `{chr, v_line}`。
- **键盘无反应**：把 `PS2_DATA` 接 LED 看按键时是否闪烁；检查三拍同步和下降沿采样；检查 FIFO 指针。
- **按键一次出多个字符**：PS/2 采样沿或 FIFO 弹出逻辑有重复；确认读数据不出队，写寄存器才出队。
- **光标跑行或消失**：光标寄存器里是显存物理行，硬件要减 `top_row` 换成屏幕行再比较；滚屏后物理行会超过 29，直接比较就画到屏幕外了。
- **Tab、方向键没反应**：先看数码管显示的按键字节，Tab 应为 `09`，方向键应为 `11` 到 `14`；若是 `00`，说明扫描码没进 `ps2_ascii` 的对应分支。
- **程序不跑或跑飞**：看 `main.dump` 的入口地址和 `sp`；确认 `imem`/`dmem` 的 `$readmemh` 文件确实加载；确认复位后 PC 为 0。
- **板上有显示但 C 程序行为不对**：先只用汇编写显存和读键盘验证硬件，再逐步换 C；用 `main.dump` 反查编译器生成的 `sb`/`lbu` 地址。
- **音频无声**：量 `AUD_PWM` A11，`note 440` 时应有 390kHz 方波，静音时是高阻；确认 `AUD_SD` D12 为 1、XDC 没有把 `AUD_PWM` 写成推挽、耳机是 TRS 三段。先用出厂 demo 确认音频口和放大器。
- **音高不对**：`note 440` 时读 `AUD_STEP0` 应为 39370320；频率按 `f * 89478` 计算，改采样率要同步改 `sys_audio.v` 的 `SAMPLE_HZ` 和软件常数。
- **综合时间长或失败**：检查可综合代码里是否误用了 `for`/`while` 循环或其它不可综合语句；检查是否把大数组写成了多驱动；确认 BRAM 没被推断成寄存器堆。

## 7. 扩展路线

**这些内容全部放到基本要求上板检查通过、代码备份之后再做。** 完整方案、寄存器分配、验证方法和风险分析在 `EXTEND.md`，这里只保留索引。

### 7.1 硬件条件

- 板上有两个独立的 micro-USB：J6 `PROG/UART` 由 FT2232HQ 同时提供 JTAG 和串口，J5 `USB HOST` 由 PIC24 提供 USB HID 主机。J5 不支持 hub，扩展坞不能给板子增加 USB 设备；串口控制台直接用 J6 的现有下载线即可，不需要扩展坞。
- 音频口可用，`AUD_PWM` 必须开漏驱动，`AUD_SD` 接 1；3.5mm 单声道。
- 以太网 PHY 为 LAN8720A，RMII，PHY 地址 1，50MHz 参考时钟必须由 FPGA 产生送到 D5。先用 MDIO 读 ID `0x0007/0xC0F1` 和 link 位确认硬件，再决定是否写 MAC。
- 温度 ADT7420、加速度计 ADXL362、PDM 麦克风都在板上，但本次扩展不使用，不写驱动、不分配引脚；新增的物理接口只有音频输出和以太网。摄像头和额外传感器不做。
- 没有 SD 卡。非易失存储只能用板载 16MB QSPI，写入有风险，放在最后；音频和图形用 BRAM 和 dmem 就够。

### 7.2 优先级

| 优先级 | 扩展 | 预计 | 风险 | 说明 |
| :--- | :--- | :--- | :--- | :--- |
| P0 | 串口控制台 + 串口加载器 | 1–2 天 | 低 | 一根 USB 线就能输入输出；改软件不用重新综合 |
| P0 | PWM 音频、键盘钢琴、音乐 | 1 天 | 低 | 已完成，新增 3.5mm 音频输出，`refs/02` |
| P1 | 以太网 MDIO 自检、ping、UDP | 4–8 天 | 高 | 本轮按用户要求跳过，保留方案 |
| P1 | RV32IM + `-O2` + `bench` | 1–2 天 | 低 | 已完成；乘法单周期，除法 32 拍阻塞 |
| P1 | 图形模式、绘图库、演示 | 3–5 天 | 中 | 已完成；320×240×8bpp 显存 76.8KB，字符层叠加 |
| P1 | CSR、trap、中断 | 2–3 天 | 中 | 已完成；PIC 四路，定时器/键盘/鼠标中断 |
| P1 | 串口鼠标、图形游戏 | 1–2 天 | 中 | 已完成；六字节鼠标包，打砖块键鼠可玩 |
| P2 | QSPI 资源读取 | 3–5 天 | 中高 | 唯一非易失存储，避开比特流区域 |
| P3 | DDR2、Cache、AM 移植 | 数周 | 高 | 进阶扩展路线，不建议短期做 |

### 7.3 建议顺序

当前按至多两周排，主线是路线 E，围绕音频和以太网两个新接口：

1. 串口控制台和加载器，解决输入输出和迭代效率，已完成。
2. 音频，`beep`、`note`、`piano`、`music`，已完成。
3. RV32IM、CSR/中断、串口鼠标和打砖块，已完成，本地仿真通过。
4. 以太网按用户要求暂时跳过，保留 `EXTEND.md` 3.6 的方案。
5. 后续可做 `bench` 的 RV32I/RV32IM 对比表、QSPI 和 AM 移植。

路线 B1 是以太网不通时的系统线：串口 → RV32IM → CSR/中断 → 图形，音频已完成。路线 B2 是演示优先：串口 → 音频 → 图形 → RV32IM → CSR/中断，音频和图形都已完成。`labextend.pdf` 里的 AM、xv6、DDR2、Cache 等进阶内容保留为长期路线，不在本次短期扩展里启动。

## 8. 实验报告计划

报告写在 `lab12/lab12实验报告.md`，按仓库模板：

1. 实验目的；
2. 实验原理：内存映射、外设读写类型、字符显存与字模、PS/2 键盘、串口控制台与加载器、图形模式；
3. 实验设备；
4. 实验步骤：系统框图、内存映射表、模块划分、软件编译流程、上板步骤；
5. 实验结果：仿真波形截图（`assets/exp1_simulation.png`）、综合资源与层次图（`assets/exp1_schematic.png`）、上板终端照片或截图、每条命令的结果；
6. 思考题：只在手册明确要求时写；`lab12.pdf` 12.4.3 的调试问题可以作为思考题素材；
7. 个人思考：第一人称写踩坑和定位过程，不写套话。

写作规范按 AGENTS.md：中文全角标点、公式用 LaTeX、不在标题里写“OJ/上板”、尽量少用括号补充。

## 9. 参考资料索引

| 文件 | 内容 |
| :--- | :--- |
| `refs/README.md` | 资料出处、删除的原件、阅读顺序 |
| `refs/01_串口通信与加密解密.md` | UART 原理、帧格式、收发代码、`uart_port` 调试器、LFSR 加密实验 |
| `refs/02_音频输出实验.md` | PWM 音频原理、正弦表生成、音调步长、参考代码 |
| `refs/03_参考板级设计与RTL.md` | 旧 n4-riscv 的 AXI 拓扑、地址映射、时钟、DDR、键盘/VGA RTL、约束说明 |
| `refs/04_软件工具链与示例程序.md` | Makefile、`sections.ld`、`sys.h`/`sys.c`、`main.c`、`mul.c`、hex/coe 格式 |
| `refs/05_系统扩展指导.md` | `labextend.pdf` 的 Markdown 版：CPU、AM、音频、图形、总线、极限挑战 |
| `refs/06_lab12指导书要点.md` | `lab12.pdf` 的章节整理：外设映射、读写类型、显示与键盘、软件、UART、验收 |
| `lab12.pdf` | 实验十二原文：硬件部分、软件部分、调试工具、验收要求 |
| `ref.xdc` | Nexys A7-100T 引脚总表，XDC 只能从这里抄 |

## 10. 设计选择与遗留项

已经定稿并实现在 `exp1_system/` 里的选择：

| 项目 | 定稿 |
| :--- | :--- |
| CPU | 流水线 `rv32ip.v`，25MHz，与 lab10 相同 |
| 字符显存 | 32 行×128 列，屏幕显示 30 行×70 列，步长 128 |
| 键盘 | 硬件扫描码转 ASCII，64 项 FIFO，读数据不出队，写 `0x0030_0008` 出队 |
| 滚屏 | 硬件起始行寄存器 `top_row`，软件只清新的底行 |
| 提示符 | 只在按回车产生的逻辑行行首显示，自动换行的续行不打印 |
| 光标 | 硬件绘制，寄存器存物理行，硬件减 `top_row` 换成屏幕行 |
| 特殊键 | Tab 送 `0x09`，方向键送 `0x11` 到 `0x14`，Home/End/Delete 送 `0x01`、`0x05`、`0x7F` |
| 行编辑 | C 软件 `readline`：行内插入删除、历史、Tab 补全、Ctrl 组合键 |
| Ctrl 编码 | `0x80` 加字母序号，和 Home/End 等控制码分开 |
| 终端命令 | hello、time、fib、calc、mem、echo、led、sw、mines、history、clear、help |
| 扫雷 | 字符棋盘，LCG 种子，首翻 3×3 无雷，帧号写数码管供 testbench 同步 |
| 有符号除法 | `mul.c` 补 `__divsi3`、`__modsi3`，`calc` 的负数运算才能链接 |
| 工具链 | `riscv32:12` 容器，`riscv64-linux-gnu-gcc` 加 `-march=rv32im -O2` |
| 中断控制器 | 独立 PIC，PEND/MASK/ACK 在 `0x00D0_0000`，CPU 只有一条 `irq_ext` |
| 鼠标 | 串口六字节包 `1B 5B 4D btn dx dy`，寄存器在 `0x0030_0010` 到 `0x0030_0020` |
| 打砖块 | 320×240 图形，鼠标/方向键控制，`breakout test` 做确定性物理自检；增量重画只清挡板/球/被打掉砖块 |
| 串口扫雷 | `mines s` 用 ANSI 定位增量镜像棋盘，状态行带选中坐标 |
| 帧缓冲写口 | 按 `dmemop` 支持 `sb/sh/sw`，游戏用 32 位写整屏填充 |

仍未做、留作后续的项目：

1. 跨行退格：硬件版 lab11 支持，C 版 `readline` 目前退到第 0 列就停住。基本验收不要求，需要时在软件里补。
2. 主频 50MHz：先按 25MHz 验收，稳定后再试，同时改 `DIV_BITS` 和 XDC 的生成时钟 `-edges`。
3. 中断、硬件乘除法、以太网等扩展：见 `EXTEND.md` 和第 7 节。串口、图形和音频已经完成。
4. 音频上板检查暂时搁置：`audio_tb` 只验证波形和音高，实际音色、响度和耳机匹配留到以后。
