//! The task drops its sp below its stack and then merely *spins*: no store
//! reaches the guard memory, only the periodic interrupt can notice. The
//! scheduler's sp check (running on the trap stack) must report it.
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const guard = 2048; // soaks up anything the victim's frame touches
var buf: [guard + sched.min_stack]u8 align(16) = undefined;
var task: sched.Task = undefined;

fn tick() void {}

fn victim(_: ?*anyopaque) void {
    var big: [sched.min_stack + 512]u8 = undefined; // frame bigger than the whole stack
    std.mem.doNotOptimizeAway(&big);
    c6.time.alarm0.startPeriodic(@intCast(c6.time.ticks_per_us * 500), &tick) catch unreachable;
    var spin: u32 = 0;
    while (spin < 100_000_000) : (spin += 1) std.mem.doNotOptimizeAway(spin);
    c6.print("UNREACHABLE spun to the end\n", .{});
}

pub fn main() void {
    sched.spawn(&task, @alignCast(buf[guard..]), victim, null, "victim") catch unreachable;
    sched.run();
    c6.print("UNREACHABLE run returned\n", .{});
}
