//! Reset reason and software resets (TRM chapter 8, table 8.1-1).
const std = @import("std");
const regs = @import("regs");
const system = @import("system.zig");

pub const Reason = enum(u5) {
    power_on = 0x01,
    sw_system = 0x03,
    deep_sleep = 0x05,
    mwdt0_core = 0x07,
    mwdt1_core = 0x08,
    rwdt_core = 0x09,
    mwdt0_cpu = 0x0b,
    sw_cpu = 0x0c,
    rwdt_cpu = 0x0d,
    brown_out = 0x0f,
    rwdt_system = 0x10,
    mwdt1_cpu = 0x11,
    super_watchdog = 0x12,
    efuse = 0x14,
    usb_uart = 0x15,
    usb_jtag = 0x16,
    jtag_cpu = 0x18,
    _,

    pub fn name(r: Reason) []const u8 {
        return std.enums.tagName(Reason, r) orelse "unknown";
    }
};

/// Cause of the most recent reset of the HP core.
pub fn reason() Reason {
    return @enumFromInt(regs.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE);
}

/// Reset the whole HP system (reason `sw_system`) via LP_AON.SYS_CFG.HPSYS_SW_RESET
/// exactly as TRM 8.1 / 12.x describe it. SRAM contents are retained.
///
/// NOT VERIFIED: esp-emu v1.4.0 does not act on this write (the CPU just keeps
/// running), so this path is untested. `cpu()` and the watchdog resets, which
/// the emulator does model, are covered by examples/reset.
pub fn systemReset() noreturn {
    regs.LP_AON.SYS_CFG.modify(.{ .HPSYS_SW_RESET = true });
    system.halt();
}

/// Reset only the CPU core (reason `sw_cpu`); SRAM contents are retained.
pub fn cpuReset() noreturn {
    regs.LP_AON.CPUCORE0_CFG.modify(.{ .CPU_CORE0_SW_RESET = true });
    system.halt();
}
