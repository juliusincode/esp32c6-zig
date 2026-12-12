//! Exercise the trap path: ebreak/ecall via exception_hook (must resume
//! correctly with all registers intact), then an illegal instruction dump.
const std = @import("std");
const c6 = @import("c6");

comptime {
    _ = c6;
}
pub const panic = c6.panic;

var hits: u32 = 0;
var last_cause: u32 = 0;

fn hook(f: *c6.trap.Frame) bool {
    last_cause = f.mcause;
    if (f.mcause == 3 or f.mcause == 11) { // ebreak / ecall(M)
        hits += 1;
        f.advance(); // ebreak may be the 2-byte c.ebreak, ecall is 4 bytes
        f.x[10] = 0xBEEF; // a0: prove the frame is written back on mret
        return true;
    }
    return false;
}

pub fn main() void {
    c6.trap.exception_hook = &hook;

    // callee-saved/temporaries must survive the trap; a0 must change
    var a0: u32 = 1;
    var s1: u32 = 0x5151_5151;
    asm volatile ("ecall"
        : [a0] "+{a0}" (a0),
          [s1] "+{s1}" (s1),
        :
        : .{ .memory = true });
    c6.print("ecall: hits={d} cause={d} a0=0x{x} s1=0x{x}\n", .{ hits, last_cause, a0, s1 });
    // memory clobber: the trap hook mutates globals behind the compiler's back
    asm volatile ("ebreak"
        :
        :
        : .{ .memory = true });
    c6.print("ebreak: hits={d} cause={d}\n", .{ hits, last_cause });

    if (hits == 2 and a0 == 0xBEEF and s1 == 0x5151_5151) {
        c6.print("TRAPS OK\n", .{});
    } else {
        c6.print("TRAPS FAIL\n", .{});
    }

    // unhandled: dump + halt
    c6.print("now an illegal instruction...\n", .{});
    asm volatile (".word 0x00000000"); // all-zero is defined illegal
    c6.print("UNREACHABLE\n", .{});
}
