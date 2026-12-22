MEMORY { ram : ORIGIN = 0, LENGTH = 32K }
SECTIONS {
  .text : { *(.init) *(.text*) *(.rodata*) *(.srodata*) } > ram
  .data : { *(.data*) *(.sdata*) } > ram
  .bss  : { . = ALIGN(4); _bss = .; *(.sbss*) *(.bss*) *(COMMON) . = ALIGN(4); _ebss = .; } > ram
  ASSERT(_ebss < 0x6800, "leave room for the stack")
}
