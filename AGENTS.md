# AGENTS.md

本仓库是**硬件/FPGA 实验课程**（数字逻辑与计算机组成）的作业仓库，不是软件工程仓库。你写 Verilog，在 Xilinx Vivado 中验证，并烧录到物理开发板。这里的“验证”指 Vivado 行为仿真加上板硬件测试，没有构建服务器。`iverilog` 只用于快速预检，**不能**替代 Vivado。

## 工具链（版本必须精确）
- 只用 **Vivado 2022.1**。
- 开发板：**Digilent Nexys A7-100T**（原 Nexys 4 DDR）。FPGA 为 Xilinx Artix-7 `XC7A100T-1CSG324C`（Vivado 中型号为 `xc7a100tcsg324-1`）。

## 开发环境

开发工作分布在两套环境中：lab01–lab11 在环境 A 完成，lab12 迁移到环境 B。动手前先确认当前在哪套环境，再选用对应命令；不要假定另一个环境的工具当前可用。

### 环境 A：Linux 本机 + Docker（lab01–lab11）

- 本机为原生 Linux，没有 Vivado；Vivado 相关步骤需要提示用户到环境 B 完成。
- 本机 Docker 可用，已有镜像：
  - `iverilog:12`：Verilog 仿真预检，`tools/iv.sh` 默认使用。
  - `riscv32:12`：RISC-V 交叉编译与验证，用于 lab09、lab10、lab12 的软件构建。
  - `latex-cn:2026`：中文 LaTeX 环境，可选。以往各实验报告都用 Markdown 写，没有现成的 LaTeX 模板或排版流程；报告较长时才考虑使用。
- 常用命令：

```bash
# 仿真预检，例：lab08/exp2_dmem 下的 dmem_top_tb
tools/iv.sh lab08/exp2_dmem dmem_top_tb

# 直接用镜像跑 iverilog
docker run --rm -v "$PWD":/work -w /work iverilog:12 \
  sh -c "iverilog -g2012 -Wall -o /tmp/sim.out design.v design_tb.v && vvp /tmp/sim.out"

# lab12 软件构建，在 lab12/exp1_system/sw 下
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$PWD":/work -w /work/sw riscv32:12 \
  bash -lc "make RISCV_PREFIX=riscv64-linux-gnu-"
```

- 镜像构建方法见 `tools/iverilog/Dockerfile`、`tools/riscv32/Dockerfile`，验证脚本为 `tools/riscv32/check.sh`。
- `tools/iv.sh` 使用 `-g2005`；手工命令和 lab12 README 使用 `-g2012 -Wall`。输出放在容器内 `/tmp`，避免在仓库里生成 root 属主文件；必须写回仓库时加 `--user "$(id -u):$(id -g)"`。
- 局限：iverilog 不做综合，无法发现推断锁存器（`Synth 8-373`）、实现阶段的多驱动网络或 Xilinx 原语/IP 问题。iverilog 通过只能算预检，权威仿真以 Vivado 行为仿真为准，最终以开发板为准。

### 环境 B：WSL2 + Windows 侧 Vivado（lab12）

仓库位于 WSL 的 `/mnt/d/Code/dlcoT`，对应 Windows 的 `D:\Code\dlcoT`。Vivado 2022.1 安装在 Windows 侧：

- Vivado 安装目录：`D:\Programs\Xilinx\Vivado\2022.1`
- 批处理入口：`D:\Programs\Xilinx\Vivado\2022.1\bin\vivado.bat`
- 该安装只有 win64，必须通过 `cmd.exe /c` 调用。
- Windows 的 `D:\Code\vivado\lab12` 对应 WSL 的 `/mnt/d/Code/vivado/lab12`，上板工程为其中的 `lab12.xpr`。

调用示例：

```bash
cd /mnt/d/Code/vivado/lab12
cmd.exe /c 'D:/Programs/Xilinx/Vivado/2022.1/bin/vivado.bat -version'
cmd.exe /c 'D:/Programs/Xilinx/Vivado/2022.1/bin/vivado.bat -mode batch -nojournal -nolog -source D:/Code/dlcoT/lab12/exp1_system/tools/board_build.tcl -tclargs D:/Code/dlcoT/lab12/exp1_system D:/Code/vivado/lab12_batch'
```

注意事项：

- 调用前先 `cd` 到 `/mnt/d/...` 下的目录，避免 `cmd.exe` 因 UNC 路径落到 `C:\Windows`。
- Tcl 和 `-tclargs` 里使用 Windows 路径，路径分隔符可用正斜杠。
- Vivado 运行在 Windows 侧，读写 `D:` 本地盘不受 WSL 9p 性能限制。
- 工程 `lab12.xpr` 可能正被 Windows 侧 Vivado GUI 打开，批处理构建优先用独立输出目录，避免工程锁。
- `lab12/exp1_system/tools/board_build.tcl` 只用 Vivado 内置 Tcl 命令，不依赖 Vivado 之外的工具；它要求源码目录内具备 8 个 RTL 文件、`sys_top.xdc` 和 7 个数据文件。

WSL 内实测能力：

- 可用：git、make、Python 3.14、本地 `iverilog`/`vvp` 11.0、`clang` 14 与 `lld` 14、Windows Python 3.11.3 与 pyserial 3.5、Vivado 2022.1。
- 不可用：Docker、RISC-V GCC、LaTeX/pandoc/pdftoppm。因此 `tools/iv.sh`、`tools/riscv32/check.sh` 和 README 中的 `docker run` 命令在 WSL 内无法直接执行；需要这些工具时提示用户到环境 A 运行。
- 仿真：可用本地 `iverilog`/`vvp` 跑 lab12 的自检 testbench，参数用 `-g2012 -Wall`；本地版本为 11.0，与镜像的 12 可能有差异，结果仍以 Vivado 行为仿真为准。
- 软件构建：没有 RISC-V GCC 时，可用 `clang --target=riscv32-unknown-elf -march=rv32im -mabi=ilp32 -mno-relax -fuse-ld=lld` 编译链接，再用 `tools/elf2hex.py` 转成 hex。
- 串口：串口调试均使用 Windows 侧环境，串口为 COM6，Windows 侧 Python 3.11.3 与 pyserial 3.5 可用。
- 通过 `cmd.exe /c` 传递带引号的命令会被剥离引号，复杂命令改用 `powershell.exe -NoProfile -Command "..."` 调用。

## 读取实验 PDF

实验 PDF 通常不适合助手直接读取，只能拿到 pypdf 提取的文本。提取文本仅作参考；具体细节向用户确认。用户阅读 PDF 后用中文转述实验要求，转述内容才是每个实验的权威规格。

## Vivado 流程顺序（不得跳过）

设计 RTL → 添加约束（XDC 引脚映射）→ **行为仿真（Run Behavioral Simulation）** → 综合（Synthesize）→ 实现（Implementation）→ 生成比特流（Generate Bitstream）→ 烧录设备（Program Device，Hardware Manager）。

- 任何设计改动后都要重新仿真。“仿真通过、上板失败”是常见且真实的问题，通常由推断锁存器导致，见下文。
- 开发板只有打开电源开关后才会被 USB 识别。识别不到时依次更换 USB 线、换实验室机器或请老师更换开发板。

## 分实验流程（用户驱动，不得跳阶段）

### lab01–lab11 通用流程

0. **先做功能仿真**：每个需要上板验证的子实验都在同一实验目录下配一个自检 testbench `<top>_tb.v`（只给上板顶层写，不给 OJ 模块写）。风格是只选少量有代表性的用例（简单用例要能在 Vivado 默认 1000ns 仿真时间内完成，较难用例控制在 100us 内），**不要穷举**；每个不匹配都 `$display`，结尾输出 `TEST PASSED`/`TEST FAILED` 并 `$finish`。可先用 iverilog 预检语法和逻辑错误，再由用户在 Vivado 行为仿真中把 tb 设为仿真顶层运行；这一步在 OJ 提交和上板之前完成。
1. **编写 `.v` 设计**：只写端口表，不含引脚信息。用户随后提交到**在线评测（OJ）**，迭代到通过。OJ 有自己的 testbench 和端口定义，模块名和端口必须与 OJ 要求一致。
2. **OJ 通过后**才编写**约束（XDC）文件**，引脚从仓库根目录的 `ref.xdc` 复制，不要修改 `ref.xdc`。之后由用户烧板上板。
3. **上板测试通过后**编写**实验报告**。
4. **用户明确说 commit 时**再直接用 `git` 提交。用户保证 git 已正确配置。

### lab12 流程

lab12 难度较大，放宽条件，且没有 OJ，验收方式为上板演示（见 `lab12/PLAN.md`）：

0. **功能仿真**：自检 testbench 放入 `lab12/exp1_system/tests/` 子目录，风格与通用流程一致。在环境 A 用 `iverilog:12` 镜像或环境 B 用本地 iverilog 跑预检，用户再在 Vivado 中运行行为仿真。
1. **上板构建与烧板**：上板工程使用 `D:\Code\vivado\lab12\lab12.xpr`，构建产物放在 `D:\Code\vivado\lab12`。仓库源码修改后同步到该工程，用户手动更新 Vivado 文件并烧板。允许拆分多个上板文件实现，但必须在 README 或报告中写全构建文件清单。
2. **生成数据文件**：允许把生成脚本和输出数据一起提交，例如纹理、字模、程序镜像。
3. **串口调试**：使用 Windows 侧环境，串口位于 COM6，Windows 侧有 Python 环境；用法见上文环境 B。
4. **上板验证**：用户检查并反馈结果。
5. **报告**：上板验证通过后编写 `lab12/lab12实验报告.md`。

lab12 的额外约束：

- 需要用户执行 Vivado 综合或实现时，先说明需要关注哪些时序、利用率结果，然后停下等待用户反馈。
- 资源或时序接近上限时，先报告实测数据和可能方案，不自行删减功能。
- 遇到重大决策，例如板上资源客观有限导致某项计划不可行，或某项计划可以更进一步推进，停下并报告用户，给出决策方案和理由。
- 每完成阶段性成果，停下并提示用户进行上板检查，列出有更新的上板文件；用户会手动更新 Vivado 上板文件。

## 上板顶层模块规则（lab01–lab11）

用户评估时会**完全清空 Vivado 工程，只加入助手的 `.v` 文件与 `.xdc`，然后综合并烧板**，不加入其他文件。因此上板顶层必须：

- 在一个 `.v` 文件里写成**一个独立模块**，所有子模块（译码器、多路选择器、编码器等）都内联或放在同一文件中，**不依赖其他文件**（不需要另带 OJ 模块）。
- 端口名与 XDC 完全一致，`.v` 和 `.xdc` 这一对文件单独就能综合并烧板。
- OJ 模块与上板顶层不同时，分别保存为**独立文件**：OJ 文件保持不变用于提交，上板另写自包含的顶层文件。
- **较难实验的例外**：把所有内容内联会让文件难以阅读时，可以放宽单文件规则（例如 lab08 字符输入界面）。此时允许附带生成的数据文件，例如 Font ROM 用 `$readmemh` 加载同目录下 `make_font.py` 生成的 `font.mem`。这种情况下必须在 README 或报告中列出完整构建文件清单（`.v` + 数据文件 + `.xdc`），并把生成脚本和输出一起提交。
- **lab09 exp2_board 按用户要求为多文件**：`cpu_top.v` + `rv32is.v` + `prog_rom.v` + `board_dmem.v` + `prog.hex` + `cpu_top.xdc`。OJ 模块仍为单文件 `lab09/exp1_cpu/rv32is.v`，上板副本保持一致，并在报告中写明完整构建清单。

lab12 的上板文件规则见上文 lab12 流程。

## 用户评估流程（用于指导用户）

1. 用户清空此前工程内容，只加入助手的代码文件和 XDC，设置顶层模块，依次执行综合 → 实现 → 生成比特流 → 烧录开发板。
2. 对照实验手册检查上板现象；出现不匹配时，通常是 XDC 与手册不符或没有重新烧录。

## 硬件铁律

XDC 中的引脚分配**必须**与 Nexys A7-100T 引脚表一致（SW0=J15，LD0=H17 等）。引脚分配错误可能造成**短路并物理损坏芯片**。绝不猜测引脚号，一律从 `ref.xdc` 或开发板手册复制。

## 七段数码管段码

Nexys A7-100T 的数码管为**共阳极、低电平点亮**。本仓库统一约定 `seg[6:0] = {G,F,E,D,C,B,A}`；接 `HEX` 时用 `HEX = {seg, DP}`（HEX[7]=G … HEX[1]=A、HEX[0]=DP），小数点不需要时置 `1'b1` 熄灭。位选 `AN[n]=0` 选中第 n 位数码管。参考如下段码：

| 字符 | seg[6:0] | 十六进制 |
|------|----------|----------|
| 0 | `7'b1000000` | `0x40` |
| 1 | `7'b1111001` | `0x79` |
| 2 | `7'b0100100` | `0x24` |
| 3 | `7'b0110000` | `0x30` |
| 4 | `7'b0011001` | `0x19` |
| 5 | `7'b0010010` | `0x12` |
| 6 | `7'b0000010` | `0x02` |
| 7 | `7'b1111000` | `0x78` |
| 8 | `7'b0000000` | `0x00` |
| 9 | `7'b0010000` | `0x10` |
| A | `7'b0001000` | `0x08` |
| b | `7'b0000011` | `0x03` |
| C | `7'b1000110` | `0x46` |
| d | `7'b0100001` | `0x21` |
| E | `7'b0000110` | `0x06` |
| F | `7'b0001110` | `0x0E` |

## 实验报告模板（中文，每实验一份）

章节依次为：**1. 实验目的** · **2. 实验原理** · **3. 实验设备** · **4. 实验步骤** · **5. 实验结果** · **6. 思考题**（仅当手册要求时保留）· **个人思考**（始终放最后）。填写实际的在线评测与上板结果，描述设计（模块结构、与 SW/LED 的 I/O 连线）。

### 报告写作规范

- **报告使用中文写作**，去掉无意义的假口语化、比喻和空泛总结，避免“不是……而是……”句式，使用中文习惯的主谓宾表达。
- **报告中不要出现“（OJ）”“（上板）”这类标签**，既不加在章节标题里（如 `### 4.1 ...（OJ）`），也不加在结果小节标题里。OJ 与上板属于工作流程信息，不是报告内容，直接写结果即可（例如“在线评测通过”）。
- **尽量少用括号补充**。能改写的直接写进句子，例如“动态（扫描）显示”改为“动态扫描显示”，“（周期 10ns）”改为“周期 10ns 的……”。仅在括号内容无法顺畅融入、且携带真实信息时保留，例如引脚位置 `CLK100MHZ`（E3）、参数覆盖、器件型号。lab04 报告是正面范例，继续保持。
- **标点规范：** 中文正文一律使用全角标点（，。；：？！）和全角引号“ ”；英文文本使用半角引号 `" "`。不要中英文混用半角标点。
- **数学公式规范：** 所有数学公式使用 LaTeX，并用 `$$` 或 `$$$$` 括起，例如 `$x=1$` 或 `$$\int x\mathrm{d}x$$`。
- **每份报告最后必须有“个人思考”一节。** 用真人第一人称、口语化语气，简要总结本次实验的收获与教训，例如踩过的坑、如何定位、对硬件设计的新认识。不要写成模板套话，不要重复前文实验步骤。
- **“思考题”一节不是固定项。** 实验手册没有思考题时，整节删除。

## Verilog 规范（与软件习惯不同）

- 按**电路图**思考，不要按代码思考。除 testbench 外，可综合代码中**不要使用 `for`/`while`**。
- **避免推断锁存器**：组合逻辑的每个 `case` 都要有 `default`，每个 `if` 都要有 `else`。锁存器是“仿真通过、上板失败”的主要原因。
- **本环境中的警告很危险。** Vivado 不会因警告停止，它们还会淹没在数百条警告中。以下警告按真实错误处理：
  - `Synth 8-689` 位宽不匹配，仿真中会产生 `z`/`x`；
  - `Synth 8-373` 推断出锁存器；
  - `Synth 8-6859` 多驱动网络（同一信号被多个 always/assign 驱动）或时序环（组合环）；
  - `Synth 8-151` 不可达 case，通常是变量名拼错被静默当作 1 位 wire。
- `wire` 与 `reg`：`reg` 只在**一个** always 块中赋值，只由单一边沿驱动，复位作为第一个条件处理；仿真中给 `reg` 初始值。
- 不要用 `reg[][]` 当二维数组或 RAM；需要存储时使用真正的 RAM 模块，每周期一次读写，不做部分位写入。
- OJ 的端口定义有时与上板定义不同，写之前确认当前构建目标。

## 仓库布局与目录约定（来自 lab01/lab02 经验）

每个实验自包含在 `labNN/` 下，按实验手册的编号为每个小题建一个 **`expN_name/`** 子目录：

- `labNN/exp1_adder/adder.v`：OJ 提交模块，端口表与 OJ 完全一致，不含引脚信息。
- `labNN/exp2_alu/alu_s.v`：OJ 模块。
- `labNN/exp2_alu/alu_top.v`：**独立、自包含的上板顶层**，所有子模块内联在这一个文件中。
- `labNN/exp2_alu/alu_top.xdc`：该上板顶层的引脚约束。
- `labNN/exp2_alu/alu_top_tb.v`：该上板顶层的自检功能仿真 testbench，放在同一目录，按 `<top>_tb.v` 命名，每个上板实验一份。
- `labNN/assets/`：报告图片，包括仿真波形截图（`expN_simulation.png`）和综合原理图截图（`expN_schematic.png`）。报告中用相对路径引用 `![caption](assets/expN_xxx.png)`，图片文件名统一为 `expN_xxx.png`。
- 实验手册 PDF 放在 `labNN/` 下。

不要在 `labNN/` 根目录随意放置文件；OJ 模块与上板顶层不同时，作为独立文件放在同一个 `expN_name/` 目录。报告放在 `labNN/labNN实验报告.md`。

## 各实验常见坑

详细问题见 `lab00/实验问题指导.md`（锁存器调试、lab02 减法溢出/进位、lab03 100kHz 扫描频率、lab09 RAM 32 位读改写、lab10 单周期 CPU 时序与 `nextpc` 初值、lab12 BRAM 的“输出寄存器”必须取消勾选等）。

## 其他要求

- 文档和代码注释始终保留最新表述，一般不在文档或代码注释中描述修正过程；修正和更新内容写在 commit message 里。
