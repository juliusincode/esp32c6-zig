//! ESP32-C6 bare-metal framework.
//!
//! An app is a root file with `pub fn main() void` (or `!void`) that imports
//! this module once so the reset entry is linked in:
//!
//!     const std = @import("std");
//!     const c6 = @import("c6");
//!     comptime { _ = c6; }
//!     pub const panic = c6.panic;
//!     pub const std_options: std.Options = .{ .logFn = c6.log.logFn };
pub const regs = @import("regs");
pub const mmio = @import("mmio");
pub const hw = @import("hw.zig");

pub const uart = @import("uart.zig");
pub const console = @import("console.zig");
pub const wdt = @import("wdt.zig");
pub const system = @import("system.zig");
pub const trap = @import("trap.zig");
pub const intr = @import("intr.zig");
pub const time = @import("time.zig");
pub const gpio = @import("gpio.zig");
pub const i2c = @import("i2c.zig");
pub const sh1106 = @import("sh1106.zig");
pub const spi = @import("spi.zig");
pub const baud = @import("baud.zig");
pub const reset = @import("reset.zig");
pub const sched = @import("sched.zig");
pub const pmp = @import("pmp.zig");
pub const shell = @import("shell.zig");
pub const log = @import("log.zig");
pub const panic = @import("panic.zig").panic;

pub const print = console.print;

comptime {
    _ = @import("start.zig"); // forces the exported entry symbols to be emitted
}
