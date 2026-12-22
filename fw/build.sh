#!/bin/sh
# Ubuntu: gcc-riscv64-unknown-elf.  Windows xPack: set CROSS=riscv-none-elf-
CROSS=${CROSS:-riscv64-unknown-elf-}
F="-march=rv32im -mabi=ilp32"
${CROSS}gcc $F -O2 -ffreestanding -nostdlib -T link.ld start.S llm.c -lgcc -o firmware.elf &&
${CROSS}objcopy -O binary firmware.elf firmware.bin
