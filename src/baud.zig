//! Pure baud-rate divider math for the ESP32-C6 UART (kept separate so it runs in host tests).
//!
//!   baud = f_src / (sclk_div * (CLKDIV + FRAG/16))      (TRM 27.4.3.1, plus the SCLK pre-divider)
//!
//! The 12-bit integer divider is extended with the 8-bit `SCLK_DIV_NUM` pre-divider for very low
//! baud rates, the same way IDF does it.
const std = @import("std");

pub const Divider = struct {
    clkdiv: u12,
    frag: u4,
    /// SCLK pre-divider, 1..256 (register value is `sclk_div - 1`)
    sclk_div: u16,
    actual_baud: u32,
};

pub const Error = error{ BaudTooHigh, BaudTooLow };

pub fn compute(src_hz: u32, baud: u32) Error!Divider {
    if (baud == 0) return error.BaudTooLow;
    const max_int: u64 = (1 << 12) - 1;
    // smallest pre-divider that lets the integer part fit in 12 bits
    const sclk_div: u64 = (@as(u64, src_hz) + max_int * baud - 1) / (max_int * baud);
    if (sclk_div > 256) return error.BaudTooLow;
    const d = @max(sclk_div, 1);
    // divisor in 1/16 units, rounded to nearest
    const den: u64 = @as(u64, baud) * d;
    const div16: u64 = ((@as(u64, src_hz) << 4) + den / 2) / den;
    // TRM 27.4.3.1: 5 Mbaud max at 80 MHz => the divisor must be at least 16
    if (div16 < 16 * 16) return error.BaudTooHigh;
    if (div16 >> 4 > max_int) return error.BaudTooLow;
    return .{
        .clkdiv = @intCast(div16 >> 4),
        .frag = @intCast(div16 & 15),
        .sclk_div = @intCast(d),
        .actual_baud = @intCast((@as(u64, src_hz) << 4) / (div16 * d)),
    };
}

fn errPercentX1000(actual: u32, want: u32) u64 {
    const diff: u64 = if (actual > want) actual - want else want - actual;
    return diff * 100_000 / want; // percent * 1000
}

test "115200 at 40 MHz matches the TRM example style (fractional divider)" {
    const d = try compute(40_000_000, 115_200);
    try std.testing.expectEqual(@as(u16, 1), d.sclk_div);
    try std.testing.expectEqual(@as(u12, 347), d.clkdiv); // 5556/16
    try std.testing.expectEqual(@as(u4, 4), d.frag);
    try std.testing.expect(errPercentX1000(d.actual_baud, 115_200) < 50); // < 0.05 %
}

test "common rates stay within 0.2 % on both 40 and 80 MHz sources" {
    const rates = [_]u32{ 1200, 2400, 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600, 1_000_000, 2_000_000 };
    for ([_]u32{ 40_000_000, 80_000_000 }) |src| {
        for (rates) |r| {
            const d = try compute(src, r);
            try std.testing.expect(errPercentX1000(d.actual_baud, r) < 200);
            try std.testing.expect(d.clkdiv >= 16);
        }
    }
}

test "exact integer divisors have no fractional part" {
    const d = try compute(40_000_000, 2_500_000); // /16
    try std.testing.expectEqual(@as(u12, 16), d.clkdiv);
    try std.testing.expectEqual(@as(u4, 0), d.frag);
    try std.testing.expectEqual(@as(u32, 2_500_000), d.actual_baud);
}

test "very low rates use the pre-divider" {
    const d = try compute(40_000_000, 300);
    try std.testing.expect(d.sclk_div > 1);
    try std.testing.expect(errPercentX1000(d.actual_baud, 300) < 200);
}

test "limits" {
    try std.testing.expectError(error.BaudTooHigh, compute(40_000_000, 40_000_000));
    try std.testing.expectError(error.BaudTooHigh, compute(40_000_000, 3_000_000)); // divisor 13.3 < 16
    _ = try compute(80_000_000, 5_000_000); // the documented maximum
    try std.testing.expectError(error.BaudTooHigh, compute(80_000_000, 5_100_000));
    try std.testing.expectError(error.BaudTooLow, compute(40_000_000, 0));
    try std.testing.expectError(error.BaudTooLow, compute(40_000_000, 10));
}
