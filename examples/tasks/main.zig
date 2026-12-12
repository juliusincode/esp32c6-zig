//! Scheduler self-test: 13 tasks exercising round-robin, sleep, ISR->task
//! events, queue back-pressure, mutex exclusion and timed waits.
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const stack_size = 1536;
fn id(arg: ?*anyopaque) u8 {
    return @intCast(@intFromPtr(arg));
}
fn tag(c: u8) ?*anyopaque {
    return @ptrFromInt(@as(usize, c));
}

// ---- 1. round robin ------------------------------------------------------
var rr_log: [16]u8 = undefined;
var rr_n: usize = 0;
fn rrTask(arg: ?*anyopaque) void {
    for (0..3) |_| {
        rr_log[rr_n] = id(arg);
        rr_n += 1;
        sched.yield();
    }
}

// ---- 2. sleepers wake in deadline order -----------------------------------
var sl_order: [3]u8 = undefined;
var sl_n: usize = 0;
var sl_ok = true;
fn sleeper(arg: ?*anyopaque) void {
    const n = id(arg);
    const ms: u64 = switch (n) {
        '1' => 30,
        '2' => 10,
        else => 20,
    };
    const t0 = c6.time.micros();
    sched.sleepMs(ms);
    const dt = c6.time.micros() - t0;
    if (dt < ms * 1000 or dt > ms * 1000 + 15_000) sl_ok = false;
    sl_order[sl_n] = n;
    sl_n += 1;
}

// ---- 3. ISR -> task event --------------------------------------------------
var isr_ev: sched.Event = .{};
var isr_got: u32 = 0;
fn alarmIsr() void {
    isr_ev.signal();
}
fn isrWaiter(_: ?*anyopaque) void {
    c6.time.alarm0.startPeriodic(@intCast(2 * c6.time.ticks_per_us * 1000), &alarmIsr) catch unreachable;
    for (0..5) |_| {
        isr_ev.wait();
        isr_got += 1;
    }
    c6.time.alarm0.stop();
}

// ---- 4. queue with back-pressure (capacity 8, 50 items) ----------------------
var queue: sched.Queue(u32, 8) = .{};
var q_sum: u32 = 0;
fn producer(_: ?*anyopaque) void {
    for (1..51) |i| {
        queue.push(@intCast(i));
        if (i % 7 == 0) sched.sleepUs(200);
    }
}
fn consumer(_: ?*anyopaque) void {
    var sum: u32 = 0;
    for (0..50) |_| sum += queue.pop();
    q_sum = sum;
}

// ---- 5. mutex: read-modify-write with a sleep inside must not lose updates ----
var mtx: sched.Mutex = .{};
var shared: u32 = 0;
fn locker(_: ?*anyopaque) void {
    for (0..5) |_| {
        mtx.lock();
        const tmp = shared;
        sched.sleepUs(100);
        shared = tmp + 1;
        mtx.unlock();
    }
}

// ---- 6. timed wait: first times out, second is signalled -------------------------
var tw_ev: sched.Event = .{};
var tw_timeout_ok = false;
var tw_signal_ok = false;
fn twWaiter(_: ?*anyopaque) void {
    const t0 = c6.time.micros();
    const r1 = tw_ev.timedWait(5_000);
    const dt = c6.time.micros() - t0;
    tw_timeout_ok = !r1 and dt >= 5_000 and dt < 20_000;
    tw_signal_ok = tw_ev.timedWait(100_000);
}
fn twSignaler(_: ?*anyopaque) void {
    sched.sleepMs(15);
    tw_ev.signal();
}

// ---- storage -------------------------------------------------------------------
const n_tasks = 13;
var tasks: [n_tasks]sched.Task = undefined;
var stacks: [n_tasks]sched.Stack(stack_size) = undefined;
var next: usize = 0;
fn start(entry: sched.Entry, arg: ?*anyopaque, name: []const u8) void {
    sched.spawnStack(&tasks[next], &stacks[next], entry, arg, name) catch unreachable;
    next += 1;
}

pub fn main() void {
    start(rrTask, tag('A'), "rrA");
    start(rrTask, tag('B'), "rrB");
    start(rrTask, tag('C'), "rrC");
    start(sleeper, tag('1'), "sleep30");
    start(sleeper, tag('2'), "sleep10");
    start(sleeper, tag('3'), "sleep20");
    start(isrWaiter, null, "isr");
    start(producer, null, "prod");
    start(consumer, null, "cons");
    start(locker, null, "lock1");
    start(locker, null, "lock2");
    start(twWaiter, null, "twait");
    start(twSignaler, null, "tsig");

    sched.run(); // returns when every task has finished

    var ok = true;
    const rr_ok = std.mem.eql(u8, rr_log[0..rr_n], "ABCABCABC");
    ok = ok and rr_ok;
    c6.print("RR {s} log={s}\n", .{ if (rr_ok) "OK" else "FAIL", rr_log[0..rr_n] });

    const so = std.mem.eql(u8, &sl_order, "231") and sl_ok;
    ok = ok and so;
    c6.print("SLEEP {s} order={s} timing_ok={}\n", .{ if (so) "OK" else "FAIL", &sl_order, sl_ok });

    const ie = isr_got == 5 and c6.time.alarm0.count >= 5;
    ok = ok and ie;
    c6.print("ISREVENT {s} n={d} alarms={d}\n", .{ if (ie) "OK" else "FAIL", isr_got, c6.time.alarm0.count });

    const qo = q_sum == 1275;
    ok = ok and qo;
    c6.print("QUEUE {s} sum={d}\n", .{ if (qo) "OK" else "FAIL", q_sum });

    const mo = shared == 10;
    ok = ok and mo;
    c6.print("MUTEX {s} counter={d}\n", .{ if (mo) "OK" else "FAIL", shared });

    const to = tw_timeout_ok and tw_signal_ok;
    ok = ok and to;
    c6.print("TIMEDWAIT {s} timeout={} signaled={}\n", .{ if (to) "OK" else "FAIL", tw_timeout_ok, tw_signal_ok });

    var max_used: usize = 0;
    var all_finished = true;
    for (&tasks) |*t| {
        max_used = @max(max_used, t.stackUsed());
        if (t.state != .finished) all_finished = false;
    }
    const so2 = all_finished and max_used > 0 and max_used < stack_size - 400;
    ok = ok and so2;
    c6.print("STACK {s} max_used={d} of {d}\n", .{ if (so2) "OK" else "FAIL", max_used, stack_size });

    c6.print("{s}\n", .{if (ok) "TASKS ALL OK" else "TASKS FAILED"});
}
