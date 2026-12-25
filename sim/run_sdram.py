#!/usr/bin/env python3
from msim_helper import execute_tb

WAVES = [
    ("FSM_and_Row", ["tb_sdram_ctrl/dut/state", "tb_sdram_ctrl/dut/row_open",
                     "tb_sdram_ctrl/dut/open_row", "tb_sdram_ctrl/dut/row_hit",
                     "tb_sdram_ctrl/dut/hi"]),
    ("Burst_Port", ["tb_sdram_ctrl/breq", "tb_sdram_ctrl/bgnt", "tb_sdram_ctrl/baddr",
                    "tb_sdram_ctrl/dut/left", "tb_sdram_ctrl/bvalid", "tb_sdram_ctrl/rdata"]),
    ("DRAM_Pins", ["tb_sdram_ctrl/dram_addr", "tb_sdram_ctrl/dram_ba",
                   "tb_sdram_ctrl/dram_dqm", "tb_sdram_ctrl/dram_dq"]),
]

if __name__ == "__main__":
    execute_tb("tb_sdram_ctrl", ["sdram_ctrl.sv"], ["sdram_model.sv", "tb_sdram_ctrl.sv"], WAVES)
