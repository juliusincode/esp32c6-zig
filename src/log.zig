//! std.log backend. In the app root:
//!     pub const std_options: std.Options = .{ .logFn = c6.log.logFn };
const std = @import("std");
const console = @import("console.zig");

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const lv = switch (level) {
        .err => "E",
        .warn => "W",
        .info => "I",
        .debug => "D",
    };
    const sc = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    console.print("[" ++ lv ++ "] " ++ sc ++ format ++ "\n", args);
}
