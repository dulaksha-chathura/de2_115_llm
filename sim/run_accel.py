#!/usr/bin/env python3
from msim_helper import execute_tb

WAVES = [
    ("Control_Regs", ["tb_llm_accel/dut/busy", "tb_llm_accel/dut/bank", "tb_llm_accel/dut/k",
                      "tb_llm_accel/dut/ow", "tb_llm_accel/dut/rows"]),
    ("MAC_Pipeline", ["tb_llm_accel/acc_bvalid", "tb_llm_accel/bdata", "tb_llm_accel/dut/xq",
                      "tb_llm_accel/dut/acc", "tb_llm_accel/dut/sum", "tb_llm_accel/dut/owe"]),
]

if __name__ == "__main__":
    execute_tb("tb_llm_accel", ["llm_accel.sv"], ["tb_llm_accel.sv"], WAVES)
