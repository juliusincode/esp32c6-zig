//! The scenario that used to be fatal: a task on a plain (unguarded) stack overruns it by 2x.
//! Everything below the stack is writable RAM, so .data/.bss are trampled, but the overrun now
//! stops with an access fault when it reaches the read-only code/constants, and the handler
//! (which lives in that protected region) is still intact to report it.
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

var task: sched.Task = undefined;
var stack: [2048]u8 align(16) = undefined;

noinline fn deep(depth: u32) u32 {
    var buf: [512]u8 = undefined;
    @memset(&buf, @truncate(depth));
    std.mem.doNotOptimizeAway(&buf);
    if (depth == 0) return buf[0];
    return deep(depth - 1) +% buf[depth % 512];
}
fn job(_: ?*anyopaque) void {
    c6.print("job: 8 x 512 B of frames on a 2 KiB stack\n", .{});
    const r = deep(8);
    c6.print("UNREACHABLE job survived {d}\n", .{r});
}
pub fn main() !void {
    try sched.spawn(&task, &stack, job, null, "job");
    sched.run();
    c6.print("UNREACHABLE run returned\n", .{});
}
