//! Console on UART0 with a `std.Io.Writer` front-end, so `std.fmt` works.
const std = @import("std");
const Writer = std.Io.Writer;
const uart = @import("uart.zig");

pub fn write(bytes: []const u8) void {
    uart.uart0.write(bytes);
}

fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    write(w.buffer[0..w.end]);
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |s| {
        write(s);
        n += s.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| write(last);
    return n + last.len * splat;
}

const vtable: Writer.VTable = .{ .drain = drain };

/// Make a writer around the console. `buffer` must outlive it; flush when done.
pub fn writer(buffer: []u8) Writer {
    return .{ .vtable = &vtable, .buffer = buffer, .end = 0 };
}

/// printf-style output. Uses a stack buffer per call, so it is safe to call
/// from interrupt/trap context (but interleaves with a print it interrupted).
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [64]u8 = undefined;
    var w = writer(&buf);
    w.print(fmt, args) catch {};
    w.flush() catch {};
}

/// Read one line from UART0 (blocking, polled): stops at `\n` or `\r`, the terminator is not stored.
/// Characters beyond `buf.len` are discarded. Returns the stored slice.
pub fn readLine(buf: []u8) []u8 {
    var n: usize = 0;
    while (true) {
        const c = uart.uart0.readByte() orelse continue;
        if (c == '\n' or c == '\r') {
            if (n == 0 and c == '\n') continue; // swallow the LF of a CRLF pair
            return buf[0..n];
        }
        if (n < buf.len) {
            buf[n] = c;
            n += 1;
        }
    }
}
