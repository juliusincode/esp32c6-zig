//! Interrupt + timer self-test: routing, ISR dispatch, priorities, systimer
//! delay / one-shot / periodic alarms.
const std = @import("std");
const c6 = @import("c6");

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const Counter = std.atomic.Value(u32);
var swi_count: Counter = .init(0);
var order_n: Counter = .init(0);
var order: [4]u8 = @splat('-');
var oneshot_hits: Counter = .init(0);
var periodic_hits: Counter = .init(0);

fn swi0() void {
    c6.regs.INTPRI.CPU_INTR_FROM_CPU_0.write(.{}); // level interrupt: clear at the source
    _ = swi_count.fetchAdd(1, .monotonic);
}
fn logOrder(c: u8) void {
    const i = order_n.fetchAdd(1, .monotonic);
    if (i < order.len) order[i] = c;
}
fn swi1() void {
    c6.regs.INTPRI.CPU_INTR_FROM_CPU_1.write(.{});
    logOrder('1');
}
fn swi2() void {
    c6.regs.INTPRI.CPU_INTR_FROM_CPU_2.write(.{});
    logOrder('2');
}
fn onOneShot() void {
    _ = oneshot_hits.fetchAdd(1, .monotonic);
}
fn onPeriodic() void {
    _ = periodic_hits.fetchAdd(1, .monotonic);
}

fn alarmCount2() u32 {
    const p: *volatile u32 = &c6.time.alarm2.count; // bumped by the ISR: never cache it
    return p.*;
}

fn waitFor(c: *Counter, at_least: u32) bool {
    var spins: u32 = 0;
    while (c.load(.monotonic) < at_least) : (spins += 1) {
        if (spins > 2_000_000) return false;
    }
    return true;
}

pub fn main() !void {
    const intr = c6.intr;
    const time = c6.time;
    var ok = true;

    // 1. software interrupt: source -> line -> ISR, three times
    const l0 = try intr.attach(.FROM_CPU_INTR0, &swi0, .{ .priority = 1 });
    intr.globalEnable();
    for (1..4) |i| {
        c6.regs.INTPRI.CPU_INTR_FROM_CPU_0.write(.{ .CPU_INTR_FROM_CPU_0 = true });
        if (!waitFor(&swi_count, @intCast(i))) ok = false;
    }
    const swi = swi_count.load(.monotonic);
    if (swi != 3) ok = false;
    c6.print("SWI {s} line={d} count={d}\n", .{ if (swi == 3) "OK" else "FAIL", l0, swi });

    // 2. priority: raise both while masked; priority 9 must run before priority 3
    _ = try intr.attach(.FROM_CPU_INTR1, &swi1, .{ .priority = 3 });
    _ = try intr.attach(.FROM_CPU_INTR2, &swi2, .{ .priority = 9 });
    intr.globalDisable();
    c6.regs.INTPRI.CPU_INTR_FROM_CPU_1.write(.{ .CPU_INTR_FROM_CPU_1 = true });
    c6.regs.INTPRI.CPU_INTR_FROM_CPU_2.write(.{ .CPU_INTR_FROM_CPU_2 = true });
    const pend = intr.pending();
    intr.globalEnable();
    _ = waitFor(&order_n, 2);
    const prio_ok = std.mem.eql(u8, order[0..2], "21");
    if (!prio_ok) ok = false;
    c6.print("PRIO {s} order={s} pending_while_masked=0x{x}\n", .{ if (prio_ok) "OK" else "FAIL", order[0..2], pend });

    // 3. time base
    const t0 = time.ticks();
    time.delayUs(2000);
    const dt = time.ticks() - t0;
    const delay_ok = dt >= 2000 * time.ticks_per_us;
    if (!delay_ok) ok = false;
    c6.print("DELAY {s} dt_ticks>=32000:{}\n", .{ if (delay_ok) "OK" else "FAIL", delay_ok });

    // 4. one-shot: exactly one callback, no re-fire
    try time.startOneShot(1 * time.ticks_per_us * 1000, &onOneShot);
    const fired = waitFor(&oneshot_hits, 1);
    time.delayUs(3000);
    const once = fired and oneshot_hits.load(.monotonic) == 1;
    if (!once) ok = false;
    c6.print("ONESHOT {s} hits={d}\n", .{ if (once) "OK" else "FAIL", oneshot_hits.load(.monotonic) });

    // 5. periodic: repeats, then stops cleanly
    try time.startPeriodic(@intCast(time.ticks_per_us * 500), &onPeriodic); // 500 us
    const rep = waitFor(&periodic_hits, 5);
    time.stopAlarm();
    const n1 = periodic_hits.load(.monotonic);
    time.delayUs(3000);
    const stopped = periodic_hits.load(.monotonic) == n1;
    if (!rep or !stopped) ok = false;
    c6.print("PERIODIC {s} hits>=5:{} stopped:{}\n", .{ if (rep and stopped) "OK" else "FAIL", rep, stopped });

    // 6. a periodic alarm must run again after stop(), however long it stayed stopped
    var good: u32 = 0;
    for (0..6) |round| {
        try time.alarm2.startPeriodic(@intCast(time.ticks_per_us * 1000), &onPeriodic); // 1 ms
        const c0 = alarmCount2();
        time.delayMs(20);
        const n = alarmCount2() - c0;
        time.alarm2.stop();
        const c1 = alarmCount2();
        time.delayMs(5);
        const quiet = alarmCount2() - c1;
        if (n >= 18 and n <= 22 and quiet == 0) good += 1;
        time.delayMs(7 * @as(u32, @intCast(round)));
    }
    ok = ok and good == 6;
    c6.print("RESTART {s} good_rounds={d}/6\n", .{ if (good == 6) "OK" else "FAIL", good });

    c6.print("{s}\n", .{if (ok) "IRQ ALL OK" else "IRQ FAILED"});
}
