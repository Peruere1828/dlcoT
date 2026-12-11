`timescale 1ns / 1ps

// rv32ip.v : RV32IM 五段流水线 CPU, 带机器模式 CSR、异常与中断
//
// 流水段: IF -> ID -> EX -> MEM -> WB, 段寄存器 IF/ID, ID/EX, EX/MEM, MEM/WB
//
// 时序与实验指导 10.2 一致, 周期以时钟下降沿为起点和终点:
//   下降沿: PC 更新; 四个段寄存器更新; 数据存储器写入 (用更新前的 MEM 级数据)
//   上升沿: 读指令存储器; 读数据存储器; 寄存器堆写回
//   组合逻辑: 译码、立即数、寄存器读、ALU、前转、跳转判断
//
// 冒险处理:
//   数据冒险  WB->ID 由"上升沿写寄存器 + 组合读"天然完成
//             WB->EX、MEM->EX 两级前转, MEM 的优先级高
//             Load-use 冒险阻塞一个周期: stallIF/stallID/stallEX 有效, flushEX 插气泡
//   控制冒险  跳转统一在 EX 阶段确定, 冲刷 IF/ID 与 ID/EX 中的两条错误指令
//   CSR 冒险  写 CSRRW/CSRRS/CSRRC 的指令在 EX 时, 后面的指令多停一拍,
//             这样紧接着的 CSR 读在 EX 看到的是已经写好的新值
//   除法冒险  div/rem 在 EX 用逐位迭代除法器, 32 拍内阻塞 IF/ID/EX 并插气泡
//
// M 扩展: OP_REG 且 funct7=0000001, funct3 依次是 mul/mulh/mulhsu/mulhu/
//         div/divu/rem/remu. 乘法是组合逻辑, 除法器每拍产生一位商.
//
// 机器模式 CSR: mstatus(0x300) misa(0x301) mie(0x304) mtvec(0x305)
//               mscratch(0x340) mepc(0x341) mcause(0x342) mtval(0x343) mip(0x344)
//   未实现的 CSR 地址当作非法指令. misa 和 mip 只读.
//
// 异常在 EX 阶段判定, 优先级高于跳转: 非法指令(2)、ecall(11)、ebreak(3)、
// 非对齐读(4)、非对齐写(6). 外部中断 irq_ext 是电平信号, 在 ID 处切断,
// 只有 mstatus.MIE 和 mie.MEIE 都置位且没有阻塞时才响应, 原因码 0x8000000B.
// mepc 指向被打断的指令, mret 之后重新执行它.
//
// 全零指令 (flush 后段寄存器的内容) 在译码时显式当作空操作;
// 其它未定义或编码非法的指令一律产生非法指令异常, 不再静默当空操作.

module rv32ip(
    input  wire        clock,
    input  wire        reset,
    // 机器外部中断, 电平有效
    input  wire        irq_ext,
    // 指令存储器接口
    output wire [31:0] imemaddr,
    input  wire [31:0] imemdataout,
    output wire        imemclk,
    // 数据存储器接口
    output wire [31:0] dmemaddr,
    input  wire [31:0] dmemdataout,
    output wire [31:0] dmemdatain,
    output wire        dmemrdclk,
    output wire        dmemwrclk,
    output wire [2:0]  dmemop,
    output wire        dmemwe,
    // 调试接口: 当前 PC
    output wire [31:0] dbgdata
);

    // 指令编码

    // 操作码 (instr[6:0])
    localparam [6:0] OP_LUI    = 7'b0110111,
                     OP_AUIPC  = 7'b0010111,
                     OP_JAL    = 7'b1101111,
                     OP_JALR   = 7'b1100111,
                     OP_BRANCH = 7'b1100011,
                     OP_LOAD   = 7'b0000011,
                     OP_STORE  = 7'b0100011,
                     OP_IMM    = 7'b0010011,
                     OP_REG    = 7'b0110011,
                     OP_SYSTEM = 7'b1110011;

    // funct3 (instr[14:12]): 同一数值在不同指令类型下含义不同, 按助记符命名
    localparam [2:0] F3_ADDI  = 3'b000,   // I 型立即数运算
                     F3_SLLI  = 3'b001,
                     F3_SLTI  = 3'b010,
                     F3_SLTIU = 3'b011,
                     F3_XORI  = 3'b100,
                     F3_SRLI  = 3'b101,   // srai 同编码, 由 funct7 区分
                     F3_ORI   = 3'b110,
                     F3_ANDI  = 3'b111,
                     F3_ADD   = 3'b000,   // R 型寄存器运算
                     F3_SLL   = 3'b001,
                     F3_SLT   = 3'b010,
                     F3_SLTU  = 3'b011,
                     F3_XOR   = 3'b100,
                     F3_SRL   = 3'b101,   // sra 同编码
                     F3_OR    = 3'b110,
                     F3_AND   = 3'b111,
                     F3_BEQ   = 3'b000,   // B 型条件分支
                     F3_BNE   = 3'b001,
                     F3_BLT   = 3'b100,
                     F3_BGE   = 3'b101,
                     F3_BLTU  = 3'b110,
                     F3_BGEU  = 3'b111;

    // CSR 指令的 funct3
    localparam [2:0] F3_CSRRW  = 3'b001,
                     F3_CSRRS  = 3'b010,
                     F3_CSRRC  = 3'b011,
                     F3_CSRRWI = 3'b101,
                     F3_CSRRSI = 3'b110,
                     F3_CSRRCI = 3'b111;

    // 立即数类型
    localparam [2:0] EXT_I = 3'd0,        // I 型: addi/lw/jalr
                     EXT_U = 3'd1,        // U 型: lui/auipc
                     EXT_S = 3'd2,        // S 型: sw
                     EXT_B = 3'd3,        // B 型: beq/bne/blt
                     EXT_J = 3'd4;        // J 型: jal

    // ALU A 端口来源
    localparam       ALU_A_RS1 = 1'b0,
                     ALU_A_PC  = 1'b1;

    // ALU B 端口来源
    localparam [1:0] ALU_B_RS2  = 2'd0,
                     ALU_B_IMM  = 2'd1,
                     ALU_B_FOUR = 2'd2;

    // ALU 控制字, 编码与实验指导的表 9.10 一致
    // 最高位是辅助位: 加减、有无符号、逻辑/算术右移靠它区分
    localparam [3:0] ALU_ADD  = 4'b0000,
                     ALU_SUB  = 4'b1000,
                     ALU_SLL  = 4'b0001,
                     ALU_SLT  = 4'b0010,
                     ALU_SLTU = 4'b1010,
                     ALU_LUI  = 4'b0011,   // 直接输出 B
                     ALU_XOR  = 4'b0100,
                     ALU_SRL  = 4'b0101,
                     ALU_SRA  = 4'b1101,
                     ALU_OR   = 4'b0110,
                     ALU_AND  = 4'b0111;

    // 跳转类型, 编码与实验指导的表 9.11 一致
    localparam [2:0] BR_NONE = 3'b000,
                     BR_JAL  = 3'b001,
                     BR_JALR = 3'b010,
                     BR_BEQ  = 3'b100,
                     BR_BNE  = 3'b101,
                     BR_LT   = 3'b110,     // blt/bltu
                     BR_GE   = 3'b111;     // bge/bgeu

    // 访存宽度, 编码与 load/store 的 funct3 相同
    localparam [2:0] MEM_BYTE = 3'b000,
                     MEM_HALF = 3'b001,
                     MEM_WORD = 3'b010;

    // M 扩展运算 (id_mop/EX_mop 的取值)
    localparam [2:0] M_MUL    = 3'd0,
                     M_MULH   = 3'd1,
                     M_MULHSU = 3'd2,
                     M_MULHU  = 3'd3,
                     M_DIV    = 3'd4,
                     M_DIVU   = 3'd5,
                     M_REM    = 3'd6,
                     M_REMU   = 3'd7;

    // CSR 地址
    localparam [11:0] CSR_MSTATUS  = 12'h300,
                      CSR_MISA     = 12'h301,
                      CSR_MIE      = 12'h304,
                      CSR_MTVEC    = 12'h305,
                      CSR_MSCRATCH = 12'h340,
                      CSR_MEPC     = 12'h341,
                      CSR_MCAUSE   = 12'h342,
                      CSR_MTVAL    = 12'h343,
                      CSR_MIP      = 12'h344;

    // 异常原因码
    localparam [3:0] CAUSE_ILLEGAL = 4'd2,
                     CAUSE_EBREAK  = 4'd3,
                     CAUSE_LOAD    = 4'd4,
                     CAUSE_STORE   = 4'd6,
                     CAUSE_ECALL   = 4'd11;

    // ------------------------------------------------------------------
    // 流水段寄存器
    // ------------------------------------------------------------------

    // IF/ID: 指令与它的 PC
    reg [31:0] IF_ID_pc;
    reg [31:0] IF_ID_instr;

    // ID/EX: ID 阶段交给 EX 阶段的全部数据和向后传递的控制信号
    reg [31:0] EX_pc;        // 本指令的 PC, auipc/jal/jalr 和分支目标要用
    reg [31:0] EX_instr;     // 完整指令, 非法指令异常的 mtval 要用
    reg [31:0] EX_imm;
    reg [31:0] EX_rs1data;
    reg [31:0] EX_rs2data;
    reg [4:0]  EX_rs1;
    reg [4:0]  EX_rs2;
    reg [4:0]  EX_rd;
    reg [2:0]  EX_branch;
    reg        EX_aluasrc;
    reg [1:0]  EX_alubsrc;
    reg [3:0]  EX_aluctr;
    reg        EX_memwr;
    reg [2:0]  EX_memop;
    reg        EX_regwr;
    reg        EX_memtoreg;
    reg        EX_is_m;      // M 扩展运算
    reg [2:0]  EX_mop;
    reg        EX_is_csr;    // CSR 读改写指令
    reg [2:0]  EX_csr_f3;
    reg [11:0] EX_csr_addr;
    reg        EX_mret;
    reg        EX_ecall;
    reg        EX_ebreak;
    reg        EX_illegal;

    // EX/MEM: MEM 阶段使用的数据和信号
    reg [31:0] MEM_alu_result;
    reg [31:0] MEM_rs2data;
    reg [4:0]  MEM_rd;
    reg        MEM_memwr;
    reg [2:0]  MEM_memop;
    reg        MEM_regwr;
    reg        MEM_memtoreg;

    // MEM/WB: WB 阶段使用的数据和信号
    reg [31:0] WB_alu_result;
    reg [31:0] WB_memout;
    reg [4:0]  WB_rd;
    reg        WB_regwr;
    reg        WB_memtoreg;

    // 机器模式 CSR
    reg [31:0] csr_mstatus;
    reg [31:0] csr_mie;
    reg [31:0] csr_mtvec;
    reg [31:0] csr_mscratch;
    reg [31:0] csr_mepc;
    reg [31:0] csr_mcause;
    reg [31:0] csr_mtval;

    // 迭代除法器
    reg        div_busy;
    reg [5:0]  div_cnt;
    reg [31:0] div_quo;
    reg [32:0] div_rem;
    reg [31:0] div_divisor;
    reg        div_quo_neg;      // 商要取负 (被除数和除数异号)
    reg        div_rem_neg;      // 余数要取负 (被除数为负)
    reg        div_byzero;
    reg [31:0] div_dividend;

    // 仿真初值, 保证复位前所有信号有确定值
    initial begin
        IF_ID_pc       = 32'b0;
        IF_ID_instr    = 32'b0;
        EX_pc          = 32'b0;
        EX_instr       = 32'b0;
        EX_imm         = 32'b0;
        EX_rs1data     = 32'b0;
        EX_rs2data     = 32'b0;
        EX_rs1         = 5'b0;
        EX_rs2         = 5'b0;
        EX_rd          = 5'b0;
        EX_branch      = BR_NONE;
        EX_aluasrc     = ALU_A_RS1;
        EX_alubsrc     = ALU_B_RS2;
        EX_aluctr      = ALU_ADD;
        EX_memwr       = 1'b0;
        EX_memop       = MEM_WORD;
        EX_regwr       = 1'b0;
        EX_memtoreg    = 1'b0;
        EX_is_m        = 1'b0;
        EX_mop         = M_MUL;
        EX_is_csr      = 1'b0;
        EX_csr_f3      = 3'b0;
        EX_csr_addr    = 12'b0;
        EX_mret        = 1'b0;
        EX_ecall       = 1'b0;
        EX_ebreak      = 1'b0;
        EX_illegal     = 1'b0;
        MEM_alu_result = 32'b0;
        MEM_rs2data    = 32'b0;
        MEM_rd         = 5'b0;
        MEM_memwr      = 1'b0;
        MEM_memop      = MEM_WORD;
        MEM_regwr      = 1'b0;
        MEM_memtoreg   = 1'b0;
        WB_alu_result  = 32'b0;
        WB_memout      = 32'b0;
        WB_rd          = 5'b0;
        WB_regwr       = 1'b0;
        WB_memtoreg    = 1'b0;
        csr_mstatus    = 32'b0;
        csr_mie        = 32'b0;
        csr_mtvec      = 32'b0;
        csr_mscratch   = 32'b0;
        csr_mepc       = 32'b0;
        csr_mcause     = 32'b0;
        csr_mtval      = 32'b0;
        div_busy       = 1'b0;
        div_cnt        = 6'd0;
        div_quo        = 32'b0;
        div_rem        = 33'b0;
        div_divisor    = 32'b0;
        div_quo_neg    = 1'b0;
        div_rem_neg    = 1'b0;
        div_byzero     = 1'b0;
        div_dividend   = 32'b0;
    end

    // ------------------------------------------------------------------
    // IF 阶段: PC 与取指
    // ------------------------------------------------------------------

    reg  [31:0] pc;
    initial pc = 32'b0;

    wire [31:0] pc_plus4 = pc + 32'd4;

    // 指令存储器在上升沿按当前 PC 取指
    assign imemaddr = pc;
    assign imemclk  = clock;

    // ------------------------------------------------------------------
    // ID 阶段: 译码、立即数、读寄存器
    // ------------------------------------------------------------------

    wire [31:0] instr   = IF_ID_instr;
    wire [6:0]  op      = instr[6:0];
    wire [4:0]  rs1     = instr[19:15];
    wire [4:0]  rs2     = instr[24:20];
    wire [4:0]  rd      = instr[11:7];
    wire [2:0]  func3   = instr[14:12];
    wire [6:0]  func7   = instr[31:25];

    // 立即数生成 (所有立即数均符号扩展到 32 位, 符号位恒为 instr[31])
    wire [31:0] immI = {{20{instr[31]}}, instr[31:20]};
    wire [31:0] immU = {instr[31:12], 12'b0};
    wire [31:0] immS = {{20{instr[31]}}, instr[31:25], instr[11:7]};
    wire [31:0] immB = {{20{instr[31]}}, instr[7], instr[30:25], instr[11:8], 1'b0};
    wire [31:0] immJ = {{12{instr[31]}}, instr[19:12], instr[20], instr[30:21], 1'b0};

    // 支持读写的 CSR 地址 (其余地址按非法指令处理)
    function csr_supported;
        input [11:0] a;
        begin
            case (a)
                CSR_MSTATUS, CSR_MISA, CSR_MIE, CSR_MTVEC, CSR_MSCRATCH,
                CSR_MEPC, CSR_MCAUSE, CSR_MTVAL, CSR_MIP: csr_supported = 1'b1;
                default: csr_supported = 1'b0;
            endcase
        end
    endfunction

    reg  [2:0]  id_extop;    // 立即数类型, 取值 EXT_*
    reg         id_regwr;    // 寄存器堆写使能
    reg         id_aluasrc;  // ALU_A_RS1 / ALU_A_PC
    reg  [1:0]  id_alubsrc;  // ALU_B_RS2 / ALU_B_IMM / ALU_B_FOUR
    reg  [3:0]  id_aluctr;   // ALU 控制字, 取值 ALU_*
    reg  [2:0]  id_branch;   // 跳转类型, 取值 BR_*
    reg         id_memtoreg; // 0: ALU 结果, 1: 数据存储器输出
    reg         id_memwr;    // 数据存储器写使能
    reg  [2:0]  id_memop;    // 访存宽度, 取值 MEM_*
    reg         id_is_m;     // M 扩展运算
    reg  [2:0]  id_mop;      // M 扩展运算类型, 取值 M_*
    reg         id_is_csr;   // CSR 读改写指令
    reg  [2:0]  id_csr_f3;
    reg  [11:0] id_csr_addr;
    reg         id_mret;
    reg         id_ecall;
    reg         id_ebreak;
    reg         id_illegal;

    always @(*) begin
        // 默认值: 全零指令按空操作处理, 避免推断出锁存器
        id_extop    = EXT_I;
        id_regwr    = 1'b0;
        id_aluasrc  = ALU_A_RS1;
        id_alubsrc  = ALU_B_RS2;
        id_aluctr   = ALU_ADD;
        id_branch   = BR_NONE;
        id_memtoreg = 1'b0;
        id_memwr    = 1'b0;
        id_memop    = MEM_WORD;
        id_is_m     = 1'b0;
        id_mop      = M_MUL;
        id_is_csr   = 1'b0;
        id_csr_f3   = 3'b000;
        id_csr_addr = 12'b000;
        id_mret     = 1'b0;
        id_ecall    = 1'b0;
        id_ebreak   = 1'b0;
        id_illegal  = 1'b0;

        if (instr == 32'b0) begin
            // 冲刷后段寄存器里的全零指令: 显式空操作, 不报非法指令
        end else begin
            case (op)
                OP_LUI: begin
                    id_extop    = EXT_U;
                    id_regwr    = 1'b1;
                    id_alubsrc  = ALU_B_IMM;
                    id_aluctr   = ALU_LUI;          // 直接输出 B
                end

                OP_AUIPC: begin
                    id_extop    = EXT_U;
                    id_regwr    = 1'b1;
                    id_aluasrc  = ALU_A_PC;
                    id_alubsrc  = ALU_B_IMM;
                    id_aluctr   = ALU_ADD;          // PC + 立即数
                end

                OP_IMM: begin
                    id_extop    = EXT_I;
                    id_regwr    = 1'b1;
                    id_alubsrc  = ALU_B_IMM;
                    case (func3)
                        F3_ADDI:  id_aluctr = ALU_ADD;
                        F3_SLTI:  id_aluctr = ALU_SLT;
                        F3_SLTIU: id_aluctr = ALU_SLTU;
                        F3_XORI:  id_aluctr = ALU_XOR;
                        F3_ORI:   id_aluctr = ALU_OR;
                        F3_ANDI:  id_aluctr = ALU_AND;
                        F3_SLLI: begin
                            // 移位量是 instr[24:20], instr[31:25] 必须是 0
                            if (func7 == 7'b0000000)
                                id_aluctr = ALU_SLL;
                            else
                                id_illegal = 1'b1;
                        end
                        F3_SRLI: begin
                            if (func7 == 7'b0000000)
                                id_aluctr = ALU_SRL;
                            else if (func7 == 7'b0100000)
                                id_aluctr = ALU_SRA;
                            else
                                id_illegal = 1'b1;
                        end
                        default:  id_illegal = 1'b1;
                    endcase
                end

                OP_REG: begin
                    id_regwr    = 1'b1;
                    id_alubsrc  = ALU_B_RS2;
                    case (func7)
                        7'b0000000: begin
                            case (func3)
                                F3_ADD:  id_aluctr = ALU_ADD;
                                F3_SLL:  id_aluctr = ALU_SLL;
                                F3_SLT:  id_aluctr = ALU_SLT;
                                F3_SLTU: id_aluctr = ALU_SLTU;
                                F3_XOR:  id_aluctr = ALU_XOR;
                                F3_SRL:  id_aluctr = ALU_SRL;
                                F3_OR:   id_aluctr = ALU_OR;
                                F3_AND:  id_aluctr = ALU_AND;
                                default: id_illegal = 1'b1;
                            endcase
                        end
                        7'b0100000: begin
                            case (func3)
                                F3_ADD:  id_aluctr = ALU_SUB;
                                F3_SRL:  id_aluctr = ALU_SRA;
                                default: id_illegal = 1'b1;
                            endcase
                        end
                        7'b0000001: begin
                            // M 扩展, funct3 八种编码全部合法
                            id_is_m = 1'b1;
                            id_mop  = func3;
                        end
                        default: id_illegal = 1'b1;
                    endcase
                end

                OP_JAL: begin
                    id_extop    = EXT_J;
                    id_regwr    = 1'b1;
                    id_aluasrc  = ALU_A_PC;
                    id_alubsrc  = ALU_B_FOUR;
                    id_aluctr   = ALU_ADD;          // 返回地址 PC+4
                    id_branch   = BR_JAL;
                end
                OP_JALR: begin
                    id_extop    = EXT_I;
                    id_regwr    = 1'b1;
                    id_aluasrc  = ALU_A_PC;
                    id_alubsrc  = ALU_B_FOUR;
                    id_aluctr   = ALU_ADD;          // 返回地址 PC+4
                    id_branch   = BR_JALR;
                    if (func3 != 3'b000)
                        id_illegal = 1'b1;
                end

                OP_BRANCH: begin
                    id_extop    = EXT_B;
                    id_alubsrc  = ALU_B_RS2;
                    case (func3)
                        F3_BEQ:  begin id_aluctr = ALU_SLT;  id_branch = BR_BEQ; end
                        F3_BNE:  begin id_aluctr = ALU_SLT;  id_branch = BR_BNE; end
                        F3_BLT:  begin id_aluctr = ALU_SLT;  id_branch = BR_LT;  end
                        F3_BGE:  begin id_aluctr = ALU_SLT;  id_branch = BR_GE;  end
                        F3_BLTU: begin id_aluctr = ALU_SLTU; id_branch = BR_LT;  end
                        F3_BGEU: begin id_aluctr = ALU_SLTU; id_branch = BR_GE;  end
                        default: id_illegal = 1'b1;
                    endcase
                end

                OP_LOAD: begin
                    id_extop    = EXT_I;
                    id_regwr    = 1'b1;
                    id_alubsrc  = ALU_B_IMM;
                    id_memtoreg = 1'b1;
                    id_memop    = func3;
                    case (func3)
                        MEM_BYTE, MEM_HALF, MEM_WORD, 3'b100, 3'b101: ;
                        default: id_illegal = 1'b1;
                    endcase
                end
                OP_STORE: begin
                    id_extop    = EXT_S;
                    id_alubsrc  = ALU_B_IMM;
                    id_memwr    = 1'b1;
                    id_memop    = func3;
                    case (func3)
                        MEM_BYTE, MEM_HALF, MEM_WORD: ;
                        default: id_illegal = 1'b1;
                    endcase
                end

                OP_SYSTEM: begin
                    case (func3)
                        3'b000: begin
                            if (instr == 32'h3020_0073)
                                id_mret = 1'b1;
                            else if (instr == 32'h0000_0073)
                                id_ecall = 1'b1;
                            else if (instr == 32'h0010_0073)
                                id_ebreak = 1'b1;
                            else
                                id_illegal = 1'b1;
                        end
                        F3_CSRRW, F3_CSRRS, F3_CSRRC,
                        F3_CSRRWI, F3_CSRRSI, F3_CSRRCI: begin
                            id_is_csr   = 1'b1;
                            id_csr_f3   = func3;
                            id_csr_addr = instr[31:20];
                            id_regwr    = 1'b1;     // rd 得到 CSR 旧值
                            if (!csr_supported(instr[31:20]))
                                id_illegal = 1'b1;
                        end
                        default: id_illegal = 1'b1;
                    endcase
                end

                default: id_illegal = 1'b1;
            endcase
        end
    end

    // 立即数选择

    reg [31:0] id_imm;
    always @(*) begin
        case (id_extop)
            EXT_I:   id_imm = immI;
            EXT_U:   id_imm = immU;
            EXT_S:   id_imm = immS;
            EXT_B:   id_imm = immB;
            EXT_J:   id_imm = immJ;
            default: id_imm = immI;
        endcase
    end

    // 寄存器堆读端口 (组合读) 与写回数据

    wire [31:0] id_busA, id_busB, wb_data;

    // ------------------------------------------------------------------
    // EX 阶段: 前转、ALU、M 扩展、CSR、分支判断、异常判定
    // ------------------------------------------------------------------

    // 前转来源: MEM 级 ALU 结果优先于 WB 级写回数据.
    // MEM 级如果是 load, 它的数据还没准备好, 由 Load-use 阻塞处理, 不参与前转.
    wire mem_fwd_rs1 = MEM_regwr & (MEM_rd != 5'd0) & (MEM_rd == EX_rs1) & ~MEM_memtoreg;
    wire mem_fwd_rs2 = MEM_regwr & (MEM_rd != 5'd0) & (MEM_rd == EX_rs2) & ~MEM_memtoreg;
    wire wb_fwd_rs1  = WB_regwr  & (WB_rd  != 5'd0) & (WB_rd  == EX_rs1);
    wire wb_fwd_rs2  = WB_regwr  & (WB_rd  != 5'd0) & (WB_rd  == EX_rs2);

    wire [31:0] ex_rs1data = mem_fwd_rs1 ? MEM_alu_result :
                             wb_fwd_rs1  ? wb_data        : EX_rs1data;
    wire [31:0] ex_rs2data = mem_fwd_rs2 ? MEM_alu_result :
                             wb_fwd_rs2  ? wb_data        : EX_rs2data;

    // ALU 输入选择
    wire [31:0] ex_alu_a = EX_aluasrc ? EX_pc : ex_rs1data;
    reg  [31:0] ex_alu_b;

    always @(*) begin
        case (EX_alubsrc)
            ALU_B_RS2:  ex_alu_b = ex_rs2data;
            ALU_B_IMM:  ex_alu_b = EX_imm;
            ALU_B_FOUR: ex_alu_b = 32'd4;
            default:    ex_alu_b = ex_rs2data;
        endcase
    end

    wire [4:0]  ex_shamt = ex_alu_b[4:0];
    wire [31:0] ex_sum   = ex_alu_a + ex_alu_b;
    wire [31:0] ex_diff  = ex_alu_a - ex_alu_b;
    wire [31:0] ex_shra  = $signed(ex_alu_a) >>> ex_shamt;
    wire        ex_lt_s  = $signed(ex_alu_a) < $signed(ex_alu_b);
    wire        ex_lt_u  = ex_alu_a < ex_alu_b;

    reg [31:0] ex_alu_result;
    always @(*) begin
        case (EX_aluctr)
            ALU_ADD:  ex_alu_result = ex_sum;
            ALU_SUB:  ex_alu_result = ex_diff;
            ALU_SLL:  ex_alu_result = ex_alu_a << ex_shamt;
            ALU_SLT:  ex_alu_result = {31'b0, ex_lt_s};
            ALU_SLTU: ex_alu_result = {31'b0, ex_lt_u};
            ALU_XOR:  ex_alu_result = ex_alu_a ^ ex_alu_b;
            ALU_SRL:  ex_alu_result = ex_alu_a >> ex_shamt;
            ALU_SRA:  ex_alu_result = ex_shra;
            ALU_OR:   ex_alu_result = ex_alu_a | ex_alu_b;
            ALU_AND:  ex_alu_result = ex_alu_a & ex_alu_b;
            ALU_LUI:  ex_alu_result = ex_alu_b;
            default:  ex_alu_result = 32'b0;
        endcase
    end

    // ------------------------------------------------------------------
    // M 扩展: 乘法 (组合) 与除法器 (逐位迭代)
    // ------------------------------------------------------------------

    // 乘法: 32x32 的 64 位积. 两个 32 位无符号/有符号数乘出的 64 位结果都能
    // 放进 64 位里, 取低 32 位是 mul, 取高 32 位是 mulh/mulhsu/mulhu.
    wire signed [63:0] ex_a_s64 = $signed({{32{ex_alu_a[31]}}, ex_alu_a});
    wire signed [63:0] ex_b_s64 = $signed({{32{ex_alu_b[31]}}, ex_alu_b});
    wire signed [63:0] ex_a_u64 = $signed({32'b0, ex_alu_a});
    wire signed [63:0] ex_b_u64 = $signed({32'b0, ex_alu_b});
    wire signed [63:0] ex_mul_ss = ex_a_s64 * ex_b_s64;
    wire signed [63:0] ex_mul_su = ex_a_s64 * ex_b_u64;
    wire signed [63:0] ex_mul_uu = ex_a_u64 * ex_b_u64;

    // 除法: 被除数和除数先取绝对值, 迭代结束后按符号修正.
    // 0x8000_0000 取绝对值仍是 0x8000_0000, 无符号意义下就是 2^31, 正好正确.
    wire        ex_is_div  = EX_is_m & EX_mop[2];        // div/divu/rem/remu
    wire        ex_is_sdiv = (EX_mop == M_DIV) | (EX_mop == M_REM);
    wire [31:0] div_abs_a  = (ex_is_sdiv & ex_alu_a[31]) ? (~ex_alu_a + 32'd1) : ex_alu_a;
    wire [31:0] div_abs_b  = (ex_is_sdiv & ex_alu_b[31]) ? (~ex_alu_b + 32'd1) : ex_alu_b;

    wire [32:0] div_shift    = {div_rem[31:0], div_quo[31]};
    wire [32:0] div_sub      = div_shift - {1'b0, div_divisor};
    wire        div_ge       = (div_shift >= {1'b0, div_divisor});
    wire [32:0] div_rem_next = div_ge ? div_sub : div_shift;
    wire [31:0] div_quo_next = {div_quo[30:0], div_ge};

    wire [31:0] div_quo_final = div_byzero ? 32'hFFFF_FFFF :
                                div_quo_neg ? (~div_quo + 32'd1) : div_quo;
    wire [31:0] div_rem_final = div_byzero ? div_dividend :
                                div_rem_neg ? (~div_rem[31:0] + 32'd1)
                                            : div_rem[31:0];

    // 一次除法的结束条件: 已经启动 (div_busy) 且 32 位商都算完 (div_cnt == 0)
    wire div_wait = (ex_is_div & ~div_busy) | (div_busy & (div_cnt != 6'd0));

    // Load-use: EX 阶段的指令要用 MEM 阶段 load 的结果.
    // 这条线在异常判定和除法启动判定之前就要用到, 必须先声明.
    wire load_use = MEM_regwr & MEM_memtoreg & (MEM_rd != 5'd0) &
                    ((MEM_rd == EX_rs1) | (MEM_rd == EX_rs2));

    reg [31:0] ex_m_result;
    always @(*) begin
        case (EX_mop)
            M_MUL:    ex_m_result = ex_mul_ss[31:0];
            M_MULH:   ex_m_result = ex_mul_ss[63:32];
            M_MULHSU: ex_m_result = ex_mul_su[63:32];
            M_MULHU:  ex_m_result = ex_mul_uu[63:32];
            M_DIV:    ex_m_result = div_quo_final;
            M_DIVU:   ex_m_result = div_quo_final;
            M_REM:    ex_m_result = div_rem_final;
            M_REMU:   ex_m_result = div_rem_final;
            default:  ex_m_result = 32'b0;
        endcase
    end

    // ------------------------------------------------------------------
    // CSR 读端口与写数据
    // ------------------------------------------------------------------

    // mip.bit11 直接跟随 irq_ext, 其余位恒为 0
    wire [31:0] csr_mip_val = {20'b0, irq_ext, 11'b0};

    reg [31:0] ex_csr_rdata;
    always @(*) begin
        case (EX_csr_addr)
            CSR_MSTATUS:  ex_csr_rdata = csr_mstatus & 32'h0000_0088;
            CSR_MISA:     ex_csr_rdata = 32'h4000_1100;
            CSR_MIE:      ex_csr_rdata = csr_mie & 32'h0000_0800;
            CSR_MTVEC:    ex_csr_rdata = csr_mtvec;
            CSR_MSCRATCH: ex_csr_rdata = csr_mscratch;
            CSR_MEPC:     ex_csr_rdata = csr_mepc;
            CSR_MCAUSE:   ex_csr_rdata = csr_mcause;
            CSR_MTVAL:    ex_csr_rdata = csr_mtval;
            CSR_MIP:      ex_csr_rdata = csr_mip_val;
            default:      ex_csr_rdata = 32'b0;
        endcase
    end

    // 立即数形式的 CSR 指令把 rs1 字段当作 5 位无符号数
    wire        ex_csr_imm = EX_csr_f3[2];
    wire [31:0] ex_csr_src = ex_csr_imm ? {27'b0, EX_rs1} : ex_rs1data;

    reg [31:0] ex_csr_wdata;
    always @(*) begin
        case (EX_csr_f3)
            F3_CSRRW, F3_CSRRWI: ex_csr_wdata = ex_csr_src;
            F3_CSRRS, F3_CSRRSI: ex_csr_wdata = ex_csr_rdata | ex_csr_src;
            F3_CSRRC, F3_CSRRCI: ex_csr_wdata = ex_csr_rdata & ~ex_csr_src;
            default:             ex_csr_wdata = ex_csr_src;
        endcase
    end

    // CSRRS/CSRRC 的 rs1 为 x0 (立即数形式为 zimm=0) 时不写
    wire ex_csr_writing = EX_is_csr &
                          ((EX_csr_f3 == F3_CSRRW) | (EX_csr_f3 == F3_CSRRWI) |
                           (EX_rs1 != 5'd0));

    // ------------------------------------------------------------------
    // 异常判定 (EX 阶段)
    // ------------------------------------------------------------------

    wire ex_is_load = EX_regwr & EX_memtoreg;

    reg ex_addr_aligned;
    always @(*) begin
        case (EX_memop)
            MEM_WORD:         ex_addr_aligned = (ex_alu_result[1:0] == 2'b00);
            MEM_HALF, 3'b101: ex_addr_aligned = (ex_alu_result[0] == 1'b0);
            default:          ex_addr_aligned = 1'b1;   // 字节总是对齐
        endcase
    end

    wire ex_misaligned = (ex_is_load | EX_memwr) & ~ex_addr_aligned;

    // 阻塞周期里 EX 用的是旧操作数, ALU 结果不可信, 不能在这里判异常:
    // Load-use 阻塞时这条指令会在下一拍用前转后的操作数重新执行, 那时再判.
    wire ex_trap_raw = EX_illegal | EX_ecall | EX_ebreak | ex_misaligned;
    wire ex_trap     = ex_trap_raw & ~load_use & ~div_wait;

    reg [3:0]  ex_trap_cause;
    reg [31:0] ex_trap_tval;
    always @(*) begin
        if (EX_illegal) begin
            ex_trap_cause = CAUSE_ILLEGAL;
            ex_trap_tval  = EX_instr;
        end else if (EX_ecall) begin
            ex_trap_cause = CAUSE_ECALL;
            ex_trap_tval  = 32'b0;
        end else if (EX_ebreak) begin
            ex_trap_cause = CAUSE_EBREAK;
            ex_trap_tval  = 32'b0;
        end else if (EX_memwr) begin
            ex_trap_cause = CAUSE_STORE;
            ex_trap_tval  = ex_alu_result;
        end else begin
            ex_trap_cause = CAUSE_LOAD;
            ex_trap_tval  = ex_alu_result;
        end
    end

    // ------------------------------------------------------------------
    // 分支判断: 相等直接比较两个源操作数, 大小用 ALU 的 SLT/SLTU 结果
    // ------------------------------------------------------------------

    wire ex_equal = (ex_alu_a == ex_alu_b);
    wire ex_less  = (EX_aluctr == ALU_SLTU) ? ex_lt_u : ex_lt_s;

    reg ex_branch_taken;
    always @(*) begin
        case (EX_branch)
            BR_JAL:  ex_branch_taken = 1'b1;
            BR_JALR: ex_branch_taken = 1'b1;
            BR_BEQ:  ex_branch_taken = ex_equal;
            BR_BNE:  ex_branch_taken = ~ex_equal;
            BR_LT:   ex_branch_taken = ex_less;
            BR_GE:   ex_branch_taken = ~ex_less;
            default: ex_branch_taken = 1'b0;
        endcase
    end

    // 跳转目标: 分支/jal 用 PC+imm, jalr 用 rs1+imm
    wire [31:0] ex_pc_imm       = EX_pc + EX_imm;
    wire [31:0] ex_rs1_imm      = ex_rs1data + EX_imm;
    wire [31:0] ex_rs1_imm_al   = {ex_rs1_imm[31:1], 1'b0};
    wire [31:0] ex_branch_target = (EX_branch == BR_JALR) ? ex_rs1_imm_al : ex_pc_imm;

    // EX 写回结果: CSR 读出的旧值 / M 扩展结果 / 普通 ALU 结果
    reg [31:0] ex_result;
    always @(*) begin
        if (EX_is_csr)
            ex_result = ex_csr_rdata;
        else if (EX_is_m)
            ex_result = ex_m_result;
        else
            ex_result = ex_alu_result;
    end

    // ------------------------------------------------------------------
    // 冒险控制
    // ------------------------------------------------------------------

    // CSR 写和 mret 在 EX 时, ID 里的下一条指令停一拍, 让紧接着的 CSR 读
    // 在 EX 阶段看到已经写好的新值. 这一拍 EX/MEM 照常锁存 CSR 指令的结果,
    // 但 ID/EX 必须插入气泡, 不能把下一条指令同时放进来.
    wire csr_stall = ex_csr_writing | EX_mret | ex_trap;

    wire stallIF = load_use | div_wait | csr_stall;    // PC 保持
    wire stallID = load_use | div_wait | csr_stall;    // IF/ID 保持
    wire stallEX = load_use | div_wait;                // ID/EX 保持, 重新执行 EX
    // 除法迭代和异常发生时 EX/MEM 插气泡; 中断时 EX 里的指令照常完成
    wire flushEX = load_use | div_wait | ex_trap;

    // 中断: 电平有效, 要求 mstatus.MIE 和 mie.MEIE 都置位, 且流水线没有阻塞.
    // IF/ID 为空 (刚冲刷完) 或 EX 正在执行跳转时不响应, 否则 mepc 会对不准.
    wire irq_pending = irq_ext & csr_mstatus[3] & csr_mie[11];
    wire irq_take = irq_pending & ~stallIF & ~ex_branch_taken & ~EX_mret &
                    (IF_ID_instr != 32'b0) & ~reset;

    wire trap_take = ex_trap | irq_take;

    // 异常取 EX 的 PC, 中断取 ID 里那条还没执行的指令的 PC
    wire [31:0] trap_epc   = irq_take ? IF_ID_pc : EX_pc;
    wire [31:0] trap_cause = irq_take ? 32'h8000_000B : {28'b0, ex_trap_cause};
    wire [31:0] trap_tval  = irq_take ? 32'b0 : ex_trap_tval;
    wire [31:0] trap_pc    = {csr_mtvec[31:2], 2'b00};

    // 跳转在 EX 阶段解决, 冲刷 IF/ID 和 ID/EX.
    // 阻塞的周期里跳转结果是用旧数据算的, 必须屏蔽冲刷
    wire flushIF = trap_take | EX_mret | (ex_branch_taken & ~stallID);  // 清 IF/ID
    wire flushID = trap_take | EX_mret | (ex_branch_taken & ~stallEX);  // 清 ID/EX

    // ------------------------------------------------------------------
    // WB 阶段: 选择写回数据
    // ------------------------------------------------------------------

    assign wb_data = WB_memtoreg ? WB_memout : WB_alu_result;

    // ------------------------------------------------------------------
    // MEM 阶段: 读数据存储器 (上升沿), 写数据存储器 (下降沿)
    // ------------------------------------------------------------------

    assign dmemaddr   = MEM_alu_result;
    assign dmemdatain = MEM_rs2data;
    assign dmemop     = MEM_memop;
    assign dmemwe     = MEM_memwr & ~reset;
    assign dmemrdclk  = clock;      // 上升沿读
    assign dmemwrclk  = ~clock;     // 下降沿写

    // ------------------------------------------------------------------
    // 时序: 全部在时钟下降沿更新
    // ------------------------------------------------------------------

    // PC: 异常/中断优先, 其次 mret, 再次阻塞, 最后跳转
    always @(negedge clock) begin
        if (reset)
            pc <= 32'b0;
        else if (trap_take)
            pc <= trap_pc;
        else if (EX_mret)
            pc <= csr_mepc;
        else if (stallIF)
            pc <= pc;
        else if (ex_branch_taken)
            pc <= ex_branch_target;
        else
            pc <= pc_plus4;
    end

    always @(negedge clock) begin
        if (reset) begin
            IF_ID_pc    <= 32'b0;
            IF_ID_instr <= 32'b0;
        end else if (flushIF) begin
            IF_ID_pc    <= 32'b0;
            IF_ID_instr <= 32'b0;
        end else if (stallID) begin
            IF_ID_pc    <= IF_ID_pc;
            IF_ID_instr <= IF_ID_instr;
        end else begin
            IF_ID_pc    <= pc;
            IF_ID_instr <= imemdataout;
        end
    end

    always @(negedge clock) begin
        if (reset) begin
            EX_pc       <= 32'b0;
            EX_instr    <= 32'b0;
            EX_imm      <= 32'b0;
            EX_rs1data  <= 32'b0;
            EX_rs2data  <= 32'b0;
            EX_rs1      <= 5'b0;
            EX_rs2      <= 5'b0;
            EX_rd       <= 5'b0;
            EX_branch   <= BR_NONE;
            EX_aluasrc  <= ALU_A_RS1;
            EX_alubsrc  <= ALU_B_RS2;
            EX_aluctr   <= ALU_ADD;
            EX_memwr    <= 1'b0;
            EX_memop    <= MEM_WORD;
            EX_regwr    <= 1'b0;
            EX_memtoreg <= 1'b0;
            EX_is_m     <= 1'b0;
            EX_mop      <= M_MUL;
            EX_is_csr   <= 1'b0;
            EX_csr_f3   <= 3'b000;
            EX_csr_addr <= 12'b0;
            EX_mret     <= 1'b0;
            EX_ecall    <= 1'b0;
            EX_ebreak   <= 1'b0;
            EX_illegal  <= 1'b0;
        end else if (flushID) begin
            EX_pc       <= 32'b0;
            EX_instr    <= 32'b0;
            EX_imm      <= 32'b0;
            EX_rs1data  <= 32'b0;
            EX_rs2data  <= 32'b0;
            EX_rs1      <= 5'b0;
            EX_rs2      <= 5'b0;
            EX_rd       <= 5'b0;
            EX_branch   <= BR_NONE;
            EX_aluasrc  <= ALU_A_RS1;
            EX_alubsrc  <= ALU_B_RS2;
            EX_aluctr   <= ALU_ADD;
            EX_memwr    <= 1'b0;
            EX_memop    <= MEM_WORD;
            EX_regwr    <= 1'b0;
            EX_memtoreg <= 1'b0;
            EX_is_m     <= 1'b0;
            EX_mop      <= M_MUL;
            EX_is_csr   <= 1'b0;
            EX_csr_f3   <= 3'b000;
            EX_csr_addr <= 12'b0;
            EX_mret     <= 1'b0;
            EX_ecall    <= 1'b0;
            EX_ebreak   <= 1'b0;
            EX_illegal  <= 1'b0;
        end else if (stallEX) begin
            // 阻塞期间 EX 用旧数据算出的结果会被丢弃, 但 WB->EX 前转得到的新数据
            // 必须留在段寄存器里, 否则重新执行 EX 时旧指令已经离开 WB, 数据就丢了
            if (wb_fwd_rs1)
                EX_rs1data <= wb_data;
            if (wb_fwd_rs2)
                EX_rs2data <= wb_data;
        end else if (csr_stall) begin
            // CSR 指令已经在本拍下降沿更新了 CSR 寄存器, 它正常进入 MEM;
            // 这里把 ID/EX 清成气泡, ID 里的指令下一拍再进 EX
            EX_pc       <= 32'b0;
            EX_instr    <= 32'b0;
            EX_imm      <= 32'b0;
            EX_rs1data  <= 32'b0;
            EX_rs2data  <= 32'b0;
            EX_rs1      <= 5'b0;
            EX_rs2      <= 5'b0;
            EX_rd       <= 5'b0;
            EX_branch   <= BR_NONE;
            EX_aluasrc  <= ALU_A_RS1;
            EX_alubsrc  <= ALU_B_RS2;
            EX_aluctr   <= ALU_ADD;
            EX_memwr    <= 1'b0;
            EX_memop    <= MEM_WORD;
            EX_regwr    <= 1'b0;
            EX_memtoreg <= 1'b0;
            EX_is_m     <= 1'b0;
            EX_mop      <= M_MUL;
            EX_is_csr   <= 1'b0;
            EX_csr_f3   <= 3'b000;
            EX_csr_addr <= 12'b0;
            EX_mret     <= 1'b0;
            EX_ecall    <= 1'b0;
            EX_ebreak   <= 1'b0;
            EX_illegal  <= 1'b0;
        end else begin
            EX_pc       <= IF_ID_pc;
            EX_instr    <= IF_ID_instr;
            EX_imm      <= id_imm;
            EX_rs1data  <= id_busA;
            EX_rs2data  <= id_busB;
            EX_rs1      <= rs1;
            EX_rs2      <= rs2;
            EX_rd       <= rd;
            EX_branch   <= id_branch;
            EX_aluasrc  <= id_aluasrc;
            EX_alubsrc  <= id_alubsrc;
            EX_aluctr   <= id_aluctr;
            EX_memwr    <= id_memwr;
            EX_memop    <= id_memop;
            EX_regwr    <= id_regwr;
            EX_memtoreg <= id_memtoreg;
            EX_is_m     <= id_is_m;
            EX_mop      <= id_mop;
            EX_is_csr   <= id_is_csr;
            EX_csr_f3   <= id_csr_f3;
            EX_csr_addr <= id_csr_addr;
            EX_mret     <= id_mret;
            EX_ecall    <= id_ecall;
            EX_ebreak   <= id_ebreak;
            EX_illegal  <= id_illegal;
        end
    end

    always @(negedge clock) begin
        if (reset | flushEX) begin
            MEM_alu_result <= 32'b0;
            MEM_rs2data    <= 32'b0;
            MEM_rd         <= 5'b0;
            MEM_memwr      <= 1'b0;
            MEM_memop      <= MEM_WORD;
            MEM_regwr      <= 1'b0;
            MEM_memtoreg   <= 1'b0;
        end else begin
            MEM_alu_result <= ex_result;
            MEM_rs2data    <= ex_rs2data;
            MEM_rd         <= EX_rd;
            MEM_memwr      <= EX_memwr;
            MEM_memop      <= EX_memop;
            MEM_regwr      <= EX_regwr;
            MEM_memtoreg   <= EX_memtoreg;
        end
    end

    always @(negedge clock) begin
        if (reset) begin
            WB_alu_result <= 32'b0;
            WB_memout     <= 32'b0;
            WB_rd         <= 5'b0;
            WB_regwr      <= 1'b0;
            WB_memtoreg   <= 1'b0;
        end else begin
            WB_alu_result <= MEM_alu_result;
            WB_memout     <= dmemdataout;
            WB_rd         <= MEM_rd;
            WB_regwr      <= MEM_regwr;
            WB_memtoreg   <= MEM_memtoreg;
        end
    end

    // ------------------------------------------------------------------
    // 迭代除法器: 每拍走一位, 32 位商, 同时得到余数.
    // 被除数是 32 位绝对值, 余数寄存器取 33 位便于和除数比较.
    // ------------------------------------------------------------------

    wire div_start = ex_is_div & ~div_busy & ~load_use & ~ex_trap & ~reset;

    always @(negedge clock) begin
        if (reset) begin
            div_busy     <= 1'b0;
            div_cnt      <= 6'd0;
            div_quo      <= 32'b0;
            div_rem      <= 33'b0;
            div_divisor  <= 32'b0;
            div_quo_neg  <= 1'b0;
            div_rem_neg  <= 1'b0;
            div_byzero   <= 1'b0;
            div_dividend <= 32'b0;
        end else if (div_start) begin
            div_busy     <= 1'b1;
            div_cnt      <= 6'd32;
            div_quo      <= div_abs_a;
            div_rem      <= 33'b0;
            div_divisor  <= div_abs_b;
            div_quo_neg  <= ex_is_sdiv & (ex_alu_a[31] ^ ex_alu_b[31]);
            div_rem_neg  <= ex_is_sdiv & ex_alu_a[31];
            div_byzero   <= (ex_alu_b == 32'd0);
            div_dividend <= ex_alu_a;
        end else if (div_busy) begin
            if (div_cnt != 6'd0) begin
                div_quo <= div_quo_next;
                div_rem <= div_rem_next;
                div_cnt <= div_cnt - 6'd1;
            end else begin
                // 32 位商已经算完, 这一拍 EX 把结果送进 EX/MEM, 除法器释放
                div_busy <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // CSR 寄存器: 机器模式, 写发生在 EX 的时钟下降沿
    // ------------------------------------------------------------------

    wire ex_csr_we = ex_csr_writing & ~ex_trap & ~load_use;

    always @(negedge clock) begin
        if (reset) begin
            csr_mstatus  <= 32'b0;
            csr_mie      <= 32'b0;
            csr_mtvec    <= 32'b0;
            csr_mscratch <= 32'b0;
            csr_mepc     <= 32'b0;
            csr_mcause   <= 32'b0;
            csr_mtval    <= 32'b0;
        end else if (trap_take) begin
            csr_mepc             <= trap_epc;
            csr_mcause           <= trap_cause;
            csr_mtval            <= trap_tval;
            csr_mstatus[7]       <= csr_mstatus[3];   // MPIE <= MIE
            csr_mstatus[3]       <= 1'b0;             // MIE  <= 0
        end else if (EX_mret) begin
            csr_mstatus[3]       <= csr_mstatus[7];   // MIE  <= MPIE
            csr_mstatus[7]       <= 1'b1;             // MPIE <= 1
        end else if (ex_csr_we) begin
            case (EX_csr_addr)
                CSR_MSTATUS:  csr_mstatus  <= ex_csr_wdata & 32'h0000_0088;
                CSR_MIE:      csr_mie      <= ex_csr_wdata & 32'h0000_0800;
                CSR_MTVEC:    csr_mtvec    <= {ex_csr_wdata[31:2], 2'b00};
                CSR_MSCRATCH: csr_mscratch <= ex_csr_wdata;
                CSR_MEPC:     csr_mepc     <= ex_csr_wdata;
                CSR_MCAUSE:   csr_mcause   <= ex_csr_wdata;
                CSR_MTVAL:    csr_mtval    <= ex_csr_wdata;
                default: ;   // misa/mip 只读, 写忽略
            endcase
        end
    end

    // ------------------------------------------------------------------
    // 寄存器堆: 上升沿写回, 组合读.
    // WB 阶段的数据因此可以在同一个周期里被 ID 阶段读到, 这就是 WB->ID 前转
    // ------------------------------------------------------------------

    rv32i_regfile myregfile(
        .WrClk (clock),
        .RegWr (WB_regwr & ~reset),
        .Ra    (rs1),
        .Rb    (rs2),
        .Rw    (WB_rd),
        .busW  (wb_data),
        .busA  (id_busA),
        .busB  (id_busB)
    );

    // ------------------------------------------------------------------
    // 调试接口
    // ------------------------------------------------------------------

    assign dbgdata = pc;

endmodule

// 寄存器堆: 两读一写, x0 恒为 0, 上升沿写入

module rv32i_regfile(
    input  wire        WrClk,
    input  wire        RegWr,
    input  wire [4:0]  Ra,
    input  wire [4:0]  Rb,
    input  wire [4:0]  Rw,
    input  wire [31:0] busW,
    output wire [31:0] busA,
    output wire [31:0] busB
);

    reg [31:0] regs [0:31];

    integer i;
    initial begin
        for (i = 0; i < 32; i = i + 1)
            regs[i] = 32'b0;
    end

    assign busA = (Ra == 5'd0) ? 32'b0 : regs[Ra];
    assign busB = (Rb == 5'd0) ? 32'b0 : regs[Rb];

    always @(posedge WrClk) begin
        if (RegWr && (Rw != 5'd0))
            regs[Rw] <= busW;
    end

endmodule
