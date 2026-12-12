//! Trap handling: vectored `mtvec` table, full register save, exception dump.
//!
//! The ESP32-C6 HP core uses vectored mode (TRM 1.6 / 3.x): exceptions enter
//! at `mtvec + 0`, machine interrupt `i` at `mtvec + 4*i`; the table must be
//! 256-byte aligned. Every slot jumps to one common entry that builds a `Frame`
//! and calls `_trapHandler`, which tells exceptions and interrupts apart by
//! `mcause`.
//!
//! All traps run on a dedicated 3 KiB trap stack (linker symbols
//! `__trap_stack_*`), selected via `mscratch`. Thread stacks therefore never
//! hold trap frames, and a fault report works even if the interrupted `sp` is
//! exhausted or garbage. Traps may nest (an exception inside a handler); an
//! interrupt cannot nest because MIE is cleared on entry.
const std = @import("std");
const console = @import("console.zig");
const system = @import("system.zig");
const pmp = @import("pmp.zig");

/// Saved context. `x[n]` is register `xn` at trap entry (`x[2]` is the
/// interrupted `sp`, `x[0]` is unused).
pub const Frame = extern struct {
    x: [32]u32,
    mepc: u32,
    mcause: u32,
    mtval: u32,
    mstatus: u32,

    /// Length in bytes of the instruction at `mepc`: with the C extension an
    /// `ebreak` is the 2-byte `c.ebreak`, an `ecall` always 4 bytes. Standard
    /// encoding: low two bits `11` => 32-bit, anything else => 16-bit.
    pub fn instructionLength(f: *const Frame) u32 {
        const half: *const u16 = @ptrFromInt(f.mepc);
        return if (half.* & 0b11 == 0b11) 4 else 2;
    }

    /// Resume *after* the trapping instruction (for ecall/ebreak handlers).
    pub fn advance(f: *Frame) void {
        f.mepc += f.instructionLength();
    }
};
comptime {
    std.debug.assert(@sizeOf(Frame) == 144);
    std.debug.assert(@offsetOf(Frame, "mepc") == 128);
}

comptime {
    asm (
        \\ .section .text.vectors,"ax",@progbits
        \\ .balign 256
        \\ .global _vector_table
        \\_vector_table:
        \\ .option push
        \\ .option norvc
        \\ .rept 32
        \\ j _trap_entry
        \\ .endr
        \\ .option pop
        \\
        \\ .section .text._trap_entry,"ax",@progbits
        \\ .balign 4
        \\ .global _trap_entry
        \\_trap_entry:
        \\ # Invariant: in thread mode mscratch = top of the trap stack; while a
        \\ # trap is being handled mscratch = 0. The swap puts us on the trap
        \\ # stack without touching the (possibly exhausted or bogus) thread sp.
        \\ csrrw sp, mscratch, sp
        \\ bnez sp, 1f
        \\ csrrw sp, mscratch, sp      # nested trap: undo, keep the current trap-stack sp
        \\1:
        \\ addi sp, sp, -144
        \\ .irp r, 1,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        \\ sw x\r, 4*\r(sp)
        \\ .endr
        \\ csrr t0, mscratch            # interrupted sp (0 => nested)
        \\ bnez t0, 2f
        \\ addi t0, sp, 144
        \\2:
        \\ sw t0, 8(sp)
        \\ csrw mscratch, zero
        \\ csrr t0, mepc
        \\ sw t0, 128(sp)
        \\ csrr t0, mcause
        \\ sw t0, 132(sp)
        \\ csrr t0, mtval
        \\ sw t0, 136(sp)
        \\ csrr t0, mstatus
        \\ sw t0, 140(sp)
        \\ mv a0, sp
        \\ call _trapHandler
        \\ lw t0, 128(sp)
        \\ csrw mepc, t0
        \\ lw t0, 140(sp)
        \\ csrw mstatus, t0
        \\ lw t0, 8(sp)                 # where are we returning to?
        \\ la t1, __trap_stack_bottom
        \\ bltu t0, t1, 3f              # below the trap stack: thread
        \\ la t1, __trap_stack_top
        \\ bltu t0, t1, 4f              # inside it: returning into a handler (nested)
        \\3:
        \\ la t1, __trap_stack_top      # back to thread mode: re-arm mscratch
        \\ csrw mscratch, t1
        \\4:
        \\ .irp r, 1,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        \\ lw x\r, 4*\r(sp)
        \\ .endr
        \\ lw sp, 8(sp)
        \\ mret
    );
}

extern var _vector_table: u8;

extern var __trap_stack_bottom: u8;
extern var __trap_stack_top: u8;

pub fn trapStackBounds() struct { bottom: usize, top: usize } {
    return .{ .bottom = @intFromPtr(&__trap_stack_bottom), .top = @intFromPtr(&__trap_stack_top) };
}

/// Point `mtvec` at our table, vectored mode (MODE = 1), and arm `mscratch`
/// with the trap stack top (thread-mode invariant, see `_trap_entry`).
pub fn install() void {
    asm volatile ("csrw mscratch, %[t]"
        :
        : [t] "r" (@intFromPtr(&__trap_stack_top)),
    );
    const base: u32 = @intCast(@intFromPtr(&_vector_table));
    asm volatile ("csrw mtvec, %[v]"
        :
        : [v] "r" (base | 1),
    );
}

/// Optional hook for exceptions (tests, emulation of instructions, syscalls).
/// Return true if handled; the hook must adjust `frame.mepc` itself.
pub var exception_hook: ?*const fn (frame: *Frame) bool = null;

/// Called for every interrupt before its handler (used by the scheduler to
/// verify that the interrupted `sp` still lies inside the running task's stack).
pub var interrupt_hook: ?*const fn (frame: *Frame) void = null;

/// True while an interrupt handler (and its hooks) runs. Scheduler primitives use it to know that
/// they must not yield from here.
pub var in_interrupt: bool = false;

/// Called after every interrupt handler, still on the trap stack. It may *rewrite the frame*: the
/// `mret` that follows resumes whatever the frame now describes (the scheduler uses this to preempt).
pub var post_interrupt_hook: ?*const fn (frame: *Frame) void = null;

/// Per-line interrupt handlers, indexed by CPU interrupt number (0..31).
pub var irq_handlers: [32]?*const fn () void = @splat(null);

pub fn causeName(code: u32) []const u8 {
    return switch (code) {
        0 => "instruction address misaligned",
        1 => "instruction access fault",
        2 => "illegal instruction",
        3 => "breakpoint",
        4 => "load address misaligned",
        5 => "load access fault",
        6 => "store/AMO address misaligned",
        7 => "store/AMO access fault",
        8 => "environment call from U-mode",
        11 => "environment call from M-mode",
        else => "unknown",
    };
}

const reg_names = [_][]const u8{
    "zero", "ra", "sp", "gp", "tp",  "t0",  "t1", "t2",
    "s0",   "s1", "a0", "a1", "a2",  "a3",  "a4", "a5",
    "a6",   "a7", "s2", "s3", "s4",  "s5",  "s6", "s7",
    "s8",   "s9", "s10", "s11", "t3", "t4", "t5", "t6",
};

fn dump(f: *const Frame) void {
    console.print("\n*** EXCEPTION: {s} (mcause=0x{x:0>8})\n", .{ causeName(f.mcause), f.mcause });
    console.print("    mepc=0x{x:0>8} mtval=0x{x:0>8} mstatus=0x{x:0>8}\n", .{ f.mepc, f.mtval, f.mstatus });
    if (f.mcause == 1 or f.mcause == 5 or f.mcause == 7) {
        var nb: [64]u8 = undefined;
        if (pmp.describe(f.mtval, &nb)) |d| console.print("    fault address 0x{x:0>8} is inside: {s}\n", .{ f.mtval, d });
    }
    var i: usize = 1;
    while (i < 32) : (i += 1) {
        console.print("    {s: <4}=0x{x:0>8}{s}", .{ reg_names[i], f.x[i], if (i % 4 == 3) "\n" else "" });
    }
    console.print("\nc6: halted\n", .{});
}

export fn _trapHandler(f: *Frame) callconv(.c) void {
    if (f.mcause & 0x8000_0000 != 0) {
        const line = f.mcause & 0x1f;
        in_interrupt = true;
        if (interrupt_hook) |hook| hook(f);
        if (irq_handlers[line]) |h| h();
        if (post_interrupt_hook) |post| post(f);
        in_interrupt = false;
        return;
    }
    if (exception_hook) |hook| if (hook(f)) return;
    dump(f);
    system.halt();
}
