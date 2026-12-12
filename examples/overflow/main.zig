//! A task overruns its stack. The canary must catch it when the task yields,
//! and the panic handler must report which task did it.
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

// One buffer, so the layout is guaranteed (Zig may reorder fields of a plain
// struct!): the lower 2 KiB is guard memory that soaks up the overrun, the
// upper part is the victim's stack.
const guard = 2048;
var buf: [guard + sched.min_stack]u8 align(16) = undefined;
var task: sched.Task = undefined;

fn smash(_: ?*anyopaque) void {
    c6.print("smash: overrunning my stack\n", .{});
    var big: [sched.min_stack + 512]u8 = undefined;
    @memset(&big, 0x42);
    @import("std").mem.doNotOptimizeAway(&big);
    sched.yield(); // dispatcher inspects the canary when we switch out
    c6.print("UNREACHABLE after overflow\n", .{});
}

pub fn main() void {
    sched.spawn(&task, @alignCast(buf[guard..]), smash, null, "smasher") catch unreachable;
    sched.run();
    c6.print("UNREACHABLE run returned\n", .{});
}
