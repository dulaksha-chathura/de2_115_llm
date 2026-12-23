# DE2-115 LLM Accelerator — Demo Run Guide

## 1. Program the FPGA (One Time)
Open Quartus Prime Programmer and flash:
`quartus/output_files/de2_115_llm.sof`

---

## 2. Run `stories260K` (`model.bin` + `tok512.bin`)

### Hardware Accelerator Mode (`256` steps)
```powershell
cd E:\de2_115_llm\host
python run.py gen --model model.bin --tokenizer tok512.bin --mode accel --steps 256 --prompt "Once upon a time"
```

### CPU vs. Accelerator Bit-Exact Comparison (`256` steps)
```powershell
cd E:\de2_115_llm\host
python run.py gen --model model.bin --tokenizer tok512.bin --mode compare --steps 256 --prompt "Once upon a time"
```

---

## 3. Run `stories42M` (`model_42m.bin` + `tokenizer_42m.bin`)

### First Upload & Run (`256` steps)
```powershell
cd E:\de2_115_llm\host
python run.py gen --model model_42m.bin --tokenizer tokenizer_42m.bin --mode accel --steps 256 --prompt "Once upon a time"
```

### Subsequent Fast Runs (`--no-upload`, `256` steps — while board stays powered on)
```powershell
cd E:\de2_115_llm\host
python run.py gen --model model_42m.bin --tokenizer tokenizer_42m.bin --mode accel --steps 256 --prompt "Once upon a time" --no-upload
```

---

## 4. Custom Prompts & Step Sizes
Replace `--prompt` and `--steps` (`stories260K` supports up to `512` steps; `stories42M` supports up to `256` steps):
```powershell
cd E:\de2_115_llm\host
python run.py gen --model model_42m.bin --tokenizer tokenizer_42m.bin --mode accel --steps 256 --prompt "Once upon a time"
```

---

## 5. SDRAM Memory Test
```powershell
cd E:\de2_115_llm\host
python run.py memtest
```
__________________________________________________________________________________________________________


# stories260K on DE2-115 (no Platform Designer needed)

    rtl/      top level + PLL, SDRAM controller, JTAG master, accelerator, PicoRV32
    quartus/  project, pins, timing
    fw/       bare-metal fixed-point inference (firmware.bin is prebuilt)
    host/     export.py, run.py, server.tcl
    sim/      ref_test.py (accuracy), run_sim.py (full-system simulation)

## Steps
1. Unzip to a path without spaces. Open quartus/de2_115_llm.qpf, Processing > Start Compilation.
   Compare pins with the DE2_115 .qsf on your System CD before programming.
2. Tools > Programmer > USB-Blaster > output_files/de2_115_llm.sof > Start. Then close the Programmer.
   LEDR0 blinks, LEDR1 (PLL locked) is on. KEY0 resets.
3. Install Python 3 and numpy. In a terminal in host/ :
       set QUARTUS_STP=<your quartus folder>\bin64\quartus_stp.exe
       python run.py memtest            (all five lines must say OK)
4. Download stories260K.bin and tok512.bin into host/ from
   https://huggingface.co/karpathy/tinyllamas/tree/main/stories260K
       python export.py stories260K.bin
5. python run.py gen --mode cpu         (Milestone 4: baseline)
   python run.py gen --mode accel       (Milestone 5)
   python run.py gen --mode compare     (both, with speedup and bus-traffic reduction)
   python run.py gen --mode switch      (SW0 down = CPU, up = accelerator; read at each run)

## Changing firmware
Edit fw/llm.c, then `sh build.sh` (xPack on Windows: CROSS=riscv-none-elf-). run.py loads it over
JTAG, so Quartus does not need recompiling.

## Design notes for your report
- Differences from the roadmap: sld_virtual_jtag replaces the JTAG-to-Avalon bridge, a simple
  valid/ready bus replaces Avalon, and llm.c replaces runq.c (integer-only, its own model format).
- The accelerator streams W from SDRAM one word at a time (4 MACs per word) and keeps x in on-chip RAM.
  It does not burst. The CPU still quantizes x and rescales the results.
- Only matmul is accelerated, so total speedup is much smaller than matmul speedup (Amdahl):
  attention, softmax and normalisation stay on the CPU.
- Possible improvements: SDRAM bursts, more MAC lanes, accelerating the attention dot products.

## Address map
0x00000000 32 KB RAM | 0x08000000 model | 0x08200000 mailbox | 0x09000000 KV cache
0x0A000000 scratch | 0x10000000 accelerator | 0x20000000 LEDs, SW, bus counters
