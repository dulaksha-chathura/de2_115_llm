# Simulation & Verification Suite (`sim/`)

Self-checking ModelSim / QuestaSim RTL testbenches for the DE2-115 LLM Accelerator.

| File | Purpose |
|---|---|
| `msim_helper.py` | ModelSim launcher and waveform builder |
| `altera_stubs.sv` | Behavioral models of `altpll`, `sld_virtual_jtag`, `dcfifo` |
| `sdram_model.sv` | Behavioral 16-bit SDR SDRAM chip |
| `tb_sdram_ctrl.sv`, `run_sdram.py` | SDRAM controller test |
| `tb_llm_accel.sv`, `run_accel.py` | Accelerator test |
| `tb_attn_dot.sv`, `run_attn.py` | Attention test |
| `tb_jtag_master.sv`, `run_jtag.py` | JTAG master test |
| `tb_system_top.sv`, `run_system.py` | Full-system test |

Run from `sim/`, for example `python run_sdram.py`. Add `--gui` for waveforms.
Check the console for `PASS` or `FAIL`.
