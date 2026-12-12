const std = @import("std");
const c6 = @import("c6");

comptime {
    _ = c6;
}
pub const panic = c6.panic;

var zero: usize = 0;

pub fn main() void {
    @setRuntimeSafety(true); // ReleaseSmall strips safety checks by default
    c6.print("about to trip over a Zig safety check\n", .{});
    const idx: usize = 7 + zero;
    var arr = [_]u8{ 1, 2, 3 };
    arr[idx % 4 + 3 - zero] = 9; // index 3..6 into [3]u8 -> panic
    c6.print("UNREACHABLE {d}\n", .{arr[0]});
}
