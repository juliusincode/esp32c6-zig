//! Memory protection: (1) code and constants are read/execute-only, (2) a task that overruns its
//! stack faults *at the first access below it* and the neighbouring memory stays intact.
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const Counter = std.atomic.Value(u32);
var faults: Counter = .init(0);
var last_cause: Counter = .init(0);
var last_addr: Counter = .init(0);
var last_region: [64]u8 = undefined;
var last_region_len: Counter = .init(0);

fn regionOf(addr: usize, buf: []u8) []const u8 {
    return c6.pmp.describe(addr, buf) orelse "(unnamed)";
}

// One 256-byte sentinel block directly below the victim's stack object: the victim's guard is the
// next 256 bytes, so after an overrun the sentinel must still hold its pattern.
const Victim = extern struct {
    sentinel: [256]u8 align(256),
    stack: sched.Stack(2048),
};
var victim: Victim = undefined;
var task: sched.Task = undefined;
var depth: u32 = 0;

fn sentinelIntact() bool {
    for (victim.sentinel) |b| if (b != 0xA7) return false;
    return true;
}

fn hook(f: *c6.trap.Frame) bool {
    if (f.mcause != 5 and f.mcause != 7) return false;
    var nb: [64]u8 = undefined;
    const region = regionOf(f.mtval, &nb);
    if (std.mem.startsWith(u8, region, "stack guard")) {
        // the overrun: report and stop (resuming a task whose sp is in its guard makes no sense)
        const in_guard = f.mtval >= @intFromPtr(&victim.stack.guard) and f.mtval < @intFromPtr(&victim.stack.guard) + sched.guard_size;
        const intact = sentinelIntact();
        c6.print("GUARD {s} fault={d} region='{s}' in_guard={} neighbour_intact={} frames={d}\n", .{ if (in_guard and intact) "OK" else "FAIL", f.mcause, region, in_guard, intact, depth });
        c6.print("{s}\n", .{if (in_guard and intact) "GUARD ALL OK" else "GUARD FAILED"});
        c6.system.halt();
    }
    // code/rodata violation of the main thread: count it, remember it, skip the store
    faults.store(faults.load(.monotonic) + 1, .monotonic);
    last_cause.store(f.mcause, .monotonic);
    last_addr.store(@intCast(f.mtval), .monotonic);
    last_region_len.store(@intCast(region.len), .monotonic);
    @memcpy(last_region[0..region.len], region);
    f.advance();
    return true;
}

noinline fn deep(n: u32) u32 {
    depth = n;
    var buf: [48]u8 = undefined; // ~64-byte frames: smaller than the guard, so none can jump over it
    @memset(&buf, @truncate(n));
    std.mem.doNotOptimizeAway(&buf);
    return deep(n + 1) +% buf[n % 48];
}
fn overrun(_: ?*anyopaque) void {
    c6.print("victim: recursing until something stops me\n", .{});
    _ = deep(0);
}

export const rodata_probe: [4]u8 = .{ 1, 2, 3, 4 };
var data_probe: u32 = 5;
var bss_probe: u32 = 0;

noinline fn code_probe() u32 {
    return 42;
}

pub fn main() !void {
    c6.trap.exception_hook = &hook;
    var ok = true;

    // 1. writing into code is refused, reading and executing are fine
    const code_p: *volatile u32 = @ptrFromInt(@intFromPtr(&code_probe));
    const before_word = code_p.*;
    faults.store(0, .monotonic);
    code_p.* = 0;
    const f1 = faults.load(.monotonic);
    const code_ok = f1 == 1 and last_cause.load(.monotonic) == 7 and std.mem.eql(u8, last_region[0..last_region_len.load(.monotonic)], "read-only code/rodata") and code_p.* == before_word and code_probe() == 42;
    ok = ok and code_ok;
    c6.print("CODE {s} faults={d} cause={d} region='{s}' word_unchanged={} still_runs={}\n", .{ if (code_ok) "OK" else "FAIL", f1, last_cause.load(.monotonic), last_region[0..last_region_len.load(.monotonic)], code_p.* == before_word, code_probe() == 42 });

    // 2. the same for constants
    const ro_p: *volatile u8 = @ptrCast(@constCast(&rodata_probe[0]));
    faults.store(0, .monotonic);
    ro_p.* = 9;
    const rodata_ok = faults.load(.monotonic) == 1 and rodata_probe[0] == 1;
    ok = ok and rodata_ok;
    c6.print("RODATA {s} faults={d} value_unchanged={}\n", .{ if (rodata_ok) "OK" else "FAIL", faults.load(.monotonic), rodata_probe[0] == 1 });

    // 3. reads of code/rodata and writes to RAM are not affected
    faults.store(0, .monotonic);
    const rd = @as(*volatile u8, @ptrCast(@constCast(&rodata_probe[2]))).*;
    const cw = code_p.*;
    @as(*volatile u32, &data_probe).* = 6;
    @as(*volatile u32, &bss_probe).* = 7;
    var local: u32 = 8;
    @as(*volatile u32, &local).* = 9;
    const normal_ok = faults.load(.monotonic) == 0 and rd == 3 and cw == before_word and data_probe == 6 and bss_probe == 7 and local == 9;
    ok = ok and normal_ok;
    c6.print("NORMAL {s} no_fault_on_reads_and_ram_writes={}\n", .{ if (normal_ok) "OK" else "FAIL", faults.load(.monotonic) == 0 });

    // 4. the stack guard; this scenario ends in the exception hook
    @memset(&victim.sentinel, 0xA7);
    try sched.spawnStack(&task, &victim.stack, overrun, null, "victim");
    const hw = task.hw_guarded;
    c6.print("SPAWN {s} hw_guarded={} pmp_entries_free={d}\n", .{ if (hw) "OK" else "FAIL", hw, c6.pmp.entriesFree() });
    if (!ok or !hw) {
        c6.print("GUARD FAILED\n", .{});
        return;
    }
    sched.run();
    c6.print("GUARD FAILED run returned without a fault\n", .{});
}
