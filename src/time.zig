//! System timer (SYSTIMER): 52-bit free-running counter @ 16 MHz, plus one
//! alarm (COMP0 / TARGET0). TRM chapter 13.
const std = @import("std");
const regs = @import("regs");
const intr = @import("intr.zig");

pub const tick_hz: u64 = 16_000_000;
pub const ticks_per_us: u64 = tick_hz / 1_000_000;

pub fn init() void {
    regs.SYSTIMER.CONF.modify(.{ .CLK_EN = true, .TIMER_UNIT0_WORK_EN = true });
}

/// Raw counter value (UNIT0). The counter lives in the CNT_CLK domain, so it
/// must be latched first (TRM 13.4.4).
pub fn ticks() u64 {
    const st = regs.SYSTIMER;
    st.UNIT0_OP.write(.{ .TIMER_UNIT0_UPDATE = true });
    while (!st.UNIT0_OP.read().TIMER_UNIT0_VALUE_VALID) {}
    const lo: u64 = st.UNIT0_VALUE_LO.read().TIMER_UNIT0_VALUE_LO;
    const hi: u64 = st.UNIT0_VALUE_HI.read().TIMER_UNIT0_VALUE_HI;
    return (hi << 32) | lo;
}

pub fn micros() u64 {
    return ticks() / ticks_per_us;
}

pub fn delayUs(us: u64) void {
    const end = ticks() + us * ticks_per_us;
    while (ticks() < end) {}
}

pub fn delayMs(ms: u64) void {
    delayUs(ms * 1000);
}

// ---------------------------------------------------------------- alarms

pub const Callback = *const fn () void;

fn setBit(reg: anytype, comptime field: []const u8, v: bool) void {
    var x = reg.read();
    @field(x, field) = v;
    reg.write(x);
}

/// One of the three SYSTIMER comparators (n = 0, 1, 2), each with its own
/// interrupt. `alarm0` backs the top-level `startOneShot`/`startPeriodic`;
/// the scheduler owns `alarm1`; `alarm2` is free.
pub fn Alarm(comptime n: u2) type {
    const N = std.fmt.comptimePrint("{d}", .{n});
    const Mode = enum { off, one_shot, periodic };
    return struct {
        var mode: Mode = .off;
        var callback: ?Callback = null;
        var line: ?intr.Line = null;
        /// Number of alarm interrupts served since boot.
        pub var count: u32 = 0;

        const st = regs.SYSTIMER;

        fn isr() void {
            // A one-shot whose target is in the past stays asserted (level): switch
            // the comparator off *before* clearing, or it would re-fire forever.
            if (mode == .one_shot) {
                setBit(&st.CONF, "TARGET" ++ N ++ "_WORK_EN", false);
                setBit(&st.INT_ENA, "TARGET" ++ N ++ "_INT_ENA", false);
                mode = .off;
            }
            var clr = @TypeOf(st.INT_CLR).Fields{};
            @field(clr, "TARGET" ++ N ++ "_INT_CLR") = true;
            st.INT_CLR.write(clr);
            count +%= 1;
            if (callback) |cb| cb();
        }

        fn ensureAttached() !void {
            if (line == null) line = try intr.attach(@field(intr.Source, "SYSTIMER_TARGET" ++ N), &isr, .{ .priority = 1 });
        }

        pub fn stop() void {
            setBit(&st.INT_ENA, "TARGET" ++ N ++ "_INT_ENA", false);
            setBit(&st.CONF, "TARGET" ++ N ++ "_WORK_EN", false);
            var clr = @TypeOf(st.INT_CLR).Fields{};
            @field(clr, "TARGET" ++ N ++ "_INT_CLR") = true;
            st.INT_CLR.write(clr);
            mode = .off;
        }

        fn load() void {
            var l = @TypeOf(@field(st, "COMP" ++ N ++ "_LOAD")).Fields{};
            @field(l, "TIMER_COMP" ++ N ++ "_LOAD") = true;
            @field(st, "COMP" ++ N ++ "_LOAD").write(l); // synchronize into the CNT_CLK domain
        }

        fn arm() void {
            setBit(&st.CONF, "TARGET" ++ N ++ "_WORK_EN", true);
            setBit(&st.INT_ENA, "TARGET" ++ N ++ "_INT_ENA", true);
        }

        /// Call `cb` (in interrupt context) once at absolute time `at` (counter ticks).
        /// A time in the past fires immediately.
        pub fn startOneShotAt(at: u64, cb: Callback) !void {
            try ensureAttached();
            stop();
            callback = cb;
            mode = .one_shot;
            const conf = &@field(st, "TARGET" ++ N ++ "_CONF");
            var c = @TypeOf(conf.*).Fields{};
            @field(c, "TARGET" ++ N ++ "_PERIOD_MODE") = false;
            conf.write(c);
            const hi = &@field(st, "TARGET" ++ N ++ "_HI");
            const lo = &@field(st, "TARGET" ++ N ++ "_LO");
            var h = @TypeOf(hi.*).Fields{};
            @field(h, "TIMER_TARGET" ++ N ++ "_HI") = @truncate(at >> 32);
            hi.write(h);
            var l = @TypeOf(lo.*).Fields{};
            @field(l, "TIMER_TARGET" ++ N ++ "_LO") = @truncate(at);
            lo.write(l);
            load();
            arm();
        }

        /// Call `cb` once, `delay_ticks` from now.
        pub fn startOneShot(delay_ticks: u64, cb: Callback) !void {
            try startOneShotAt(ticks() + delay_ticks, cb);
        }

        /// Call `cb` every `period_ticks` (max 2^26-1 ticks = ~4.19 s).
        pub fn startPeriodic(period_ticks: u26, cb: Callback) !void {
            try ensureAttached();
            stop();
            callback = cb;
            mode = .periodic;
            const conf = &@field(st, "TARGET" ++ N ++ "_CONF");
            // Prime the comparator: its running target is only taken over from TARGETn_HI/LO while the
            // alarm is in *target* mode. Without this step a periodic alarm that was stopped once never
            // fires again (seen on the emulator after any stop(); it works after a one-shot).
            var prime = @TypeOf(conf.*).Fields{};
            @field(prime, "TARGET" ++ N ++ "_PERIOD_MODE") = false;
            conf.write(prime);
            const first = ticks() + period_ticks;
            const hi = &@field(st, "TARGET" ++ N ++ "_HI");
            const lo = &@field(st, "TARGET" ++ N ++ "_LO");
            var h = @TypeOf(hi.*).Fields{};
            @field(h, "TIMER_TARGET" ++ N ++ "_HI") = @truncate(first >> 32);
            hi.write(h);
            var l = @TypeOf(lo.*).Fields{};
            @field(l, "TIMER_TARGET" ++ N ++ "_LO") = @truncate(first);
            lo.write(l);
            load();
            // now switch to period mode
            var c = @TypeOf(conf.*).Fields{};
            @field(c, "TARGET" ++ N ++ "_PERIOD") = period_ticks;
            @field(c, "TARGET" ++ N ++ "_PERIOD_MODE") = true;
            conf.write(c);
            load();
            arm();
        }
    };
}

pub const alarm0 = Alarm(0);
pub const alarm1 = Alarm(1);
pub const alarm2 = Alarm(2);

// Compatibility aliases for alarm 0
pub const startOneShot = alarm0.startOneShot;
pub const startPeriodic = alarm0.startPeriodic;
pub const stopAlarm = alarm0.stop;
