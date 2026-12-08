`timescale 1ns / 1ps

// ----------------------------------------------------------------------
// 音频输出: 双通道正弦波 + 包络 + 8 位 PWM
//
// 时钟固定 100MHz. 采样率 48kHz, 用 27 位累加器把 100MHz 分成
// 48000 个采样点, 平均误差为 0. 每个采样点:
//   phase += step, 取 phase[31:24] 查 256 点正弦表;
//   gate 为 1 时包络每采样加一, 为 0 时每采样减一, 5.3ms 走完全量程;
//   两路按包络和音量加权平均, 得到 8 位 PWM 占空比.
//
// PWM 计数器在 100MHz 下自由运行 0..255, 载波频率
// 100MHz / 256 = 390.6kHz, 远高于音频带宽. AUD_PWM 开漏输出:
// 需要拉低时驱动 0, 其余时间高阻, 由板上上拉到模拟 3.3V. 因此平均
// 电压 = VDD * mix / 256, mix 为 128 时是 1.65V 的静态中点.
//
// 寄存器写脉冲来自 CPU 25MHz 时钟域, 高电平保持 40ns, 在 100MHz
// 下至少被采样 4 次, 数据和选通都稳定, 不需要额外的跨时钟握手.
// status 只用于调试, 读回时可能落在包络变化中间, 软件不要用它做
// 精确判断.
//
// 内存映射 (CPU 数据地址):
//   0x0080_0000  AUD_CTRL   bit0 使能, bit1 通道 0 门控, bit2 通道 1,
//                           bit[15:8] 音量
//   0x0080_0004  AUD_STEP0  通道 0 相位步长, step = f * 2^32 / 48000
//   0x0080_0008  AUD_STEP1  通道 1 相位步长
//   0x0080_000C  AUD_STATUS {env1[7:0], env0[7:0]}, 只读, 调试用
// ----------------------------------------------------------------------
module sys_audio #(
    // 256 点 8 位无符号正弦表, 每行 "@地址 数据", 由 tools/make_sine.py 生成
    parameter [8*255:0] SINE_FILE = "sine256.hex",
    // 复位默认音量, 0-255. 32 约为满量程八分之一, 避免一上电过响.
    parameter integer DEFAULT_VOL = 32
) (
    input  wire        clk,          // 100MHz
    input  wire        reset,
    // CPU 写端口, 选通在 clk 上升沿采样
    input  wire        wr_ctrl,
    input  wire        wr_step0,
    input  wire        wr_step1,
    input  wire [31:0] wdata,
    // 调试读回
    output wire [31:0] status,
    // 板上音频接口
    output wire        pwm,          // 开漏: 0 或 z
    output wire        sd            // 放大器使能, 恒为 1
);

    localparam integer CLK_HZ    = 100000000;
    localparam integer SAMPLE_HZ = 48000;

    // ------------------------------------------------------------------
    // 正弦表
    // ------------------------------------------------------------------

    (* rom_style = "distributed" *) reg [7:0] sine [0:255];

    initial begin
        $readmemh(SINE_FILE, sine);
    end

    // ------------------------------------------------------------------
    // 控制寄存器
    // ------------------------------------------------------------------

    reg        en;
    reg        gate0, gate1;
    reg [7:0]  vol;
    reg [31:0] step0, step1;

    initial begin
        en    = 1'b0;
        gate0 = 1'b0;
        gate1 = 1'b0;
        vol   = DEFAULT_VOL[7:0];
        step0 = 32'd0;
        step1 = 32'd0;
    end

    always @(posedge clk) begin
        if (reset) begin
            en    <= 1'b0;
            gate0 <= 1'b0;
            gate1 <= 1'b0;
            vol   <= DEFAULT_VOL[7:0];
            step0 <= 32'd0;
            step1 <= 32'd0;
        end else begin
            if (wr_ctrl) begin
                en    <= wdata[0];
                gate0 <= wdata[1];
                gate1 <= wdata[2];
                vol   <= wdata[15:8];
            end
            if (wr_step0)
                step0 <= wdata;
            if (wr_step1)
                step1 <= wdata;
        end
    end

    // ------------------------------------------------------------------
    // 48kHz 采样使能
    //
    // 每个 100MHz 周期加 48000, 达到 100000000-48000 时减去
    // 100000000-48000, 等效于加 48000 后对 100000000 取模, 进位即
    // 一个采样点. 平均每 2083.33 个时钟采样一次, 长期正好 48kHz.
    // ------------------------------------------------------------------

    localparam [26:0] SAMPLE_ADD = SAMPLE_HZ;
    localparam [26:0] SAMPLE_MOD = CLK_HZ - SAMPLE_HZ;

    reg [26:0] sacc;
    initial sacc = 27'd0;

    wire sample_tick = (sacc >= SAMPLE_MOD);

    always @(posedge clk) begin
        if (reset)
            sacc <= 27'd0;
        else if (sample_tick)
            sacc <= sacc - SAMPLE_MOD;
        else
            sacc <= sacc + SAMPLE_ADD;
    end

    // ------------------------------------------------------------------
    // 相位累加与包络
    // ------------------------------------------------------------------

    reg [31:0] phase0, phase1;
    reg [7:0]  env0, env1;

    initial begin
        phase0 = 32'd0;
        phase1 = 32'd0;
        env0   = 8'd0;
        env1   = 8'd0;
    end

    always @(posedge clk) begin
        if (reset) begin
            phase0 <= 32'd0;
            phase1 <= 32'd0;
            env0   <= 8'd0;
            env1   <= 8'd0;
        end else if (sample_tick) begin
            phase0 <= phase0 + step0;
            phase1 <= phase1 + step1;

            if (gate0) begin
                if (env0 != 8'hFF)
                    env0 <= env0 + 8'd1;
            end else begin
                if (env0 != 8'd0)
                    env0 <= env0 - 8'd1;
            end

            if (gate1) begin
                if (env1 != 8'hFF)
                    env1 <= env1 + 8'd1;
            end else begin
                if (env1 != 8'd0)
                    env1 <= env1 - 8'd1;
            end
        end
    end

    // ------------------------------------------------------------------
    // 混音
    //
    // g = env * vol / 256, 单路满音量时 g = 254. 两路同时打开时把
    // 两路增益减半, 保证 g0 + g1 <= 255, 留出静音权重. 混合公式是
    //   mix = (s0*g0 + s1*g1 + 128*(256-g0-g1)) / 256,
    // 无符号运算, 不会出现负数. 单路满幅时 mix 在 1..254 之间.
    // ------------------------------------------------------------------

    wire [7:0] s0 = sine[phase0[31:24]];
    wire [7:0] s1 = sine[phase1[31:24]];

    wire [7:0] g0_raw = (env0 * vol) >> 8;
    wire [7:0] g1_raw = (env1 * vol) >> 8;
    wire [8:0] g_raw_sum = {1'b0, g0_raw} + {1'b0, g1_raw};

    wire [7:0] g0 = (g_raw_sum > 9'd255) ? {1'b0, g0_raw[7:1]} : g0_raw;
    wire [7:0] g1 = (g_raw_sum > 9'd255) ? {1'b0, g1_raw[7:1]} : g1_raw;
    wire [8:0] g_sum = {1'b0, g0} + {1'b0, g1};

    wire [16:0] mix_acc = ({9'd0, s0} * {9'd0, g0})
                        + ({9'd0, s1} * {9'd0, g1})
                        + (17'd128 * (17'd256 - {8'd0, g_sum}));

    wire [7:0] mix = mix_acc[15:8];

    // 样本值只在采样使能时更新, 寄存器输出让乘法到 PWM 比较之间多一拍,
    // 100MHz 下时序更松, 也不会在 PWM 周期中间跟着组合逻辑抖动.
    reg [7:0] mix_r;
    initial mix_r = 8'd128;

    always @(posedge clk) begin
        if (reset)
            mix_r <= 8'd128;
        else if (sample_tick)
            mix_r <= mix;
    end

    // ------------------------------------------------------------------
    // PWM
    // ------------------------------------------------------------------

    reg [7:0] pwm_cnt;
    initial pwm_cnt = 8'd0;

    always @(posedge clk)
        pwm_cnt <= pwm_cnt + 8'd1;

    // 低电平占空比 = (256-mix)/256, 滤波后平均电压 = VDD*mix/256.
    // 关闭时全部高阻, 由板上电阻把 AUD_PWM 拉到 3.3V.
    wire pwm_low = en && (pwm_cnt >= mix_r);

    assign pwm = pwm_low ? 1'b0 : 1'bz;
    assign sd  = 1'b1;

    assign status = {16'b0, env1, env0};

endmodule
