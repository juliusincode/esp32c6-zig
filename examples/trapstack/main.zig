//! The dedicated trap stack: ISRs and exception handlers must never run on the
//! thread stack, even when `sp` is garbage, and traps may nest.
const std = @import("std");
const c6 = @import("c6");

comptime {
    _ = c6;
}
pub const panic = c6.panic;

fn sp() usize {
    return asm volatile ("mv %[r], sp"
        : [r] "=r" (-> usize),
    );
}
fn mscratch() usize {
    return asm volatile ("csrr %[r], mscratch"
        : [r] "=r" (-> usize),
    );
}
fn inTrapStack(a: usize) bool {
    const b = c6.trap.trapStackBounds();
    return a >= b.bottom and a < b.top;
}

var isr_sp: usize = 0;
var isr_hit: std.atomic.Value(u32) = .init(0);
fn swi() void {
    isr_sp = sp();
    c6.regs.INTPRI.CPU_INTR_FROM_CPU_0.write(.{});
    isr_hit.store(1, .release);
}

var hook_count: u32 = 0;
var bad_sp_seen: usize = 0;
var nested_sp_ok = false;
var handler_sp_ok = false;
fn hook(f: *c6.trap.Frame) bool {
    hook_count += 1;
    switch (hook_count) {
        1 => { // outer exception, taken with a garbage thread sp
            bad_sp_seen = f.x[2];
            handler_sp_ok = inTrapStack(sp());
            asm volatile (".2byte 0" ::: .{ .memory = true }); // nested exception inside the handler
            f.advance();
        },
        2 => { // the nested one
            nested_sp_ok = inTrapStack(sp()) and inTrapStack(f.x[2]);
            f.advance();
        },
        else => f.advance(), // later, independent trap
    }
    return true;
}

pub fn main() !void {
    const top = c6.trap.trapStackBounds().top;
    const thread_sp = sp();

    // 1. interrupt handlers run on the trap stack
    _ = try c6.intr.attach(.FROM_CPU_INTR0, &swi, .{ .priority = 1 });
    c6.intr.globalEnable();
    c6.regs.INTPRI.CPU_INTR_FROM_CPU_0.write(.{ .CPU_INTR_FROM_CPU_0 = true });
    while (isr_hit.load(.acquire) == 0) {}
    const isr_ok = inTrapStack(isr_sp) and !inTrapStack(thread_sp);
    c6.print("ISR STACK {s} isr_sp_in_trap_stack={} thread_sp_outside={}\n", .{ if (isr_ok) "OK" else "FAIL", inTrapStack(isr_sp), !inTrapStack(thread_sp) });

    // 2+3. exception with a bogus thread sp, plus a nested exception inside the handler
    c6.trap.exception_hook = &hook;
    asm volatile (
        \\ mv t0, sp
        \\ li sp, 0xDEAD0001
        \\ .2byte 0
        \\ mv sp, t0
        :
        :
        : .{ .x5 = true, .memory = true });
    const bad_ok = bad_sp_seen == 0xDEAD0001 and handler_sp_ok and hook_count == 2;
    c6.print("BAD SP {s} frame_sp=0x{x} handler_on_trap_stack={}\n", .{ if (bad_ok) "OK" else "FAIL", bad_sp_seen, handler_sp_ok });
    c6.print("NESTED {s} traps={d}\n", .{ if (nested_sp_ok and hook_count == 2) "OK" else "FAIL", hook_count });

    // 4. mscratch re-armed after the outer trap returned: an unrelated trap still works
    asm volatile (".2byte 0" ::: .{ .memory = true });
    const rearmed = mscratch() == top and hook_count == 3 and sp() == thread_sp;
    c6.print("MSCRATCH {s} rearmed={} sp_restored={}\n", .{ if (rearmed) "OK" else "FAIL", mscratch() == top, sp() == thread_sp });

    c6.print("{s}\n", .{if (isr_ok and bad_ok and nested_sp_ok and rearmed) "TRAPSTACK ALL OK" else "TRAPSTACK FAILED"});
}
