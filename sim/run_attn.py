#!/usr/bin/env python3
from msim_helper import execute_tb

WAVES = [
    ("Attn_FSM", ["tb_attn_dot/dut/state", "tb_attn_dot/dut/attv", "tb_attn_dot/dut/row",
                  "tb_attn_dot/dut/elem", "tb_attn_dot/dut/r_ptr"]),
    ("DSP_Math", ["tb_attn_dot/dut/opa", "tb_attn_dot/dut/opb", "tb_attn_dot/dut/prod",
                  "tb_attn_dot/dut/acc", "tb_attn_dot/dut/sres"]),
]

if __name__ == "__main__":
    execute_tb("tb_attn_dot", ["llm_accel.sv"], ["tb_attn_dot.sv"], WAVES)
