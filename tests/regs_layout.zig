const std = @import("std");
const regs = @import("regs");

test "all register layouts resolve and match the SVD offsets" {
    var n: usize = 0;
    inline for (@typeInfo(regs.types).@"struct".decl_names) |name| {
        const T = @field(regs.types, name);
        std.mem.doNotOptimizeAway(@sizeOf(T)); // resolving runs the per-type comptime offset asserts
        n += 1;
    }
    try std.testing.expect(n >= 62);
}

test "spot checks against the TRM" {
    try std.testing.expectEqual(@as(usize, 0x1c), @offsetOf(regs.types.UART0, "STATUS"));
    try std.testing.expectEqual(@as(usize, 0x48), @offsetOf(regs.types.TIMG0, "WDTCONFIG0"));
    try std.testing.expectEqual(@as(usize, 0x64), @offsetOf(regs.types.TIMG0, "WDTWPROTECT"));
    try std.testing.expectEqual(@as(u32, 0x6000_0000), @intFromPtr(regs.UART0));
    try std.testing.expectEqual(@as(u32, 0x600b_1c00), @intFromPtr(regs.LP_WDT));
    try std.testing.expectEqual(@as(usize, 77), @typeInfo(regs.Interrupt).@"enum".field_names.len);
}

test "interrupt matrix: map register of source s is at INTERRUPT_CORE0 + 4*s" {
    const names = @typeInfo(regs.Interrupt).@"enum".field_names;
    const values = @typeInfo(regs.Interrupt).@"enum".field_values;
    var matched: usize = 0;
    inline for (0..names.len) |i| {
        const map = names[i] ++ "_INTR_MAP";
        if (@hasField(regs.types.INTERRUPT_CORE0, map)) {
            try std.testing.expectEqual(@as(usize, 4 * values[i]), @offsetOf(regs.types.INTERRUPT_CORE0, map));
            matched += 1;
        }
    }
    try std.testing.expect(matched >= 40); // the rule holds for every source whose map register is named after it
}
