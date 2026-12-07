set here [file dirname [file normalize [info script]]]
create_project VGA_Cuadrado $here -part xc7a35tcpg236-1 -force
add_files -fileset sources_1 [file join $here basys3_vga_square.sv]
add_files -fileset constrs_1 [file join $here basys3.xdc]
set_property top basys3_vga_square [get_filesets sources_1]
update_compile_order -fileset sources_1
close_project
