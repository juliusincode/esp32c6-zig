const std = @import("std");
const c6 = @import("c6");

comptime {
    _ = c6;
}
pub const panic = c6.panic;
pub const std_options: std.Options = .{ .logFn = c6.log.logFn };

// `export` = externally visible, so the optimizer cannot constant-fold them away.
export var data_probe: u32 = 0x1234_5678; // .data: loaded by the ROM from the image
export var bss_probe: [16]u32 = @splat(0); // zero-init => .bss; the ROM does not load it, _start must clear it

// .noinit survives the deliberate restart below (never cleared, never loaded).
export var restart_magic: u32 linksection(".noinit") = undefined;

pub fn main() void {
    if (restart_magic != 0xB007_B007) {
        // 1st boot: dirty the .bss, then re-enter the reset vector. A correct
        // _start must hand us a zeroed .bss again on the 2nd pass.
        restart_magic = 0xB007_B007;
        @memset(&bss_probe, 0xAAAA_AAAA);
        c6.print("dirtied bss, restarting runtime...\n", .{});
        asm volatile (
            \\ la t0, _start
            \\ jr t0
        );
        unreachable;
    }
    c6.print("Hello from Zig on ESP32-C6!\n", .{});
    c6.print("data={x} bss_clear={}\n", .{ data_probe, std.mem.allEqual(u32, &bss_probe, 0) });
    std.log.info("log works: {d} + {d} = {d}", .{ 2, 40, 42 });
    std.log.scoped(.demo).warn("scoped log, 0x{X}", .{@as(u32, 0xC0FFEE)});
    c6.print("HELLO DONE\n", .{});
}
