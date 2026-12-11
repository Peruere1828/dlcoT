# ----------------------------------------------------------------------
# 单模块综合, 用于定位 Vivado 2022.1 的 EXCEPTION_ACCESS_VIOLATION 崩在哪个模块
#
# 用法 (在放源码和 hex 的目录下执行):
#   vivado -mode batch -nojournal -nolog -source bisect_synth.tcl -tclargs <module>
#   vivado -mode batch -nojournal -nolog -source bisect_synth.tcl -tclargs <module> <sys_video 文件>
#
# 要测的模块: sys_video sys_bus sys_serial rv32ip sys_audio sys_gpu sys_top
# 第二个参数可以不填, 默认用 sys_video.v; 用来试 sys_video 的不同版本.
# 综合通过会打印 "RESULT <module> OK"; 崩溃或出错则不会有这一行.
# ----------------------------------------------------------------------
set m  [lindex $argv 0]
set sv [lindex $argv 1]
if {$m eq ""} {
    puts "usage: vivado -mode batch -source bisect_synth.tcl -tclargs <module> ?<sys_video file>?"
    exit 1
}
if {$sv eq ""} { set sv "sys_video.v" }

# 关掉多线程, 排除子进程崩溃导致父进程退出的可能
set_param general.maxThreads 1

puts "BISECT module=$m sys_video=$sv"

read_verilog [list sys_top.v rv32ip.v sys_bus.v $sv sys_keyboard.v \
                   sys_serial.v sys_audio.v sys_gpu.v]

synth_design -top $m -part xc7a100tcsg324-1 -mode out_of_context -jobs 1
puts "RESULT $m OK"
exit 0
