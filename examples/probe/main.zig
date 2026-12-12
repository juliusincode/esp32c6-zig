//! Guards the hardware assumptions the interrupt driver rests on, found
//! empirically because the TRM/SVD do not document them:
//!   * PLIC_MX (0x2000_1000) and CLINT (0x2000_1800) respond
//!   * no CLIC: 0x2080_0000 faults and the CLIC CSRs are illegal
//!   * the ROM hands over with mstatus.MIE = 1 (we disable it in _start)
const c6 = @import("c6");

comptime {
    _ = c6;
}
pub const panic = c6.panic;

var faulted: bool = false;
fn hook(f: *c6.trap.Frame) bool {
    faulted = true;
    f.advance();
    return true;
}
fn faultedNow() bool {
    return @as(*volatile bool, &faulted).*;
}

fn readFaults(addr: usize) bool {
    faulted = false;
    const p: *volatile u32 = @ptrFromInt(addr);
    _ = p.*;
    return faultedNow();
}

fn csrIllegal(comptime csr: []const u8) bool {
    faulted = false;
    _ = asm volatile ("csrr %[r], " ++ csr
        : [r] "=r" (-> u32),
        :
        : .{ .memory = true });
    return faultedNow();
}

fn mstatus() u32 {
    return asm volatile ("csrr %[r], mstatus"
        : [r] "=r" (-> u32),
    );
}

pub fn main() void {
    c6.trap.exception_hook = &hook;
    const plic = !readFaults(0x2000_1000) and !readFaults(0x2000_1000 + 0x90);
    const clint = !readFaults(0x2000_1800);
    const no_clic_mem = readFaults(0x2080_0000);
    const no_clic_csr = csrIllegal("0x347") and csrIllegal("0xfb1"); // mintthresh, mintstatus
    // our own _start must have disabled machine interrupts (ROM leaves MIE=1)
    const mie_off = mstatus() & 8 == 0;

    c6.print("PLIC_MX present: {}\n", .{plic});
    c6.print("CLINT present: {}\n", .{clint});
    c6.print("no CLIC (memory): {}\n", .{no_clic_mem});
    c6.print("no CLIC (CSRs): {}\n", .{no_clic_csr});
    c6.print("mstatus.MIE cleared by _start: {}\n", .{mie_off});
    c6.print("{s}\n", .{if (plic and clint and no_clic_mem and no_clic_csr and mie_off) "PROBE OK" else "PROBE FAILED"});
}
