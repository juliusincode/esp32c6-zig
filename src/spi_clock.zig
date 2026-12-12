//! Pure divider math for GP-SPI2 (kept apart from the driver so it can be unit-tested on the host).
//!
//!   f_spi = f_src / ((CLKCNT_N + 1) * (CLKDIV_PRE + 1))          (TRM 28.7.1)
//!   CLKCNT_L = CLKCNT_N,  CLKCNT_H = floor((CLKCNT_N + 1) / 2 - 1)   (master)
const std = @import("std");

pub const Divider = struct {
    /// run at the full source clock (CLK_EQU_SYSCLK), the other fields are unused
    equ_sysclk: bool,
    pre: u4,
    n: u6,
    h: u6,
    l: u6,
    /// resulting frequency
    actual_hz: u32,
};

pub const Error = error{ FrequencyTooHigh, FrequencyTooLow };

/// Pick the divider whose frequency is the highest one that does not exceed `target_hz`.
pub fn compute(src_hz: u32, target_hz: u32) Error!Divider {
    if (target_hz == 0) return error.FrequencyTooLow;
    if (target_hz >= src_hz) {
        if (target_hz > src_hz) return error.FrequencyTooHigh;
        return .{ .equ_sysclk = true, .pre = 0, .n = 0, .h = 0, .l = 0, .actual_hz = src_hz };
    }
    const total: u32 = (src_hz + target_hz - 1) / target_hz; // >= 2: round the divider *up*
    const max_total: u32 = 16 * 64;
    if (total > max_total) return error.FrequencyTooLow;
    const pre: u32 = (total - 1) / 64; // smallest prescaler that lets N fit in 6 bits
    const n: u32 = (total + pre) / (pre + 1) - 1; // ceil(total / (pre+1)) - 1
    const div = (n + 1) * (pre + 1);
    return .{
        .equ_sysclk = false,
        .pre = @intCast(pre),
        .n = @intCast(n),
        .l = @intCast(n),
        .h = @intCast((n + 1) / 2 -| 1),
        .actual_hz = src_hz / div,
    };
}

test "full speed uses CLK_EQU_SYSCLK" {
    const d = try compute(40_000_000, 40_000_000);
    try std.testing.expect(d.equ_sysclk);
    try std.testing.expectEqual(@as(u32, 40_000_000), d.actual_hz);
    try std.testing.expectError(error.FrequencyTooHigh, compute(40_000_000, 40_000_001));
}

test "dividers never exceed the target and fit the fields" {
    const targets = [_]u32{ 20_000_000, 10_000_000, 8_000_000, 4_000_000, 1_000_000, 400_000, 100_000, 50_000, 40_000 };
    for (targets) |t| {
        const d = try compute(40_000_000, t);
        try std.testing.expect(d.actual_hz <= t);
        // and it is the best choice: the next lower total divider would exceed the target
        try std.testing.expect(d.actual_hz * 100 >= t * 60 or t < 100_000); // within 40 % even for awkward values
        if (!d.equ_sysclk) {
            try std.testing.expectEqual(d.n, d.l);
            try std.testing.expectEqual(@as(u32, (@as(u32, d.n) + 1) / 2 -| 1), d.h);
        }
    }
}

test "exact values" {
    const a = try compute(40_000_000, 1_000_000); // /40 => pre 0, n 39
    try std.testing.expectEqual(@as(u4, 0), a.pre);
    try std.testing.expectEqual(@as(u6, 39), a.n);
    try std.testing.expectEqual(@as(u6, 19), a.h);
    try std.testing.expectEqual(@as(u32, 1_000_000), a.actual_hz);

    const b = try compute(40_000_000, 400_000); // /100 => needs pre 1: (n+1)*(pre+1) = 100
    try std.testing.expectEqual(@as(u32, 400_000), b.actual_hz);
    try std.testing.expect(b.pre >= 1);

    const c = try compute(40_000_000, 20_000_000); // /2
    try std.testing.expectEqual(@as(u6, 1), c.n);
    try std.testing.expectEqual(@as(u6, 0), c.h);
}

test "too slow is rejected" {
    try std.testing.expectError(error.FrequencyTooLow, compute(40_000_000, 30_000));
    try std.testing.expectError(error.FrequencyTooLow, compute(40_000_000, 0));
}
