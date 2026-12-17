# exp1_system

lab12 计算机系统工程：RV32IM CPU + M 模式中断 + 字符显存 + PS/2 键盘 + VGA 显示 + PWM 音频，跑 C 语言终端程序；J6 的 USB-UART 提供 115200 串口控制台、硬件加载器和串口鼠标。图形层上有一个用键盘和鼠标玩的打砖块，另有一个 320×240 RGB444 双缓冲的 GPU 图形子系统。总体设计见 `../PLAN.md`，3D 规划见 `../PLAN_3D.md`。

## 1. 构建文件清单

Vivado 工程只需要下面这些文件，顶层设为 `sys_top`：

| 文件 | 作用 |
| :--- | :--- |
| `sys_top.v` | 顶层连线与时钟复位，另含指令存储器、毫秒定时器、数码管扫描 |
| `rv32ip.v` | RV32IM 五段流水线 CPU，M 扩展乘除法、M 模式 CSR、同步异常和机器外部中断 |
| `sys_bus.v` | 64KB 数据存储器、总线译码、键盘 FIFO、显存与图形写选通、外设寄存器 |
| `sys_video.v` | 640×480 VGA 时序、字符显存与字模、320×240 图形层与调色板、像素合成 |
| `sys_gpu.v` | GPU 命令 FIFO、4x4 顶点变换、近平面裁剪、透视除法、背面剔除、Z-buffer、逐顶点光照、透视校正纹理和亮度、雾、RGB444 双缓冲帧缓冲、扫描输出与统计 |
| `sys_keyboard.v` | PS/2 帧接收与扫描码转 ASCII |
| `sys_serial.v` | 115200 串口收发、字节转键盘控制码、硬件加载器 |
| `sys_audio.v` | 双通道正弦波、包络、48kHz 采样与 8 位 PWM，开漏音频输出 |
| `sine256.hex` | 256 点 8 位正弦表，`tools/make_sine.py` 生成 |
| `main.hex` | 指令存储器初始化，`sw/Makefile` 生成 |
| `main_d.hex` | 数据存储器初始化，`sw/Makefile` 生成，已补齐到 16384 字 |
| `vga_font.txt` | 256 字符 × 16 行字模，从 `lab11/exp1_charterm/vga_font.txt` 复制，即林同学修正过的版本 |
| `bunny_vtx.hex` | 995 个兔子顶点，每个 16 字节，`tools/obj2scene.py` 从 `tools/bunny.ply` 生成 |
| `bunny_tri.hex` | 1904 个兔子三角形索引和面法线，每个 16 字节，`tools/obj2scene.py` 生成 |
| `tex_atlas.hex` | 256×256 RGB332 纹理图集，`tools/make_texture.py` 生成 |
| `sys_top.xdc` | 引脚约束，引脚全部从仓库根目录 `ref.xdc` 复制，含串口 C4/D4/D3/E5 与音频 A11/D12 |

`main.hex`、`main_d.hex`、`vga_font.txt`、`sine256.hex`、`bunny_vtx.hex`、`bunny_tri.hex`、`tex_atlas.hex` 必须作为设计源文件一起加入工程。`$readmemh` 的路径按 Vivado 的运行目录解析，不是按源文件目录；默认的相对路径在 iverilog 下从 `exp1_system` 运行没问题，在 Vivado 里可能找不到。`sys_top` 有七个字符串参数可以覆盖路径，见 1.1。

### 1.1 Vivado 找不到 hex 文件

`sys_top` 的参数：

| 参数 | 默认值 | 作用 |
| :--- | :--- | :--- |
| `MAIN_HEX_FILE` | `main.hex` | 指令存储器初始化 |
| `MAIN_D_HEX_FILE` | `main_d.hex` | 数据存储器初始化 |
| `FONT_FILE` | `vga_font.txt` | 字模 ROM 初始化 |
| `SINE_FILE` | `sine256.hex` | 音频正弦表初始化 |
| `VTX_FILE` | `bunny_vtx.hex` | GPU 顶点 ROM 初始化 |
| `TRI_FILE` | `bunny_tri.hex` | GPU 三角形索引和面法线 ROM 初始化 |
| `TEX_FILE` | `tex_atlas.hex` | GPU 256×256 RGB332 纹理 ROM 初始化 |
| `AUD_DEFAULT_VOL` | `32` | 音频复位默认音量，0–255 |

在 Vivado 里把 `sys_top` 设为顶层后，打开 Synthesis Settings 的 Generics/Parameters 页，填上七个文件路径参数的绝对路径；`AUD_DEFAULT_VOL` 是音量，按需修改。Windows 用正斜杠，例如：

```text
MAIN_HEX_FILE   = D:/Code/vivado/lab12/main.hex
MAIN_D_HEX_FILE = D:/Code/vivado/lab12/main_d.hex
FONT_FILE       = D:/Code/vivado/lab12/vga_font.txt
SINE_FILE       = D:/Code/vivado/lab12/sine256.hex
VTX_FILE        = D:/Code/vivado/lab12/bunny_vtx.hex
TRI_FILE        = D:/Code/vivado/lab12/bunny_tri.hex
TEX_FILE        = D:/Code/vivado/lab12/tex_atlas.hex
```

也可以直接在 Tcl Console 里设置：

```tcl
set_property generic {
    MAIN_HEX_FILE="D:/Code/vivado/lab12/main.hex"
    MAIN_D_HEX_FILE="D:/Code/vivado/lab12/main_d.hex"
    FONT_FILE="D:/Code/vivado/lab12/vga_font.txt"
    SINE_FILE="D:/Code/vivado/lab12/sine256.hex"
    VTX_FILE="D:/Code/vivado/lab12/bunny_vtx.hex"
    TRI_FILE="D:/Code/vivado/lab12/bunny_tri.hex"
    TEX_FILE="D:/Code/vivado/lab12/tex_atlas.hex"
} [get_filesets sources_1]
```

路径换成你工程里七个文件的实际位置。Verilog 字符串里用 `/`，不要用 `\`；如果一定要用反斜杠，写成 `\\`。参数只影响综合时 `$readmemh` 从哪里读初始化数据，不改变端口和引脚约束。

### 1.2 上板工程

本机用 `D:\Code\vivado\lab12\lab12.xpr` 上板。工程里的源码副本在 `lab12.srcs/sources_1/new/`，约束在 `lab12.srcs/constrs_1/new/sys_top.xdc`，顶层 `sys_top` 的七个文件参数指向 `D:\Code\vivado\lab12\` 下的数据文件。更新仓库里的 RTL、XDC、`main.hex`/`main_d.hex`、兔子数据和纹理后，把它们同步到工程目录，重新运行 `synth_1` 和 `impl_1`，比特流在 `lab12.runs/impl_1/sys_top.bit`。

工程的增量综合已关闭，布局用 `ExtraTimingOpt`，布线用 `Explore`，布线后再跑一次 `phys_opt_design`。2026-12-15 的 M2 构建结果：WNS -0.046ns、TNS -0.208ns，9 个失败端点在 sys_clk_pin 时钟域，保持时间满足；LUT 23719/63400，LUT as Memory 12980/19000，寄存器 5401/126800，Block RAM Tile 132.5/135，DSP 44/240，DRC 0 Errors、111 Warnings。M3 把图形帧缓冲拆成 4 个 8 位存储体、再各自拆成 16384 和 2816 字两段，深度缓冲拆成奇偶两个字节存储体并拆成 32768 和 5632 字两段；GPU 帧缓冲改为 RGB444 双缓冲，RGB444 的高 9 位按 4096 像素一段分成 19 段/页，每段占 1 个 `RAMB36`，两页共 38 个，其余 3 个蓝位用 3 个 1 位存储体，每个低段 4 个、高段 1 个共 15 个，GPU 帧缓冲合计 53 个 `RAMB36`。每个存储体单独写 always，读口无条件寄存后再按页面和地址段选通。最终完整构建结果为 WNS +0.172ns、TNS 0、WHS +0.053ns，保持时间满足；LUT 28139/63400，LUT as Memory 12980/19000，寄存器 10350/126800，Block RAM Tile 131.5/135，其中 `RAMB36` 131 个、`RAMB18` 1 个，DSP 54/240，DRC 0 Errors、140 Warnings，比特流生成成功。

### 1.3 非工程模式一键构建

`tools/board_build.tcl` 不做工程文件，直接从源码目录读入 8 个 RTL 和 XDC，综合、实现、布线、出比特流，同时把七个初始化文件复制到输出目录，所以不用改顶层参数。输出目录必须放在仓库外；如果上板工程已经占用 `D:\Code\vivado\lab12`，批处理输出换一个目录：

```bash
vivado -mode batch -nojournal -nolog \
  -source exp1_system/tools/board_build.tcl \
  -tclargs D:/Code/dlcoT/lab12/exp1_system D:/Code/vivado/lab12_batch
```

输出目录里得到 `sys_top.bit`、`sys_top_routed.dcp`、`timing.rpt`、`timing_paths.rpt`、`util.rpt`、`drc.rpt`。每次都是干净的一次性流程，不会有坏 checkpoint 或增量综合库残留。脚本在布局后和布线后各跑一次 `phys_opt_design`，布局用 `ExtraTimingOpt`，布线用 `Explore`。

`tools/bisect_synth.tcl` 用来定位综合崩溃：只综合一个模块，语法是 `-tclargs <模块名> ?<sys_video 文件>?`，可以逐个模块跑，崩了也不会影响下一个。

仿真用的 testbench 不需要加入工程：

| 文件 | 作用 |
| :--- | :--- |
| `tests/rv32im_tb.v` | CPU 级乘除法自检，37 个结果逐项比对，含除零和 `INT_MIN / -1` |
| `tests/csr_tb.v` | CPU 级 CSR、ecall/ebreak、非法指令、非对齐访存和外部中断自检 |
| `tests/sys_mmio_tb.v` | 外设级自检，不例化 CPU，直接模拟总线时序，含串口、图形、PIC 与鼠标寄存器 |
| `tests/gfx_tb.v` | 图形层自检，覆盖调色板、字节/半字/字写、清屏引擎、2 倍放大与字符叠加 |
| `tests/gpu_tb.v` | GPU 自检，覆盖异步命令 FIFO、CLEAR、屏幕空间三角形、屏幕外负坐标裁剪、统计、fence、翻页与 RGB444 扫描输出 |
| `tests/gpu3d_tb.v` | GPU M2 单元自检，用 6 顶点小模型检查矩阵变换、透视、背面剔除、Z-buffer 与光照 |
| `tests/gpu_clip_tb.v` | GPU M3 近平面裁剪自检，两顶点在内裁成四边形成两个三角形，全在外面的三角形被跳过 |
| `tests/gpu_clip1_tb.v` | GPU M3 近平面裁剪自检，单顶点在内裁成一个三角形 |
| `tests/gpu_bunny_tb.v` | GPU M3 整帧自检，带纹理、逐顶点光照和雾渲染一帧兔子并比对统计项和代表像素 |
| `tests/gpu_seam_tb.v` | 正对圆柱 UV 原接缝的整帧自检，检查中央竖带不再出现压缩纹理条纹 |
| `tests/gpu_bright_tb.v` | 亮度透视校正自检，用大深度差三角形检查 $(B\cdot D)/D$ 像素结果 |
| `tests/audio_tb.v` | 音频自检，覆盖 48kHz 采样、A4 音高、包络、PWM 载波与高阻静音 |
| `tests/sys_game_tb.v` | 全系统自检，跑串口鼠标、定时器中断、`breakout test` 和真实游戏主循环 |
| `tests/mines_serial_tb.v` | 全系统自检，串口发 `mines s 7`，检查 ANSI 棋盘和退出 |
| `tests/sys_top_tb.v` | 全系统自检，装入真实的 `main.hex`，用 PS/2 时序敲键并检查屏幕内容 |
| `tests/uart_tb.v` | 串口收发、键映射与鼠标包解析自检 |
| `tests/loader_tb.v` | 加载器协议自检 |
| `tests/sys_uart_tb.v` | 全系统串口控制台与加载器自检 |
| `sw/` | C 软件工程，含 `irq.c` 中断层和 `game.c` 打砖块 |
| `tools/serial_load.py` | 主机侧串口加载脚本，依赖 `pyserial`，`--dry-run` 不需要 |
| `tools/serial_mouse.py` | 主机侧串口鼠标桥，`--selftest` 不需要串口设备 |
| `tools/make_sine.py` | 生成 `sine256.hex`，改正弦表时重新运行 |
| `tools/obj2scene.py` | 从 `tools/bunny.ply` 生成 `bunny_vtx.hex`、`bunny_tri.hex` 和 `sw/bunny_scene.h` |
| `tools/elf2hex.py` | 用 clang/lld 生成 ELF 后转成 `main.hex`、`main_d.hex` |

## 2. 板上操作

| 资源 | 用途 |
| :--- | :--- |
| `CPU_RESETN`、`BTNC` | 复位，松开后屏幕清空并显示提示符 |
| USB HID 口 | PS/2 键盘，接键盘后即可输入 |
| J6 USB-UART | 串口控制台与加载器，115200 8N1，无流控，PC 终端关闭本地回显 |
| J8 音频口 | 3.5mm 单声道耳机或有源音箱，`AUD_SD` 恒为 1，音量较大 |
| VGA 口 | 显示器，分辨率 640×480@60Hz |
| `LED[15]` | 约 1Hz 心跳，说明时钟与定时器在运行 |
| `LED[14:0]` | 软件写 `0x0060_0000` 的值 |
| 数码管 | 最近一次按键的 ASCII 码，软件写 `0x0060_0004`；`SW[15]` 置 1 时改为显示毫秒计数 |
| `SW[15:0]` | 软件读 `0x0050_0000` |

上电后屏幕显示：

```text
RV32I System  lab12
hello | time | fib n | help
> 
```

支持的命令：

| 命令 | 输出 |
| :--- | :--- |
| `hello` | `Hello World!` |
| `time` | `time: HH:MM:SS` |
| `fib n` | 第 n 项斐波那契数，n > 46 提示溢出 |
| `calc <表达式>` | 整数四则运算，支持括号、负号、`0x` 十六进制 |
| `mem <地址> [个数]` | 按字打印数据地址空间，默认 8 个字，最多 32 个 |
| `mines [s] [种子]` | 扫雷小游戏，9×9 / 10 雷；带 `s` 时棋盘镜像到串口，不带种子时用毫秒计数 |
| `gfx <演示>` | 图形模式，演示有 `test`、`plasma`、`stars`、`cube`、`mandel`，`gfx off` 回到字符模式 |
| `beep [频率] [毫秒]` | 响一声，默认 440Hz、200ms |
| `note <频率>` | 持续音，`note 0` 停止 |
| `piano` | 键盘钢琴，A W S E D F T G Y H U J K，上下键换八度，Q 退出 |
| `music [曲号]` | 播放曲谱，不带参数列出 `twinkle`、`ode`、`tigers` 三首 |
| `vol [0-255]` | 设置音量，不带参数显示当前值；复位默认 32，约为满量程的 1/8 |
| `irq [n]` | 打印定时器中断次数、中断总次数和同步异常次数；带 n 时等 n 个 tick 再打印一次 |
| `mouse` | 打印最近一次鼠标事件的 `dx/dy/btn`，没有事件时输出 `mouse: no event` |
| `bench [n]` | 整数跑分，默认 200000 次迭代，输出操作数、毫秒数、每秒操作数和校验和 |
| `breakout [test]` | 图形打砖块，`test` 只跑确定性物理自检 |
| `echo <文字>` | 原样打印参数 |
| `led <值>` | 写 `LED[14:0]`，`0x` 开头按十六进制，否则十进制 |
| `sw` | 打印拨动开关的值，如 `sw: 0xa55a` |
| `history` | 列出最近 8 条命令 |
| `history clear` | 清空历史 |
| `clear` | 清屏 |
| `help` | 命令列表 |
| 其它 | `Unknown Command` |

命令行编辑在软件里完成，按键的行为如下：

| 按键 | 作用 |
| :--- | :--- |
| 可打印字符 | 插在光标处，右侧内容右移 |
| Backspace | 删除光标左边的字符 |
| Delete | 删除光标右边的字符 |
| Left / Right | 光标在行内移动 |
| Home / End | 光标跳到行首、行尾 |
| Up / Down | 在最近 8 条命令历史里前翻、后翻，回到第 0 层恢复正在编辑的内容 |
| Tab | 补全命令名，唯一候选补全后加一个空格，多个候选补到公共前缀 |
| Ctrl+A / Ctrl+E | 光标跳到行首、行尾 |
| Ctrl+U | 清空当前行 |
| Ctrl+L | 清屏并把已经输入的内容重画在第一行 |
| Ctrl+C | 放弃当前行，显示 `^C` 并换行 |
| Enter | 执行命令 |

按住 Ctrl 再按字母时，硬件送出 `0x80 | 字母序号`，例如 Ctrl+L 是 `0x8C`、Ctrl+C 是 `0x83`。这样 Ctrl 组合键不会和 Home、End、方向键的控制码撞车，软件按值分派即可。

光标是硬件画的下划线，约 1.5Hz 闪烁。软件每次写完字符都会更新 `0x0021_0004`，硬件把寄存器里的物理行减去 `top_row` 得到屏幕行，所以滚屏之后光标仍然贴着提示符。

输入行最多 79 个字符。提示符占两列，超过 70 列的部分自动落到下一行，续行不重复打印提示符。行满或换行到了第 30 行会触发滚屏。串口行编辑用 ANSI 退格实现，很长且跨行的输入在部分终端上重画位置可能不准；VGA 的显示不受影响。

### 2.1 串口控制台

J6 的 FT2232 同时提供 JTAG 下载和一路 USB-UART，不需要扩展坞。PC 上会多出一个串口，通常 Linux 是 `/dev/ttyUSB1`，Windows 是设备管理器里的第二个 COM 口。终端参数固定为 115200 8N1，无流控，本地回显关闭。

板上电或复位后，VGA 和串口同时显示启动横幅、命令提示和 `> `。串口收到的字节在硬件里并入键盘 FIFO，所以 `getchar` 不需要区分来源；`putch`、换行、退格、行编辑和命令输出同时写 VGA 和串口。PC 终端必须关闭本地回显，否则输入的字符会显示两遍。

`mines` 的棋盘用 `vga_put` 直接画在 VGA 上，串口只镜像命令行输出和状态行；逐格刷新会在 115200 下发大量 ANSI 定位序列，把终端拖慢。扫雷仍然在 VGA 上玩。

### 2.2 串口加载器

加载器不依赖软件，一直监听原始串口。收到 `ESC` 后跟 `L`，它拉高 CPU 复位、清空键盘 FIFO，回 `LOADER`，然后按行处理：

| 输入 | 作用 |
| :--- | :--- |
| `#I` | 选择指令存储器 |
| `#D` | 选择数据存储器 |
| `#C` | 清空当前选择的存储器，完成后回 `C` |
| `@00000000` | 设置字地址 |
| `00500093` | 写入一个 32 位字，地址加一 |
| `#R` | 释放 CPU，从 0 开始运行，回 `OK` |

`main.hex` 和 `main_d.hex` 本身就是 `@字地址` 加 8 位十六进制字，主机脚本只在前面加 `#I` 或 `#D`、必要时加 `#C`，末尾加 `#R`。`main_d.hex` 末尾为补满 16384 字而加的全零会被裁掉，当前音频版本实际发送约 716 字。

在 `exp1_system` 目录下：

```bash
pip install pyserial
python3 tools/serial_load.py --port /dev/ttyUSB1 --verbose main.hex main_d.hex
```

Windows 把 `--port` 换成 `COM4` 一类。没有 `pyserial` 时可以先跑 `--dry-run`，只统计字数。下载完成后 CPU 自动从头运行，改 C 代码只需重新编译和加载，不用重新综合、实现、生成比特流。

如果脚本找不到串口，先 `ls /dev/ttyUSB*` 或看设备管理器；J6 的 FT2232 一般给出两个口，串口是第二个。如果进不了加载器，先确认终端能通过串口在 VGA 上打出字符；输入都不通时不要怀疑加载器协议。

### 2.3 音频输出

音频硬件在 `sys_audio.v`。100MHz 时钟用 27 位累加器分出 48kHz 采样，两路 32 位相位累加器查 256 点正弦表，包络每采样加一或减一，两路按音量和包络加权后送 8 位 PWM。PWM 计数器自由运行，载波为 $100\text{MHz}/256=390.6\text{kHz}$，经过板上低通滤波得到模拟电压。

`AUD_PWM` 必须开漏驱动，代码只输出 `0` 或 `z`，高电平由板上上拉到模拟 3.3V；`AUD_SD` 直接接 1。XDC 里 A11 是 `AUD_PWM`，D12 是 `AUD_SD`，不要改成推挽输出。

软件在 `sw/audio.c`。频率按 $f \times 89478 \approx f \times 2^{32}/48000$ 换算成相位步长，440Hz 的误差约 5ppm。`beep` 和 `note` 直接开通道 0；`piano` 把 13 个键映射到 C4 到 C5，上下键换八度；`music` 把曲谱字符串解码成音名、八度和时值，逐音符播放，Ctrl+C 停止。曲谱格式是 `C4:300 E4:300 G4:600 R:200`，休止符也可以写 `R`。

复位后的默认音量是 32，约为满量程的八分之一，第一次接耳机不会突然很响。听不清时用 `vol 64` 或更高逐步加大，`vol` 不带参数会打印当前值。绝对响度还取决于耳机灵敏度和放大器，默认值按“不高于正常交谈”留了余量，实际以耳朵舒适为准。

```text
> music
music:
 1 twinkle
 2 ode
 3 tigers
> music 1
music: twinkle
...
music: done
```

没有耳机时可以用示波器看 A11，静音是全高阻，发声时是占空比随样本变化的 390kHz 方波。耳机用三段 TRS 插头；四段 TRRS 耳麦的麦克风环可能接触不良。`AUD_SD=1` 时音量明显偏大，第一次试听不要把耳机贴得太近。

### 2.4 串口鼠标

板上的 USB HOST 口同一时间只能接一个 HID 设备，接鼠标就不能接键盘，所以鼠标走 J6 的串口。主机运行 `tools/serial_mouse.py`：Linux 从 `/dev/input/mice` 读相对位移，Windows 轮询光标位置，统一按 115200 8N1 发六字节包：

| 字节 | 含义 |
| :--- | :--- |
| `1B 5B 4D` | 包头，等同 `ESC [ M` |
| `btn` | bit0 左键，bit1 右键，bit2 中键 |
| `dx` | 水平位移，8 位补码 |
| `dy` | 垂直位移，8 位补码，向下为正 |

硬件里的 `uart_mouse` 只吞掉包头之后的三个字节，所以鼠标包不会进键盘 FIFO；普通的 `ESC [ A` 方向键序列不受影响。软件通过 `0x0030_0010` 到 `0x0030_0020` 读累计位移和按键，读 `MOUSE_ACK` 清待处理位。中断控制器把鼠标事件作为一路中断送给 CPU，`mouse` 命令可以打印最近一次事件。

Linux：

```bash
pip install pyserial
python3 tools/serial_mouse.py --port /dev/ttyUSB1
```

Windows：

```bat
pip install pyserial
python tools\serial_mouse.py --port COM6
```

`--backend auto` 会按操作系统选择来源，也可以显式写 `--backend windows` 或 `--backend linux`。脚本每 2ms 把累计位移发一次，不会攒成 10ms 一批；`--scale` 调灵敏度，`--invert-y` 反转垂直方向，`--dry-run` 只打印包不发串口。没有鼠标设备时用 `python3 tools/serial_mouse.py --selftest` 检查编码和限幅。鼠标包和终端输入共用一条串口；Windows 的 COM 口是独占的，运行鼠标脚本前要先关闭串口终端（PuTTY 等），画面看 VGA。退出游戏后关掉脚本，终端可以重新打开。

## 3. 小游戏

### 3.1 扫雷

`mines` 会清屏进入一个 9×9、10 颗雷的字符版扫雷。棋盘用 `#` 表示未翻开，`1`–`8` 是周围雷数，空格是周围没有雷的格子，`F` 是插旗，`*` 是踩到的雷。

`mines` 默认只画 VGA，串口只显示一行提示；用纯串口玩时加 `s`：

```text
> mines s          # 9x9 棋盘用 ANSI 光标定位镜像到串口, 种子用毫秒
> mines s 7        # 固定种子 7
```

串口镜像只发送变化的格子和状态行，方向键移动时不会重发整张棋盘。选中格用格子右列上的 `>` 标记，状态行带 `sel: 行,列`。用 VGA 玩时用硬件光标，不需要加 `s`。

| 按键 | 作用 |
| :--- | :--- |
| 方向键 | 移动选中的格子，硬件光标就是选中框 |
| 回车或空格 | 翻开当前格 |
| `F` | 插旗 / 取消插旗 |
| `R` | 重开一局，种子不变，所以同一手棋局一样 |
| `Q` | 退出，回到命令行 |

规则和 `Simon Tatham's Portable Puzzle Collection` 的 mines 一致：第一次翻开的位置和它周围 8 格保证没有雷，选雷时先把可用格列成表，每次随机取一个再和表尾交换。随机数用线性同余，种子写进 `mines <种子>`，`sw/mines_ref.py` 是同一算法的 Python 参考模型，用来算 testbench 的期望棋盘。

游戏每画完一帧就把帧号写到数码管寄存器 `0x0060_0004`，上板时数码管会跟着跳，testbench 也靠它判断一帧是否画完。

### 3.2 打砖块

`breakout` 进入 320×240 图形打砖块。挡板在最下面，球从挡板出发，打掉 10×5 块砖，三条命，全部打完显示 `YOU WIN`，掉球三次显示 `GAME OVER`。

| 输入 | 作用 |
| :--- | :--- |
| 鼠标左右移动 | 移动挡板，水平位移一比一映射 |
| 左方向键 / 右方向键 | 每次移动 6 像素，没有鼠标时也能玩 |
| 空格 / 鼠标左键 | 发球 |
| `P` | 暂停 / 继续 |
| `Q`、`Esc`、Ctrl+C | 退出，回到命令行 |

游戏直接以 VGA 场消隐的上升沿为帧节拍，固定 60Hz，不再用 16ms 定时器硬对，避免和 60Hz 产生差拍。画面用增量重画：第一帧先清字符层和帧缓冲，之后每帧只清挡板、球和被打掉砖块占过的矩形，再把受影响的活砖块补画回来。HUD 只在比分或命数变化时重画，球场顶边留了 14 像素，球不会飞进 HUD。单帧只有几百个 32 位写，不再整屏清屏，所以看不到砖块逐行刷新的过程。`breakout test` 不开图形、不等按键，跑 200 步确定性物理，检查挡板限幅、三面墙反弹、挡板反弹、砖块消失、掉命重置和速度上界，最后打印 `GAME TEST PASSED`，适合放进仿真。

## 4. 图形模式

`gfx` 进入 320×240、8 位索引色的图形层，硬件把每个像素放大成 2×2 显示在 640×480 上。字符层仍然工作，字模点亮的像素一律显示白色，所以提示符和状态栏可以直接叠在图形上。

| 命令 | 内容 |
| :--- | :--- |
| `gfx test` | 静态测试图：8 条等宽竖彩条、全宽渐变、两个圆、交叉线和矩形 |
| `gfx plasma` | 动态等离子，160×120 计算后每像素写 2×2 |
| `gfx stars` | 96 颗星下落，每帧先用硬件清屏 |
| `gfx cube` | 自动旋转的线框立方体 |
| `gfx mandel` | Mandelbrot 集，80×60 个 4×4 方块 |
| `gfx off` | 回到字符模式 |

演示期间任意键退出，退出后自动清屏回到命令行提示符。帧缓冲地址是 `y*320 + x`，软件里 `(y<<8) + (y<<6) + x` 就是 `y*320 + x`，不要用乘法。

清屏由硬件完成：写 `GFX_CTRL` bit1，硬件用 19200 个周期把帧缓冲清零，期间 `GFX_STATUS` bit0 为 1。逐字节清 76800 字节要慢得多，动画每帧都靠这个引擎。`GFX_STATUS` bit1 是场消隐，`gfx_wait_frame` 用它对齐帧，避免撕裂。

调色板 256 项、每项 RGB444。`gfx_init` 把 0 到 16 号写成固定的 16 色加灰阶，17 号以后按三角波生成彩虹；画图时用固定色能保证相邻序号颜色一定不同。`gfx_set_pal(i, rgb)` 可以单独改一项，需要红色就写 `0xF00`。

CPU 是 25MHz、每条指令约一个周期，写一个像素加上地址计算大约十几个周期。等离子一帧 19200 次内层循环约 2ms 计算加 3ms 写，实测二十帧每秒左右；星空每帧只有硬件清屏和 96 次写，跑满 60Hz。

## 5. 内存映射

CPU 数据地址 32 位，`sys_bus` 按段译码：

| 地址 | 大小 | 设备 | 访问 |
| :--- | ---: | :--- | :--- |
| `0x0000_0000` | 64 KiB | 指令存储器 16K 字 | 取指，只读 |
| `0x0010_0000` | 64 KiB | 数据存储器 16K 字，索引 `addr[15:2]` | `lb/lbu/lh/lhu/lw`、`sb/sh/sw` |
| `0x0020_0000` | 4 KiB | 字符显存 32 行 × 128 列，按字节 | 写，读回固定为 0 |
| `0x0021_0000` | 4 B | 显示起始行 `top_row` | 写 |
| `0x0021_0004` | 4 B | 光标 `{物理行[4:0], 列[6:0]}`，硬件换算成屏幕行 | 写 |
| `0x0030_0000` | 4 B | 键盘数据，低 8 位 ASCII | 读，不出队 |
| `0x0030_0004` | 4 B | 键盘状态：bit0 有数据，bit1 溢出 | 读 |
| `0x0030_0008` | 4 B | 键盘弹出 | 写任意值 |
| `0x0030_0010` | 4 B | 鼠标累计水平位移，有符号 16 位，饱和 | 读 |
| `0x0030_0014` | 4 B | 鼠标累计垂直位移，向下为正 | 读 |
| `0x0030_0018` | 4 B | 鼠标按键：bit0 左，bit1 右，bit2 中 | 读 |
| `0x0030_001C` | 4 B | 鼠标状态：bit0 有待处理事件 | 读 |
| `0x0030_0020` | 4 B | 鼠标应答，写任意值清事件和位移，按键保持 | 写 |
| `0x0040_0000` | 4 B | 毫秒定时器 | 读 |
| `0x0050_0000` | 4 B | `SW[15:0]` | 读 |
| `0x0060_0000` | 4 B | `LED[14:0]` | 写 |
| `0x0060_0004` | 4 B | 数码管调试值 | 写 |
| `0x0070_0000` | 4 B | 串口数据：写低 8 位发送，读低 8 位是最近收到的原始字节 | 读/写 |
| `0x0070_0004` | 4 B | 串口状态：bit0 键盘 FIFO 有数据，bit1 发送 FIFO 满，bit2 键盘溢出，bit3 帧错误，bit4 收到过字节 | 读 |
| `0x0070_0008` | 4 B | 串口控制：bit0 并入键盘使能，bit1 清发送 FIFO，bit2 清粘滞标志 | 写 |
| `0x0080_0000` | 4 B | 音频控制：bit0 使能，bit1 通道 0，bit2 通道 1，bit[15:8] 音量 | 读/写 |
| `0x0080_0004` | 4 B | 音频通道 0 相位步长 | 读/写 |
| `0x0080_0008` | 4 B | 音频通道 1 相位步长 | 读/写 |
| `0x0080_000C` | 4 B | 音频包络状态 `{env1, env0}` | 只读，调试 |
| `0x00A0_0000` | 4 B | 图形控制：bit0 图形模式，bit1 清屏自清除，bit[15:8] 调色板地址 | 读/写 |
| `0x00A0_0004` | 4 B | 调色板数据，低 12 位 RGB444 | 读/写 |
| `0x00A0_0008` | 4 B | 图形状态：bit0 清屏忙，bit1 场消隐 | 读 |
| `0x00B0_0000` | 76800 B | 图形帧缓冲 320×240，每像素一字节，地址 `y*320+x` | `sb/sh/sw` 写 |
| `0x00D0_0000` | 4 B | 中断挂起：bit0 定时器，bit1 键盘，bit2 鼠标，bit3 串口 | 读，无副作用 |
| `0x00D0_0004` | 4 B | 中断屏蔽，位定义同上，复位为 0 | 读/写 |
| `0x00D0_0008` | 4 B | 中断应答，写 1 清定时器和串口的粘滞位 | 写 |
| `0x00E0_0000` | 4 B | GPU 命令字，高 8 位 opcode | 写 |
| `0x00E0_0004` | 4 B | GPU 状态：bit0 FIFO 满，bit1 忙碌，bit2 帧结束，bit3 阴影 | 读 |
| `0x00E0_0008` | 4 B | GPU fence 帧号，写目标，读到已完成 | 读/写 |
| `0x00E0_000C` | 4 B | GPU 统计项编号，写低 4 位 | 写 |
| `0x00E0_0010` | 4 B | GPU 统计值 | 读 |
| `0x00E0_0014` | 4 B | 场同步计数 | 读 |
| `0x00E0_0018` | 4 B | 上一帧 100MHz 周期数 | 读 |
| `0x00E0_001C` | 4 B | GPU 控制：bit0 显示使能 | 读/写 |

`0x0020_0000` 与 `0x0021_0000` 的高 12 位相同，所以显存按 `addr[31:16]` 译码，寄存器按整字地址精确比较。

图形帧缓冲的写口按 `dmemop` 支持 `sb`、`sh`、`sw`。游戏的全屏填充用 `sw` 一次写四个像素；写口仍然是“一个地址 + 一个数据 + 4 位字节使能”的写法，Vivado 才能推断成 Block RAM。

## 4.1 GPU 图形子系统

`gpu` 命令打开 320×240 RGB444 双缓冲的 GPU 帧缓冲，硬件按 2 倍放大扫描到 640×480。GPU 内部按 RGB565 计算颜色，写回后台页时截成与 VGA 等效的 RGB444；`PRESENT` 在下一个 VSYNC 上升沿交换前后台页，等翻页完成才结束，随后才处理 `FENCE`，因此下一帧命令一定写入后台页。M3 的 GPU 支持清屏、屏幕空间实心三角形、4×4 矩阵顶点变换、近平面裁剪、透视除法、屏幕空间背面剔除、8 位深度缓冲、逐顶点光照、256×256 RGB332 纹理的透视校正最近邻采样和线性雾；模型顶点、三角形索引和纹理分别在综合时从 `bunny_vtx.hex`、`bunny_tri.hex` 和 `tex_atlas.hex` 读入 GPU 的 Block ROM。

| 命令 | 内容 |
| :--- | :--- |
| `gpu`、`gpu bunny` | 带纹理的兔子模型查看器：鼠标拖动旋转，2 秒无鼠标输入后缓慢自动旋转，任意键退出并打印帧率和统计 |
| `gpu demo` | M1 的三个旋转屏幕空间三角形，约 5 秒后打印帧率与统计 |
| `gpu off` | 关闭 GPU 显示，回到字符模式 |

GPU 命令写在 `0x00E0_0000`，高 8 位是 opcode：

| opcode | 参数 | 作用 |
| :--- | :--- | :--- |
| `0x01` | 一个 RGB565 颜色字 | 后台页填成截断后的 RGB444，深度缓冲同时清零 |
| `0x02` | `{y0,x0}`、`{y1,x1}`、`{y2,x2}`、颜色 | 屏幕空间实心三角形，不做深度测试 |
| `0x03` | 无 | `PRESENT`，锁存统计，下一个 VSYNC 交换前后台页并置帧结束 |
| `0x04` | 帧号 | `FENCE`，完成时更新 fence 帧号 |
| `0x05` | 16 个字 | 4×4 Q16.16 矩阵，行主序 |
| `0x06` | 光 x、y、z 和 ambient | 物体空间光方向 Q8.8 三轴，低 6 位为环境光 |
| `0x07` | 三角形数、RGB565 基色 | 从索引缓冲画前 N 个三角形 |
| `0x08` | `{bias[31:16], scale[15:0]}` | 1/w 到 8 位深度的线性映射参数 |
| `0x09` | 1 或 0 | 打开或关闭纹理采样 |
| `0x0A` | near、far、RGB565 颜色 | 线性雾，深度大于等于 near 不加雾，小于等于 far 加满 |

命令经 16 项异步 FIFO 从 25MHz 的 CPU 时钟域送到 100MHz 的 GPU 时钟域。`GPU_STATUS` bit0 是 FIFO 满，bit1 是忙碌，bit2 是帧结束；`GPU_FENCE` 写帧号，读回该帧号表示命令已经执行完；`GPU_STATS_IDX` 选择统计项，`GPU_STATS_DAT` 读值，统计项 0 到 4 依次是上一帧 GPU 忙碌周期数、三角形数、像素数、FIFO 溢出次数和命令字数。统计项 0 的单位是 100MHz 周期，软件除以 10000 后按 x100us 打印。

顶点变换和光栅都在 `sys_gpu.v` 内：4 个乘法器并行计算矩阵的四行，4 拍累加完一个顶点，输出裁剪空间坐标；近平面取 $W \ge 0.0625$，用 Sutherland-Hodgman 把三角形裁成最多四个顶点，两个在内时拆成两个三角形；随后 48 拍逐位除法求 $1/w$，屏幕坐标由 $X/W$ 和 $Y/W$ 映射到 320×240。三角形按屏幕空间有向面积剔背面，正面三角形 setup 后逐像素做边函数和 Z-buffer 比较。深度值 0 最远、255 最近，深度缓冲每个 16 位字放两个像素；帧缓冲每个像素一个 17 位地址，清除要写 76800 个像素，扫描输出和清除都按这个格式处理。

逐顶点光照在取顶点时计算：顶点法线长度约为 127，与软件每帧转入物体空间的光方向点积，加上环境光后得到 0 到 32 的亮度。纹理和亮度都用透视校正：顶点属性保存 $1/w$（$D$）、$u/w$、$v/w$ 和 $B/w$，setup 用两个 56 位除法器并行求平面梯度，光栅时逐像素累加，三个 10 拍像素除法器并行算出纹理坐标 $u$、$v$ 和亮度 $B$；纹理图集是 256×256 RGB332，最近邻采样后与亮度相乘，再按深度和 `FOG` 参数与雾颜色混合。M3 的单像素光栅一帧 1190652 个 100MHz 周期，约 11.9ms，扫描和 GPU 渲染通过双缓冲并行，仍在 60fps 的 16.7ms 预算内。

兔子数据由 `tools/obj2scene.py` 生成：输入 `tools/bunny.ply` 是 8171 顶点、16301 面的 Stanford Bunny，模型最长边归一化到 1000 单位后用边长 56 的顶点聚类减面；聚类后按有向边缺口去掉 41 个绕向冲突的折叠面，用已有顶点扇形封住边界环增加 30 个面，删掉 4 个正反重叠重复面；再分裂 34 个非流形顶点、补 30 个面并删掉 4 个重复面，得到边全部恰好两面、绕向一致的闭合流形网格，共 975 个顶点和 1904 个三角形。圆柱投影在切向接缝处把 U 展开为 17 位连续坐标，跨接缝三角形把低 U 一侧加 65536，并复制 20 个接缝顶点，最终顶点文件为 995 个顶点；`w1` 的 bit16 存 U 的第 17 位，旧顶点文件该位为 0。顶点文件每个 16 字节：`w0={y,x}`，`w1={u[16],z}`，`w2={v,u[15:0]}` 是圆柱投影纹理坐标，`w3={nz,ny,nx}` 是累加相邻面得到的平滑顶点法线；三角形文件每个 16 字节，包含三个 16 位索引和归一化到 127 的 8 位面法线，面法线在顶点法线为零时作为回退。纹理图集由 `tools/make_texture.py` 生成，是 16 像素一格的棕黄色双色棋盘格，图中包含细网格线，便于观察透视校正和纹理环绕。

`gpu` 查看器开始时清空字符显存，退出时清屏并把终端恢复。`gpu demo` 保留 M1 行为，终端文字仍叠加在三角形画面上。

字符显存的读写都在像素时钟域，CPU 侧的写选通、地址和数据在 `cpu_clk` 周期内保持整拍稳定，由 `pclk` 上升沿采样写入。读出保持组合，字模输出后寄存三级；图形和 GPU 扫描通路同步补拍，文字与画面仍然对齐。

中断控制器只有三个寄存器：PEND、MASK、ACK。定时器和串口的挂起位是粘滞的，键盘和鼠标是电平，键盘弹出 FIFO、鼠标写 `MOUSE_ACK` 后自然撤销。`irq_ext = |(PEND & MASK)`，软件在陷阱处理程序里读 PEND 分派。

读数据寄存器不会出队，必须再写一次 `0x0030_0008` 才弹出队首。这样处理是因为 CPU 没有独立的 load 使能，`dmemaddr` 在一次访存中会保持多个时钟周期，读副作用会导致一次按键被消费多次。串口收到的字节在硬件里直接并入同一个键盘 FIFO，所以软件仍然只读 `0x0030_0000` 到 `0x0030_0008`，不需要区分 PS/2 和串口；`0x0070_0000` 的读只用于调试，没有副作用。串口发送 FIFO 有 4096 字节，键盘 FIFO 有 64 项。

## 6. 编译软件

在 `exp1_system` 目录下运行：

```bash
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work/sw riscv32:12 \
  bash -lc 'make RISCV_PREFIX=riscv64-linux-gnu-'
```

产物 `main.hex`、`main_d.hex` 复制到上一级目录，直接加入 Vivado 工程。

清理与检查：

```bash
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work/sw riscv32:12 \
  bash -lc 'make clean RISCV_PREFIX=riscv64-linux-gnu- && make RISCV_PREFIX=riscv64-linux-gnu- && make check RISCV_PREFIX=riscv64-linux-gnu-'
```

`make check` 打印入口和两个 hex 的段地址，正常情况是：

- `main.dump` 的 `0x0` 处是 `entry`，开头把栈指针设到 `0x10FFFC`；
- `main.hex` 只有一个 `@00000000`；
- `main_d.hex` 从 `@00000000` 开始，数据段较多时会出现第二个 `@` 段地址，加载器按出现顺序处理。

当前 `main.hex` 约 11208 字，`main_d.hex` 补齐到 16384 字；串口加载脚本只发送到最后一个非零字。可以用 dry-run 检查：

如果没有 RISC-V GCC，也可以用 clang 14 的 riscv32 目标和 lld 编译，再用 `tools/elf2hex.py` 生成两个 hex：

```bash
cd sw
clang --target=riscv32-unknown-elf -march=rv32im -mabi=ilp32 -mno-relax \
  -mcmodel=medany -fvisibility=hidden -O2 -Wall -Wextra -fno-builtin \
  -fno-stack-protector -c *.c
clang --target=riscv32-unknown-elf -march=rv32im -mabi=ilp32 -mno-relax \
  -mcmodel=medany -fvisibility=hidden -O2 -static -Wl,--build-id=none \
  -Wl,-Tsections.ld -nostdlib -nostartfiles -e entry -fuse-ld=lld \
  audio.o game.o gfx.o gpu.o irq.o main.o mines.o sys.o -o main.elf
python3 ../tools/elf2hex.py main.elf ../main.hex ../main_d.hex
```

`gpu.c` 包含 `bunny_scene.h`，这个头文件由 `tools/obj2scene.py` 生成，只定义顶点数和三角形数。

```bash
python3 tools/serial_load.py --dry-run main.hex main_d.hex
```

编译参数里几个不能省：

| 参数 | 原因 |
| :--- | :--- |
| `-march=rv32im -mabi=ilp32` | 交叉 GCC 默认生成 RV64；CPU 有硬件乘除法 |
| `-O2` | 打砖块和跑分需要速度；`make OPT=-O0` 可以退回小体积 |
| `-Wl,--build-id=none` | 否则 `.note.gnu.build-id` 落在地址 0，把 `entry` 挤到 `0x24` |
| `-fno-stack-protector` | Ubuntu 默认开 SSP，会引入 `__stack_chk_fail` |
| `-mno-relax` | 关闭链接松弛，反汇编与源程序对得上 |
| `-nostdlib -nolibc -nostartfiles` | 没有 C 库，`strcmp`、`puts` 自己实现 |

默认编 RV32IM，不链接 `mul.c`。要对比没有硬件乘除法的版本：

```bash
make clean
make RV32I=1 RISCV_PREFIX=riscv64-linux-gnu-
```

`RV32I=1` 把 `ARCH` 换成 `rv32i` 并把 `mul.c` 编进来，提供 `__mulsi3`、`__divsi3` 等。切换指令集前必须 `make clean`，否则会复用旧参数的 `.o`。

## 7. 仿真

十六个 testbench 都在 `tests/` 目录下，可以先用 iverilog 预检，再在 Vivado 里跑行为仿真。涉及外设的 testbench 要把全部设计文件一起编译，可以先设一个变量（下面的命令都在 `exp1_system` 目录下执行，RTL 和 `main.hex`、`bunny_vtx.hex` 等初始化文件按这个目录解析）：

```bash
RTL="sys_top.v rv32ip.v sys_bus.v sys_video.v sys_gpu.v sys_keyboard.v sys_serial.v sys_audio.v"
```

```bash
# CPU 乘除法
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s rv32im_tb -o /tmp/rv32im.out rv32ip.v tests/rv32im_tb.v && vvp /tmp/rv32im.out"

# CPU CSR、异常与中断
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s csr_tb -o /tmp/csr.out rv32ip.v tests/csr_tb.v && vvp /tmp/csr.out"

# 串口收发、键映射与鼠标包
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s uart_tb -o /tmp/uart.out $RTL tests/uart_tb.v && vvp /tmp/uart.out"

# 加载器协议
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s loader_tb -o /tmp/loader.out $RTL tests/loader_tb.v && vvp /tmp/loader.out"

# 外设级
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s sys_mmio_tb -o /tmp/sim.out $RTL tests/sys_mmio_tb.v && vvp /tmp/sim.out"

# 图形层, 约 2ms 仿真时间
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s gfx_tb -o /tmp/gfx.out $RTL tests/gfx_tb.v && vvp /tmp/gfx.out"

# GPU 命令、清屏、三角形与扫描输出, 约 1ms 仿真时间
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s gpu_tb -o /tmp/gpu.out sys_gpu.v tests/gpu_tb.v && vvp /tmp/gpu.out"

# GPU M2 顶点变换、背面剔除、Z-buffer 和光照
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s gpu3d_tb -o /tmp/gpu3d.out sys_gpu.v tests/gpu3d_tb.v && vvp /tmp/gpu3d.out"

# GPU M3 近平面裁剪
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s gpu_clip_tb -o /tmp/gpuclip.out sys_gpu.v tests/gpu_clip_tb.v && vvp /tmp/gpuclip.out"

docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s gpu_clip1_tb -o /tmp/gpuclip1.out sys_gpu.v tests/gpu_clip1_tb.v && vvp /tmp/gpu_clip1.out"

# GPU M3 纹理兔子整帧, 约 11ms GPU 仿真时间
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s gpu_bunny_tb -o /tmp/gpubunny.out sys_gpu.v tests/gpu_bunny_tb.v && vvp /tmp/gpubunny.out"

# 音频, 约 45ms 仿真时间
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s audio_tb -o /tmp/audio.out sys_audio.v tests/audio_tb.v && vvp /tmp/audio.out"

# 全系统串口控制台与加载器, 约 20ms
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s sys_uart_tb -o /tmp/sys_uart.out $RTL tests/sys_uart_tb.v && vvp /tmp/sys_uart.out"

# 全系统中断、鼠标与打砖块, 约 100ms 仿真时间, 超时保护 250ms
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s sys_game_tb -o /tmp/game.out $RTL tests/sys_game_tb.v && vvp /tmp/game.out"

# 扫雷串口镜像, 约 125ms 仿真时间, 超时保护 250ms
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s mines_serial_tb -o /tmp/mines.out $RTL tests/mines_serial_tb.v && vvp /tmp/mines.out"

# 全系统, 约 70ms 仿真时间, 超时保护 300ms
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work iverilog:12 \
  bash -lc "iverilog -g2012 -Wall -s sys_top_tb -o /tmp/sim.out $RTL tests/sys_top_tb.v && vvp /tmp/sim.out"
```

`rv32im_tb` 用一段汇编程序把 37 个乘除法结果写进数据存储器，逐项比对：有符号和无符号乘、`mulh/mulhsu/mulhu`、负数除法、`INT_MIN / -1`、除零的商和余数。`csr_tb` 检查 CSR 读写和读写冒险、ecall/ebreak 的 `mepc/mcause/mstatus`、非法指令、非对齐 load/store，以及 `irq_ext` 拉高后中断入口的 `mepc` 和 `mstatus.MIE/MPIE`。

`sys_mmio_tb` 覆盖显存字节读写、起始行、光标、数据存储器 `sw/lw/sb/lbu/sh`、栈顶地址、LED 与开关、PS/2 收字符、FIFO 读出队语义、回车与断码、Tab 与 `E0` 扩展键的字节映射、Ctrl 组合键的 `0x80|序号` 编码、扩展键断码不出队、定时器递增、串口 MMIO，以及 PIC 的 PEND/MASK/ACK、鼠标位移累加饱和和 `MOUSE_ACK` 清零。

`uart_tb` 覆盖 115200 的位宽、起始位/数据/停止位、发送 FIFO 满和 flush、接收帧错误与背靠背字节、串口按键到方向键/Home/End/Delete/Ctrl 组合键的映射，以及六字节鼠标包：鼠标事件产生、按键和位移正确、payload 不进键盘 FIFO，`ESC [ A` 仍然映射成上方向键。`loader_tb` 覆盖 `ESC L` 进入、banner、`#I/#D/#C/@/字/#R`、重复地址覆盖和清零写次数。`sys_uart_tb` 先在串口上等 `RV32I System`，发 `hello\r` 并检查 `Hello World!`，再用 `ESC L` 装入一段小程序，检查 imem、dmem、`cpu_hold` 和 PC；它同时覆盖 UART 输入并入键盘 FIFO、C 的 `putch` 镜像和加载器全流程。

`gfx_tb` 只例化 `sys_video`，依次检查调色板写入与读回、帧缓冲字节写不覆盖相邻字节、`sw/sh` 一次写四个/两个像素、清屏引擎 19200 个周期后落 busy、图形模式位置位与复位；最后等 VGA 扫到第 0、1 行，逐像素比对颜色：2 倍放大后的两个色块、帧缓冲为 0 处为黑、字符 `A` 的字模像素为白。这一项要 1.2ms 仿真时间，是 640×480 时序决定的。

`gpu_tb` 只例化 `sys_gpu`，覆盖异步命令 FIFO、清屏、屏幕空间三角形、屏幕外负坐标裁剪、统计、fence、VSYNC 翻页和 RGB444 扫描输出。`gpu3d_tb` 用一个 6 顶点、3 三角形的小模型检查 M2/M3 硬件：矩阵透视变换后的屏幕位置、近处三角形先画完远处后画时 Z-buffer 仍保留近处、反向绕向三角形被背面剔除、环境光把颜色撑满、深度缓冲被 CLEAR 清掉以及 PRESENT 在 VSYNC 翻页。`gpu_clip_tb` 和 `gpu_clip1_tb` 用只有几个顶点的小模型检查近平面裁剪：两顶点在近平面内、一个在外的三角形裁成四边形后拆成两个三角形，三顶点都在外的三角形完全跳过，以及单顶点在内的三角形。`gpu_bunny_tb` 用和 `gpu` 查看器相同的初始视角、矩阵、光照、深度、纹理和雾参数渲染整帧兔子，检查统计项为 761 个正面三角形、21764 个像素，并比对背景、身体、受光面和雾化部位的代表像素。`gpu_seam_tb` 在正对圆柱 UV 原接缝的视角渲染整帧，检查统计项为 723 个正面三角形、24978 个像素，并检查原竖带位置恢复连续棋盘格。`gpu_bright_tb` 用深度为 4/8/6、亮度为 31/8/16 的三角形检查像素 (160,100) 的透视校正亮度为 21，屏幕线性值 18 会得到不同颜色。M3 纹理、雾和双缓冲管线在旧网格上曾完成整帧 76800 个 RGB444 像素与 Python 定点参考的逐像素比对；网格修复和接缝修复后的数据重新通过统计、代表像素和极限俯仰角底面闭合检查。GPU 忙碌 1190652 周期，约 11.9ms。

`audio_tb` 只例化 `sys_audio`。复位和关闭时检查 `AUD_PWM` 全高阻、`AUD_SD` 恒为 1；释放复位后数 2ms 内的采样使能，理论 96 个；写入 A4 的相位步长后等包络到满量程，用相位累加器最高位的翻转测 10 个周期，核对 440Hz；关闭门控后再等 6ms，包络必须回到 0；然后打开通道 1，检查两路包络都能到 255，再测 PWM 载波周期 2560ns、中点占空比 128/256。仿真时间约 45ms，比全系统短，调音频时优先跑这一项。

`sys_game_tb` 用真实 C 程序启动系统，先发一个 `1B 5B 4D 01 05 FB` 鼠标包并检查 `mouse: dx=5 dy=-5 btn=1`，再跑 `breakout test` 检查 `GAME TEST PASSED`，用 `irq 3` 检查 1ms 定时器中断至少走了 3 拍。最后真正进入 `breakout`：检查图形模式、挡板初始位置 140，右方向键把挡板移到 146，串口鼠标 `dx=+40` 再移到 186，空格发球后球离开挡板向上运动，按 `Q` 退出后图形模式关闭、终端恢复。

`sys_top_tb` 分三个阶段。第一阶段装入真实的 C 程序，依次输入 `hello`、`fib 10`、`xyz`、按住 Shift 的 `Hello`、退格、`time`、`fib 46`、`fib 47`，连续输入 75 个字符验证行尾换行并在第二行行内改一个字符，再用左右方向键在行内插入、用 Tab 补全、用上下方向键翻历史、用 Home 和 Delete 改行，最后敲回车触发滚屏。第二阶段复位后测 `echo`、`sw`、`led`、`history`、`history clear`、`clear` 命令和 Ctrl+A/E/L/C/U 五个组合键，其中 Ctrl+C 另用一条跨两行的输入行验证，`^C` 必须打在第 2 行行尾；再测 `calc` 的四则运算、括号与除零、`mem` 读寄存器、`time` 的时:分:秒格式。命令之间逐字符比对显存内容；光标另外检查两项：读回光标的物理行并换算成屏幕行，以及等 VGA 扫描到光标格时 `cursor_here` 必须为 1。第三阶段用 `mi` + Tab 补成 `mines`，以固定种子 7 进入游戏，逐格比对棋盘：开局全隐藏、翻开左上角后的洪泛区域、插旗与取消、踩雷提示、`R` 重开、`Q` 退出回到命令行。

最后一段输入 `gfx test`，用真实 C 程序写图形寄存器，检查硬件进入图形模式、帧缓冲里出现 8 条彩条的调色板序号，再敲任意键退出，确认模式位清零并回到命令行。接着输入 `note 523` 和 `note 0`，检查 C 的解析、MMIO 译码、相位步长和门控位；声音波形本身由 `audio_tb` 负责。

`sys_top_tb` 仿真时间约 70ms，`sys_game_tb` 约 100ms；Vivado 里要把默认的 1000ns 改掉，testbench 内的超时保护分别是 300ms 和 250ms。

## 8. 综合后要检查的警告

Vivado 不会因为警告停下来，综合日志里几百条警告要挑着看。下面四类必须处理干净，其余可以忽略：

| 警告码 | 含义 | 本设计的检查点 |
| :--- | :--- | :--- |
| `Synth 8-373` | 推断出锁存器 | 所有组合 `always` 块都先给默认值，`case` 都有 `default` |
| `Synth 8-689` | 位宽不匹配 | 拼接与赋值逐条对齐，dmem 索引 `addr[15:2]` 为 14 位、imem 索引 `addr[15:2]` 为 14 位、显存索引 `addr[11:0]` 为 12 位 |
| `Synth 8-6859` | 多驱动或组合环 | 每个 `reg` 只在一个 `always` 块里赋值 |
| `Synth 8-151` | 不可达 case 分支 | `case` 常量无重复，`ps2_ascii` 的扫描码表已逐项核对 |

综合完成后在日志里过滤：

```bash
grep -E '8-373|8-689|8-6859|8-151' vivado.log
```

同时确认存储器映射：

- 指令存储器 16K×32 的读写在上升沿，映射为约 16 个 `RAMB36` 的 simple dual-port。如果它被拆成 `RAMD64E`，先检查写端口是不是被改到了下降沿；下降沿写端口 Vivado 不会推断成 Block RAM。
- 数据存储器是 64KB、16K×32，保持上升沿读、下降沿读改写。Vivado 会把它实现成 LUTRAM，约 8K 个 `RAMD64E`。不要改回 128KB，128KB 会超过 7A100T 的 LUTRAM 容量。
- 字符显存 4K×8、字模 4K×12、正弦表 256×8 和串口发送 FIFO 4K×8 也走 LUTRAM，分别约 512、768、32、512 个 `RAMD64E`。音频的两级包络增益是 8×8 乘法，Vivado 会用 DSP48 或少量 LUT 实现；100MHz 下组合路径约几纳秒，时序不收敛时再在采样使能后加一级寄存器。
- 图形帧缓冲 76800 字节拆成 4 个 8 位存储体 `gfb0` 到 `gfb3`，每个存储体再拆成 16384 和 2816 字两段，共 20 个 `RAMB36E1`。GPU 帧缓冲是 RGB444 双缓冲，高 9 位 `{R,G,B[3]}` 每页 19 段 4096 像素，每段 4096x9 正好 1 个 `RAMB36E1`，两页 38 个；其余 `B[2:0]` 用 3 个 1 位存储体，每个存储体低段 131072 字占 4 个、高段 32768 字占 1 个，共 15 个；GPU 帧缓冲合计 53 个。深度缓冲是奇偶两个 8 位存储体并拆成 32768 和 5632 字两段，共 20 个；指令存储器 16 个；GPU 顶点、三角形和纹理 ROM 也映射到 Block RAM。整设计最终为 131 个 `RAMB36E1` 和 1 个 `RAMB18E1`，合计 131.5/135。每个存储体单独一个写 always 块，读口对每个存储体无条件寄存，再在外部按页面、bank 或地址段选通，避免非 2 次幂深度取整和条件读写导致的分布式 RAM 推断。
- 存储体推断有三个要注意的地方。第一，图形帧缓冲如果写成 32 位字加 4 位逐字节使能，Vivado 2022.1 判断地址宽度超过 12 位后会放弃 byte-wide write enable，把存储体展开成 32 个 `RAMB36E1`，必须按字节拆成独立存储体。第二，Vivado 会把非 2 次幂深度向上取整到 2 的幂，例如 19200 字会变成 32768 字，所以图形帧缓冲拆成 16384/2816，深度缓冲和 GPU 帧缓冲也要按 2 的幂或 4096 像素段拆开。第三，同一个 always 块里用 `if/else` 条件写和条件读会报 `Synth 8-6849` 并把存储体推断成分布式 RAM；宽度大于 8 位且深度超过 4096 字的存储体也会被拆成 8 位加若干 1 位，所以 RGB444 的 9 位高位按 4096 像素一段，每段独立成 `RAMB36E1`，最终综合报告里 `u_fb` 为 53 个 `RAMB36`，`u_zbuf` 为 20 个。
- LUTRAM 仍主要来自 64KB 数据存储器、字符显存、字模和串口 FIFO，最终实测 12980 个 LUT as Memory，7A100T 提供 19000 个。如果 DRC 还报 `UTLZ-1`，先看综合报告里哪个存储器被拆成了 LUTRAM；不要靠 `drc.disableLUTOverUtilError` 绕过，LUTRAM 超了布局布线也会失败。

## 9. 与 `../PLAN.md` 的差异

| PLAN 中的写法 | 实际实现 | 原因 |
| :--- | :--- | :--- |
| 全系统 testbench 用单独的 `test.hex` | 直接用 `main.hex` 跑真实 C 程序 | 少一份要维护的测试程序，覆盖范围更完整 |
| CPU 先保持 RV32I | 已升级到 RV32IM，软件默认 `-march=rv32im -O2` | 打砖块需要乘法，跑分需要硬件除法 |
| 中断用 CPU 内部三路 mie/mip | 外接一个三寄存器 PIC，CPU 只有一条 `irq_ext` | 分派逻辑放软件更灵活，CPU 只实现标准的 MEIP |
| 鼠标考虑 PS/2 | 走 J6 串口，主机脚本发六字节包 | J5 的 USB HOST 同时只能接一个 HID 设备 |
| 游戏只做字符版 | 图形版打砖块，键鼠都能玩 | 图形层已经可用，鼠标在图形下才有意义 |
| 25MHz/50MHz 可调 | 固定 25MHz | VGA 640×480@60Hz 需要 25MHz 像素时钟，CPU 用同一个分频，改主频要同时改分频参数和 XDC |
| 第一版不做光标 | 做了硬件光标 | 只加一个写寄存器和一次行号换算，终端更好用 |
| 键盘 16 项 FIFO | 64 项 | 串口一次粘贴的字符较多，留余量 |
| `0x0020_0000` 和 `0x0021_0000` 用 `addr[16]` 区分 | 显存按 `addr[31:16]`、寄存器按整字地址 | 两者高 12 位相同，整字比较更直接 |
| 扫雷作为扩展 | 用字符终端实现，不动硬件，种子可复现 |
| 键盘 Tab 与方向键可选 | 已实现，Tab 送 `0x09`、方向键送 `0x11` 到 `0x14`，Home/End/Delete 也一并支持 | Tab 的扫描码 `8'h0D` 在按键解析状态机里先判断，不能经 `ascii_of` 转换，因为 Enter 的 ASCII 也是 `0x0D` |
| 行编辑只做退格 | 左右方向键行内插入、Home/End/Delete、上下键历史、Tab 补全 | 核心是 `readline`，硬件的按键 FIFO 只负责送字节 |
| 串口实验用 8O1 | 控制台和加载器统一 115200 8N1 | PC 终端只配一套参数，避免奇校验和加载器互相干扰 |
| 串口接收单独 FIFO | 并入键盘 FIFO | `getchar` 不需要区分 PS/2 和串口 |
| 加载器用 `i/d/r/q` 命令 | `ESC L` 进入，`#I/#D/#C/@/字/#R` | 和 `main.hex` 的 `@字地址` 格式直接对齐，主机脚本简单 |
| 串口逐格镜像 mines | mines 只画 VGA | 逐格 ANSI 定位会塞满 115200，拖慢系统 |
| `sys_top_tb` 超时 70ms | 300ms，正常约 70ms | `-O2` 后软件快了很多，图形和音频命令仍在同一套用例里 |
| 全部模块写在 `sys_top.v` 一个文件 | 拆成 `sys_top/sys_bus/sys_video/sys_keyboard/sys_serial/sys_audio` 六个文件 | 加图形和音频后单文件太长，按键盘、视频、串口、音频分组更好读 |
| 图形帧缓冲待定 | 320×240×8bpp，Block RAM，硬件清屏 | 76800 字节放 LUTRAM 会挤掉数据存储器，必须用 BRAM |
| 音频用硬件音序器 | 硬件只做双通道发声，曲谱在 C 里解码 | 音符表放软件改起来不用重新综合，串口加载几秒就能听新曲子 |
| PWM 音频按 8O1 之外的参考代码 | 100MHz 计数 256，48kHz 采样，开漏输出 | 载波 390.6kHz 远高于音频带宽，板上低通滤波后就是模拟电压 |

## 10. 常见问题

| 现象 | 排查方向 |
| :--- | :--- |
| 黑屏 | 确认 bitstream 下载成功；查 VGA 引脚、`pclk` 的 BUFG、行场时序；消隐期间 RGB 已经是 0 |
| 有显示但字符错位 | 字模顺序、`{chr, v_line}` 地址、显存行步长 128 |
| 画面是乱码 | `main_d.hex` 没有加载或数据段地址不对；检查 `@` 段地址是否按文件顺序处理 |
| 键盘无反应 | `PS2_CLK`/`PS2_DATA` 接的是 USB HID 口；先看输入时数据线是否变化 |
| 一次按键出多个字符 | 读数据寄存器出队了；确认只有写 `0x0030_0008` 才弹出 |
| 光标跑行或消失 | 光标寄存器写的是显存物理行，硬件必须减去 `top_row` 再和扫描行比较；滚屏后物理行会超出 0 到 29 |
| 方向键、Tab 没反应 | 先看数码管上显示的按键字节：Tab 应为 `09`，方向键应为 `11` 到 `14`；如果是 `00`，说明扫描码没进 `ps2_ascii` 的扩展分支 |
| 程序不跑 | 看 `main.dump` 的 `entry` 是否在 `0x0`，`entry` 有没有 `lui sp,0x110`；确认 `main.hex` 已加入工程 |
| 综合或仿真报找不到 `main.hex` | `$readmemh` 用的是相对路径。行为仿真的工作目录在工程下的 `sim_1/behav/xsim`，找不到时把 `main.hex`、`main_d.hex`、`vga_font.txt`、`sine256.hex`、`bunny_vtx.hex`、`bunny_tri.hex`、`tex_atlas.hex` 复制到该目录，或把七个文件名参数改成绝对路径 |
| 综合报锁存器 | 检查译码 `case` 有没有 `default`、读数据选择有没有默认值 |
| 串口无输出 | 端口选错；J6 的 FT2232 一般给出两个口，选 UART 那个；确认 115200 8N1、无流控、本地回显关闭；确认 bitstream 里有新串口逻辑 |
| 串口输出乱码 | 波特率、校验位、停止位不对；本设计是 8N1，不要用 8O1；检查 USB 线和地线 |
| 串口能输出不能输入 | 先看 VGA 上有没有回显；没有就查 `UART_TXD_IN` C4 和终端是否真的在发；有回显但加载器不进，查 `ESC L` 是否是原始 `0x1B` 加 `L` |
| 加载器不响应 `ESC L` | 先确认串口输入能打到 VGA；`ESC L` 不依赖软件，程序跑飞也能进；脚本会发 `0x1B 0x4C` |
| 加载器能进但 `#C` 不过 | 脚本在等 `C` 应答；清 16384 字约 0.66ms；确认没有用旧脚本，且终端没有被本地回显干扰 |
| 下载 OK 但程序不跑 | `#R` 后 CPU 从 0 开始；检查 `main.hex` 第一个字和 `imem[0]`；加载地址按字而不是字节；`main_d.hex` 是否已清空并重写 |
| 上电就卡住 | 如果 `UART_STATUS` bit1 恒为 1，`vga_init` 的串口清屏会一直等；检查发送 FIFO 的 `full` 逻辑和 `uart_tx` 复位 |
| 图形命令黑屏 | 先看字符层：屏幕上应该还能看到白字，`gfx off` 能回到终端说明总线译码正常；再查帧缓冲是不是被综合成 LUTRAM、`GFX_CTRL` bit0 有没有置上 |
| 图形只有黑白两色 | 调色板没有写进去，或者 RGB444 的高低 4 位接反；用 `gfx_get_pal` 读回比对 |
| 图形正常但文字错位 | 字符层和图形层必须延迟同样的拍数；帧缓冲是 BRAM 读，比字符层晚一拍，像素合成里两级寄存器不能少 |
| 音频无声 | 先量 `AUD_PWM` A11：`music`/`note` 时应有 390kHz 方波，静音时是高阻；确认 `AUD_SD` D12 为 1、耳机是 TRS 三段、XDC 没改成推挽；也可以先跑板上出厂 demo 确认音频口 |
| 音频只有噪声 | 检查 `sine256.hex` 是否加载、相位步长是否为 0、PWM 载波是否真是 100MHz 计数；默认音量 32 已经较小，需要更小时用 `vol 16` |
| 音高不对 | `note 440` 时读 `AUD_STEP0` 应为 39370320；`note` 的频率按 $f \times 89478$ 计算，改采样率时要同步改 `sys_audio.v` 的 `SAMPLE_HZ` 和软件里的常数 |
| `piano` 按键不响 | 先确认普通命令行能输入；钢琴只认 A W S E D F T G Y H U J K 和上下键，Q 退出。方向键换八度后屏幕会打印当前八度 |
| 串口扫雷看不到棋盘 | 默认只画 VGA；用 `mines s` 打开串口镜像，终端要支持 ANSI 光标定位，窗口至少 24 行 |
| Windows 鼠标脚本打不开 COM6 | COM 口是独占的，先关闭 PuTTY 等串口终端；设备管理器里确认哪个 COM 口是 J6 的 UART，通常不是第一个 |
| Windows 鼠标方向反了 | 脚本默认把光标位移翻成屏幕方向；用 `--invert-y` 再翻一次，或用 `--scale` 调灵敏度 |
| 打砖块画面有残影 | 增量重画只清挡板、球和被打掉砖块的矩形；如果自己改了绘制顺序，确保每帧把受影响的活砖块补画回来 |
| 鼠标移动一顿一顿 | 先确认 `tools/serial_mouse.py` 是新版（每 2ms 发送，不是旧版攒 10ms）；Windows 上关闭“提高指针精确度”，`--scale` 先用 1.0；如果仍然卡，说明瓶颈在主机光标轮询，需要改成原始输入 |
| 定时器中断不走 | 先读 `mstatus.MIE` 和 `mie.MEIE`，再看 PIC MASK 是否为 7、PEND bit0 是否在跳；`irq` 命令会同时打印中断次数和同步异常次数 |
| 中断一来就死机 | 检查陷阱入口是否保存了全部寄存器、`mepc` 对中断不加 4、对 ecall 加 4；同步异常次数不为 0 说明程序里有非法指令或非对齐访问 |
| 串口鼠标没反应 | 先跑 `serial_mouse.py --selftest`；确认包是 `1B 5B 4D btn dx dy`、串口是 115200 8N1、`mouse` 命令能看到事件；鼠标包不会进命令行，别把 payload 当成按键 |
| 打砖块卡顿 | 确认软件是 `-O2` 且 `-march=rv32im`；帧缓冲填充用 `sw`，如果退回逐字节写会慢四倍；帧率由 VGA 场消隐驱动，先看 `gfx test` 是否正常；如果帧缓冲又退回逐字节写，画面会慢很多 |
| 图形帧缓冲写不进去 | 检查 `gfx_wop` 是否接对；`sw` 需要 4 位字节使能全开，`sh` 按 `waddr[1]` 选高低半字 |
| GPU 旋转时出现整块背景深蓝 | 单缓冲时渲染期间 VGA 也扫描同一帧缓冲会造成撕裂；当前用 RGB444 双缓冲，`PRESENT` 在 VSYNC 上升沿翻页并在翻页完成后才放行 `FENCE`，先确认 `vsync` 连线、`front_page` 和 `render_page` 相反以及 `PRESENT` 后 fence 会等到翻页完成 |
| GPU 颜色比 RGB565 粗 | 帧缓冲按 VGA 输出保存 RGB444，写后台页时截取 `RGB565[15:12]`、`[10:7]`、`[4:1]`，扫描输出直接送这 12 位；改截取位置会导致色偏 |
| 仿真过了板上不对 | 先只看数码管和 LED：心跳 LED 在闪说明时钟与定时器正常，再查显存、键盘和串口 |
