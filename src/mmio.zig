//! Typed, volatile 32-bit MMIO registers.
//!
//! The generated `regs.zig` describes every register as `Reg(Fields)` where
//! `Fields` is a `packed struct(u32)`. All accesses go through a `*volatile`
//! pointer, so the compiler can neither elide nor reorder them against other
//! volatile accesses.
//!
//!     const st = regs.UART0.STATUS.read();          // RoReg / Reg
//!     regs.UART0.CONF0.modify(.{ .TXFIFO_RST = true });
//!     regs.TIMG0.WDTCONFIG0.write(.{});             // all-zero
const std = @import("std");

fn check(comptime T: type) void {
    if (@bitSizeOf(T) != 32) @compileError("register field struct must be exactly 32 bits: " ++ @typeName(T));
}

/// Read/write register.
pub fn Reg(comptime T: type) type {
    comptime check(T);
    return extern struct {
        raw: u32,
        const Self = @This();
        pub const Fields = T;

        pub inline fn read(r: *volatile Self) T {
            return @bitCast(r.raw);
        }
        pub inline fn write(r: *volatile Self, v: T) void {
            r.raw = @bitCast(v);
        }
        pub inline fn readRaw(r: *volatile Self) u32 {
            return r.raw;
        }
        pub inline fn writeRaw(r: *volatile Self, v: u32) void {
            r.raw = v;
        }
        /// Read-modify-write; `changes` is an anonymous struct naming the fields to alter:
        /// `reg.modify(.{ .EN = false, .DIV = 3 })`.
        pub inline fn modify(r: *volatile Self, comptime changes: anytype) void {
            var v = r.read();
            inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| {
                @field(v, name) = @field(changes, name);
            }
            r.write(v);
        }
        /// Same as `modify` but takes runtime values (struct of the same shape).
        pub inline fn modifyRt(r: *volatile Self, changes: anytype) void {
            var v = r.read();
            inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| {
                @field(v, name) = @field(changes, name);
            }
            r.write(v);
        }
    };
}

/// Read-only register (all fields are read-only in the SVD).
pub fn RoReg(comptime T: type) type {
    comptime check(T);
    return extern struct {
        raw: u32,
        const Self = @This();
        pub const Fields = T;

        pub inline fn read(r: *volatile Self) T {
            return @bitCast(r.raw);
        }
        pub inline fn readRaw(r: *volatile Self) u32 {
            return r.raw;
        }
    };
}

/// Write-only register (all fields are write-only in the SVD).
pub fn WoReg(comptime T: type) type {
    comptime check(T);
    return extern struct {
        raw: u32,
        const Self = @This();
        pub const Fields = T;

        pub inline fn write(r: *volatile Self, v: T) void {
            r.raw = @bitCast(v);
        }
        pub inline fn writeRaw(r: *volatile Self, v: u32) void {
            r.raw = v;
        }
    };
}
