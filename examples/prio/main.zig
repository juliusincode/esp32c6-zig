//! Task priorities: strict ordering, round-robin among equals, immediate preemption by higher
//! priority (task wake-ups and ISR events), priority inheritance, dynamic priority changes.
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const Counter = std.atomic.Value(u32);

var tasks: [6]sched.Task = undefined;
var stacks: [6]sched.Stack(2048) = undefined;
fn spawn(i: usize, prio: u8, entry: sched.Entry, arg: ?*anyopaque, name: []const u8) void {
    sched.spawnStack(&tasks[i], &stacks[i], entry, arg, name) catch unreachable;
    sched.setPriority(&tasks[i], prio);
}
fn tag(c: u8) ?*anyopaque {
    return @ptrFromInt(@as(usize, c));
}
fn untag(p: ?*anyopaque) u8 {
    return @intCast(@intFromPtr(p));
}

var log: [48]u8 = undefined;
var log_n: usize = 0;
fn put(c: u8) void {
    if (log_n < log.len) {
        log[log_n] = c;
        log_n += 1;
    }
}
fn resetLog() void {
    log_n = 0;
}
fn logStr() []const u8 {
    return log[0..log_n];
}
fn now_us() u64 {
    return c6.time.micros();
}

// ---- 1. strict order + round-robin among equals (cooperative) ----
fn stepper(arg: ?*anyopaque) void {
    for (0..3) |_| {
        put(untag(arg));
        sched.yield();
    }
}

// ---- 2. waking a higher-priority task from a task: it runs at once ----
var ev: sched.Event = .{};
fn waiterHigh(_: ?*anyopaque) void {
    ev.wait();
    put('H');
}
fn signallerLow(_: ?*anyopaque) void {
    put('1');
    ev.signal();
    put('2');
}

// ---- 3. ISR -> task latency while a spinner of priority 1 runs: listener above vs. equal ----
var isr_ev: sched.Event = .{};
var t_isr: u32 = 0; // ticks (low 32 bits), written by the ISR
var lats: [10]u64 = @splat(0);
var lat_n: u32 = 0;
var stop_spin: Counter = .init(0);
fn alarmCb() void {
    const p: *volatile u32 = &t_isr;
    p.* = @truncate(c6.time.ticks());
    isr_ev.signal();
}
fn listener(_: ?*anyopaque) void {
    for (0..10) |_| {
        isr_ev.wait();
        const t_run: u32 = @truncate(c6.time.ticks());
        lats[lat_n] = (t_run -% @as(*volatile u32, &t_isr).*) / c6.time.ticks_per_us;
        lat_n += 1;
    }
    c6.time.alarm0.stop();
    stop_spin.store(1, .monotonic);
}
fn lowSpinner(_: ?*anyopaque) void {
    while (stop_spin.load(.monotonic) == 0) std.mem.doNotOptimizeAway(@as(u32, 1));
}
const Lat = struct { avg: u64, max: u64 };
/// 10 ISR events (period 2.3 ms, unrelated to the 1 ms slice so the phase drifts); the first
/// event is a cold start and is left out of the average.
fn isrLatency(listener_prio: u8) !Lat {
    lat_n = 0;
    stop_spin.store(0, .monotonic);
    try c6.time.alarm0.startPeriodic(@intCast(2300 * c6.time.ticks_per_us), &alarmCb);
    spawn(0, 1, lowSpinner, null, "low");
    spawn(1, listener_prio, listener, null, "listen");
    sched.run();
    var sum: u64 = 0;
    var mx: u64 = 0;
    for (lats[1..]) |l| {
        sum += l;
        mx = @max(mx, l);
    }
    return .{ .avg = sum / 9, .max = mx };
}

// ---- 4. strict priority: a low task gets nothing while higher ones are ready ----
var a_end = [2]u64{ 0, 0 };
var a_n = [2]u32{ 0, 0 };
var low_start: u64 = 0;
fn highSpinner(arg: ?*anyopaque) void {
    const k = untag(arg);
    const t0 = now_us();
    var n: u32 = 0;
    while (now_us() - t0 < 20_000) n +%= 1;
    a_n[k] = n;
    a_end[k] = now_us();
}
fn lowTask(_: ?*anyopaque) void {
    low_start = now_us();
}

// ---- 5. priority inheritance ----
var mtx: sched.Mutex = .{};
var t_base: u64 = 0;
var h_got_us: u64 = 0;
var m_end_us: u64 = 0;
fn lowOwner(_: ?*anyopaque) void {
    mtx.lock();
    const t0 = now_us();
    while (now_us() - t0 < 3_000) std.mem.doNotOptimizeAway(@as(u32, 2)); // 3 ms of "work" under the lock
    mtx.unlock();
}
fn mediumSpinner(_: ?*anyopaque) void {
    sched.sleepMs(1);
    const t0 = now_us();
    while (now_us() - t0 < 40_000) std.mem.doNotOptimizeAway(@as(u32, 3)); // never yields
    m_end_us = now_us() - t_base;
}
fn highWaiter(_: ?*anyopaque) void {
    sched.sleepMs(2);
    mtx.lock();
    h_got_us = now_us() - t_base;
    mtx.unlock();
}

// ---- 6. dynamic priority ----
fn demoter(_: ?*anyopaque) void {
    put('a');
    sched.setPriority(sched.currentTask().?, 0); // the other task now outranks us and runs at once
    put('b');
}
fn peerTask(_: ?*anyopaque) void {
    for (0..3) |_| {
        put('q');
        sched.yield();
    }
}

pub fn main() !void {
    var ok = true;

    // 1. order
    spawn(0, 1, stepper, tag('A'), "A");
    spawn(1, 3, stepper, tag('B'), "B");
    spawn(2, 2, stepper, tag('C'), "C");
    spawn(3, 2, stepper, tag('D'), "D");
    sched.run();
    const order_ok = std.mem.eql(u8, logStr(), "BBBCDCDCDAAA");
    ok = ok and order_ok;
    c6.print("ORDER {s} log={s}\n", .{ if (order_ok) "OK" else "FAIL", logStr() });

    // 2. wake -> run now (works cooperatively too)
    resetLog();
    spawn(0, 1, signallerLow, null, "S");
    spawn(1, 3, waiterHigh, null, "H");
    sched.run();
    const wake_ok = std.mem.eql(u8, logStr(), "1H2");
    ok = ok and wake_ok;
    c6.print("WAKEYIELD {s} log={s}\n", .{ if (wake_ok) "OK" else "FAIL", logStr() });

    // 3. ISR latency with preemption on: a higher-priority listener must run at once, an equal-priority
    //    one has to wait for the end of the spinner's 1 ms slice
    sched.enablePreemption(1000);
    const hi = try isrLatency(5);
    const eq = try isrLatency(1);
    const lat_ok = hi.avg * 2 < eq.avg and hi.max < 1000;
    ok = ok and lat_ok;
    c6.print("ISRLAT {s} higher_prio_avg_us={d} (max {d}) equal_prio_avg_us={d} (max {d})\n", .{ if (lat_ok) "OK" else "FAIL", hi.avg, hi.max, eq.avg, eq.max });

    // 4. strict priority
    spawn(0, 2, highSpinner, tag(0), "h0");
    spawn(1, 2, highSpinner, tag(1), "h1");
    spawn(2, 1, lowTask, null, "low");
    sched.run();
    const lo_n = @min(a_n[0], a_n[1]);
    const hi_n = @max(a_n[0], a_n[1]);
    const strict_ok = low_start >= @max(a_end[0], a_end[1]) and hi_n <= 3 * lo_n and lo_n > 0;
    ok = ok and strict_ok;
    c6.print("STRICT {s} low_started_after_high={} equal_share={d}:{d}\n", .{ if (strict_ok) "OK" else "FAIL", low_start >= @max(a_end[0], a_end[1]), a_n[0], a_n[1] });

    // 5. priority inheritance: M (3) spins 40 ms, L (1) owns the lock, H (5) wants it
    t_base = now_us();
    spawn(0, 1, lowOwner, null, "L");
    spawn(1, 3, mediumSpinner, null, "M");
    spawn(2, 5, highWaiter, null, "H");
    sched.run();
    const inherit_ok = h_got_us < 15_000 and m_end_us > 35_000;
    ok = ok and inherit_ok;
    c6.print("INHERIT {s} high_got_lock_ms={d} medium_spun_ms={d}\n", .{ if (inherit_ok) "OK" else "FAIL", h_got_us / 1000, m_end_us / 1000 });

    // 6. dynamic priority, cooperative
    sched.enablePreemption(0);
    resetLog();
    spawn(0, 2, demoter, null, "P"); // starts above Q, demotes itself below it
    spawn(1, 1, peerTask, null, "Q");
    sched.run();
    const dyn_ok = std.mem.eql(u8, logStr(), "aqqqb");
    ok = ok and dyn_ok;
    c6.print("SETPRIO {s} log={s}\n", .{ if (dyn_ok) "OK" else "FAIL", logStr() });

    c6.print("{s}\n", .{if (ok) "PRIO ALL OK" else "PRIO FAILED"});
}
