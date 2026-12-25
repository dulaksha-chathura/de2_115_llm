onfinish stop
configure wave -signalnamewidth 1
add wave -group {Top_Status} tb_system_top/dut_top/clk
add wave -group {Top_Status} tb_system_top/dut_top/rst
add wave -group {Top_Status} tb_system_top/dut_top/cpu_run
add wave -group {Top_Status} tb_system_top/dut_top/trap
add wave -group {Top_Status} tb_system_top/ledr
add wave -group {System_Bus} tb_system_top/dut_top/bs
add wave -group {System_Bus} tb_system_top/dut_top/a
add wave -group {System_Bus} tb_system_top/dut_top/wd
add wave -group {System_Bus} tb_system_top/dut_top/rd
add wave -group {System_Bus} tb_system_top/dut_top/ack
run -all
wave zoom full
