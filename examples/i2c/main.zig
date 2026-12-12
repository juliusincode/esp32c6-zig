//! I2C master self-test against the emulator's bus. Run with
//!   --i2c-dev 0:0x20  --i2c-dev 0:0x34,reg=0x03=0x4a
//!   --i2c-dev 0:0x5a,width=2,fill=0,reg=0xd006=0xab      (build.zig passes these)
//! The emulator always has a 24Cxx-style EEPROM at 0x50.
const std = @import("std");
const c6 = @import("c6");
const i2c = c6.i2c;
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

fn pattern(buf: []u8, seed: u8) void {
    for (buf, 0..) |*b, i| b.* = @truncate(i *% 7 +% seed);
}

/// The whole functional suite; `label` distinguishes the polled run from the task (interrupt) run.
fn suite(label: []const u8, reg: u8) !bool {
    var ok = true;

    // 1. bus scan
    const found = i2c.scan();
    const want: u128 = (1 << 0x20) | (1 << 0x34) | (1 << 0x50) | (1 << 0x5a);
    const scan_ok = found == want;
    ok = ok and scan_ok;
    c6.print("{s} SCAN {s} found:", .{ label, if (scan_ok) "OK" else "FAIL"});
    for (0..128) |a| if (found >> @intCast(a) & 1 != 0) c6.print(" 0x{x}", .{a});
    c6.print("\n", .{});

    // 2. register file: write pointer+2 bytes, read back with repeated start;
    //    the third byte comes from the next, never-written register (fill = 0xFF)
    try i2c.write(0x20, &.{ reg, 0xAB, 0xCD });
    var r3: [3]u8 = undefined;
    try i2c.writeRead(0x20, &.{reg}, &r3);
    const reg_ok = std.mem.eql(u8, &r3, &.{ 0xAB, 0xCD, 0xFF });
    ok = ok and reg_ok;
    c6.print("{s} REGFILE {s} {x} {x} {x}\n", .{ label, if (reg_ok) "OK" else "FAIL", r3[0], r3[1], r3[2] });

    // 3. preloaded chip id
    var id: [1]u8 = undefined;
    try i2c.writeRead(0x34, &.{0x03}, &id);
    ok = ok and id[0] == 0x4a;
    c6.print("{s} CHIPID {s} 0x{x}\n", .{ label, if (id[0] == 0x4a) "OK" else "FAIL", id[0] });

    // 4. 16-bit register addresses; reg 0xd007 was never written (fill = 0)
    var w16: [2]u8 = undefined;
    try i2c.writeRead(0x5a, &.{ 0xd0, 0x06 }, &w16);
    const w16_ok = w16[0] == 0xab and w16[1] == 0x00;
    ok = ok and w16_ok;
    c6.print("{s} REG16 {s} {x} {x}\n", .{ label, if (w16_ok) "OK" else "FAIL", w16[0], w16[1] });

    // 5. NACK on an absent device, and the bus must keep working afterwards
    var nack = false;
    i2c.write(0x55, &.{1}) catch |e| {
        nack = e == error.Nack;
    };
    const probe_absent = i2c.probe(0x55);
    var recovered = true;
    i2c.write(0x20, &.{ 0x11, 0x77 }) catch {
        recovered = false;
    };
    var chk: [1]u8 = undefined;
    i2c.writeRead(0x20, &.{0x11}, &chk) catch {
        recovered = false;
    };
    recovered = recovered and chk[0] == 0x77;
    const nack_ok = nack and !probe_absent and recovered;
    ok = ok and nack_ok;
    c6.print("{s} NACK {s} nack={} probe_absent={} recovered={}\n", .{ label, if (nack_ok) "OK" else "FAIL", nack, probe_absent, recovered });

    // 6. transfers far beyond the 32-byte FIFOs (streamed)
    inline for (.{ 100, 250 }) |n| {
        var out: [1 + n]u8 = undefined;
        out[0] = 0x00; // register pointer
        pattern(out[1..], n);
        var back: [n]u8 = undefined;
        var long_ok = true;
        i2c.write(0x20, &out) catch {
            long_ok = false;
        };
        i2c.writeRead(0x20, &.{0x00}, &back) catch {
            long_ok = false;
        };
        long_ok = long_ok and std.mem.eql(u8, out[1..], &back);
        ok = ok and long_ok;
        c6.print("{s} LONG {s} n={d}\n", .{ label, if (long_ok) "OK" else "FAIL", n });
    }

    // 7. over-long requests are rejected before touching the bus
    var big: [max_read_plus]u8 = undefined;
    const too_long = (i2c.read(0x20, &big) == error.TooLong) and (i2c.write(0x20, big[0 .. i2c.max_write + 1]) == error.TooLong);
    ok = ok and too_long;
    c6.print("{s} LIMITS {s}\n", .{ label, if (too_long) "OK" else "FAIL"});

    // 8. built-in EEPROM at 0x50
    var ee: [3]u8 = undefined;
    var ee_ok = true;
    i2c.write(0x50, &.{ 0x00, 0x11, 0x22, 0x33 }) catch {
        ee_ok = false;
    };
    c6.time.delayMs(6); // a real 24Cxx needs up to 5 ms after the stop for its write cycle
    i2c.writeRead(0x50, &.{0x00}, &ee) catch {
        ee_ok = false;
    };
    ee_ok = ee_ok and std.mem.eql(u8, &ee, &.{ 0x11, 0x22, 0x33 });
    ok = ok and ee_ok;
    c6.print("{s} EEPROM {s} {x} {x} {x}\n", .{ label, if (ee_ok) "OK" else "FAIL", ee[0], ee[1], ee[2] });

    c6.print("{s} SUITE {s}\n", .{ label, if (ok) "OK" else "FAILED" });
    return ok;
}

const max_read_plus = i2c.max_read + 1;

// ---- the same suite inside a scheduler task: now the interrupt engine is in charge ----
var task_ok = false;
fn suiteTask(_: ?*anyopaque) void {
    task_ok = suite("[task]", 0xFA) catch false; // 0xFA..: untouched by the first run's 250-byte LONG test
}

// ---- the CPU must stay free while a long transaction is on the wire ----
var xfer_done = false;
var xfer_us: u64 = 0;
var ticker_ticks: u32 = 0;
var xfer_ok = false;
/// 251-byte write plus 250-byte readback: a transfer far beyond both FIFOs. Returns its duration.
fn workload(ok_out: *bool) ?u64 {
    var out: [251]u8 = undefined;
    out[0] = 0x00;
    pattern(out[1..], 9);
    var back: [250]u8 = undefined;
    const t0 = c6.time.micros();
    i2c.write(0x20, &out) catch return null;
    i2c.writeRead(0x20, &.{0x00}, &back) catch return null;
    const us = c6.time.micros() - t0;
    ok_out.* = std.mem.eql(u8, out[1..], &back);
    return us;
}
fn worker(_: ?*anyopaque) void {
    xfer_us = workload(&xfer_ok) orelse 0;
    xfer_done = true;
}
fn ticker(_: ?*anyopaque) void {
    while (!xfer_done) {
        sched.sleepUs(200);
        ticker_ticks += 1;
    }
}
// two tasks talking to different devices at the same time: transactions must not mix
var peer_ok = [2]bool{ false, false };
fn peer(arg: ?*anyopaque) void {
    const k: usize = @intFromPtr(arg);
    const addr: u7 = if (k == 0) 0x20 else 0x5a;
    var good = true;
    for (0..20) |i| {
        if (k == 0) {
            i2c.write(0x20, &.{ 0x80, @truncate(i) }) catch {
                good = false;
            };
            var r: [1]u8 = undefined;
            i2c.writeRead(0x20, &.{0x80}, &r) catch {
                good = false;
            };
            if (r[0] != @as(u8, @truncate(i))) good = false;
        } else {
            var r: [1]u8 = undefined;
            i2c.writeRead(addr, &.{ 0xd0, 0x06 }, &r) catch {
                good = false;
            };
            if (r[0] != 0xab) good = false;
        }
        sched.sleepUs(50);
    }
    peer_ok[k] = good;
}

var tasks: [4]sched.Task = undefined;
var stacks: [4]sched.Stack(2048) = undefined;
fn start(i: usize, entry: sched.Entry, arg: ?*anyopaque, name: []const u8) void {
    sched.spawn(&tasks[i], &stacks[i].bytes, entry, arg, name) catch unreachable;
}

pub fn main() !void {
    try i2c.init(.{ .sda = .init(6), .scl = .init(7), .freq_hz = 100_000 });
    var ok = try suite("[poll]", 0x10);

    const irq0 = i2c.irqCount();
    start(0, suiteTask, null, "suite");
    sched.run();
    ok = ok and task_ok;
    const used_irq = i2c.irqCount() > irq0;
    ok = ok and used_irq;
    c6.print("TASKMODE {s} interrupts_served={d}\n", .{ if (task_ok and used_irq) "OK" else "FAIL", i2c.irqCount() - irq0 });

    // the same load once polled (no scheduler) as the timing reference
    var poll_ok = false;
    const poll_us = workload(&poll_ok) orelse 0;
    start(0, worker, null, "worker");
    start(1, ticker, null, "ticker");
    sched.run();
    // the ticker sleeps 200 us at a time: if it never ran during the transfer, the driver kept the CPU
    // and it must not be much slower than polling: a transfer that waits for its timeout would be
    const not_slower = xfer_us > 0 and xfer_us <= 3 * poll_us + 2000;
    const cpu_free = poll_ok and not_slower and ticker_ticks >= 2;
    ok = ok and cpu_free;
    c6.print("CPUFREE {s} poll_us={d} task_us={d} ticker_ticks={d}\n", .{ if (cpu_free) "OK" else "FAIL", poll_us, xfer_us, ticker_ticks });

    start(0, peer, @ptrFromInt(0), "peer0");
    start(1, peer, @ptrFromInt(1), "peer1");
    sched.run();
    const peers = peer_ok[0] and peer_ok[1];
    ok = ok and peers and xfer_ok;
    c6.print("SHARED {s} peer0={} peer1={} long_ok={}\n", .{ if (peers and xfer_ok) "OK" else "FAIL", peer_ok[0], peer_ok[1], xfer_ok });

    c6.print("{s}\n", .{if (ok) "I2C ALL OK" else "I2C FAILED"});
}
