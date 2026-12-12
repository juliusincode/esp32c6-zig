//! Physical Memory Protection (16 entries). Memory protection for a bare-metal image.
//!
//! In machine mode only *locked* entries (L=1) are enforced, and a locked entry can neither be
//! changed nor freed until the next reset. So regions are protected once and stay protected:
//!  * `protectImage()` makes code and constants read/execute-only (a stray write faults instead of
//!    silently corrupting the program, including the exception handler itself);
//!  * `sched` puts a no-access guard below every task stack.
//! A violation raises a load/store access fault with `mtval` = the faulting address; the trap
//! dump names the region via `describe()`.
//!
//! Entries are allocated from the hardware state (first entry with cfg == 0), and identical
//! requests are de-duplicated, so a soft restart or re-spawning a task on its stack costs nothing.
const std = @import("std");

pub const entries = 16;

pub const Perm = struct { r: bool = false, w: bool = false, x: bool = false };

pub const Kind = enum { code, stack_guard };

pub const Region = struct {
    base: usize,
    end: usize, // exclusive
    kind: Kind,
    name: []const u8,
};

pub const Error = error{
    /// no free PMP entry left (entries are permanent)
    NoFreeEntry,
    /// NAPOT regions must be a power of two (>= 8 bytes) and aligned to their size
    BadRegion,
};

// ---------------------------------------------------------------- CSR access

fn csrName(comptime n: u12) []const u8 {
    return std.fmt.comptimePrint("0x{x}", .{n});
}

fn readAddr(i: usize) u32 {
    inline for (0..entries) |k| {
        if (i == k) return asm volatile ("csrr %[r], " ++ csrName(0x3b0 + k)
            : [r] "=r" (-> u32),
        );
    }
    unreachable;
}

fn writeAddr(i: usize, v: u32) void {
    inline for (0..entries) |k| {
        if (i == k) {
            asm volatile ("csrw " ++ csrName(0x3b0 + k) ++ ", %[v]"
                :
                : [v] "r" (v),
            );
            return;
        }
    }
    unreachable;
}

fn readCfgWord(w: usize) u32 {
    inline for (0..4) |k| {
        if (w == k) return asm volatile ("csrr %[r], " ++ csrName(0x3a0 + k)
            : [r] "=r" (-> u32),
        );
    }
    unreachable;
}

fn writeCfgWord(w: usize, v: u32) void {
    inline for (0..4) |k| {
        if (w == k) {
            asm volatile ("csrw " ++ csrName(0x3a0 + k) ++ ", %[v]"
                :
                : [v] "r" (v),
            );
            return;
        }
    }
    unreachable;
}

fn cfg(i: usize) u8 {
    return @truncate(readCfgWord(i / 4) >> @intCast(8 * (i % 4)));
}

fn setCfg(i: usize, v: u8) void {
    const sh: u5 = @intCast(8 * (i % 4));
    var w = readCfgWord(i / 4);
    w &= ~(@as(u32, 0xFF) << sh);
    w |= @as(u32, v) << sh;
    writeCfgWord(i / 4, w);
}

const L: u8 = 0x80;
const A_TOR: u8 = 1 << 3;
const A_NAPOT: u8 = 3 << 3;

fn permBits(p: Perm) u8 {
    return @as(u8, @intFromBool(p.r)) | (@as(u8, @intFromBool(p.w)) << 1) | (@as(u8, @intFromBool(p.x)) << 2);
}

// ---------------------------------------------------------------- bookkeeping

var regions: [entries]?Region = @splat(null);

/// Number of PMP entries not yet in use.
pub fn entriesFree() usize {
    var n: usize = 0;
    for (0..entries) |i| {
        if (cfg(i) == 0) n += 1;
    }
    return n;
}

fn firstFree(start: usize) ?usize {
    var i = start;
    while (i < entries) : (i += 1) {
        if (cfg(i) == 0) return i;
    }
    return null;
}

fn remember(i: usize, r: Region) void {
    regions[i] = r;
}

/// Describe the protected region containing `addr` (for fault reports), e.g.
/// "stack guard of task 'victim'". Only regions registered during this boot have names.
pub fn describe(addr: usize, buf: []u8) ?[]const u8 {
    for (regions) |maybe| {
        const r = maybe orelse continue;
        if (addr >= r.base and addr < r.end) {
            return switch (r.kind) {
                .code => std.fmt.bufPrint(buf, "{s}", .{r.name}) catch r.name,
                .stack_guard => std.fmt.bufPrint(buf, "stack guard of task '{s}'", .{r.name}) catch r.name,
            };
        }
    }
    return null;
}

// ---------------------------------------------------------------- locking regions

/// Lock `[base, base+size)` with `perm` (no access by default). One entry, permanent.
pub fn lockNapot(base: usize, size: usize, perm: Perm, kind: Kind, name: []const u8) Error!void {
    if (size < 8 or !std.math.isPowerOfTwo(size) or base % size != 0) return error.BadRegion;
    const addr: u32 = @intCast((base | (size / 2 - 1)) >> 2);
    const want: u8 = L | A_NAPOT | permBits(perm);
    // already protected (soft restart, task respawned on the same stack)?
    for (0..entries) |i| {
        if (cfg(i) == want and readAddr(i) == addr) {
            remember(i, .{ .base = base, .end = base + size, .kind = kind, .name = name });
            return;
        }
    }
    const i = firstFree(0) orelse return error.NoFreeEntry;
    writeAddr(i, addr); // address first: the config write locks both
    setCfg(i, want);
    remember(i, .{ .base = base, .end = base + size, .kind = kind, .name = name });
}

/// Lock an arbitrary 4-byte aligned range `[lo, hi)` using a TOR pair (two entries, permanent).
pub fn lockRange(lo: usize, hi: usize, perm: Perm, kind: Kind, name: []const u8) Error!void {
    if (lo % 4 != 0 or hi % 4 != 0 or hi <= lo) return error.BadRegion;
    const a_lo: u32 = @intCast(lo >> 2);
    const a_hi: u32 = @intCast(hi >> 2);
    const want_hi: u8 = L | A_TOR | permBits(perm);
    for (0..entries - 1) |i| {
        if (cfg(i) == L and readAddr(i) == a_lo and cfg(i + 1) == want_hi and readAddr(i + 1) == a_hi) {
            remember(i + 1, .{ .base = lo, .end = hi, .kind = kind, .name = name });
            return;
        }
    }
    var k: usize = 0;
    while (true) {
        const i = firstFree(k) orelse return error.NoFreeEntry;
        if (i + 1 >= entries) return error.NoFreeEntry;
        if (cfg(i + 1) == 0) {
            writeAddr(i, a_lo);
            setCfg(i, L); // locked OFF entry: holds the lower bound and is not "free" any more
            writeAddr(i + 1, a_hi);
            setCfg(i + 1, want_hi);
            remember(i + 1, .{ .base = lo, .end = hi, .kind = kind, .name = name });
            return;
        }
        k = i + 1;
    }
}

extern var __rx_start: u8;
extern var __rx_end: u8;

/// Make code and constants read/execute-only. Called from `_start`; failure (no free entry)
/// just leaves them writable.
pub fn protectImage() void {
    lockRange(@intFromPtr(&__rx_start), @intFromPtr(&__rx_end), .{ .r = true, .x = true }, .code, "read-only code/rodata") catch {};
}
