//! SPI master self-test. Part 1: the clock divider (transfer-time ratios). Part 2:
//! a real slave, the emulator's SD card in SPI mode (`--sd FILE,cs=10`, whose byte i is
//! (i*31 + (i>>8)*7) & 0xFF): init sequence, CMD17 block reads, CMD24 write + readback.
const std = @import("std");
const c6 = @import("c6");
const spi = c6.spi;
const sched = c6.sched;
const gpio = c6.gpio;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const sclk: gpio.Pin = .{ .n = 6 };
const mosi: gpio.Pin = .{ .n = 7 };
const miso: gpio.Pin = .{ .n = 2 };
const cs_pin: gpio.Pin = .{ .n = 10 };

fn pat(i: usize) u8 {
    return @truncate(i *% 31 +% (i >> 8) *% 7);
}

// ---------------------------------------------------------------- SD card (SPI mode)

var cs: spi.ChipSelect = undefined;

fn sdCmd(cmd: u8, arg: u32, crc: u8) !u8 {
    _ = try spi.exchange(0xFF);
    const frame = [6]u8{ 0x40 | cmd, @truncate(arg >> 24), @truncate(arg >> 16), @truncate(arg >> 8), @truncate(arg), crc };
    try spi.write(&frame);
    var r: u8 = 0xFF;
    for (0..16) |_| {
        r = try spi.exchange(0xFF);
        if (r & 0x80 == 0) break;
    }
    return r;
}

fn sdBlockAddr(block: u32, sdhc: bool) u32 {
    return if (sdhc) block else block * 512;
}

fn sdReadBlock(block: u32, sdhc: bool, out: *[512]u8) !bool {
    spi.acquire(); // tasks sharing the bus must hold it for the whole CS sequence
    defer spi.release();
    cs.select();
    defer {
        cs.deselect();
        _ = spi.exchange(0xFF) catch {};
    }
    if (try sdCmd(17, sdBlockAddr(block, sdhc), 0x01) != 0x00) return false;
    var tok: u8 = 0xFF;
    for (0..2000) |_| {
        tok = try spi.exchange(0xFF);
        if (tok != 0xFF) break;
    }
    if (tok != 0xFE) return false;
    try spi.read(out);
    var crc: [2]u8 = undefined;
    try spi.read(&crc);
    return true;
}

fn sdWriteBlock(block: u32, sdhc: bool, data: *const [512]u8) !bool {
    spi.acquire();
    defer spi.release();
    cs.select();
    defer {
        cs.deselect();
        _ = spi.exchange(0xFF) catch {};
    }
    if (try sdCmd(24, sdBlockAddr(block, sdhc), 0x01) != 0x00) return false;
    _ = try spi.exchange(0xFF);
    _ = try spi.exchange(0xFE); // data token
    try spi.write(data);
    try spi.write(&.{ 0xFF, 0xFF }); // dummy CRC
    const resp = try spi.exchange(0xFF);
    if (resp & 0x1F != 0x05) return false; // 0b00101: data accepted
    for (0..100_000) |_| { // busy: card holds MISO low
        if (try spi.exchange(0xFF) == 0xFF) return true;
    }
    return false;
}

fn clockTest() !bool {
    var ok = true;

    // ---- part 1: clock divider ---------------------------------------------------
    // The emulator ignores PCR_SPI2_CLKM_SEL and always assumes an 80 MHz source, so
    // absolute frequencies cannot be checked there. The *ratio* of transfer times
    // for two divider settings does not depend on the source, and must follow it.
    try spi.init(.{ .sclk = sclk, .mosi = mosi, .miso = miso, .freq_hz = 1_000_000 });
    var scratch: [64]u8 = undefined;
    var best: [3]u64 = undefined;
    for ([_]u32{ 1_000_000, 400_000, 100_000 }, 0..) |f, k| {
        _ = try spi.setFrequency(f);
        var b: u64 = std.math.maxInt(u64);
        for (0..3) |_| {
            const t0 = c6.time.ticks();
            try spi.transfer(null, &scratch, scratch.len);
            b = @min(b, c6.time.ticks() - t0);
        }
        best[k] = b;
    }
    // 100 kHz is programmed as /400 -> 98.5 kHz after rounding up the divider
    const ratio_x100 = best[2] * 100 / best[1]; // expect ~ 4.0 * (400/406) ... ~ 4.0
    const clock_ok = best[0] < best[1] and best[1] < best[2] and ratio_x100 >= 350 and ratio_x100 <= 450;
    ok = ok and clock_ok;
    c6.print("CLOCK {s} ratio_100k_400k={d}.{d:0>2} monotonic={}\n", .{ if (clock_ok) "OK" else "FAIL", ratio_x100 / 100, ratio_x100 % 100, best[0] < best[1] and best[1] < best[2] });
    return ok;
}

fn sdSuite(label: []const u8) !bool {
    var ok = true;
    // ---- part 2: SD card ------------------------------------------------------
    cs = spi.ChipSelect.init(cs_pin);
    try spi.init(.{ .sclk = sclk, .mosi = mosi, .miso = miso, .freq_hz = 400_000 });
    const f_init = spi.frequency();

    for (0..10) |_| _ = try spi.exchange(0xFF); // >= 74 clocks with CS high
    cs.select();
    const r0 = try sdCmd(0, 0, 0x95);
    var r7: [4]u8 = undefined;
    const r8 = try sdCmd(8, 0x1AA, 0x87);
    try spi.read(&r7);
    var acmd: u8 = 0xFF;
    for (0..1000) |_| {
        _ = try sdCmd(55, 0, 0x01);
        acmd = try sdCmd(41, 0x4000_0000, 0x01);
        if (acmd == 0x00) break;
        c6.time.delayUs(100);
    }
    var ocr: [4]u8 = undefined;
    const r58 = try sdCmd(58, 0, 0x01);
    try spi.read(&ocr);
    cs.deselect();
    _ = try spi.exchange(0xFF);

    const sdhc = ocr[0] & 0x40 != 0;
    const init_ok = r0 == 0x01 and r8 == 0x01 and r7[2] == 0x01 and r7[3] == 0xAA and acmd == 0x00 and r58 == 0x00;
    ok = ok and init_ok;
    c6.print("{s} SDINIT {s} cmd0=0x{x} cmd8=0x{x} echo=0x{x}{x} acmd41=0x{x} sdhc={} f={d}Hz\n", .{ label, if (init_ok) "OK" else "FAIL", r0, r8, r7[2], r7[3], acmd, sdhc, f_init });

    // faster clock for data transfers (also exercises runtime divider changes)
    const f_fast = try spi.setFrequency(10_000_000);

    var blk: [512]u8 = undefined;
    var read_ok = true;
    for ([_]u32{ 0, 1, 3, 100 }) |b| {
        const got = sdReadBlock(b, sdhc, &blk) catch false;
        var match = got;
        if (got) for (blk, 0..) |v, i| {
            if (v != pat(@as(usize, b) * 512 + i)) match = false;
        };
        if (!match) read_ok = false;
    }
    ok = ok and read_ok;
    c6.print("{s} SDREAD {s} blocks=4 f={d}Hz\n", .{ label, if (read_ok) "OK" else "FAIL", f_fast });

    // write block 5 with the inverted pattern, read it back, neighbours untouched
    var wr: [512]u8 = undefined;
    for (&wr, 0..) |*v, i| v.* = ~pat(5 * 512 + i);
    const wrote = sdWriteBlock(5, sdhc, &wr) catch false;
    var back: [512]u8 = undefined;
    const rb = sdReadBlock(5, sdhc, &back) catch false;
    var n4: [512]u8 = undefined;
    const r4 = sdReadBlock(4, sdhc, &n4) catch false;
    var neigh = r4;
    if (r4) for (n4, 0..) |v, i| {
        if (v != pat(4 * 512 + i)) neigh = false;
    };
    const write_ok = wrote and rb and std.mem.eql(u8, &back, &wr) and neigh;
    ok = ok and write_ok;
    c6.print("{s} SDWRITE {s} wrote={} readback={} neighbour_intact={}\n", .{ label, if (write_ok) "OK" else "FAIL", wrote, rb and std.mem.eql(u8, &back, &wr), neigh });

    c6.print("{s} SUITE {s}\n", .{ label, if (ok) "OK" else "FAILED" });
    return ok;
}

// ---- the same suite inside a task: now the TRANS_DONE interrupt engine is in charge ----
var task_ok = false;
fn suiteTask(_: ?*anyopaque) void {
    task_ok = sdSuite("[task]") catch false;
}

// ---- CPU must stay free while SD blocks are on the wire; two tasks share the bus ----
var readers_done: u32 = 0;
var ticker_ticks: u32 = 0;
var reader_ok = [2]bool{ true, true };
fn blockReader(arg: ?*anyopaque) void {
    const k: u32 = @intCast(@intFromPtr(arg));
    var blk: [512]u8 = undefined;
    for (0..6) |i| {
        const b: u32 = 10 + k * 20 + @as(u32, @intCast(i));
        const got = sdReadBlock(b, true, &blk) catch false;
        var match = got;
        if (got) for (blk, 0..) |v, j| {
            if (v != pat(@as(usize, b) * 512 + j)) match = false;
        };
        if (!match) reader_ok[k] = false;
    }
    readers_done += 1;
}
fn ticker(_: ?*anyopaque) void {
    while (readers_done < 2) {
        sched.sleepUs(200);
        ticker_ticks += 1;
    }
}
var tasks: [3]sched.Task = undefined;
// sdSuite keeps four 512-byte buffers on its stack, so the suite task needs a big one
var suite_stack: sched.Stack(8192) = undefined;
var stacks: [3]sched.Stack(4096) = undefined;
fn start(i: usize, entry: sched.Entry, arg: ?*anyopaque, name: []const u8) void {
    const stack: []align(16) u8 = if (entry == suiteTask) &suite_stack.bytes else &stacks[i].bytes;
    sched.spawn(&tasks[i], stack, entry, arg, name) catch unreachable;
}

pub fn main() !void {
    var ok = try clockTest();
    ok = ok and try sdSuite("[poll]");

    const irq0 = spi.irqCount();
    start(0, suiteTask, null, "suite");
    sched.run();
    const used_irq = spi.irqCount() > irq0;
    ok = ok and task_ok and used_irq;
    c6.print("TASKMODE {s} interrupts_served={d}\n", .{ if (task_ok and used_irq) "OK" else "FAIL", spi.irqCount() - irq0 });

    start(0, blockReader, @ptrFromInt(0), "reader0");
    start(1, blockReader, @ptrFromInt(1), "reader1");
    start(2, ticker, null, "ticker");
    sched.run();
    const shared_ok = reader_ok[0] and reader_ok[1];
    const cpu_free = ticker_ticks >= 2;
    ok = ok and shared_ok and cpu_free;
    c6.print("SHARED {s} reader0={} reader1={}\n", .{ if (shared_ok) "OK" else "FAIL", reader_ok[0], reader_ok[1] });
    c6.print("CPUFREE {s} ticker_ticks={d}\n", .{ if (cpu_free) "OK" else "FAIL", ticker_ticks });

    c6.print("{s}\n", .{if (ok) "SPI ALL OK" else "SPI FAILED"});
}
