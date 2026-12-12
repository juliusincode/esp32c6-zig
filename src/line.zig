//! Pure line-editing helpers for the shell (host-testable).
const std = @import("std");

/// Byte-at-a-time line editor with echo/erase feedback. Handles CR, LF, CRLF (one line, not two),
/// backspace/DEL, Ctrl-C and overflow; ignores other control bytes.
pub fn Editor(comptime cap: usize) type {
    return struct {
        const Self = @This();
        buf: [cap]u8 = undefined,
        len: usize = 0,
        after_cr: bool = false,

        pub const Event = union(enum) {
            none,
            /// printable byte accepted: echo it
            echo: u8,
            /// last byte deleted: move back, blank, move back
            erase,
            /// line is full
            bell,
            /// Ctrl-C: the line was thrown away
            cancelled,
            /// a complete line; the slice stays valid until the next `feed` of a printable byte
            line: []const u8,
        };

        pub fn feed(e: *Self, c: u8) Event {
            if (c == '\n' and e.after_cr) { // second half of CRLF
                e.after_cr = false;
                return .none;
            }
            e.after_cr = c == '\r';
            switch (c) {
                '\r', '\n' => {
                    const l = e.buf[0..e.len];
                    e.len = 0;
                    return .{ .line = l };
                },
                0x08, 0x7f => {
                    if (e.len == 0) return .none;
                    e.len -= 1;
                    return .erase;
                },
                0x03 => {
                    e.len = 0;
                    return .cancelled;
                },
                else => {
                    if (c < 0x20 or c >= 0x7f) return .none;
                    if (e.len >= cap) return .bell;
                    e.buf[e.len] = c;
                    e.len += 1;
                    return .{ .echo = c };
                },
            }
        }
    };
}

/// Split `line` into whitespace separated tokens; `"double quoted text"` is one token (without the
/// quotes). Tokens are slices of `line`. Returns how many tokens were stored (at most `out.len`).
pub fn tokenize(line: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and n < out.len) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i >= line.len) break;
        if (line[i] == '"') {
            const start = i + 1;
            var j = start;
            while (j < line.len and line[j] != '"') j += 1;
            out[n] = line[start..j];
            n += 1;
            i = if (j < line.len) j + 1 else j;
        } else {
            const start = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
            out[n] = line[start..i];
            n += 1;
        }
    }
    return n;
}

// ------------------------------------------------------------------ tests

fn feedAll(e: anytype, bytes: []const u8, got: *std.ArrayList(u8), gpa: std.mem.Allocator) !?[]const u8 {
    var line: ?[]const u8 = null;
    for (bytes) |b| {
        switch (e.feed(b)) {
            .echo => |c| try got.append(gpa, c),
            .erase => try got.appendSlice(gpa, "<E>"),
            .bell => try got.append(gpa, '!'),
            .cancelled => try got.appendSlice(gpa, "<C>"),
            .line => |l| line = l,
            .none => {},
        }
    }
    return line;
}

test "plain line, echo and CR/LF/CRLF terminators" {
    const gpa = std.testing.allocator;
    var e: Editor(16) = .{};
    var echo: std.ArrayList(u8) = .empty;
    defer echo.deinit(gpa);
    for ([_][]const u8{ "ls\r", "ls\n", "ls\r\n" }) |input| {
        echo.clearRetainingCapacity();
        const l = try feedAll(&e, input, &echo, gpa);
        try std.testing.expectEqualStrings("ls", l.?);
        try std.testing.expectEqualStrings("ls", echo.items);
    }
}

test "CRLF is one line, not a line plus an empty line" {
    const gpa = std.testing.allocator;
    var e: Editor(16) = .{};
    var echo: std.ArrayList(u8) = .empty;
    defer echo.deinit(gpa);
    var lines: usize = 0;
    for ("a\r\nb\r\n") |c| {
        switch (e.feed(c)) {
            .line => lines += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), lines);
}

test "backspace and DEL erase, extra backspaces on an empty line are ignored" {
    const gpa = std.testing.allocator;
    var e: Editor(16) = .{};
    var echo: std.ArrayList(u8) = .empty;
    defer echo.deinit(gpa);
    const l = try feedAll(&e, "\x08\x7fecxx\x7f\x08ho\r", &echo, gpa);
    try std.testing.expectEqualStrings("echo", l.?);
    try std.testing.expectEqualStrings("ecxx<E><E>ho", echo.items);
}

test "Ctrl-C discards the line" {
    const gpa = std.testing.allocator;
    var e: Editor(16) = .{};
    var echo: std.ArrayList(u8) = .empty;
    defer echo.deinit(gpa);
    _ = try feedAll(&e, "abc\x03", &echo, gpa);
    const l = try feedAll(&e, "x\r", &echo, gpa);
    try std.testing.expectEqualStrings("x", l.?);
}

test "overflow rings the bell and keeps the first bytes" {
    const gpa = std.testing.allocator;
    var e: Editor(4) = .{};
    var echo: std.ArrayList(u8) = .empty;
    defer echo.deinit(gpa);
    const l = try feedAll(&e, "abcdef\r", &echo, gpa);
    try std.testing.expectEqualStrings("abcd", l.?);
    try std.testing.expectEqualStrings("abcd!!", echo.items);
}

test "control and 8-bit bytes are ignored" {
    const gpa = std.testing.allocator;
    var e: Editor(16) = .{};
    var echo: std.ArrayList(u8) = .empty;
    defer echo.deinit(gpa);
    const l = try feedAll(&e, "a\x01\x1b\xffb\r", &echo, gpa);
    try std.testing.expectEqualStrings("ab", l.?);
}

test "tokenize: spaces, tabs, quotes, limits" {
    var out: [4][]const u8 = undefined;
    var n = tokenize("  gpio \t set  4 1 ", &out);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("gpio", out[0]);
    try std.testing.expectEqualStrings("set", out[1]);
    try std.testing.expectEqualStrings("4", out[2]);
    try std.testing.expectEqualStrings("1", out[3]);

    n = tokenize("echo \"hello  big world\" x", &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("hello  big world", out[1]);

    n = tokenize("say \"unterminated text", &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("unterminated text", out[1]);

    try std.testing.expectEqual(@as(usize, 0), tokenize("   \t ", &out));
    var small: [2][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), tokenize("a b c d", &small)); // surplus tokens are dropped
}
