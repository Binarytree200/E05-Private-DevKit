ENTRY(e05_boot_entry)
SECTIONS {
 . = 0x1036e0;
 .text : { KEEP(*(.text.entry)) *(.text*) *(.rodata*) }
 .data : { *(.data*) }
 .bss : { *(.bss*) *(COMMON) }
 /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
 ASSERT(SIZEOF(.text) <= 768, "hook must finish below the original IRQ stack")
 ASSERT(SIZEOF(.data) == 0 && SIZEOF(.bss) == 0, "no runtime global storage")
}
