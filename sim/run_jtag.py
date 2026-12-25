#!/usr/bin/env python3
from msim_helper import execute_tb

WAVES = [
    ("JTAG_TAP", ["tb_jtag_master/dut/u_vj/ir_in", "tb_jtag_master/dut/u_vj/tdi",
                  "tb_jtag_master/dut/u_vj/virtual_state_uir",
                  "tb_jtag_master/dut/u_vj/virtual_state_udr"]),
    ("Control_Bus", ["tb_jtag_master/cpu_run", "tb_jtag_master/m_valid", "tb_jtag_master/m_ready",
                     "tb_jtag_master/m_addr", "tb_jtag_master/m_wdata", "tb_jtag_master/m_wstrb"]),
]

if __name__ == "__main__":
    execute_tb("tb_jtag_master", ["jtag_master.sv"], ["tb_jtag_master.sv"], WAVES)
