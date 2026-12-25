#!/usr/bin/env python3
from msim_helper import execute_tb

WAVES = [
    ("Top_Status", ["tb_system_top/dut_top/clk", "tb_system_top/dut_top/rst",
                    "tb_system_top/dut_top/cpu_run", "tb_system_top/dut_top/trap",
                    "tb_system_top/ledr"]),
    ("System_Bus", ["tb_system_top/dut_top/bs", "tb_system_top/dut_top/a",
                    "tb_system_top/dut_top/wd", "tb_system_top/dut_top/rd",
                    "tb_system_top/dut_top/ack"]),
]

if __name__ == "__main__":
    execute_tb("tb_system_top",
               ["sdram_ctrl.sv", "llm_accel.sv", "jtag_master.sv", "picorv32.v", "de2_115_llm.sv"],
               ["sdram_model.sv", "tb_system_top.sv"], WAVES)
