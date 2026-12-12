//! Four boots in one run, each proving a reset path and its reported reason:
//!   power-on -> sw CPU reset -> MWDT0 CPU reset -> MWDT0 system reset
//! (reset.systemReset() is not exercised: esp-emu does not model that path.)
//! State survives the resets in .noinit (SRAM is retained). A *fed* watchdog
//! must not fire.
const std = @import("std");
const c6 = @import("c6");

comptime {
    _ = c6;
}
pub const panic = c6.panic;

export var magic: u32 linksection(".noinit") = undefined;
export var stage: u32 linksection(".noinit") = undefined;

var wdt_irq_ticks: u64 = 0;
var wdt_irq_hit: std.atomic.Value(u32) = .init(0);

fn wdtIsr() void {
    wdt_irq_ticks = c6.time.ticks();
    c6.regs.TIMG0.INT_CLR_TIMERS.write(.{ .WDT_INT_CLR = true });
    c6.wdt.mwdt0Stop(); // one shot: level interrupt would otherwise re-fire
    wdt_irq_hit.store(1, .release);
}

fn expect(want: c6.reset.Reason) void {
    const got = c6.reset.reason();
    c6.print("RESET stage={d} reason={s}(0x{x}) {s}\n", .{ stage, got.name(), @intFromEnum(got), if (got == want) "OK" else "MISMATCH" });
    if (got != want) {
        c6.print("RESET FAILED\n", .{});
        c6.system.halt();
    }
}

pub fn main() void {
    if (magic != 0xC0DE_0006) { // first boot after power-on
        magic = 0xC0DE_0006;
        stage = 0;
    }
    switch (stage) {
        0 => {
            expect(.power_on);
            stage = 1;
            c6.print("-> software CPU reset\n", .{});
            c6.reset.cpuReset();
        },
        1 => {
            expect(.sw_cpu);
            // timing: the "interrupt" action must fire after ~40 ms (validates prescaler + timeout)
            _ = c6.intr.attach(.TG0_WDT_LEVEL, &wdtIsr, .{ .priority = 1 }) catch unreachable;
            c6.regs.TIMG0.INT_ENA_TIMERS.modify(.{ .WDT_INT_ENA = true });
            c6.intr.globalEnable();
            const t0 = c6.time.ticks();
            c6.wdt.mwdt0Start(40, .interrupt);
            var spins: u32 = 0;
            while (wdt_irq_hit.load(.acquire) == 0 and spins < 20_000_000) : (spins += 1) {}
            const ms = (wdt_irq_ticks -% t0) / (c6.time.tick_hz / 1000);
            const timing_ok = wdt_irq_hit.load(.acquire) == 1 and ms >= 30 and ms <= 200;
            c6.print("WDT IRQ {s} elapsed_ms={d} (configured 40)\n", .{ if (timing_ok) "OK" else "BAD", ms });
            if (!timing_ok) c6.system.halt();
            c6.intr.globalDisable();
            // a fed watchdog must stay quiet: feed every 10 ms for ~150 ms
            c6.wdt.mwdt0Start(60, .reset_cpu);
            for (0..15) |_| {
                c6.time.delayMs(10);
                c6.wdt.mwdt0Feed();
            }
            c6.print("FED WATCHDOG survived\n", .{});
            stage = 2;
            c6.print("-> starving MWDT0 (CPU reset)\n", .{});
            while (true) {} // no feed
        },
        2 => {
            expect(.mwdt0_cpu);
            stage = 3;
            c6.wdt.mwdt0Start(50, .reset_system);
            c6.print("-> starving MWDT0 (system reset)\n", .{});
            while (true) {}
        },
        else => {
            expect(.mwdt0_core);
            c6.print("RESET ALL OK\n", .{});
        },
    }
}
