//! UART self-test. Needs (build.zig passes them) scripted console input:
//!   LINE> -> "hello world\r\n"   LINE2> -> "second\n"   READY> -> "ping 123\n"
//!   FLOOD> -> 50 digits + "\n" (51 bytes)    WAKE> -> "go\n"
//! The emulator does not time UART bytes, check parity/data width, or raise the RX-timeout
//! interrupt, so those are covered at register level (readback) and by the reader-side drain.
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const flood_bytes: u32 = 51; // length of the FLOOD> payload in build.zig (50 digits + LF)
const U0 = c6.uart.Port(0, 32);
const U1 = c6.uart.Port(1, 16);

fn ppm(actual: u32, want: u32) u64 {
    const d: u64 = if (actual > want) actual - want else want - actual;
    return d * 1_000_000 / want;
}

// ---- WAKE test (scheduler) ----------------------------------------------------------
var wake_byte: ?u8 = null;
var wake_us: u64 = 0;
fn reader(_: ?*anyopaque) void {
    const t0 = c6.time.micros();
    wake_byte = U0.readBlocking(1_000_000);
    wake_us = c6.time.micros() - t0;
}
fn sender(_: ?*anyopaque) void {
    sched.sleepMs(5);
    c6.print("WAKE>\n", .{}); // the emulator answers this prompt with "go\n"
}
var t_reader: sched.Task = undefined;
var t_sender: sched.Task = undefined;
var s_reader: sched.Stack(2048) = undefined;
var s_sender: sched.Stack(2048) = undefined;

pub fn main() !void {
    var ok = true;

    // ---- 1. baud divider registers on UART1 ----------------------------------------------
    var baud_ok = true;
    var worst: u64 = 0;
    const bauds = [_]u32{ 300, 1200, 9600, 19200, 57600, 115_200, 230_400, 460_800, 921_600, 1_000_000, 2_000_000 };
    for (bauds) |b| {
        const want = try c6.baud.compute(40_000_000, b);
        try U1.init(.{ .baud = b });
        const d = c6.regs.UART1.CLKDIV.read();
        const cc = c6.regs.UART1.CLK_CONF.read();
        const regs_match = d.CLKDIV == want.clkdiv and d.FRAG == want.frag and cc.SCLK_DIV_NUM == want.sclk_div - 1 and cc.SCLK_SEL == 3;
        const e = ppm(U1.baud(), b);
        worst = @max(worst, e);
        if (!regs_match or e > 2000) baud_ok = false; // within 0.2 %
    }
    // out-of-range rates are refused and leave the port usable
    const too_fast = U1.setBaud(3_000_000);
    const too_slow = U1.setBaud(10);
    const refuse_ok = too_fast == error.BaudTooHigh and too_slow == error.BaudTooLow and U1.baud() == 2_000_000;
    ok = ok and baud_ok and refuse_ok;
    c6.print("BAUD {s} rates={d} worst_error_ppm={d} refuses_bad={}\n", .{ if (baud_ok and refuse_ok) "OK" else "FAIL", bauds.len, worst, refuse_ok });

    // ---- 2. frame format registers --------------------------------------------------------
    const Frame = struct { cfg: c6.uart.Config, bits: u2, pen: bool, odd: bool, stop: u2 };
    const frames = [_]Frame{
        .{ .cfg = .{ .data_bits = 8 }, .bits = 3, .pen = false, .odd = false, .stop = 1 },
        .{ .cfg = .{ .data_bits = 7, .parity = .even, .stop_bits = .two }, .bits = 2, .pen = true, .odd = false, .stop = 3 },
        .{ .cfg = .{ .data_bits = 8, .parity = .odd }, .bits = 3, .pen = true, .odd = true, .stop = 1 },
        .{ .cfg = .{ .data_bits = 5, .stop_bits = .one_and_half }, .bits = 0, .pen = false, .odd = false, .stop = 2 },
    };
    var frame_ok = true;
    for (frames) |f| {
        try U1.init(f.cfg);
        const c0 = c6.regs.UART1.CONF0.read();
        if (c0.BIT_NUM != f.bits or c0.PARITY_EN != f.pen or c0.PARITY != f.odd or c0.STOP_BIT_NUM != f.stop) frame_ok = false;
    }
    const bad_frame = U1.init(.{ .data_bits = 9 }) == error.BadFrame;
    ok = ok and frame_ok and bad_frame;
    c6.print("FRAME {s} combos={d} rejects_9_bits={}\n", .{ if (frame_ok and bad_frame) "OK" else "FAIL", frames.len, bad_frame });

    // ---- 3. console readLine (polled) --------------------------------------------------------
    var lb: [64]u8 = undefined;
    c6.print("LINE>\n", .{});
    const l1 = c6.console.readLine(&lb);
    var l1c: [32]u8 = undefined;
    @memcpy(l1c[0..l1.len], l1); // keep it: the second call reuses the buffer
    const l1s = l1c[0..l1.len];
    c6.print("LINE2>\n", .{});
    const l2 = c6.console.readLine(&lb);
    const line_ok = std.mem.eql(u8, l1s, "hello world") and std.mem.eql(u8, l2, "second");
    ok = ok and line_ok;
    c6.print("LINE {s} '{s}' '{s}'\n", .{ if (line_ok) "OK" else "FAIL", l1s, l2 });

    // ---- 4. interrupt-driven RX on UART0 ------------------------------------------------------
    try U0.init(.{ .baud = null, .rx_fifo_threshold = 1 }); // leave the console setup alone

    c6.intr.globalEnable(); // Port.init() attaches the ISR but never enables interrupts globally

    // ISR-only delivery: no reader call may touch the FIFO before we look at the ring
    U0.discardRx();
    const runs0 = U0.isr_runs;
    U0.setLoopback(true);
    U0.write("12345");
    U0.flush();
    c6.time.delayUs(2000);
    U0.setLoopback(false);
    const isr_queued = U0.queued();
    const isr_ok = isr_queued == 5 and U0.isr_runs > runs0;
    ok = ok and isr_ok;
    c6.print("ISR {s} queued_by_isr={d} runs={d}\n", .{ if (isr_ok) "OK" else "FAIL", isr_queued, U0.isr_runs - runs0 });
    U0.discardRx();

    // loopback: 2000 bytes through a 32-byte ring, producer and consumer interleaved
    U0.setLoopback(true);
    var sent: u32 = 0;
    var recvd: u32 = 0;
    var mismatch: u32 = 0;
    const total: u32 = 2000;
    var spin: u32 = 0;
    while (recvd < total and spin < 2_000_000) : (spin += 1) {
        if (sent < total and sent - recvd < 24) {
            U0.writeByte(@truncate(sent *% 7 +% (sent >> 8)));
            sent += 1;
        }
        while (U0.readByte()) |b| {
            if (b != @as(u8, @truncate(recvd *% 7 +% (recvd >> 8)))) mismatch += 1;
            recvd += 1;
        }
    }
    U0.flush();
    U0.setLoopback(false);
    U0.discardRx();
    const loop_ok = recvd == total and mismatch == 0 and U0.dropped == 0 and U0.fifo_overflows == 0;
    ok = ok and loop_ok;
    c6.print("LOOPBACK {s} bytes={d} mismatches={d} dropped={d} hw_overflows={d}\n", .{ if (loop_ok) "OK" else "FAIL", recvd, mismatch, U0.dropped, U0.fifo_overflows });

    // scripted input: wait for the prompt answer
    c6.print("READY>\n", .{});
    var got: [16]u8 = undefined;
    var gn: usize = 0;
    while (U0.readBlocking(2_000_000)) |b| {
        if (b == '\n') break;
        if (gn < got.len) {
            got[gn] = b;
            gn += 1;
        }
    }
    const inj_ok = std.mem.eql(u8, got[0..gn], "ping 123");
    ok = ok and inj_ok;
    c6.print("INJECT {s} line='{s}'\n", .{ if (inj_ok) "OK" else "FAIL", got[0..gn] });

    // flood: 51 bytes into a 32-byte ring that nobody reads: keep the first 32, count the rest
    const dropped0 = U0.dropped;
    c6.print("FLOOD>\n", .{});
    var wait_ms: u32 = 0;
    while (U0.available() < 32 and wait_ms < 3000) : (wait_ms += 1) c6.time.delayMs(1);
    c6.time.delayMs(50); // let the tail of the payload arrive
    const avail = U0.available();
    var first: [32]u8 = undefined;
    const nread = U0.read(&first);
    const flood_ok = avail == 32 and nread == 32 and U0.dropped - dropped0 == flood_bytes - 32 and std.mem.eql(u8, &first, "01234567890123456789012345678901");
    ok = ok and flood_ok;
    c6.print("FLOOD {s} kept={d} dropped={d} first_32_intact={}\n", .{ if (flood_ok) "OK" else "FAIL", avail, U0.dropped - dropped0, std.mem.eql(u8, &first, "01234567890123456789012345678901") });

    // below the FIFO threshold no interrupt fires (and the emulator never raises the RX-timeout one):
    // only the reader-side drain can deliver these 4 bytes
    try U0.init(.{ .baud = null, .rx_fifo_threshold = 16 });
    c6.print("PUMP>\n", .{});
    var pump_buf: [8]u8 = undefined;
    var pn: usize = 0;
    var pump_wait: u32 = 0;
    while (pn < 4 and pump_wait < 3000) : (pump_wait += 1) {
        pn += U0.read(pump_buf[pn..]);
        c6.time.delayMs(1);
    }
    const pump_ok = pn == 4 and std.mem.eql(u8, pump_buf[0..4], "abc\n") and U0.dropped == dropped0 + flood_bytes - 32;
    ok = ok and pump_ok;
    c6.print("PUMP {s} got={d}\n", .{ if (pump_ok) "OK" else "FAIL", pn });
    try U0.init(.{ .baud = null, .rx_fifo_threshold = 1 }); // the task test below relies on the RX interrupt

    // a reader task blocked in readBlocking() must be woken by the RX interrupt, long before its 1 s timeout
    U0.discardRx();
    try sched.spawn(&t_reader, &s_reader.bytes, reader, null, "reader");
    try sched.spawn(&t_sender, &s_sender.bytes, sender, null, "sender");
    sched.run();
    const wake_ok = wake_byte != null and wake_byte.? == 'g' and wake_us < 500_000;
    ok = ok and wake_ok;
    c6.print("WAKE {s} byte={?c} latency_under_500ms={}\n", .{ if (wake_ok) "OK" else "FAIL", wake_byte, wake_us < 500_000 });

    c6.print("{s}\n", .{if (ok) "UART ALL OK" else "UART FAILED"});
}
