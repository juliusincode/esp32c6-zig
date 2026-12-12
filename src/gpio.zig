//! GPIO + IO_MUX (31 pads, GPIO0..GPIO30). TRM chapters on GPIO / IO MUX.
//!
//! Pads 16/17 carry the UART0 console, 12/13 USB, so avoid them for your own use.
//! Output goes through the GPIO matrix: FUNCn_OUT_SEL_CFG resets to 0x80 =
//! "plain GPIO output register", so for simple I/O only ENABLE/OUT/IN and the
//! IO_MUX pad config are needed.
const std = @import("std");
const regs = @import("regs");
const intr = @import("intr.zig");
const system = @import("system.zig");

pub const pad_count = 31;

pub const Mode = enum { disabled, input, output, input_output };
pub const Pull = enum { none, up, down };
pub const Drive = enum(u2) { weak = 0, medium = 1, strong = 2, strongest = 3 };
pub const IntType = enum(u3) {
    disabled = 0,
    rising = 1,
    falling = 2,
    any_edge = 3,
    low_level = 4,
    high_level = 5,
};

pub const Config = struct {
    mode: Mode = .input,
    pull: Pull = .none,
    drive: Drive = .strong,
};

pub const Pin = struct {
    n: u5,

    pub fn init(n: u5) Pin {
        std.debug.assert(n < pad_count);
        return .{ .n = n };
    }
    inline fn bit(p: Pin) u32 {
        return @as(u32, 1) << p.n;
    }
};

const PinReg = @TypeOf(regs.GPIO.PIN0);
const PadReg = @TypeOf(regs.IO_MUX.GPIO0);

fn pinReg(p: Pin) *volatile PinReg {
    return @ptrFromInt(@intFromPtr(&regs.GPIO.PIN0) + 4 * @as(usize, p.n));
}
fn padReg(p: Pin) *volatile PadReg {
    return @ptrFromInt(@intFromPtr(&regs.IO_MUX.GPIO0) + 4 * @as(usize, p.n));
}

pub fn configure(p: Pin, c: Config) void {
    const input = c.mode == .input or c.mode == .input_output;
    const output = c.mode == .output or c.mode == .input_output;
    // MCU_SEL = 1 selects the GPIO function of the pad
    padReg(p).modifyRt(.{
        .MCU_SEL = @as(u3, 1),
        .FUN_IE = input,
        .FUN_WPU = c.pull == .up,
        .FUN_WPD = c.pull == .down,
        .FUN_DRV = @intFromEnum(c.drive),
    });
    if (output) regs.GPIO.ENABLE_W1TS.writeRaw(p.bit()) else regs.GPIO.ENABLE_W1TC.writeRaw(p.bit());
}

pub fn set(p: Pin, level: bool) void {
    if (level) regs.GPIO.OUT_W1TS.writeRaw(p.bit()) else regs.GPIO.OUT_W1TC.writeRaw(p.bit());
}
pub fn high(p: Pin) void {
    set(p, true);
}
pub fn low(p: Pin) void {
    set(p, false);
}
pub fn toggle(p: Pin) void {
    set(p, !outputLevel(p));
}
/// What the pad is being driven with (output register), not the pad state.
pub fn outputLevel(p: Pin) bool {
    return regs.GPIO.OUT.readRaw() & p.bit() != 0;
}
/// Pad level as seen by the input path (needs `FUN_IE`, i.e. an input mode).
pub fn read(p: Pin) bool {
    return regs.GPIO.IN.readRaw() & p.bit() != 0;
}

// ---------------------------------------------------------------- GPIO matrix

const InSelReg = @TypeOf(regs.GPIO.FUNC0_IN_SEL_CFG);
const OutSelReg = @TypeOf(regs.GPIO.FUNC0_OUT_SEL_CFG);

fn inSelReg(signal: u8) *volatile InSelReg {
    return @ptrFromInt(@intFromPtr(&regs.GPIO.FUNC0_IN_SEL_CFG) + 4 * @as(usize, signal));
}
// NB: the SVD declares only 30 FUNCn_OUT_SEL_CFG registers, the chip has 31 pads:
// address by offset instead of by name.
fn outSelReg(p: Pin) *volatile OutSelReg {
    return @ptrFromInt(@intFromPtr(&regs.GPIO.FUNC0_OUT_SEL_CFG) + 4 * @as(usize, p.n));
}

/// Open-drain pad driver (PIN.PAD_DRIVER): the pad only pulls low, never drives high.
pub fn setOpenDrain(p: Pin, enable: bool) void {
    pinReg(p).modifyRt(.{ .PAD_DRIVER = enable });
}

/// Feed peripheral input `signal` (GPIO matrix signal index) from this pad.
pub fn routeInput(p: Pin, signal: u8) void {
    inSelReg(signal).write(.{ .IN_SEL = @as(u6, p.n), .SEL = true });
}

/// Drive this pad from peripheral output `signal`; output enable comes from the
/// peripheral too (`OEN_SEL = 0`).
pub fn routeOutput(p: Pin, signal: u8) void {
    outSelReg(p).write(.{ .OUT_SEL = signal, .OEN_SEL = false });
}

// ---------------------------------------------------------------- interrupts

pub const Handler = *const fn (pin: Pin) void;
var handlers: [pad_count]?Handler = @splat(null);
var line: ?intr.Line = null;
/// Total GPIO interrupts dispatched since boot.
pub var dispatched: u32 = 0;

fn isr() void {
    const st = regs.GPIO.STATUS.readRaw();
    // acknowledge first: edge events arriving while handlers run are kept
    regs.GPIO.STATUS_W1TC.writeRaw(st);
    var pending = st;
    while (pending != 0) {
        const n: u5 = @intCast(@ctz(pending));
        pending &= pending - 1;
        dispatched +%= 1;
        if (handlers[n]) |h| h(.{ .n = n });
    }
}

/// Call `handler` (interrupt context) when `kind` occurs on the pin. For
/// level types the condition must go away (or be disabled) in the handler,
/// otherwise it re-fires immediately.
pub fn onInterrupt(p: Pin, kind: IntType, handler: Handler) !void {
    if (line == null) line = try intr.attach(.GPIO, &isr, .{ .priority = 1 });
    const was = system.irqDisable();
    defer if (was) system.irqEnable();
    handlers[p.n] = handler;
    regs.GPIO.STATUS_W1TC.writeRaw(p.bit());
    pinReg(p).modifyRt(.{ .INT_TYPE = @intFromEnum(kind), .INT_ENA = @as(u5, 1) }); // bit0 = CPU interrupt
}

pub fn disableInterrupt(p: Pin) void {
    pinReg(p).modifyRt(.{ .INT_TYPE = @as(u3, 0), .INT_ENA = @as(u5, 0) });
    regs.GPIO.STATUS_W1TC.writeRaw(p.bit());
    handlers[p.n] = null;
}
