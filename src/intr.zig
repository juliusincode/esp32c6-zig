//! Interrupts: peripheral source -> (INTERRUPT_CORE0 matrix) -> CPU line -> (PLIC_MX @0x2000_1000) -> mie/mstatus.
//! NB: the per-line enable/type/priority/threshold registers live in PLIC_MX
//! (see hw.zig). The SVD's INTPRI block at 0x600C_5000 looks identical but is
//! not wired to the core (found empirically, absent from TRM v1.2).
//!
//! Model (TRM 1.6): every peripheral source can be routed to one of 28 external
//! CPU lines (IDs 1-2, 5-6, 8-31). Per line: enable, level/edge type, priority
//! 0..15. Lines with priority *below* the threshold are masked. The matrix map
//! register of source `s` sits at `INTERRUPT_CORE0 + 4*s` (checked in tests/).
const std = @import("std");
const regs = @import("regs");
const trap = @import("trap.zig");
const hw = @import("hw.zig");
const system = @import("system.zig");

pub const Source = regs.Interrupt;
pub const Line = u5;
pub const Trigger = enum { level, edge };
pub const Options = struct {
    /// 1..15 (higher wins; equal priority: lower line number wins).
    priority: u4 = 1,
    trigger: Trigger = .level,
};

const plic = hw.PLIC_MX;

fn matrixReg(src: Source) *volatile u32 {
    return @ptrFromInt(@intFromPtr(regs.INTERRUPT_CORE0) + 4 * @as(usize, @intFromEnum(src)));
}

/// Lines the interrupt controller can route external sources to.
pub fn isRoutable(line: u32) bool {
    return line == 1 or line == 2 or line == 5 or line == 6 or (line >= 8 and line <= 31);
}

/// Reset state for the controller: all lines off, threshold 1, nothing pending
/// in `mie`. Called from `_start`.
pub fn init() void {
    asm volatile ("csrw mie, zero");
    plic.ENABLE.write(.{});
    plic.TYPE.write(.{});
    plic.THRESH.write(.{ .threshold = 1 });
}

pub fn route(src: Source, line: Line) void {
    std.debug.assert(isRoutable(line));
    matrixReg(src).* = line;
}

/// Disconnect a source (map 0 = no line).
pub fn unroute(src: Source) void {
    matrixReg(src).* = 0;
}

pub fn configure(line: Line, o: Options) void {
    plic.PRI[line].write(.{ .priority = o.priority });
    const was = system.irqDisable();
    defer if (was) system.irqEnable();
    var t = plic.TYPE.readRaw();
    const bit = @as(u32, 1) << line;
    t = if (o.trigger == .edge) t | bit else t & ~bit;
    plic.TYPE.writeRaw(t);
}

pub fn enableLine(line: Line) void {
    const bit = @as(u32, 1) << line;
    const was = system.irqDisable();
    defer if (was) system.irqEnable();
    plic.ENABLE.writeRaw(plic.ENABLE.readRaw() | bit);
    asm volatile ("csrs mie, %[b]"
        :
        : [b] "r" (bit),
    );
}

pub fn disableLine(line: Line) void {
    const bit = @as(u32, 1) << line;
    const was = system.irqDisable();
    defer if (was) system.irqEnable();
    asm volatile ("csrc mie, %[b]"
        :
        : [b] "r" (bit),
    );
    plic.ENABLE.writeRaw(plic.ENABLE.readRaw() & ~bit);
}

/// Acknowledge a *claimed edge* interrupt (toggle the clear bit). Level
/// interrupts must be cleared at their source instead.
pub fn clearEdge(line: Line) void {
    const bit = @as(u32, 1) << line;
    plic.CLEAR.writeRaw(bit);
    plic.CLEAR.writeRaw(0);
}

pub fn setThreshold(t: u8) void {
    plic.THRESH.write(.{ .threshold = t });
}

/// Pending bitmask of external lines (PLIC_MX EIP status).
pub fn pending() u32 {
    return plic.EIP_STATUS.readRaw();
}

pub fn globalEnable() void {
    system.irqEnable();
}
pub fn globalDisable() void {
    _ = system.irqDisable();
}

var used_lines: u32 = 0;

pub const AttachError = error{NoFreeLine};

/// One-stop setup: pick a free line, install `handler`, route `src` to it,
/// configure and enable. Global interrupts are *not* touched; call
/// `globalEnable()` when you are ready. Returns the line used.
pub fn attach(src: Source, handler: *const fn () void, o: Options) AttachError!Line {
    const was = system.irqDisable();
    defer if (was) system.irqEnable();
    var line: u32 = 1;
    while (line < 32) : (line += 1) {
        if (!isRoutable(line) or used_lines & (@as(u32, 1) << @intCast(line)) != 0) continue;
        const l: Line = @intCast(line);
        used_lines |= @as(u32, 1) << l;
        trap.irq_handlers[l] = handler;
        configure(l, o);
        route(src, l);
        enableLine(l);
        return l;
    }
    return error.NoFreeLine;
}

pub fn detach(src: Source, line: Line) void {
    const was = system.irqDisable();
    defer if (was) system.irqEnable();
    unroute(src);
    disableLine(line);
    trap.irq_handlers[line] = null;
    used_lines &= ~(@as(u32, 1) << line);
}
