# ----------------------------------------------------------------------
# 非工程模式一键构建: 综合 → 实现 → 出比特流
#
# 用法 (在任意目录执行, 建议把输出目录放在仓库外):
#   vivado -mode batch -nojournal -nolog -source board_build.tcl \
#          -tclargs <源码目录> <输出目录>
#
# 例:
#   vivado -mode batch -nojournal -nolog -source board_build.tcl \
#          -tclargs D:\Code\dlcoT\lab12\exp1_system D:\Code\vivado\lab12_batch
#
# 源码目录里要有 8 个 RTL、sys_top.xdc 和 main.hex / main_d.hex /
# vga_font.txt / sine256.hex / bunny_vtx.hex / bunny_tri.hex / tex_atlas.hex. 七个数据
# 文件会复制到输出目录, 这样 $readmemh 的相对路径在输出目录里就能找到,
# 不用改顶层参数.
# ----------------------------------------------------------------------
set src [lindex $argv 0]
set out [lindex $argv 1]

if {$src eq "" || $out eq ""} {
    puts "usage: vivado -mode batch -source board_build.tcl -tclargs <src dir> <out dir>"
    exit 1
}

set src [file normalize $src]
set out [file normalize $out]
puts "SOURCE = $src"
puts "OUTPUT = $out"

file mkdir $out
cd $out

foreach f {main.hex main_d.hex vga_font.txt sine256.hex bunny_vtx.hex bunny_tri.hex tex_atlas.hex} {
    if {![file exists $src/$f]} {
        puts "ERROR: missing $src/$f"
        exit 1
    }
    file copy -force $src/$f $out/$f
}
file mkdir $out/.Xil
cd $out

read_verilog [list $src/sys_top.v      $src/rv32ip.v   $src/sys_bus.v \
                   $src/sys_video.v    $src/sys_keyboard.v \
                   $src/sys_serial.v   $src/sys_audio.v  $src/sys_gpu.v]
read_xdc $src/sys_top.xdc

synth_design -top sys_top -part xc7a100tcsg324-1
opt_design
place_design -directive ExtraTimingOpt
phys_opt_design
route_design -directive Explore
phys_opt_design

report_timing_summary -file $out/timing.rpt
report_timing -max_paths 30 -file $out/timing_paths.rpt
report_utilization    -file $out/util.rpt
report_drc            -file $out/drc.rpt
puts "----- timing summary -----"
report_timing_summary -max_paths 1 -delay_type min_max

write_checkpoint -force $out/sys_top_routed.dcp
write_bitstream -force $out/sys_top.bit
puts "BITSTREAM = $out/sys_top.bit"
