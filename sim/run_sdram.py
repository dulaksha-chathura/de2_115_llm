#!/usr/bin/env python3
from msim_helper import execute_tb

WAVES = [
    ("Lookahead_FSM", ["tb_sdram_ctrl/dut/state", "tb_sdram_ctrl/dut/row_open",
                       "tb_sdram_ctrl/dut/row_hit", "tb_sdram_ctrl/has_next",
                       "tb_sdram_ctrl/dut/next_piped"]),
    ("Data_Bus", ["tb_sdram_ctrl/valid", "tb_sdram_ctrl/ack", "tb_sdram_ctrl/addr",
                  "tb_sdram_ctrl/rdata", "tb_sdram_ctrl/dram_dq"]),
]

if __name__ == "__main__":
    execute_tb("tb_sdram_ctrl", ["sdram_ctrl.sv"], ["sdram_model.sv", "tb_sdram_ctrl.sv"], WAVES)
