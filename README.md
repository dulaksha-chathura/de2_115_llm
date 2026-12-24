# DE2-115 LLM Accelerator (`stories260K` & `stories42M` — No Platform Designer Needed)

Hardware-accelerated Llama 2 inference on the **Terasic DE2-115 (Cyclone IV EP4CE115)** at **100 MHz**, featuring a bare-metal **PicoRV32 (`RV32IM`)** processor, a **200 MB/s single-burst SDRAM controller** (`DQ[15:0]`), a **double-buffered 4-way INT8 Tensor Core engine (`llm_accel`)**, a **streaming hardware attention unit (`attn_dot`)**, and **128 KB of On-Chip Shared Memory (`SMEM`)** with **100% bit-exact Q16.16 precision** (`Bit-exact check: PASS`).

---

## Repository Structure

```text
rtl/      Top level + PLL, 200 MB/s burst SDRAM controller, JTAG master, llm_accel + attn_dot, PicoRV32
quartus/  Quartus Prime project, pin assignments, and timing constraints (de2_115_llm.sof is prebuilt)
fw/       Bare-metal fixed-point inference in C (firmware.bin is prebuilt)
host/     export.py, run.py, server.tcl, plus prebuilt demo models & tokenizers
sim/      ref_test.py (accuracy verification), run_sim.py (full-system simulation)
```

---

## 1. Quick Demo Run Guide (Zero Compilation Required)

### Step A: Program the FPGA (One Time)
Open **Quartus Prime Programmer** (`Tools > Programmer > USB-Blaster`), select **`quartus/output_files/de2_115_llm.sof`**, and click **Start** (then close the Programmer window so `quartus_stp` can lock the JTAG cable).
- `LEDR0` blinks (100 MHz heartbeat), `LEDR1` is solid ON (`PLL locked`), `KEY0` resets, and `SW0` selects CPU (`0`) vs. Accelerator (`1`) when using `--mode switch`.

### Step B: Run `stories260K` (`model.bin` + `tok512.bin`)
* **Hardware Accelerator Mode (`256` steps):**
  ```powershell
  cd E:\de2_115_llm\host
  python run.py gen --model model.bin --tokenizer tok512.bin --mode accel --steps 256 --prompt "Once upon a time"
  ```
* **CPU vs. Accelerator Bit-Exact Comparison (`256` steps):**
  ```powershell
  cd E:\de2_115_llm\host
  python run.py gen --model model.bin --tokenizer tok512.bin --mode compare --steps 256 --prompt "Once upon a time"
  ```

### Step C: Run `stories42M` (`model_42m.bin` + `tokenizer_42m.bin`)
* **First Upload & Run (`256` steps, uploads at ~265 KB/s):**
  ```powershell
  cd E:\de2_115_llm\host
  python run.py gen --model model_42m.bin --tokenizer tokenizer_42m.bin --mode accel --steps 256 --prompt "Once upon a time"
  ```
* **Subsequent Fast Runs (`--no-upload`, `256` steps — while board stays powered on):**
  ```powershell
  cd E:\de2_115_llm\host
  python run.py gen --model model_42m.bin --tokenizer tokenizer_42m.bin --mode accel --steps 256 --prompt "Once upon a time" --no-upload
  ```

### Step D: Custom Prompts, Step Sizes & SDRAM Health Check
* **Custom Prompts & Step Sizes** (`stories260K` supports up to `512` steps; `stories42M` supports up to `256` steps):
  ```powershell
  cd E:\de2_115_llm\host
  python run.py gen --model model_42m.bin --tokenizer tokenizer_42m.bin --mode accel --steps 256 --prompt "Once upon a time"
  ```
* **SDRAM Memory Test** (all 6 lines must print `OK`):
  ```powershell
  cd E:\de2_115_llm\host
  python run.py memtest
  ```

---

## 2. Full Setup & Rebuilding From Scratch (Optional)

1. **FPGA Synthesis:** Open `quartus/de2_115_llm.qpf` in Quartus Prime (path without spaces) and run **Processing > Start Compilation**.
2. **Host Environment:** Install Python 3 and `numpy`. If `quartus_stp` is not on your system `PATH`, set:
   ```powershell
   \$env:QUARTUS_STP = "C:\intelFPGA_lite\23.1std\quartus\bin64\quartus_stp.exe"
   ```
3. **Exporting Custom Llama2.c Models (`export.py`):**
   * Download `stories260K.bin` and `tok512.bin` from [karpathy/tinyllamas](https://huggingface.co/karpathy/tinyllamas/tree/main/stories260K) (or any `llama2.c` float `.bin` checkpoint):
     ```powershell
     cd E:\de2_115_llm\host
     python export.py stories260K.bin model.bin
     python export.py stories42M.bin model_42m.bin
     ```
4. **Recompiling Bare-Metal RISC-V Firmware (`fw/llm.c`):**
   ```powershell
   cd E:\de2_115_llm\fw
   \$GCC = "E:\riscv-gcc\xpack-riscv-none-elf-gcc-15.2.0-1-win32-x64\xpack-riscv-none-elf-gcc-15.2.0-1\bin"
   & "\$GCC\riscv-none-elf-gcc.exe" -march=rv32im -mabi=ilp32 -O2 -ffreestanding -nostdlib -T link.ld start.S llm.c -lgcc -o firmware.elf
   & "\$GCC\riscv-none-elf-objcopy.exe" -O binary firmware.elf firmware.bin
   ```
   *(Note: `run.py` uploads `firmware.bin` over JTAG automatically unless `--no-upload` is passed.)*

---

## 3. Architecture & Design Notes

- **Custom Lightweight SoC (No Platform Designer):** Uses `sld_virtual_jtag` + `jtag_master` (with 64 KB burst transfers) and a zero-bubble valid/ready system bus instead of Avalon/Nios II, paired with bare-metal integer-only `llm.c` (`RV32IM`).
- **200 MB/s Burst SDRAM Controller (`sdram_ctrl.sv`):** Drives the lower 16-bit SDRAM chip (`DQ[15:0]`, 64 MB usable) at 100 MHz (`CL=2`), streaming full weight matrices and KV-cache rows as single uninterrupted bursts at **1 word per 2 clocks (200 MB/s peak)** while keeping rows open across page hits.
- **Double-Buffered Matrix Engine (`llm_accel.sv`):** Computes 4 INT8×INT8 MACs per cycle directly from dedicated on-chip `ACC_XBUF` (`0x1000_4000`) into dual-bank `ACC_OBUF` (`0x1000_8000` / `0x1000_A000`), allowing PicoRV32 to rescale bank `0` in parallel while the next matrix streams into bank `1`.
- **Streaming Hardware Attention Unit (`attn_dot`):** Offloads `Q·K^T` and `Att·V` dot products directly over the SDRAM burst port, eliminating >99% of CPU external SDRAM traffic while preserving bit-exact 32-bit Q16.16 accuracy (`Bit-exact check: PASS`).
- **128 KB On-Chip Shared Memory (`SMEM`):** Keeps active transformer vectors (`x`, `xn`, `q`, `k`, `v`, `o`, `h1`, `h_gate`, `att`) and lookup tables (`exp`, `RMSNorm` weights) on-chip to minimize off-chip memory movement.

---

## 4. Hardware Address Map

| Address Range | Size | Target / Function |
| :--- | :--- | :--- |
| `0x0000_0000` – `0x0000_7FFF` | 32 KB | CPU Block RAM (Instructions `.text`, `.data`, `.bss`, and Stack) |
| `0x0002_0000` – `0x0003_FFFF` | 128 KB | On-Chip Shared Memory (`SMEM`: activations & cached lookup tables) |
| `0x0800_0000` – `0x0BEF_FFFF` | 63 MB | External SDRAM: Model weights (`0x0800_0000`) + dynamic 32-bit KV cache below mailbox |
| `0x0BF0_0000` – `0x0BFF_FFFF` | 1 MB | External SDRAM: Host ↔ PicoRV32 Mailbox (`MB_PROF`, `MB_PROMPT`, `MB_OUT`) |
| `0x1000_0000` – `0x1000_FFFF` | 64 KB | Matrix Engine (`0x1000_0000` regs, `0x1000_4000` `XBUF`, `0x1000_8000` dual-bank `OBUF`) |
| `0x2000_0000` – `0x2000_001F` | 32 B | GPIO & Performance Counters (`LEDR`, `SW0`, CPU/DMA SDRAM access counters, capability ID) |
| `0x3000_0000` – `0x3000_7FFF` | 32 KB | Streaming Hardware Attention Unit (`0x3000_0000` regs, `0x3000_4000` `DOTV` vector buffer) |
