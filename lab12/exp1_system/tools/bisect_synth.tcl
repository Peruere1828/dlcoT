# ----------------------------------------------------------------------
# 单模块综合, 用于定位 Vivado 2022.1 的 EXCEPTION_ACCESS_VIOLATION 崩在哪个模块
#
# 用法 (可以在任意目录执行, 其余 RTL 按本脚本所在目录的上一级解析):
#   vivado -mode batch -nojournal -nolog -source bisect_synth.tcl -tclargs <module>
#   vivado -mode batch -nojournal -nolog -source bisect_synth.tcl -tclargs <module> <sys_video 文件>
#
# 要测的模块: sys_video sys_bus sys_serial rv32ip sys_audio sys_gpu sys_top
# 第二个参数可以不填, 默认用仓库里的 sys_video.v; 用来试 sys_video 的不同版本,
# 填相对路径时相对于当前工作目录.
# 综合通过会打印 "RESULT <module> OK"; 崩溃或出错则不会有这一行.
# ----------------------------------------------------------------------
set m  [lindex $argv 0]
set sv [lindex $argv 1]
if {$m eq ""} {
    puts "usage: vivado -mode batch -source bisect_synth.tcl -tclargs <module> ?<sys_video file>?"
    exit 1
}
set src [file normalize [file join [file dirname [info script]] ..]]
if {$sv eq ""} { set sv "$src/sys_video.v" }

# 关掉多线程, 排除子进程崩溃导致父进程退出的可能
set_param general.maxThreads 1

puts "BISECT module=$m sys_video=$sv"

read_verilog [list "$src/sys_top.v" "$src/rv32ip.v" "$src/sys_bus.v" $sv \
                   "$src/sys_keyboard.v" "$src/sys_serial.v" \
                   "$src/sys_audio.v" "$src/sys_gpu.v"]

synth_design -top $m -part xc7a100tcsg324-1 -mode out_of_context
puts "RESULT $m OK"
exit 0
