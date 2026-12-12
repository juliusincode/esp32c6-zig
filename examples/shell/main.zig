//! An interactive shell as a framework application: UART0 RX interrupt -> ring -> shell task
//! (priority 3), a blinker (1) and a CPU-burning task (0) under preemption, and commands that use
//! GPIO, I2C and SPI+SD from task context. Try it:  zig build run -Dapp=shell -Demu=... then pass
//! the devices, e.g. --i2c-dev 0:0x20 --sd card.img,cs=10  (build.zig's test feeds a whole session).
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;
const gpio = c6.gpio;
const i2c = c6.i2c;
const spi = c6.spi;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const Rx = c6.uart.Port(0, 128);

// ---------------------------------------------------------------- background tasks
const Counter = std.atomic.Value(u32);
var shutdown: Counter = .init(0);
var blinks: Counter = .init(0);
var load_loops: Counter = .init(0);
const led: gpio.Pin = .{ .n = 8 };

fn blinker(_: ?*anyopaque) void {
    gpio.configure(led, .{ .mode = .output });
    while (shutdown.load(.monotonic) == 0) {
        gpio.toggle(led);
        _ = blinks.fetchAdd(1, .monotonic);
        sched.sleepMs(2);
    }
}
fn burner(_: ?*anyopaque) void { // lowest priority: soaks up every idle cycle
    while (shutdown.load(.monotonic) == 0) _ = load_loops.fetchAdd(1, .monotonic);
}

// ---------------------------------------------------------------- commands
fn parseHex(s: []const u8) ?u8 {
    return std.fmt.parseInt(u8, std.mem.trimStart(u8, s, "0x"), 16) catch null;
}

fn gpioCmd(a: []const []const u8) void {
    const usage = "usage: gpio get <pin> | gpio set <pin> <0|1>\n";
    if (a.len < 3) return c6.print(usage, .{});
    const pin_n = std.fmt.parseInt(u5, a[2], 10) catch return c6.print(usage, .{});
    if (pin_n >= gpio.pad_count) return c6.print("gpio: pin {d} out of range\n", .{pin_n});
    const p = gpio.Pin.init(pin_n);
    if (std.mem.eql(u8, a[1], "set") and a.len == 4) {
        gpio.configure(p, .{ .mode = .input_output });
        gpio.set(p, a[3][0] == '1');
        c6.print("gpio{d}={d}\n", .{ pin_n, @intFromBool(gpio.outputLevel(p)) });
    } else if (std.mem.eql(u8, a[1], "get")) {
        gpio.configure(p, .{ .mode = .input_output });
        c6.print("gpio{d}={d}\n", .{ pin_n, @intFromBool(gpio.read(p)) });
    } else c6.print(usage, .{});
}

var i2c_ready = false;
fn i2cCmd(a: []const []const u8) void {
    const usage = "usage: i2c scan | i2c rd <addr> <reg> <n>   (hex)\n";
    if (!i2c_ready) {
        i2c.init(.{ .sda = .init(6), .scl = .init(7) }) catch return c6.print("i2c: init failed\n", .{});
        i2c_ready = true;
    }
    if (a.len == 2 and std.mem.eql(u8, a[1], "scan")) {
        const found = i2c.scan();
        c6.print("found:", .{});
        for (0..128) |x| if (found >> @intCast(x) & 1 != 0) c6.print(" 0x{x}", .{x});
        c6.print("\n", .{});
    } else if (a.len == 5 and std.mem.eql(u8, a[1], "rd")) {
        const addr = parseHex(a[2]) orelse return c6.print(usage, .{});
        const reg = parseHex(a[3]) orelse return c6.print(usage, .{});
        const n = std.fmt.parseInt(usize, a[4], 10) catch return c6.print(usage, .{});
        var buf: [16]u8 = undefined;
        if (n == 0 or n > buf.len or addr > 0x7f) return c6.print(usage, .{});
        i2c.writeRead(@intCast(addr), &.{reg}, buf[0..n]) catch |e| return c6.print("i2c: {s}\n", .{@errorName(e)});
        c6.print("read:", .{});
        for (buf[0..n]) |b| c6.print(" 0x{x:0>2}", .{b});
        c6.print("\n", .{});
    } else c6.print(usage, .{});
}

// SD card in SPI mode (the emulator's card: `--sd FILE,cs=10`)
const sd_cs: gpio.Pin = .{ .n = 10 };
var cs: spi.ChipSelect = undefined;
var sd_sdhc = false;
var sd_ready = false;

fn sdCmdRaw(cmd: u8, arg: u32, crc: u8) !u8 {
    _ = try spi.exchange(0xFF);
    try spi.write(&[6]u8{ 0x40 | cmd, @truncate(arg >> 24), @truncate(arg >> 16), @truncate(arg >> 8), @truncate(arg), crc });
    var r: u8 = 0xFF;
    for (0..16) |_| {
        r = try spi.exchange(0xFF);
        if (r & 0x80 == 0) break;
    }
    return r;
}

fn sdInit() !bool {
    cs = spi.ChipSelect.init(sd_cs);
    try spi.init(.{ .sclk = .init(6), .mosi = .init(5), .miso = .init(2), .freq_hz = 400_000 });
    spi.acquire();
    defer spi.release();
    for (0..10) |_| _ = try spi.exchange(0xFF);
    cs.select();
    defer {
        cs.deselect();
        _ = spi.exchange(0xFF) catch {};
    }
    if (try sdCmdRaw(0, 0, 0x95) != 0x01) return false;
    var r7: [4]u8 = undefined;
    if (try sdCmdRaw(8, 0x1AA, 0x87) != 0x01) return false;
    try spi.read(&r7);
    var ready = false;
    for (0..1000) |_| {
        _ = try sdCmdRaw(55, 0, 0x01);
        if (try sdCmdRaw(41, 0x4000_0000, 0x01) == 0) {
            ready = true;
            break;
        }
        sched.sleepUs(100);
    }
    if (!ready) return false;
    var ocr: [4]u8 = undefined;
    if (try sdCmdRaw(58, 0, 0x01) != 0) return false;
    try spi.read(&ocr);
    sd_sdhc = ocr[0] & 0x40 != 0;
    _ = try spi.setFrequency(10_000_000);
    return true;
}

fn sdReadBlock(block: u32, out: *[512]u8) !bool {
    spi.acquire();
    defer spi.release();
    cs.select();
    defer {
        cs.deselect();
        _ = spi.exchange(0xFF) catch {};
    }
    if (try sdCmdRaw(17, if (sd_sdhc) block else block * 512, 0x01) != 0) return false;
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

fn sdCmd(a: []const []const u8) void {
    const usage = "usage: sd init | sd read <block>\n";
    if (a.len == 2 and std.mem.eql(u8, a[1], "init")) {
        const ok = sdInit() catch |e| return c6.print("sd: {s}\n", .{@errorName(e)});
        sd_ready = ok;
        if (ok) c6.print("sd: ready sdhc={}\n", .{sd_sdhc}) else c6.print("sd: no card\n", .{});
    } else if (a.len == 3 and std.mem.eql(u8, a[1], "read")) {
        if (!sd_ready) return c6.print("sd: run 'sd init' first\n", .{});
        const block = std.fmt.parseInt(u32, a[2], 10) catch return c6.print(usage, .{});
        var buf: [512]u8 = undefined;
        const ok = sdReadBlock(block, &buf) catch |e| return c6.print("sd: {s}\n", .{@errorName(e)});
        if (!ok) return c6.print("sd: read failed\n", .{});
        c6.print("block {d}:", .{block});
        for (buf[0..8]) |b| c6.print(" {x:0>2}", .{b});
        c6.print(" ...\n", .{});
    } else c6.print(usage, .{});
}

fn loadCmd(_: []const []const u8) void {
    c6.print("load: blinker toggled {d} times, burner looped {d} times, preemptions {d}\n", .{ blinks.load(.monotonic), load_loops.load(.monotonic), sched.preemptions });
}

fn shutdownCmd(_: []const []const u8) void {
    shutdown.store(1, .monotonic);
    c6.print("shutting down background tasks\n", .{});
}

const Sh = c6.shell.Shell(Rx, &.{
    .{ .name = "gpio", .help = "gpio get <pin> | gpio set <pin> <0|1>", .run = gpioCmd },
    .{ .name = "i2c", .help = "i2c scan | i2c rd <addr> <reg> <n>", .run = i2cCmd },
    .{ .name = "sd", .help = "sd init | sd read <block>", .run = sdCmd },
    .{ .name = "load", .help = "background task statistics", .run = loadCmd },
    .{ .name = "halt", .help = "stop the background tasks", .run = shutdownCmd },
});

fn shellTask(_: ?*anyopaque) void {
    Sh.run(.{ .prompt = "c6", .numbered = true, .banner = "esp32c6-zig shell" });
    shutdown.store(1, .monotonic);
}

var tasks: [3]sched.Task = undefined;
var shell_stack: sched.Stack(8192) = undefined;
var blink_stack: sched.Stack(2048) = undefined;
var burn_stack: sched.Stack(2048) = undefined;

pub fn main() !void {
    // threshold 1: every received byte raises an interrupt, so the shell wakes immediately
    // (the emulator never raises the RX-timeout interrupt that would flush a partial FIFO)
    try Rx.init(.{ .baud = null, .rx_fifo_threshold = 1 });
    sched.enablePreemption(1000);
    try sched.spawnStack(&tasks[0], &shell_stack, shellTask, null, "shell");
    try sched.spawnStack(&tasks[1], &blink_stack, blinker, null, "blinker");
    try sched.spawnStack(&tasks[2], &burn_stack, burner, null, "burner");
    sched.setPriority(&tasks[0], 3);
    sched.setPriority(&tasks[1], 1);
    sched.setPriority(&tasks[2], 0);
    sched.run();
    // 17 scripted commands: if input only trickled in via the 1 s polling timeout instead of the RX
    // interrupt waking the shell task, this would take ~17 s
    const session_ms = c6.time.micros() / 1000;
    c6.print("RESPONSIVE {s} session_ms={d}\n", .{ if (session_ms < 2000) "OK" else "FAIL", session_ms });
    c6.print("SHELL DONE\n", .{});
}
