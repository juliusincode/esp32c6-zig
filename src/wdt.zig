//! Watchdogs. After a flash boot the ROM leaves MWDT0 and the RTC watchdog
//! armed (TRM 15.2.2.4: FLASHBOOT_MOD_EN), plus the super watchdog. All
//! three would reset the chip, so bring-up code disables them first.
const regs = @import("regs");

/// Write-protect unlock key shared by MWDT, RWDT and SWD (TRM chapter 15/16).
pub const key: u32 = 0x50D8_3AA1;

pub fn disableMwdt() void {
    inline for (.{ regs.TIMG0, regs.TIMG1 }) |t| {
        t.WDTWPROTECT.writeRaw(key);
        t.WDTCONFIG0.modify(.{ .WDT_EN = false, .WDT_FLASHBOOT_MOD_EN = false });
        t.WDTWPROTECT.writeRaw(0);
    }
}

pub fn disableRwdt() void {
    const w = regs.LP_WDT;
    w.WDTWPROTECT.writeRaw(key);
    w.WDTCONFIG0.modify(.{ .WDT_EN = false, .WDT_FLASHBOOT_MOD_EN = false });
    w.WDTWPROTECT.writeRaw(0);
}

pub fn disableSwd() void {
    const w = regs.LP_WDT;
    w.SWD_WPROTECT.writeRaw(key);
    w.SWD_CONF.modify(.{ .SWD_DISABLE = true });
    w.SWD_WPROTECT.writeRaw(0);
}

pub fn disableAll() void {
    disableMwdt();
    disableRwdt();
    disableSwd();
}

// ---------------------------------------------------------------- MWDT0 as a real watchdog

pub const Action = enum(u2) {
    off = 0,
    interrupt = 1,
    /// reset the CPU core only (reset reason `mwdt0_cpu`)
    reset_cpu = 2,
    /// reset the whole system (reset reason `mwdt0_core`)
    reset_system = 3,
};

/// Arm MWDT0 (TIMG0): after `timeout_ms` without `mwdt0Feed()` perform `action`.
/// Clocked from XTAL/40000 = 1 kHz, so one tick is one millisecond.
pub fn mwdt0Start(timeout_ms: u32, action: Action) void {
    const t = regs.TIMG0;
    t.WDTWPROTECT.writeRaw(key);
    t.WDTCONFIG1.write(.{ .WDT_CLK_PRESCALE = 40_000 });
    t.WDTCONFIG2.write(.{ .WDT_STG0_HOLD = timeout_ms });
    t.WDTCONFIG0.write(.{
        .WDT_EN = true,
        .WDT_STG0 = @intFromEnum(action),
        .WDT_USE_XTAL = true,
        .WDT_CPU_RESET_LENGTH = 1,
        .WDT_SYS_RESET_LENGTH = 1,
        .WDT_PROCPU_RESET_EN = true,
        .WDT_CONF_UPDATE_EN = true, // latch the new configuration
    });
    t.WDTFEED.writeRaw(1);
    t.WDTWPROTECT.writeRaw(0);
}

pub fn mwdt0Feed() void {
    const t = regs.TIMG0;
    t.WDTWPROTECT.writeRaw(key);
    t.WDTFEED.writeRaw(1);
    t.WDTWPROTECT.writeRaw(0);
}

pub fn mwdt0Stop() void {
    disableMwdt();
}
