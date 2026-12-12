//! Hand-written register blocks that are NOT in the SVD / TRM v1.2 but exist
//! on the chip. Layouts are validated against the emulator (tests/ + irq example).
const std = @import("std");
const mmio = @import("mmio");

const Word = packed struct(u32) { value: u32 = 0 };
const Pri = packed struct(u32) { priority: u4 = 0, _r: u28 = 0 };
const Thresh = packed struct(u32) { threshold: u8 = 0, _r: u24 = 0 };

/// PLIC_MX @ 0x2000_1000: the machine-mode external interrupt controller the
/// HP core actually uses (same field layout as the INTPRI block in the SVD,
/// which is *not* the live one). Line n: bit n of ENABLE/TYPE/CLEAR/EIP.
pub const PlicMx = extern struct {
    /// bit n = line n enabled
    ENABLE: mmio.Reg(Word),
    /// bit n: 0 = level, 1 = edge
    TYPE: mmio.Reg(Word),
    /// toggle bit n (0 -> 1 -> 0) to clear a claimed edge interrupt
    CLEAR: mmio.Reg(Word),
    /// pending (enabled and unmasked) lines
    EIP_STATUS: mmio.RoReg(Word),
    /// priority 0..15 per line; line n at 0x10 + 4n
    PRI: [32]mmio.Reg(Pri),
    /// lines with priority below this are masked
    THRESH: mmio.Reg(Thresh),

    comptime {
        std.debug.assert(@offsetOf(PlicMx, "EIP_STATUS") == 0x0c);
        std.debug.assert(@offsetOf(PlicMx, "PRI") == 0x10);
        std.debug.assert(@offsetOf(PlicMx, "THRESH") == 0x90);
    }
};
pub const PLIC_MX: *volatile PlicMx = @ptrFromInt(0x2000_1000);
