`timescale 1ns / 1ps

// audio_tb.v : 音频外设自检
//
// 只例化 sys_audio, 直接写寄存器和观察 PWM. 覆盖:
//   1. 复位和关闭时 AUD_PWM 全高阻, AUD_SD 恒为 1
//   2. 48kHz 采样使能: 2ms 内约 96 个采样点
//   3. A4 440Hz 的相位步长与实测周期
//   4. 包络: 门控打开后约 5.3ms 到满量程, 关闭后回到 0
//   5. PWM 载波 390.6kHz, 中点占空比 50%
//
// 音频波形用相位累加器最高位的翻转周期测量, 比数 PWM 脉冲更直接.
// 仿真时间约 22ms, 不需要 Vivado 的默认 1000ns.
module audio_tb;

    reg clk = 1'b0;
    always #5 clk = ~clk;          // 100MHz

    reg         reset = 1'b1;
    reg         wr_ctrl = 1'b0;
    reg         wr_step0 = 1'b0;
    reg         wr_step1 = 1'b0;
    reg  [31:0] wdata = 32'd0;
    wire [31:0] status;
    wire        pwm;
    wire        sd;

    integer errors = 0;

    sys_audio #(.SINE_FILE("sine256.hex")) dut (
        .clk      (clk),
        .reset    (reset),
        .wr_ctrl  (wr_ctrl),
        .wr_step0 (wr_step0),
        .wr_step1 (wr_step1),
        .wdata    (wdata),
        .status   (status),
        .pwm      (pwm),
        .sd       (sd)
    );

    wire phase_msb = dut.phase0[31];

    // 统计采样使能, 用来检查 48kHz
    integer tick_cnt = 0;
    always @(posedge clk)
        if (dut.sample_tick)
            tick_cnt <= tick_cnt + 1;

    // ------------------------------------------------------------------
    // 激励
    // ------------------------------------------------------------------

    task wr_ctrl_v;
        input [31:0] v;
        begin
            @(negedge clk);
            wr_ctrl = 1'b1;
            wdata   = v;
            repeat (4) @(posedge clk);
            @(negedge clk);
            wr_ctrl = 1'b0;
        end
    endtask

    task wr_step0_v;
        input [31:0] v;
        begin
            @(negedge clk);
            wr_step0 = 1'b1;
            wdata    = v;
            repeat (4) @(posedge clk);
            @(negedge clk);
            wr_step0 = 1'b0;
        end
    endtask

    task wr_step1_v;
        input [31:0] v;
        begin
            @(negedge clk);
            wr_step1 = 1'b1;
            wdata    = v;
            repeat (4) @(posedge clk);
            @(negedge clk);
            wr_step1 = 1'b0;
        end
    endtask

    // 数 n 个时钟, 检查 pwm 一直是高阻
    task expect_z;
        input integer n;
        input [255:0] name;
        integer k;
        integer bad;
        begin
            bad = 0;
            for (k = 0; k < n; k = k + 1) begin
                @(posedge clk);
                if (pwm !== 1'bz)
                    bad = bad + 1;
            end
            if (bad != 0) begin
                errors = errors + 1;
                $display("MISMATCH %0s: %0d/%0d 个时钟不是高阻", name, bad, n);
            end
        end
    endtask

    // 等相位最高位的 n 个周期, 返回平均周期
    task measure_tone;
        input integer n;
        output real period_ns;
        integer k;
        time t0, t1;
        begin
            @(posedge phase_msb);
            t0 = $time;
            for (k = 0; k < n; k = k + 1)
                @(posedge phase_msb);
            t1 = $time;
            period_ns = (t1 - t0) / (n * 1.0);
        end
    endtask

    // 从一个 PWM 下降沿开始数 256 个时钟, 检查载波周期和低电平个数
    task measure_pwm;
        output real period_ns;
        output integer low_clocks;
        integer k;
        time t0, t1;
        begin
            @(negedge pwm);
            t0 = $time;
            low_clocks = 0;
            for (k = 0; k < 256; k = k + 1) begin
                @(posedge clk);
                if (pwm === 1'b0)
                    low_clocks = low_clocks + 1;
            end
            t1 = $time;
            period_ns = t1 - t0;
        end
    endtask

    // ------------------------------------------------------------------
    // 测试流程
    // ------------------------------------------------------------------

    real    period;
    integer low;
    integer ticks;
    real    expect_ns;

    initial begin
        $dumpfile("audio_tb.vcd");
        $dumpvars(1, audio_tb);

        // 复位: 全高阻, 放大器使能
        repeat (10) @(posedge clk);
        expect_z(2000, "reset muted");
        if (sd !== 1'b1) begin
            errors = errors + 1;
            $display("MISMATCH sd: reset 后 AUD_SD=%b, 期望 1", sd);
        end
        if (dut.vol !== 8'd32) begin
            errors = errors + 1;
            $display("MISMATCH vol: reset 后音量=%0d, 期望 32", dut.vol);
        end

        reset = 1'b0;
        repeat (10) @(posedge clk);

        // 48kHz: 2ms 理论 96 个采样点
        tick_cnt = 0;
        #2_000_000;
        ticks = tick_cnt;
        if ((ticks < 95) || (ticks > 97)) begin
            errors = errors + 1;
            $display("MISMATCH sample: 2ms 内 %0d 个采样点, 期望 96", ticks);
        end

        // A4: step = 440 * 2^32 / 48000 ≈ 39370534, 取 440*89478
        wr_step0_v(32'd39370320);
        wr_ctrl_v({16'd0, 8'd180, 5'd0, 1'b0, 1'b1, 1'b1});   // 音量 180, 使能, 通道 0

        if (dut.step0 !== 32'd39370320) begin
            errors = errors + 1;
            $display("MISMATCH step0: %0d", dut.step0);
        end

        // 包络 255 个采样点约 5.31ms, 等 6ms
        #6_000_000;
        if (dut.env0 !== 8'hFF) begin
            errors = errors + 1;
            $display("MISMATCH env0 attack: %0d, 期望 255", dut.env0);
        end

        // 440Hz 周期 2.2727ms, 测 10 个周期约 22.7ms
        measure_tone(10, period);
        expect_ns = 1_000_000_000.0 / 440.0;
        if ((period < expect_ns * 0.998) || (period > expect_ns * 1.002)) begin
            errors = errors + 1;
            $display("MISMATCH tone: 周期 %0.1f ns, 期望 %0.1f ns", period, expect_ns);
        end

        // 关闭门控, 等包络回到 0
        wr_ctrl_v({16'd0, 8'd180, 5'd0, 1'b0, 1'b0, 1'b1});
        #6_000_000;
        if (dut.env0 !== 8'd0) begin
            errors = errors + 1;
            $display("MISMATCH env0 release: %0d, 期望 0", dut.env0);
        end

        // 中点: 8 位 PWM 载波 100MHz/256 = 390.625kHz, 周期 2560ns
        measure_pwm(period, low);
        if ((period < 2550.0) || (period > 2570.0)) begin
            errors = errors + 1;
            $display("MISMATCH pwm: 载波周期 %0.1f ns, 期望 2560 ns", period);
        end
        if ((low < 126) || (low > 130)) begin
            errors = errors + 1;
            $display("MISMATCH pwm: 中点低电平 %0d/256, 期望 128", low);
        end

        // 双通道: 通道 1 也打开, 两路增益减半, 输出仍然是 0 或 z
        wr_step1_v(32'd46796994);                 // 523Hz
        wr_ctrl_v({16'd0, 8'd255, 5'd0, 1'b1, 1'b1, 1'b1});
        #6_000_000;
        if (dut.env0 !== 8'hFF || dut.env1 !== 8'hFF) begin
            errors = errors + 1;
            $display("MISMATCH env dual: env0=%0d env1=%0d, 期望 255/255",
                     dut.env0, dut.env1);
        end

        // 关闭音频: 回到全高阻
        wr_ctrl_v(32'd0);
        expect_z(2000, "disabled muted");

        if (errors == 0)
            $display("TEST PASSED");
        else
            $display("TEST FAILED: %0d errors", errors);

        $display("[%0t] 仿真结束", $time);
        $finish;
    end

    initial begin
        #80_000_000;
        $display("TEST FAILED: timeout");
        $finish;
    end

endmodule
