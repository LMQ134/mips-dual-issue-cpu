# create_core2.tcl —— 为双发射核(CORE2)单独建工程并综合, 不动原 project/
cd [file normalize [file join [file dirname [info script]] ..]]

set project_name thinpad_top_core2
set project_path ./project_core2
set project_part xc7a200tfbg676-2

file delete -force $project_path
create_project -force $project_name $project_path -part $project_part

add_files -scan_for_includes [glob -nocomplain ../src/soc]

set ip_files [concat \
    [glob -nocomplain ../src/soc/xilinx_ip/*/*.xci] \
    [glob -nocomplain ../src/soc/xilinx_ip/*/*.xcix]]
if {[llength $ip_files] > 0} {
    add_files -quiet $ip_files
}

add_files -fileset constrs_1 -quiet ./constraints

set ips [get_ips -quiet]
if {[llength $ips] > 0} {
    upgrade_ip -quiet $ips
}

set_property top thinpad_top [current_fileset]
set_property verilog_define {CORE2} [current_fileset]
update_compile_order -fileset sources_1

puts "INFO: CORE2 project created with [llength [get_files *.v]] verilog files"
