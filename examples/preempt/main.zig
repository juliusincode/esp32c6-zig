//! Preemptive time slicing on top of the cooperative scheduler.
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const Counter = std.atomic.Value(u32);

fn tag(c: usize) ?*anyopaque {
    return @ptrFromInt(c);
}
fn untag(p: ?*anyopaque) usize {
    return @intFromPtr(p);
}

// ---- storage: five guarded stacks reused by every phase (re-spawn is free, see pmp) ----
var tasks: [5]sched.Task = undefined;
var stacks: [5]sched.Stack(2048) = undefined;
fn spawn(i: usize, entry: sched.Entry, arg: ?*anyopaque, name: []const u8) void {
    sched.spawnStack(&tasks[i], &stacks[i], entry, arg, name) catch unreachable;
}

// ---- phase 1: fairness and wake-up on time while tasks never yield ----
var stop: Counter = .init(0);
var spins = [3]u32{ 0, 0, 0 };
var sleeper_us: u64 = 0;
fn spinner(arg: ?*anyopaque) void {
    var n: u32 = 0;
    while (stop.load(.monotonic) == 0) n +%= 1; // never yields, never blocks
    spins[untag(arg)] = n;
}
fn timekeeper(_: ?*anyopaque) void {
    sched.sleepMs(50);
    stop.store(1, .monotonic);
}
fn sleeper(_: ?*anyopaque) void {
    const t0 = c6.time.micros();
    sched.sleepMs(5);
    sleeper_us = c6.time.micros() - t0;
}

// ---- phase 2: registers survive preemption at arbitrary instructions ----
noinline fn work(seed: u32, iters: u32) u32 {
    var x = seed;
    var a: u32 = 1;
    var b: u32 = 2;
    var c: u32 = 3;
    var d: u32 = 4;
    var i: u32 = 0;
    while (i < iters) : (i += 1) {
        x = x *% 1664525 +% 1013904223;
        a +%= x >> 3;
        b ^= a *% 31;
        c = (c << 1) | (c >> 31);
        c ^= b;
        d +%= a ^ c;
    }
    return a ^ b ^ c ^ d ^ x;
}
const work_iters = 250_000;
const seeds = [3]u32{ 12345, 987654321, 0xDEADBEEF };
var results = [3]u32{ 0, 0, 0 };
fn checksum(arg: ?*anyopaque) void {
    const k = untag(arg);
    results[k] = work(seeds[k], work_iters);
}

// ---- phase 3: Mutex under preemption (4 tasks, read-modify-write with an open window) ----
var mtx: sched.Mutex = .{};
var locked_total: u32 = 0;
var racy_total: u32 = 0;
const rounds = 1500;
noinline fn window() void {
    var i: u32 = 0;
    while (i < 40) : (i += 1) std.mem.doNotOptimizeAway(i);
}
fn incrementer(_: ?*anyopaque) void {
    for (0..rounds) |_| {
        mtx.lock();
        const t = locked_total;
        window();
        locked_total = t + 1;
        mtx.unlock();
        const r = racy_total; // no lock: lost updates are allowed to happen
        window();
        racy_total = r + 1;
    }
}

// ---- phase 4: cooperative mode is untouched when preemption is off ----
var coop_yields: u32 = 0;
fn politely(_: ?*anyopaque) void {
    for (0..3) |_| {
        coop_yields += 1;
        sched.yield();
    }
}

pub fn main() !void {
    var ok = true;
    sched.enablePreemption(1000); // 1 ms slices

    // 1. fairness + timely wake-up
    const p0 = sched.preemptions;
    for (0..3) |i| spawn(i, spinner, tag(i), "spin");
    spawn(3, timekeeper, null, "keeper");
    spawn(4, sleeper, null, "sleeper");
    sched.run(); // would never return without preemption: the spinners do not yield
    const lo = @min(spins[0], @min(spins[1], spins[2]));
    const hi = @max(spins[0], @max(spins[1], spins[2]));
    const fair = lo > 0 and hi <= 4 * lo and sched.preemptions - p0 >= 10;
    ok = ok and fair;
    c6.print("FAIR {s} spins_min={d} spins_max={d} preemptions={d}\n", .{ if (fair) "OK" else "FAIL", lo, hi, sched.preemptions - p0 });
    const wake = sleeper_us >= 5000 and sleeper_us <= 5000 + 8000;
    ok = ok and wake;
    c6.print("WAKE {s} slept_us={d} (asked 5000, 3 busy tasks)\n", .{ if (wake) "OK" else "FAIL", sleeper_us });

    // 2. registers
    var expect: [3]u32 = undefined;
    for (0..3) |i| expect[i] = work(seeds[i], work_iters); // undisturbed reference, no scheduler running
    const p1 = sched.preemptions;
    for (0..3) |i| spawn(i, checksum, tag(i), "sum");
    sched.run();
    const sums = results[0] == expect[0] and results[1] == expect[1] and results[2] == expect[2];
    const pre2 = sched.preemptions - p1;
    ok = ok and sums and pre2 >= 10;
    c6.print("CHECKSUM {s} tasks=3 all_match={} preemptions={d}\n", .{ if (sums and pre2 >= 10) "OK" else "FAIL", sums, pre2 });

    // 2b. stress: 50 us slices make interrupts land in every tiny window of the context switch path
    sched.enablePreemption(50);
    const p2 = sched.preemptions;
    results = .{ 0, 0, 0 };
    for (0..3) |i| spawn(i, checksum, tag(i), "sum");
    sched.run();
    const stress_sums = results[0] == expect[0] and results[1] == expect[1] and results[2] == expect[2];
    const pre2b = sched.preemptions - p2;
    const stress_ok = stress_sums and pre2b >= 500;
    ok = ok and stress_ok;
    c6.print("STRESS {s} all_match={} preemptions={d}\n", .{ if (stress_ok) "OK" else "FAIL", stress_sums, pre2b });
    sched.enablePreemption(1000);

    // 3. mutex
    for (0..4) |i| spawn(i, incrementer, null, "inc");
    sched.run();
    const mutex_ok = locked_total == 4 * rounds;
    ok = ok and mutex_ok;
    c6.print("MUTEX {s} locked={d} racy_lost={d}\n", .{ if (mutex_ok) "OK" else "FAIL", locked_total, 4 * rounds - racy_total });

    // 4. back to cooperative
    sched.enablePreemption(0);
    const p3 = sched.preemptions;
    spawn(0, politely, null, "a");
    spawn(1, politely, null, "b");
    sched.run();
    const coop = coop_yields == 6 and sched.preemptions == p3;
    ok = ok and coop;
    c6.print("COOP {s} yields={d} preemptions_added={d}\n", .{ if (coop) "OK" else "FAIL", coop_yields, sched.preemptions - p3 });

    c6.print("{s}\n", .{if (ok) "PREEMPT ALL OK" else "PREEMPT FAILED"});
}
