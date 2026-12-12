//! Small system-level helpers.
pub inline fn wfi() void {
    asm volatile ("wfi");
}

pub fn halt() noreturn {
    while (true) wfi();
}

/// Disable machine-mode interrupts; returns whether they were enabled.
pub inline fn irqDisable() bool {
    const prev = asm volatile ("csrrci %[r], mstatus, 8"
        : [r] "=r" (-> u32),
    );
    return prev & 8 != 0;
}

pub inline fn irqEnable() void {
    asm volatile ("csrsi mstatus, 8");
}
