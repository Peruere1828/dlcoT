# csr.S : 机器模式 CSR / 异常 / 中断测试程序
#
# 主程序先把各个 CSR 的复位值和读写结果存到 0x0010_0000 起的数据存储器,
# 再依次触发 ecall、ebreak、非法指令、非对齐读、非对齐写, 最后打开
# MEIE 和 mstatus.MIE 等 testbench 拉高 irq_ext.
#
# 陷阱入口用 s0 存记录基址, s1 存陷阱计数, 每条记录四个字:
#   {mcause, mepc, mstatus(读出的有效位), mtval}
# 记录放在 0x0010_0100, 即结果区偏移 0x100. 同步陷阱把 mepc 加 4 后 mret,
# 中断不改 mepc, 直接 mret 回到被打断的指令.
#
# 重新生成 csr.hex (在 lab12/exp1_system 目录下):
#   docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD":/work -w /work/tb_cpu \
#     riscv32:12 bash -lc \
#       'riscv64-linux-gnu-as -march=rv32im -mabi=ilp32 -o /tmp/c.o csr.S &&
#        riscv64-linux-gnu-ld -m elf32lriscv -Ttext=0 -o /tmp/c.elf /tmp/c.o &&
#        riscv64-linux-gnu-objcopy -O verilog --verilog-data-width=4 --reverse-bytes=4 \
#          -R .riscv.attributes /tmp/c.elf csr.hex'
# objcopy 的 verilog 输出按存储顺序打印字节, 小端机要用 --reverse-bytes=4 把
# 每个字里的四个字节反过来. .riscv.attributes 不是可加载段, 用 -R 去掉, 否则
# --reverse-bytes 会因为它的长度不是 4 的倍数而报错.

        .section .text
        .globl _start
_start:
        li   s0, 0x00100100        # 陷阱记录基址
        li   s1, 0                 # 陷阱计数
        li   s2, 0x00100000        # 结果基址

        # ---------------- CSR 复位值 ----------------
        csrrs t0, mstatus, zero
        sw   t0, 0x44(s2)
        csrrs t0, mie, zero
        sw   t0, 0x48(s2)
        csrrs t0, mtvec, zero
        sw   t0, 0x34(s2)
        csrrs t0, mepc, zero
        sw   t0, 0x38(s2)
        csrrs t0, mcause, zero
        sw   t0, 0x3C(s2)
        csrrs t0, mtval, zero
        sw   t0, 0x40(s2)
        csrrs t0, mscratch, zero
        sw   t0, 0x4C(s2)
        csrrs t0, mip, zero
        sw   t0, 0x30(s2)

        # ---------------- mscratch 读写 ----------------
        li   t0, 0x12345678
        csrrw t1, mscratch, t0
        sw   t1, 0x00(s2)          # 旧值 0
        csrrs t2, mscratch, zero
        sw   t2, 0x04(s2)          # 0x12345678

        li   t3, 0x000000F0
        csrrc t4, mscratch, t3
        sw   t4, 0x08(s2)          # 旧值 0x12345678
        csrrs t5, mscratch, zero
        sw   t5, 0x0C(s2)          # 0x12345608

        csrrwi t6, mscratch, 21
        sw   t6, 0x10(s2)          # 旧值 0x12345608
        csrrsi a0, mscratch, 2
        sw   a0, 0x18(s2)          # 旧值 21
        csrrci a1, mscratch, 1
        sw   a1, 0x1C(s2)          # 旧值 23
        csrrs a2, mscratch, zero
        sw   a2, 0x20(s2)          # 22

        # ---------------- CSR 写后立即读 ----------------
        li   t0, 0xCAFEBABE
        csrrw zero, mscratch, t0
        csrrs a3, mscratch, zero   # 紧跟着读, 必须看到新值
        sw   a3, 0x24(s2)

        # ---------------- misa 只读 ----------------
        csrrs a4, misa, zero
        sw   a4, 0x28(s2)
        li   t0, 0x12340000
        csrrw zero, misa, t0       # 写只读 CSR, 值被忽略
        csrrs a5, misa, zero
        sw   a5, 0x2C(s2)

        # ---------------- 安装陷阱入口 ----------------
        la   t0, trap_entry
        sw   t0, 0x50(s2)          # 期望的 mtvec
        csrw mtvec, t0
        csrrs t1, mtvec, zero
        sw   t1, 0x54(s2)

        li   t0, 0x2000
        csrw mepc, t0
        csrrs t1, mepc, zero
        sw   t1, 0x58(s2)

        # ---------------- ecall ----------------
        la   t0, ecall_site
        sw   t0, 0x5C(s2)
ecall_site:
        ecall
        li   t0, 0x2222
        sw   t0, 0x94(s2)          # 返回后继续执行的标记

        # ---------------- ebreak ----------------
        la   t0, ebreak_site
        sw   t0, 0x60(s2)
ebreak_site:
        ebreak

        # ---------------- 非法指令 ----------------
        la   t0, illegal_site
        sw   t0, 0x64(s2)
illegal_site:
        .word 0xFFFFFFFF

        # ---------------- 非对齐读 ----------------
        la   t0, lw_site
        sw   t0, 0x68(s2)
        li   t1, 0x00100002
        sw   t1, 0x70(s2)
lw_site:
        lw   t2, 0(t1)

        # ---------------- 非对齐写 ----------------
        la   t0, sw_site
        sw   t0, 0x6C(s2)
        li   t1, 0x00100002
        sw   t1, 0x74(s2)
sw_site:
        sw   t2, 0(t1)

        lw   t0, 0x00(s2)          # 非对齐写如果漏过去, 这里会变
        sw   t0, 0x78(s2)

        # ---------------- 非对齐半字读 ----------------
        # 地址 0x00100003 是奇数, lhu 要求 2 字节对齐
        la   t0, lhu_site
        sw   t0, 0x98(s2)
        li   t1, 0x00100003
        sw   t1, 0x9C(s2)
lhu_site:
        lhu  t4, 0(t1)

        # ---------------- 打开机器外部中断 ----------------
        li   t0, 0x800             # mie.MEIE
        csrw mie, t0
        csrsi mstatus, 8           # mstatus.MIE
        csrrs t1, mstatus, zero
        sw   t1, 0x7C(s2)

        li   t0, 0x5555
        sw   t0, 0x88(s2)          # 告诉 testbench 可以拉中断了
        la   t0, wait_loop
        sw   t0, 0x90(s2)
wait_loop:
        lw   t3, 0x8C(s2)          # testbench 写 1 放行
        beq  t3, zero, wait_loop

        li   t1, 0x6666
        sw   t1, 0x84(s2)          # 中断返回后从这里继续
        csrrs t2, mstatus, zero
        sw   t2, 0x80(s2)
        csrci mstatus, 8           # 关中断, 避免测试结束时再进陷阱
1:      j    1b

        # ==================================================================
        # 陷阱入口: 记录 {mcause, mepc, mstatus, mtval}
        # 同步陷阱把 mepc 加 4, 中断直接 mret
        # ==================================================================
        .align 2
trap_entry:
        csrr t0, mcause
        csrr t1, mepc
        csrr t2, mstatus
        csrr t3, mtval
        slli t4, s1, 4
        add  t5, s0, t4
        sw   t0, 0(t5)
        sw   t1, 4(t5)
        sw   t2, 8(t5)
        sw   t3, 12(t5)
        addi s1, s1, 1
        blt  t0, zero, trap_irq
        addi t1, t1, 4
        csrw mepc, t1
        mret
trap_irq:
        mret
