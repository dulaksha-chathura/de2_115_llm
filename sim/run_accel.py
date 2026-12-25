#!/usr/bin/env python3
from msim_helper import execute_tb

WAVES = [
    ("Accel_FSM", ["tb_llm_accel/dut/state", "tb_llm_accel/dut/k", "tb_llm_accel/dut/row",
                   "tb_llm_accel/m_has_next", "tb_llm_accel/m_next_addr"]),
    ("MAC_Unit", ["tb_llm_accel/m_rdata", "tb_llm_accel/dut/xq", "tb_llm_accel/dut/acc"]),
]

if __name__ == "__main__":
    execute_tb("tb_llm_accel", ["llm_accel.sv"], ["tb_llm_accel.sv"], WAVES)
