//! I2C master (HP I2C0), polled. TRM chapter 29.
//!
//! The controller executes a list of up to eight commands (RSTART / WRITE /
//! READ / STOP) against two 32-byte FIFOs. Transfers longer than a FIFO are
//! *streamed*: the TX FIFO is refilled while the WRITE command runs and the RX
//! FIFO is drained while READ commands run, so only the command-length limits
//! remain (write <= 254 data bytes, read <= 511 bytes).
//!
//! Pins go through the GPIO matrix (SCL = signal 45, SDA = signal 46), open
//! drain. The bus needs pull-ups: `Config.internal_pullup` enables the weak
//! (~45 kOhm) internal ones, fine for short wires at 100 kHz, but use real
//! resistors on a real bus.
const std = @import("std");
const regs = @import("regs");
const gpio = @import("gpio.zig");
const time = @import("time.zig");
const intr = @import("intr.zig");
const sched = @import("sched.zig");
const system = @import("system.zig");

const hw = regs.I2C0;

pub const sig_scl: u8 = 45; // I2CEXT0_SCL_in/out
pub const sig_sda: u8 = 46; // I2CEXT0_SDA_in/out

const sclk_hz: u32 = 40_000_000; // XTAL
const fifo_depth = 32;

pub const Config = struct {
    sda: gpio.Pin,
    scl: gpio.Pin,
    /// 40 kHz .. 2 MHz (limited by the 9-bit timing counters and fSCLK/fSCL > 20)
    freq_hz: u32 = 100_000,
    internal_pullup: bool = true,
    /// software limit for one transaction, on top of its byte time
    timeout_us: u32 = 20_000,
};

pub const Error = error{
    /// slave did not acknowledge the address or a data byte
    Nack,
    Timeout,
    ArbitrationLost,
    /// request longer than a command sequence can express
    TooLong,
    BadFrequency,
    /// no free CPU interrupt line for the I2C ISR
    NoFreeInterrupt,
};

var cfg: Config = undefined;
var bit_us_x10: u32 = 1000; // time of one SCL cycle in 0.1 us (for timeouts)

// ---------------------------------------------------------------- command words

const Op = enum(u3) { write = 1, stop = 2, read = 3, end = 4, rstart = 6 };

fn cmdWord(op: Op, byte_num: u8, ack_check: bool, ack_value_nack: bool) u32 {
    return @as(u32, byte_num) |
        (@as(u32, @intFromBool(ack_check)) << 8) | // ack_check_en; ack_exp stays 0 (slave must ACK)
        (@as(u32, @intFromBool(ack_value_nack)) << 10) | // ack_value (reads): 1 = send NACK
        (@as(u32, @intFromEnum(op)) << 11);
}

fn comd(i: usize) *volatile u32 {
    return @ptrFromInt(@intFromPtr(&hw.COMD0) + 4 * i);
}

const CmdList = struct {
    n: usize = 0,
    fn push(l: *CmdList, w: u32) Error!void {
        if (l.n >= 8) return error.TooLong;
        comd(l.n).* = w; // COMMAND_DONE (bit 31) must be written as 0
        l.n += 1;
    }
    /// READ `n` bytes: all but the last ACKed, the last NACKed (ends the read).
    fn pushRead(l: *CmdList, n: usize) Error!void {
        var left = n - 1;
        while (left > 0) {
            const chunk: u8 = @intCast(@min(left, 255));
            try l.push(cmdWord(.read, chunk, false, false));
            left -= chunk;
        }
        try l.push(cmdWord(.read, 1, false, true));
    }
};

// ---------------------------------------------------------------- init

pub fn init(c: Config) Error!void {
    cfg = c;
    const total = sclk_hz / c.freq_hz; // SCLK cycles per SCL period
    if (total < 20 or total > 1000) return error.BadFrequency;
    bit_us_x10 = @max(1, 10_000_000 / c.freq_hz);

    // pads: open-drain, input enabled, matrix-routed
    for ([_]struct { p: gpio.Pin, sig: u8 }{ .{ .p = c.scl, .sig = sig_scl }, .{ .p = c.sda, .sig = sig_sda } }) |x| {
        gpio.configure(x.p, .{ .mode = .input_output, .pull = if (c.internal_pullup) .up else .none });
        gpio.setOpenDrain(x.p, true);
        gpio.routeOutput(x.p, x.sig);
        gpio.routeInput(x.p, x.sig);
    }

    // clock + reset
    regs.PCR.I2C0_CONF.modify(.{ .I2C0_CLK_EN = true, .I2C0_RST_EN = true });
    regs.PCR.I2C0_CONF.modify(.{ .I2C0_RST_EN = false });
    hw.CLK_CONF.write(.{ .SCLK_SEL = false, .SCLK_DIV_NUM = 0, .SCLK_ACTIVE = true }); // XTAL / 1

    // master mode, open-drain forced outputs
    hw.CTR.write(.{
        .MS_MODE = true,
        .SDA_FORCE_OUT = true,
        .SCL_FORCE_OUT = true,
        .CLK_EN = true,
        .ARBITRATION_EN = true,
        .RX_FULL_ACK_LEVEL = true,
    });

    // timing per TRM 29.4.7: fSCL = fSCLK / (low + high + wait_high + 3 + filter)
    const filter: u32 = 3;
    const low = (total - 3 - filter) / 2;
    const high = total - 3 - filter - low;
    const half = total / 2;
    const sda_hold = @max(low / 2, 6); // >= 4 + 3*fSCLK/fAPB
    hw.FILTER_CFG.write(.{ .SCL_FILTER_THRES = @as(u4, filter), .SDA_FILTER_THRES = @as(u4, filter), .SCL_FILTER_EN = true, .SDA_FILTER_EN = true });
    hw.SCL_LOW_PERIOD.write(.{ .SCL_LOW_PERIOD = @as(u9, @intCast(low)) });
    hw.SCL_HIGH_PERIOD.write(.{ .SCL_HIGH_PERIOD = @as(u9, @intCast(high)), .SCL_WAIT_HIGH_PERIOD = 0 });
    hw.SDA_HOLD.write(.{ .TIME = @as(u9, @intCast(sda_hold)) });
    hw.SDA_SAMPLE.write(.{ .TIME = @as(u9, @intCast(high / 2)) });
    hw.SCL_START_HOLD.write(.{ .TIME = @as(u9, @intCast(half)) });
    hw.SCL_RSTART_SETUP.write(.{ .TIME = @as(u9, @intCast(half)) });
    hw.SCL_STOP_HOLD.write(.{ .TIME = @as(u9, @intCast(half)) });
    hw.SCL_STOP_SETUP.write(.{ .TIME = @as(u9, @intCast(half)) });
    // TRM limit 6: STRETCH_PROTECT_NUM + SDA_HOLD > SCL_LOW_PERIOD
    hw.SCL_STRETCH_CONF.write(.{ .STRETCH_PROTECT_NUM = @as(u10, @intCast(@max(low, sda_hold) - sda_hold + 1)) });

    // watermarks for the interrupt engine: refill TX when <= 8 bytes are left, drain RX at >= 16
    hw.FIFO_CONF.write(.{ .NONFIFO_EN = false, .RXFIFO_WM_THRHD = 16, .TXFIFO_WM_THRHD = 8 });
    hw.CTR.modify(.{ .CONF_UPGATE = true }); // latch the configuration
    resetFifos();
    clearInts();
}

fn resetFifos() void {
    hw.FIFO_CONF.modify(.{ .TX_FIFO_RST = true, .RX_FIFO_RST = true });
    hw.FIFO_CONF.modify(.{ .TX_FIFO_RST = false, .RX_FIFO_RST = false });
}

fn clearInts() void {
    hw.INT_CLR.writeRaw(0xFFFF_FFFF);
}

// ---------------------------------------------------------------- transaction engine

/// Execute the prepared command list. Inside a scheduler task the calling task sleeps on an
/// interrupt-driven engine (other tasks keep running); otherwise the CPU polls.
fn run(tx: []const u8, rx: []u8) Error!void {
    if (sched.currentTask() != null) return runIrq(tx, rx);
    return runPolled(tx, rx);
}

// ---------------------------------------------------------------- interrupt engine

const Irq = struct {
    var tx: []const u8 = &.{};
    var tx_i: usize = 0;
    var rx: []u8 = &.{};
    var rx_i: usize = 0;
    var err: ?Error = null;
    var done: bool = false;
    var ev: sched.Event = .{};
    var attached = false;
    /// serialises transactions between tasks (the state above is shared)
    var lock: sched.Mutex = .{};
    /// interrupts served by the engine since boot (diagnostics/tests)
    var runs: u32 = 0;
};

/// Interrupts served by the I2C ISR since boot.
pub fn irqCount() u32 {
    return Irq.runs;
}

/// Move bytes between the buffers and the FIFOs and fold hardware status into `Irq`. Called with
/// interrupts disabled: from the ISR, and from the waiting task's periodic service.
fn service(st: @TypeOf(hw.INT_STATUS.read())) void {
    while (Irq.tx_i < Irq.tx.len and hw.SR.read().TXFIFO_CNT < fifo_depth) : (Irq.tx_i += 1) hw.DATA.writeRaw(Irq.tx[Irq.tx_i]);
    while (Irq.rx_i < Irq.rx.len and hw.SR.read().RXFIFO_CNT > 0) : (Irq.rx_i += 1) Irq.rx[Irq.rx_i] = @truncate(hw.DATA.readRaw());

    if (Irq.err == null) {
        if (st.NACK_INT_ST) Irq.err = error.Nack;
        if (st.ARBITRATION_LOST_INT_ST) Irq.err = error.ArbitrationLost;
        if (st.TIME_OUT_INT_ST) Irq.err = error.Timeout;
    }
    // the watermark interrupts are level-triggered: switch them off once they have no more work
    var ena = hw.INT_ENA.read();
    if (Irq.tx_i >= Irq.tx.len) ena.TXFIFO_WM_INT_ENA = false;
    if (Irq.rx_i >= Irq.rx.len) ena.RXFIFO_WM_INT_ENA = false;
    hw.INT_ENA.write(ena);
    hw.INT_CLR.writeRaw(@as(u32, @bitCast(st)));

    if (st.TRANS_COMPLETE_INT_ST or Irq.err != null) {
        Irq.done = true;
        hw.INT_ENA.write(.{});
        Irq.ev.signal();
    }
}

fn isr() void {
    Irq.runs +%= 1;
    service(hw.INT_STATUS.read());
}

fn runIrq(tx: []const u8, rx: []u8) Error!void {
    if (!Irq.attached) {
        _ = intr.attach(.I2C_EXT0, &isr, .{ .priority = 1 }) catch return error.NoFreeInterrupt;
        Irq.attached = true;
    }
    Irq.lock.lock();
    defer Irq.lock.unlock();

    clearInts();
    resetFifos();
    while (Irq.ev.tryWait()) {} // forget a late signal of an earlier transaction
    Irq.tx = tx;
    Irq.tx_i = 0;
    Irq.rx = rx;
    Irq.rx_i = 0;
    Irq.err = null;
    Irq.done = false;
    while (Irq.tx_i < tx.len and hw.SR.read().TXFIFO_CNT < fifo_depth) : (Irq.tx_i += 1) hw.DATA.writeRaw(tx[Irq.tx_i]);

    hw.INT_ENA.write(.{
        .TRANS_COMPLETE_INT_ENA = true,
        .NACK_INT_ENA = true,
        .ARBITRATION_LOST_INT_ENA = true,
        .TIME_OUT_INT_ENA = true,
        .TXFIFO_WM_INT_ENA = Irq.tx_i < tx.len,
        .RXFIFO_WM_INT_ENA = rx.len > 0,
    });
    hw.CTR.modify(.{ .TRANS_START = true });

    const bytes = tx.len + rx.len + 2;
    const budget_us: u64 = cfg.timeout_us + (@as(u64, bytes) * 11 * bit_us_x10) / 10;
    const deadline = time.ticks() + budget_us * time.ticks_per_us;
    // The watermark interrupts normally keep the FIFOs fed. As a safety net the task also wakes
    // every ~8 bytes of bus time and services them itself: a late or missing watermark
    // interrupt then costs latency instead of a TX underrun / RX overrun.
    const slice_us: u64 = @max(50, (8 * 9 * @as(u64, bit_us_x10)) / 10);
    while (true) {
        const now = time.ticks();
        if (now >= deadline) break;
        const left_us = (deadline - now) / time.ticks_per_us;
        _ = Irq.ev.timedWait(@min(slice_us, left_us));
        const was = system.irqDisable();
        if (!Irq.done) service(hw.INT_STATUS.read());
        const finished = Irq.done;
        if (was) system.irqEnable();
        if (finished) break;
    }

    // freeze the state: nothing may change while we look at it
    const was = system.irqDisable();
    hw.INT_ENA.write(.{});
    const err = Irq.err;
    const done = Irq.done;
    if (was) system.irqEnable();

    // after an error the controller sends a STOP by itself; let the bus settle before the next user
    var settle: u32 = 0;
    while (hw.SR.read().BUS_BUSY and settle < 100_000) : (settle += 1) {}

    var result: ?Error = err;
    if (result == null and !done) {
        hw.CTR.modify(.{ .FSM_RST = true }); // un-stick the controller
        result = error.Timeout;
    }
    // bytes that arrived after the last service
    while (Irq.rx_i < rx.len and hw.SR.read().RXFIFO_CNT > 0) : (Irq.rx_i += 1) rx[Irq.rx_i] = @truncate(hw.DATA.readRaw());
    if (result == null and Irq.rx_i != rx.len) result = error.Timeout;
    clearInts();
    resetFifos();
    if (result) |e| return e;
}

fn runPolled(tx: []const u8, rx: []u8) Error!void {
    clearInts();
    resetFifos();

    var tx_i: usize = 0;
    var rx_i: usize = 0;
    // preload the FIFO, the rest is streamed while the transfer runs
    while (tx_i < tx.len and hw.SR.read().TXFIFO_CNT < fifo_depth) : (tx_i += 1) hw.DATA.writeRaw(tx[tx_i]);

    hw.CTR.modify(.{ .TRANS_START = true });

    // generous but bounded: fixed part + ~11 SCL cycles per byte on the wire
    const bytes = tx.len + rx.len + 2;
    const budget_us: u64 = cfg.timeout_us + (@as(u64, bytes) * 11 * bit_us_x10) / 10;
    const deadline = time.ticks() + budget_us * time.ticks_per_us;

    var err: ?Error = null;
    while (true) {
        const raw = hw.INT_RAW.read();
        if (raw.NACK_INT_RAW and err == null) err = error.Nack;
        if (raw.ARBITRATION_LOST_INT_RAW and err == null) err = error.ArbitrationLost;
        if (raw.TIME_OUT_INT_RAW and err == null) err = error.Timeout;

        // keep the FIFOs flowing
        while (tx_i < tx.len and hw.SR.read().TXFIFO_CNT < fifo_depth) : (tx_i += 1) hw.DATA.writeRaw(tx[tx_i]);
        while (rx_i < rx.len and hw.SR.read().RXFIFO_CNT > 0) : (rx_i += 1) rx[rx_i] = @truncate(hw.DATA.readRaw());

        if (raw.TRANS_COMPLETE_INT_RAW) break;
        if (err != null and !hw.SR.read().BUS_BUSY) break; // controller issued STOP after the error
        if (time.ticks() >= deadline) {
            if (err == null) err = error.Timeout;
            hw.CTR.modify(.{ .FSM_RST = true }); // un-stick the controller
            break;
        }
    }
    // drain what is left
    while (rx_i < rx.len and hw.SR.read().RXFIFO_CNT > 0) : (rx_i += 1) rx[rx_i] = @truncate(hw.DATA.readRaw());

    const raw_end = hw.INT_RAW.read();
    if (err == null and raw_end.NACK_INT_RAW) err = error.Nack;
    clearInts();
    resetFifos();
    if (err) |e| return e;
    if (rx_i != rx.len) return error.Timeout; // controller finished but bytes are missing
}

inline fn addrW(a: u7) u8 {
    return @as(u8, a) << 1;
}
inline fn addrR(a: u7) u8 {
    return (@as(u8, a) << 1) | 1;
}

/// Maximum data bytes of one `write`/the write part of `writeRead`.
pub const max_write = 254;
/// Maximum bytes of one `read`/the read part of `writeRead`.
pub const max_read = 511;

/// START, address+W, data..., STOP.
pub fn write(addr: u7, data: []const u8) Error!void {
    if (data.len > max_write) return error.TooLong;
    var l: CmdList = .{};
    try l.push(cmdWord(.rstart, 0, false, false));
    try l.push(cmdWord(.write, @intCast(1 + data.len), true, false));
    try l.push(cmdWord(.stop, 0, false, false));

    // address byte + data go through the FIFO as one stream
    var buf: [1 + max_write]u8 = undefined;
    buf[0] = addrW(addr);
    @memcpy(buf[1..][0..data.len], data);
    return run(buf[0 .. 1 + data.len], &.{});
}

/// START, address+R, `buf.len` bytes (last one NACKed), STOP.
pub fn read(addr: u7, buf: []u8) Error!void {
    if (buf.len == 0) return;
    if (buf.len > max_read) return error.TooLong;
    var l: CmdList = .{};
    try l.push(cmdWord(.rstart, 0, false, false));
    try l.push(cmdWord(.write, 1, true, false));
    try l.pushRead(buf.len);
    try l.push(cmdWord(.stop, 0, false, false));
    return run(&.{addrR(addr)}, buf);
}

/// START, address+W, `wdata`, repeated START, address+R, `rbuf`, STOP: the
/// standard "set register pointer, then read" access.
pub fn writeRead(addr: u7, wdata: []const u8, rbuf: []u8) Error!void {
    if (rbuf.len == 0) return write(addr, wdata);
    if (wdata.len > max_write or rbuf.len > max_read) return error.TooLong;
    var l: CmdList = .{};
    try l.push(cmdWord(.rstart, 0, false, false));
    try l.push(cmdWord(.write, @intCast(1 + wdata.len), true, false));
    try l.push(cmdWord(.rstart, 0, false, false));
    try l.push(cmdWord(.write, 1, true, false));
    try l.pushRead(rbuf.len);
    try l.push(cmdWord(.stop, 0, false, false));

    var buf: [1 + max_write + 1]u8 = undefined;
    buf[0] = addrW(addr);
    @memcpy(buf[1..][0..wdata.len], wdata);
    buf[1 + wdata.len] = addrR(addr);
    return run(buf[0 .. 2 + wdata.len], rbuf);
}

/// Does a device acknowledge its address?
pub fn probe(addr: u7) bool {
    var l: CmdList = .{};
    l.push(cmdWord(.rstart, 0, false, false)) catch unreachable;
    l.push(cmdWord(.write, 1, true, false)) catch unreachable;
    l.push(cmdWord(.stop, 0, false, false)) catch unreachable;
    run(&.{addrW(addr)}, &.{}) catch return false;
    return true;
}

/// Bitmask of responding 7-bit addresses (bit n = address n), skipping the
/// reserved ranges 0x00-0x07 and 0x78-0x7F.
pub fn scan() u128 {
    var found: u128 = 0;
    var a: u8 = 0x08;
    while (a < 0x78) : (a += 1) {
        if (probe(@intCast(a))) found |= @as(u128, 1) << @intCast(a);
    }
    return found;
}
