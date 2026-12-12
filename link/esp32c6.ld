/* ESP32-C6 bare-metal, everything in HP SRAM (loaded by the ROM from flash @0x0) */
ENTRY(_start)

MEMORY
{
    /* HP SRAM: 0x4080_0000..0x4087_FFFF. Upper part is ROM scratch (IDF keeps ~72K) */
    RAM (rwx) : ORIGIN = 0x40800000, LENGTH = 0x60000
}

SECTIONS
{
    .text : ALIGN(4)
    {
        __rx_start = .;
        KEEP(*(.text.init))
        KEEP(*(.text.vectors))   /* 256-byte aligned by its own .balign */
        *(.text .text.*)
    } > RAM

    .rodata : ALIGN(4)
    {
        *(.srodata .srodata.*)
        *(.rodata .rodata.*)
    } > RAM

    /* code + constants end here: the PMP makes [__rx_start, __rx_end) read/execute-only */
    __rx_end = ALIGN(4);

    .data : ALIGN(4)
    {
        *(.sdata .sdata.*)
        *(.data .data.*)
    } > RAM

    .bss (NOLOAD) : ALIGN(4)
    {
        __bss_start = .;
        *(.sbss .sbss.*)
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
        __bss_end = .;
    } > RAM

    /* dedicated stack for all traps (exceptions + interrupts), see src/trap.zig */
    .trap_stack (NOLOAD) : ALIGN(16)
    {
        __trap_stack_bottom = .;
        . += 3072;
        __trap_stack_top = .;
    } > RAM

    /* survives a soft restart of the runtime (jump to _start); never cleared, never loaded */
    .noinit (NOLOAD) : ALIGN(4)
    {
        *(.noinit .noinit.*)
    } > RAM

    __global_pointer$ = ADDR(.data) + 0x800;
    __stack_top = ORIGIN(RAM) + LENGTH(RAM);

    /DISCARD/ : { *(.eh_frame*) *(.riscv.attributes) *(.comment) }
}
