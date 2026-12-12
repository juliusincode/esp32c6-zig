//! SPI master on GP-SPI2, CPU-controlled transfers (TRM chapter 28).
//!
//! Data goes through the sixteen 32-bit buffers W0..W15, so one hardware
//! transaction moves up to 64 bytes full-duplex; longer buffers are split into
//! chunks. Chip select is *software* (a plain GPIO, see `ChipSelect`), which
//! keeps CS asserted across chunks and across multi-part protocols such as SD
//! commands.
//!
//! Pins use the GPIO matrix: SCLK = FSPICLK (signal 63, out), MOSI = FSPID
//! (65, out), MISO = FSPIQ (64, in). Pass the same pad as `mosi` and `miso`
//! for an internal loopback.
const std = @import("std");
const regs = @import("regs");
const gpio = @import("gpio.zig");
const time = @import("time.zig");
const clk = @import("spi_clock.zig");
const intr = @import("intr.zig");
const sched = @import("sched.zig");

const hw = regs.SPI2;

pub const sig_sclk: u8 = 63; // FSPICLK_out
pub const sig_miso: u8 = 64; // FSPIQ_in
pub const sig_mosi: u8 = 65; // FSPID_out

pub const src_hz: u32 = 40_000_000; // XTAL (PCR_SPI2_CLKM_SEL = 0)
pub const max_chunk = 64;

pub const Mode = enum(u2) { mode0, mode1, mode2, mode3 };

pub const Config = struct {
    sclk: gpio.Pin,
    mosi: gpio.Pin,
    miso: gpio.Pin,
    freq_hz: u32 = 1_000_000,
    mode: Mode = .mode0,
    /// weak pull-up on MISO (useful for open-drain style slaves and for SD cards)
    miso_pullup: bool = true,
};

pub const Error = error{ Timeout, FrequencyTooHigh, FrequencyTooLow, NoFreeInterrupt };

var cur_hz: u32 = 0;

pub fn init(c: Config) Error!void {
    // pads
    gpio.configure(c.sclk, .{ .mode = .output });
    gpio.routeOutput(c.sclk, sig_sclk);
    if (c.mosi.n == c.miso.n) { // loopback: one pad is both data out and data in
        gpio.configure(c.mosi, .{ .mode = .input_output });
        gpio.routeOutput(c.mosi, sig_mosi);
        gpio.routeInput(c.miso, sig_miso);
    } else {
        gpio.configure(c.mosi, .{ .mode = .output });
        gpio.routeOutput(c.mosi, sig_mosi);
        gpio.configure(c.miso, .{ .mode = .input, .pull = if (c.miso_pullup) .up else .none });
        gpio.routeInput(c.miso, sig_miso);
    }

    // clocks and reset
    regs.PCR.SPI2_CONF.modify(.{ .SPI2_CLK_EN = true, .SPI2_RST_EN = true });
    regs.PCR.SPI2_CONF.modify(.{ .SPI2_RST_EN = false });
    regs.PCR.SPI2_CLKM_CONF.modify(.{ .SPI2_CLKM_SEL = @as(u2, 0), .SPI2_CLKM_EN = true }); // XTAL
    // Not described in the TRM; IDF sets all three when using GP-SPI2 as master.
    hw.CLK_GATE.write(.{ .CLK_EN = true, .MST_CLK_ACTIVE = true, .MST_CLK_SEL = true });

    // transaction shape: full duplex, no command/address/dummy phases
    const edge = modeEdges(c.mode);
    hw.USER.write(.{
        .DOUTDIN = true,
        .USR_MOSI = true,
        .USR_MISO = true,
        .CK_OUT_EDGE = edge.out,
    });
    hw.MISC.write(.{
        .CS0_DIS = true, // CS is a GPIO
        .CK_IDLE_EDGE = edge.idle,
    });
    hw.CTRL.write(.{}); // MSB first for both directions (reset value)
    hw.DMA_CONF.write(.{}); // CPU-controlled: no DMA

    _ = try setFrequency(c.freq_hz);
}

/// (CK_IDLE_EDGE, CK_OUT_EDGE) per TRM table 28.7-1.
fn modeEdges(m: Mode) struct { idle: bool, out: bool } {
    return switch (m) {
        .mode0 => .{ .idle = false, .out = false },
        .mode1 => .{ .idle = false, .out = true },
        .mode2 => .{ .idle = true, .out = true },
        .mode3 => .{ .idle = true, .out = false },
    };
}

pub fn setMode(m: Mode) void {
    const e = modeEdges(m);
    hw.USER.modify(.{ .CK_OUT_EDGE = e.out });
    hw.MISC.modify(.{ .CK_IDLE_EDGE = e.idle });
    update();
}

/// Set the SCLK frequency (rounded down to what the divider can do); returns the real one.
pub fn setFrequency(target_hz: u32) Error!u32 {
    const d = try clk.compute(src_hz, target_hz);
    hw.CLOCK.write(.{
        .CLK_EQU_SYSCLK = d.equ_sysclk,
        .CLKDIV_PRE = d.pre,
        .CLKCNT_N = d.n,
        .CLKCNT_H = d.h,
        .CLKCNT_L = d.l,
    });
    update();
    cur_hz = d.actual_hz;
    return d.actual_hz;
}

pub fn frequency() u32 {
    return cur_hz;
}

// ---------------------------------------------------------------- transfers

// ---------------------------------------------------------------- interrupt-driven wait

var done_ev: sched.Event = .{};
var irq_attached = false;
var irq_count: u32 = 0;
var bus_lock: sched.Mutex = .{};

/// TRANS_DONE interrupts served since boot (diagnostics/tests).
pub fn irqCount() u32 {
    return irq_count;
}

fn doneIsr() void {
    irq_count +%= 1;
    hw.DMA_INT_ENA.write(.{});
    hw.DMA_INT_CLR.write(.{ .TRANS_DONE_INT_CLR = true });
    done_ev.signal();
}

/// Start the prepared transaction and sleep until the TRANS_DONE interrupt (or the deadline).
fn waitIrq(budget_us: u64) Error!void {
    if (!irq_attached) {
        _ = intr.attach(.SPI2, &doneIsr, .{ .priority = 1 }) catch return error.NoFreeInterrupt;
        irq_attached = true;
    }
    while (done_ev.tryWait()) {}
    hw.DMA_INT_CLR.write(.{ .TRANS_DONE_INT_CLR = true });
    hw.DMA_INT_ENA.write(.{ .TRANS_DONE_INT_ENA = true });
    hw.CMD.write(.{ .USR = true });
    const signalled = done_ev.timedWait(budget_us);
    hw.DMA_INT_ENA.write(.{});
    if (!signalled and hw.CMD.read().USR) return error.Timeout;
}

/// Tasks that share the bus must bracket a whole chip-select sequence with these (the
/// transfer functions themselves are not locked, because CS is yours):
///     spi.acquire(); cs.select(); ...transfers...; cs.deselect(); spi.release();
/// Outside the scheduler they are no-ops.
pub fn acquire() void {
    if (sched.currentTask() != null) bus_lock.lock();
}
pub fn release() void {
    if (sched.currentTask() != null) bus_lock.unlock();
}

/// Latch the configuration registers into the SPI clock domain.
fn update() void {
    hw.CMD.write(.{ .UPDATE = true });
    var guard: u32 = 0;
    while (hw.CMD.read().UPDATE) : (guard += 1) if (guard > 1_000_000) return;
}

fn dataReg(i: usize) *volatile u32 {
    return @ptrFromInt(@intFromPtr(&hw.W0) + 4 * i);
}

fn chunk(tx: ?[]const u8, rx: ?[]u8, n: usize) Error!void {
    std.debug.assert(n >= 1 and n <= max_chunk);
    // pack TX bytes little-endian into the buffer words (idle filler 0xFF when only reading)
    var w: usize = 0;
    while (w * 4 < n) : (w += 1) {
        var word: u32 = 0;
        for (0..4) |k| {
            const i = w * 4 + k;
            const b: u8 = if (i >= n) 0xFF else if (tx) |t| t[i] else 0xFF;
            word |= @as(u32, b) << @intCast(8 * k);
        }
        dataReg(w).* = word;
    }
    hw.MS_DLEN.write(.{ .MS_DATA_BITLEN = @as(u18, @intCast(n * 8 - 1)) });
    update();

    // bounded wait: wire time at the current clock plus margin
    const wire_us: u64 = (@as(u64, n) * 8 * 1_000_000) / @max(cur_hz, 1);
    const budget_us = wire_us * 4 + 1000;
    if (sched.currentTask() != null) {
        try waitIrq(budget_us);
    } else {
        hw.CMD.write(.{ .USR = true });
        const deadline = time.ticks() + budget_us * time.ticks_per_us;
        while (hw.CMD.read().USR) {
            if (time.ticks() >= deadline) return error.Timeout;
        }
    }

    if (rx) |r| {
        var i: usize = 0;
        while (i < n) : (i += 1) r[i] = @truncate(dataReg(i / 4).* >> @intCast(8 * (i % 4)));
    }
}

/// Full-duplex exchange. `tx` and `rx` (when given) must be `n` bytes; with
/// `tx == null` the line idles high (0xFF) while reading.
pub fn transfer(tx: ?[]const u8, rx: ?[]u8, n: usize) Error!void {
    var off: usize = 0;
    while (off < n) {
        const len = @min(max_chunk, n - off);
        try chunk(if (tx) |t| t[off..][0..len] else null, if (rx) |r| r[off..][0..len] else null, len);
        off += len;
    }
}

pub fn write(tx: []const u8) Error!void {
    return transfer(tx, null, tx.len);
}

/// Read `rx.len` bytes while sending 0xFF.
pub fn read(rx: []u8) Error!void {
    return transfer(null, rx, rx.len);
}

/// Replace `buf` with the bytes received while sending it.
pub fn transferInPlace(buf: []u8) Error!void {
    var off: usize = 0;
    while (off < buf.len) {
        const len = @min(max_chunk, buf.len - off);
        try chunk(buf[off..][0..len], buf[off..][0..len], len);
        off += len;
    }
}

pub fn exchange(b: u8) Error!u8 {
    var x = [1]u8{b};
    try transferInPlace(&x);
    return x[0];
}

/// Software chip select (active low by default).
pub const ChipSelect = struct {
    pin: gpio.Pin,
    active_low: bool = true,

    pub fn init(pin: gpio.Pin) ChipSelect {
        gpio.configure(pin, .{ .mode = .output });
        const cs: ChipSelect = .{ .pin = pin };
        cs.deselect();
        return cs;
    }
    pub fn select(cs: ChipSelect) void {
        gpio.set(cs.pin, !cs.active_low);
    }
    pub fn deselect(cs: ChipSelect) void {
        gpio.set(cs.pin, cs.active_low);
    }
};
