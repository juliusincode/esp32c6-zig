//! Zig panic handler. In the app root: `pub const panic = c6.panic;`
const std = @import("std");
const console = @import("console.zig");
const system = @import("system.zig");

var panicking = false;

fn handler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    if (panicking) system.halt(); // panic inside panic: give up quietly
    panicking = true;
    console.print("\n*** PANIC: {s}\n", .{msg});
    if (first_trace_addr) |a| console.print("    at 0x{x:0>8}\n", .{a});
    console.print("c6: halted\n", .{});
    system.halt();
}

pub const panic = std.debug.FullPanic(handler);
