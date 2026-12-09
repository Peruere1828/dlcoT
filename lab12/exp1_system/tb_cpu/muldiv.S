# muldiv.S : RV32IM 乘除法测试程序
#
# 每条指令的结果都写到 0x0010_0000 起的数据存储器, 由 rv32im_tb.v 逐字比对.
# 最后往 0x0010_0800 写 1 表示程序跑完.
#
# 重新生成 muldiv.hex (在 lab12/exp1_system 目录下):
#   docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD":/work -w /work/tb_cpu \
#     riscv32:12 bash -lc \
#       'riscv64-linux-gnu-as -march=rv32im -mabi=ilp32 -o /tmp/m.o muldiv.S &&
#        riscv64-linux-gnu-ld -m elf32lriscv -Ttext=0 -o /tmp/m.elf /tmp/m.o &&
#        riscv64-linux-gnu-objcopy -O verilog --verilog-data-width=4 --reverse-bytes=4 \
#          -R .riscv.attributes /tmp/m.elf muldiv.hex'
# objcopy 的 verilog 输出按存储顺序打印字节, 小端机要用 --reverse-bytes=4 把
# 每个字里的四个字节反过来. .riscv.attributes 不是可加载段, 用 -R 去掉, 否则
# --reverse-bytes 会因为它的长度不是 4 的倍数而报错.

        .section .text
        .globl _start
_start:
        li   s0, 0x00100000        # 结果基址
        li   s1, 0x00100800        # 完成标志

        # ---- mul: 32 位积的低半部分 ----
        li   t0, 7
        li   t1, 6
        mul  t2, t0, t1
        sw   t2, 0(s0)             # 42
        li   t0, -7
        mul  t2, t0, t1
        sw   t2, 4(s0)             # -42

        li   t0, 0x80000000
        li   t1, 2
        mul  t2, t0, t1
        mulh t3, t0, t1
        sw   t2, 8(s0)             # 0x00000000
        sw   t3, 12(s0)            # 0x00000001

        li   t0, 0x7fffffff
        li   t1, 0x7fffffff
        mulh t2, t0, t1
        sw   t2, 16(s0)            # 0x3fffffff

        # ---- mulh / mulhu / mulhsu: 负数操作数 ----
        li   t0, -7
        li   t1, 6
        mulh   t2, t0, t1
        mul    t3, t0, t1
        mulhu  t4, t0, t1
        mulhsu t5, t0, t1
        sw   t2, 20(s0)            # 0xffffffff
        sw   t3, 24(s0)            # 0xffffffd6
        sw   t4, 28(s0)            # 0x00000005
        sw   t5, 32(s0)            # 0xffffffff

        li   t0, 6
        li   t1, -7
        mulhsu t2, t0, t1
        mulhu  t3, t0, t1
        mulh   t4, t0, t1
        sw   t2, 36(s0)            # 0x00000005
        sw   t3, 40(s0)            # 0x00000005
        sw   t4, 44(s0)            # 0xffffffff

        # ---- 有符号除法 ----
        li   t0, 7
        li   t1, 2
        div  t2, t0, t1
        rem  t3, t0, t1
        sw   t2, 48(s0)            # 3
        sw   t3, 52(s0)            # 1

        li   t0, -7
        li   t1, 2
        div  t2, t0, t1
        rem  t3, t0, t1
        sw   t2, 56(s0)            # -3
        sw   t3, 60(s0)            # -1

        li   t0, 7
        li   t1, -2
        div  t2, t0, t1
        rem  t3, t0, t1
        sw   t2, 64(s0)            # -3
        sw   t3, 68(s0)            # 1

        li   t0, -7
        li   t1, -2
        div  t2, t0, t1
        rem  t3, t0, t1
        sw   t2, 72(s0)            # 3
        sw   t3, 76(s0)            # -1

        # ---- INT_MIN / -1 溢出, 不陷入 ----
        li   t0, 0x80000000
        li   t1, -1
        div  t2, t0, t1
        rem  t3, t0, t1
        sw   t2, 80(s0)            # 0x80000000
        sw   t3, 84(s0)            # 0

        # ---- 除零 ----
        li   t0, 7
        li   t1, 0
        div  t2, t0, t1
        rem  t3, t0, t1
        sw   t2, 88(s0)            # 0xffffffff
        sw   t3, 92(s0)            # 7

        # ---- 无符号除法 ----
        li   t0, -1
        li   t1, 1
        divu t2, t0, t1
        remu t3, t0, t1
        sw   t2, 96(s0)            # 0xffffffff
        sw   t3, 100(s0)           # 0

        li   t1, 2
        divu t2, t0, t1
        remu t3, t0, t1
        sw   t2, 104(s0)           # 0x7fffffff
        sw   t3, 108(s0)           # 1

        li   t0, 7
        li   t1, 0
        divu t2, t0, t1
        remu t3, t0, t1
        sw   t2, 112(s0)           # 0xffffffff
        sw   t3, 116(s0)           # 7

        li   t0, -1
        divu t2, t0, t1
        remu t3, t0, t1
        sw   t2, 120(s0)           # 0xffffffff
        sw   t3, 124(s0)           # 0xffffffff

        li   t0, 0x80000000
        li   t1, 2
        div  t2, t0, t1
        rem  t3, t0, t1
        sw   t2, 128(s0)           # 0xc0000000
        sw   t3, 132(s0)           # 0

        # ---- load-use 后面紧跟除法: 除法器不能提前启动 ----
        lw   t0, 0(s0)             # 42
        li   t1, 2
        div  t2, t0, t1
        sw   t2, 136(s0)           # 21

        # ---- 背靠背两次除法 ----
        li   t0, 100
        li   t1, 7
        div  t2, t0, t1
        rem  t3, t0, t1
        sw   t2, 140(s0)           # 14
        sw   t3, 144(s0)           # 2

        # ---- 完成标志 ----
        li   t2, 1
        sw   t2, 0(s1)
1:      j    1b
