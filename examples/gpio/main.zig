//! GPIO self-test using pad loopback (an output pad also feeds its own input):
//! level readback, pull resistors, and edge/level interrupts with dispatch.
const std = @import("std");
const c6 = @import("c6");

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const gpio = c6.gpio;
const Counter = std.atomic.Value(u32);
var hits: Counter = .init(0);
var last_pin: Counter = .init(0xFF);

fn onPin(p: gpio.Pin) void {
    last_pin.store(p.n, .monotonic);
    _ = hits.fetchAdd(1, .monotonic);
}

fn expectHits(want: u32) bool {
    var spins: u32 = 0;
    while (hits.load(.monotonic) < want and spins < 200_000) : (spins += 1) {}
    c6.time.delayUs(50); // let a spurious extra event show up
    return hits.load(.monotonic) == want;
}

pub fn main() !void {
    var ok = true;
    const a = gpio.Pin.init(4);
    const b = gpio.Pin.init(5);
    const c = gpio.Pin.init(6);

    // 1. output -> input loopback on pad 4
    gpio.configure(a, .{ .mode = .input_output });
    gpio.low(a);
    const lo = gpio.read(a);
    gpio.high(a);
    const hi = gpio.read(a);
    gpio.toggle(a);
    const tg = gpio.read(a);
    const loop_ok = !lo and hi and !tg;
    if (!loop_ok) ok = false;
    c6.print("LOOPBACK {s} low={} high={} toggled={}\n", .{ if (loop_ok) "OK" else "FAIL", lo, hi, tg });

    // 2. pull resistors on an undriven input pad
    gpio.configure(c, .{ .mode = .input, .pull = .up });
    c6.time.delayUs(20);
    const up = gpio.read(c);
    gpio.configure(c, .{ .mode = .input, .pull = .down });
    c6.time.delayUs(20);
    const down = gpio.read(c);
    const pull_ok = up and !down;
    if (!pull_ok) ok = false;
    c6.print("PULL {s} up={} down={}\n", .{ if (pull_ok) "OK" else "FAIL", up, down });

    // 3. edge interrupts on pad 5 (loopback)
    gpio.configure(b, .{ .mode = .input_output });
    gpio.low(b);
    try gpio.onInterrupt(b, .rising, &onPin);
    c6.intr.globalEnable();
    gpio.high(b); // rising -> 1 hit
    const r1 = expectHits(1);
    gpio.low(b); // falling must NOT fire
    const r2 = expectHits(1);
    gpio.high(b); // rising again
    const r3 = expectHits(2);
    const edge_ok = r1 and r2 and r3 and last_pin.load(.monotonic) == 5;
    if (!edge_ok) ok = false;
    c6.print("EDGE {s} hits={d} pin={d}\n", .{ if (edge_ok) "OK" else "FAIL", hits.load(.monotonic), last_pin.load(.monotonic) });

    // 4. any-edge counts both directions
    try gpio.onInterrupt(b, .any_edge, &onPin);
    gpio.low(b);
    const e1 = expectHits(3);
    gpio.high(b);
    const e2 = expectHits(4);
    gpio.disableInterrupt(b);
    gpio.low(b);
    const e3 = expectHits(4); // disabled: no more events
    const any_ok = e1 and e2 and e3;
    if (!any_ok) ok = false;
    c6.print("ANYEDGE {s} hits={d} dispatched={d}\n", .{ if (any_ok) "OK" else "FAIL", hits.load(.monotonic), gpio.dispatched });

    c6.print("{s}\n", .{if (ok) "GPIO ALL OK" else "GPIO FAILED"});
}
