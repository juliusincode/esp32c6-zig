//! Reset entry. The ROM bootloader loads our image and jumps to `_start`
//! with the CPU in M-mode, interrupts off, stack in ROM scratch RAM.
const std = @import("std");
const app = @import("root");
const console = @import("console.zig");
const system = @import("system.zig");
const trap = @import("trap.zig");
const pmp = @import("pmp.zig");
const intr = @import("intr.zig");
const time = @import("time.zig");
const wdt = @import("wdt.zig");

extern var __bss_start: u8;
extern var __bss_end: u8;

export fn _start() linksection(".text.init") callconv(.naked) noreturn {
    asm volatile (
        \\ .option push
        \\ .option norelax
        \\ la gp, __global_pointer$
        \\ .option pop
        \\ la sp, __stack_top
        \\ call _zigStart
    );
}

export fn _zigStart() noreturn {
    // The ROM already copied .text/.rodata/.data; only .bss needs zeroing.
    const bss_len = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    const bss: [*]u8 = @ptrCast(&__bss_start);
    @memset(bss[0..bss_len], 0);

    _ = system.irqDisable(); // the ROM hands over with mstatus.MIE = 1
    trap.install();
    pmp.protectImage();
    wdt.disableAll();
    intr.init();
    time.init();

    const ret = app.main();
    if (@typeInfo(@TypeOf(ret)) == .error_union) {
        ret catch |e| console.print("\nc6: main returned error.{s}\n", .{@errorName(e)});
    }
    console.print("c6: main returned, halting\n", .{});
    system.halt();
}
