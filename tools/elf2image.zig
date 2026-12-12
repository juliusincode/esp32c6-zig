//! elf2image — turn a riscv32 ELF into an ESP32-C6 bootable image.
//!
//! The ROM bootloader of the C6 reads an image from flash offset 0x0, copies
//! every segment to its load address and jumps to the entry point. This tool
//! produces exactly that image (header + extended header + segments +
//! checksum + optional SHA-256), i.e. what `esptool elf2image` does, minus the
//! flash-mapped (IROM/DROM) magic we don't need for RAM-resident firmware.
//!
//! Format reference: ESP-IDF "Firmware Image Format" / esptool bin_image.py
//! and TRM chapter 9 (Chip Boot Control).
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const chip_id_esp32c6: u16 = 13;
pub const magic: u8 = 0xE9;
pub const checksum_magic: u8 = 0xEF;

/// HP SRAM, the only place the ROM will load RAM segments to on the C6.
pub const sram_start: u32 = 0x4080_0000;
pub const sram_end: u32 = 0x4088_0000;

pub const FlashMode = enum(u8) { qio = 0, qout = 1, dio = 2, dout = 3 };
pub const FlashFreq = enum {
    @"80m",
    @"40m",
    @"20m",

    /// Header nibble. C6 ROM quirk: 80m is encoded as 0, same as 40m.
    pub fn code(f: FlashFreq) u4 {
        return switch (f) {
            .@"80m", .@"40m" => 0x0,
            .@"20m" => 0x2,
        };
    }
};
pub const FlashSize = enum(u4) {
    @"1MB" = 0,
    @"2MB" = 1,
    @"4MB" = 2,
    @"8MB" = 3,
    @"16MB" = 4,
};

pub const Options = struct {
    flash_mode: FlashMode = .dio,
    flash_freq: FlashFreq = .@"80m",
    flash_size: FlashSize = .@"2MB",
    append_digest: bool = true,
    /// Minimum chip revision as major*100+minor (0 = any).
    min_rev_full: u16 = 0,
    max_rev_full: u16 = 0xFFFF,
};

pub const Error = error{
    NotElf,
    UnsupportedElf,
    TruncatedElf,
    NoLoadSegments,
    SegmentOutsideSram,
    OverlappingSegments,
    EntryOutsideSegments,
} || std.mem.Allocator.Error;

const Segment = struct {
    addr: u32,
    data: std.ArrayList(u8),
};

fn rd16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}
fn rd32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn lessThanSeg(_: void, a: Segment, b: Segment) bool {
    return a.addr < b.addr;
}

/// Convert an in-memory ELF into an image. Caller owns the returned slice.
pub fn buildImage(gpa: std.mem.Allocator, elf: []const u8, opt: Options) Error![]u8 {
    if (elf.len < 52 or !std.mem.eql(u8, elf[0..4], "\x7fELF")) return error.NotElf;
    // ELFCLASS32, little endian, EM_RISCV
    if (elf[4] != 1 or elf[5] != 1 or rd16(elf, 0x12) != 0xF3) return error.UnsupportedElf;

    const entry = rd32(elf, 0x18);
    const phoff = rd32(elf, 0x1C);
    const phentsize = rd16(elf, 0x2A);
    const phnum = rd16(elf, 0x2C);
    if (phentsize < 32) return error.UnsupportedElf;

    var segs: std.ArrayList(Segment) = .empty;
    defer {
        for (segs.items) |*s| s.data.deinit(gpa);
        segs.deinit(gpa);
    }

    // 1. collect PT_LOAD segments that actually carry bytes (skips pure .bss)
    var i: usize = 0;
    while (i < phnum) : (i += 1) {
        const ph = phoff + i * phentsize;
        if (ph + 32 > elf.len) return error.TruncatedElf;
        const p_type = rd32(elf, ph);
        const p_offset = rd32(elf, ph + 4);
        const p_paddr = rd32(elf, ph + 12);
        const p_filesz = rd32(elf, ph + 16);
        if (p_type != 1 or p_filesz == 0) continue; // PT_LOAD only
        if (@as(u64, p_offset) + p_filesz > elf.len) return error.TruncatedElf;
        if (p_paddr < sram_start or @as(u64, p_paddr) + p_filesz > sram_end)
            return error.SegmentOutsideSram;

        var data: std.ArrayList(u8) = .empty;
        errdefer data.deinit(gpa);
        try data.appendSlice(gpa, elf[p_offset..][0..p_filesz]);
        try segs.append(gpa, .{ .addr = p_paddr, .data = data });
    }
    if (segs.items.len == 0) return error.NoLoadSegments;
    std.mem.sort(Segment, segs.items, {}, lessThanSeg);

    // 2. merge segments that touch (after 4-byte padding); reject overlaps
    var merged: std.ArrayList(Segment) = .empty;
    defer merged.deinit(gpa);
    // data ownership moves from `segs` into `merged` (the moved-from entry is reset to .empty)
    defer for (merged.items) |*s| s.data.deinit(gpa);
    for (segs.items) |*s| {
        if (merged.items.len > 0) {
            const prev = &merged.items[merged.items.len - 1];
            const prev_end = prev.addr + @as(u32, @intCast(prev.data.items.len));
            if (s.addr < prev_end) return error.OverlappingSegments;
            if (s.addr <= std.mem.alignForward(u32, prev_end, 4)) {
                try prev.data.appendNTimes(gpa, 0, s.addr - prev_end);
                try prev.data.appendSlice(gpa, s.data.items);
                s.data.deinit(gpa);
                s.data = .empty;
                continue;
            }
        }
        try merged.append(gpa, s.*);
        s.data = .empty; // moved
    }

    // 3. every segment length must be a multiple of 4
    var entry_ok = false;
    for (merged.items) |*s| {
        const pad = std.mem.alignForward(usize, s.data.items.len, 4) - s.data.items.len;
        try s.data.appendNTimes(gpa, 0, pad);
        const end = s.addr + @as(u32, @intCast(s.data.items.len));
        if (entry >= s.addr and entry < end) entry_ok = true;
    }
    if (!entry_ok) return error.EntryOutsideSegments;

    // 4. serialize
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    // common header
    try out.append(gpa, magic);
    try out.append(gpa, @intCast(merged.items.len));
    try out.append(gpa, @intFromEnum(opt.flash_mode));
    try out.append(gpa, (@as(u8, @intFromEnum(opt.flash_size)) << 4) | opt.flash_freq.code());
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, entry)));

    // extended header (16 bytes)
    try out.append(gpa, 0xEE); // WP pin: disabled
    try out.appendSlice(gpa, &.{ 0, 0, 0 }); // SPI pin drive settings
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, chip_id_esp32c6)));
    try out.append(gpa, 0); // legacy min_rev
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, opt.min_rev_full)));
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, opt.max_rev_full)));
    try out.appendSlice(gpa, &.{ 0, 0, 0, 0 }); // reserved
    try out.append(gpa, @intFromBool(opt.append_digest));

    var csum: u8 = checksum_magic;
    for (merged.items) |s| {
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, s.addr)));
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, @intCast(s.data.items.len)))));
        try out.appendSlice(gpa, s.data.items);
        for (s.data.items) |b| csum ^= b;
    }

    // pad so that the checksum byte is the last byte of a 16-byte block
    const pad = (16 - (out.items.len + 1) % 16) % 16;
    try out.appendNTimes(gpa, 0, pad);
    try out.append(gpa, csum);

    if (opt.append_digest) {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(out.items, &digest, .{});
        try out.appendSlice(gpa, &digest);
    }
    return out.toOwnedSlice(gpa);
}

fn usage() noreturn {
    std.debug.print(
        \\usage: elf2image [options] -o OUT.bin IN.elf
        \\  --flash-mode  qio|qout|dio|dout   (default dio)
        \\  --flash-freq  80m|40m|20m          (default 80m)
        \\  --flash-size  1MB|2MB|4MB|8MB|16MB (default 2MB)
        \\  --no-digest                        do not append the SHA-256
        \\
    , .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var opt: Options = .{};
    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-o")) {
            i += 1;
            if (i >= args.len) usage();
            out_path = args[i];
        } else if (std.mem.eql(u8, a, "--no-digest")) {
            opt.append_digest = false;
        } else if (std.mem.eql(u8, a, "--flash-mode") or std.mem.eql(u8, a, "--flash-freq") or std.mem.eql(u8, a, "--flash-size")) {
            i += 1;
            if (i >= args.len) usage();
            const v = args[i];
            if (std.mem.eql(u8, a, "--flash-mode")) {
                opt.flash_mode = std.meta.stringToEnum(FlashMode, v) orelse usage();
            } else if (std.mem.eql(u8, a, "--flash-freq")) {
                opt.flash_freq = std.meta.stringToEnum(FlashFreq, v) orelse usage();
            } else {
                opt.flash_size = std.meta.stringToEnum(FlashSize, v) orelse usage();
            }
        } else if (a.len > 0 and a[0] == '-') {
            usage();
        } else {
            in_path = a;
        }
    }
    if (in_path == null or out_path == null) usage();

    const elf = std.Io.Dir.cwd().readFileAlloc(io, in_path.?, gpa, .limited(64 * 1024 * 1024)) catch |e| {
        std.debug.print("elf2image: cannot read '{s}': {t}\n", .{ in_path.?, e });
        std.process.exit(1);
    };
    defer gpa.free(elf);

    const img = buildImage(gpa, elf, opt) catch |e| {
        std.debug.print("elf2image: {s}: {t}\n", .{ in_path.?, e });
        std.process.exit(1);
    };
    defer gpa.free(img);

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path.?, .data = img }) catch |e| {
        std.debug.print("elf2image: cannot write '{s}': {t}\n", .{ out_path.?, e });
        std.process.exit(1);
    };
}

// ---------------------------------------------------------------- tests

/// Build a tiny RV32 ELF with the given PT_LOAD segments (addr, bytes).
fn testElf(gpa: std.mem.Allocator, entry: u32, loads: []const struct { u32, []const u8 }) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(gpa);
    const w32 = struct {
        fn f(l: *std.ArrayList(u8), g: std.mem.Allocator, v: u32) !void {
            try l.appendSlice(g, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
        }
    }.f;
    var hdr: [52]u8 = @splat(0);
    @memcpy(hdr[0..4], "\x7fELF");
    hdr[4] = 1;
    hdr[5] = 1;
    hdr[6] = 1;
    std.mem.writeInt(u16, hdr[0x10..][0..2], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, hdr[0x12..][0..2], 0xF3, .little);
    std.mem.writeInt(u32, hdr[0x18..][0..4], entry, .little);
    std.mem.writeInt(u32, hdr[0x1C..][0..4], 52, .little);
    std.mem.writeInt(u16, hdr[0x2A..][0..2], 32, .little);
    std.mem.writeInt(u16, hdr[0x2C..][0..2], @intCast(loads.len), .little);
    try b.appendSlice(gpa, &hdr);
    var data_off: u32 = 52 + 32 * @as(u32, @intCast(loads.len));
    for (loads) |l| {
        try w32(&b, gpa, 1); // PT_LOAD
        try w32(&b, gpa, data_off);
        try w32(&b, gpa, l[0]);
        try w32(&b, gpa, l[0]);
        try w32(&b, gpa, @intCast(l[1].len));
        try w32(&b, gpa, @intCast(l[1].len));
        try w32(&b, gpa, 5);
        try w32(&b, gpa, 4);
        data_off += @intCast(l[1].len);
    }
    for (loads) |l| try b.appendSlice(gpa, l[1]);
    return b.toOwnedSlice(gpa);
}

test "single segment layout, checksum and digest" {
    const gpa = std.testing.allocator;
    const elf = try testElf(gpa, 0x4080_0000, &.{.{ 0x4080_0000, "\x01\x02\x03\x04" }});
    defer gpa.free(elf);
    const img = try buildImage(gpa, elf, .{});
    defer gpa.free(img);

    try std.testing.expectEqual(@as(u8, 0xE9), img[0]);
    try std.testing.expectEqual(@as(u8, 1), img[1]); // one segment
    try std.testing.expectEqual(@as(u8, 0x10), img[3]); // 2MB | 80m(=0)
    try std.testing.expectEqual(@as(u32, 0x4080_0000), rd32(img, 4));
    try std.testing.expectEqual(@as(u16, 13), rd16(img, 12)); // chip id
    try std.testing.expectEqual(@as(u8, 1), img[23]); // append_digest
    try std.testing.expectEqual(@as(u32, 0x4080_0000), rd32(img, 24));
    try std.testing.expectEqual(@as(u32, 4), rd32(img, 28));
    // 24 hdr + 8 seg hdr + 4 data = 36 -> pad to 47, checksum at 47, total 48 + 32
    try std.testing.expectEqual(@as(usize, 48 + 32), img.len);
    try std.testing.expectEqual(@as(u8, 0xEF ^ 1 ^ 2 ^ 3 ^ 4), img[47]);
    var d: [32]u8 = undefined;
    Sha256.hash(img[0..48], &d, .{});
    try std.testing.expectEqualSlices(u8, &d, img[48..]);
}

test "adjacent segments merge, gap is zero-filled" {
    const gpa = std.testing.allocator;
    const elf = try testElf(gpa, 0x4080_0000, &.{
        .{ 0x4080_0000, "\xAA\xAA\xAA" },
        .{ 0x4080_0004, "\xBB\xBB\xBB\xBB" },
    });
    defer gpa.free(elf);
    const img = try buildImage(gpa, elf, .{ .append_digest = false });
    defer gpa.free(img);
    try std.testing.expectEqual(@as(u8, 1), img[1]);
    try std.testing.expectEqual(@as(u32, 8), rd32(img, 28));
    try std.testing.expectEqualSlices(u8, "\xAA\xAA\xAA\x00\xBB\xBB\xBB\xBB", img[32..40]);
}

test "rejects segments outside HP SRAM and bad entry" {
    const gpa = std.testing.allocator;
    const bad = try testElf(gpa, 0x4200_0000, &.{.{ 0x4200_0000, "\x00\x00\x00\x00" }});
    defer gpa.free(bad);
    try std.testing.expectError(error.SegmentOutsideSram, buildImage(gpa, bad, .{}));

    const noentry = try testElf(gpa, 0x4081_0000, &.{.{ 0x4080_0000, "\x00\x00\x00\x00" }});
    defer gpa.free(noentry);
    try std.testing.expectError(error.EntryOutsideSegments, buildImage(gpa, noentry, .{}));

    try std.testing.expectError(error.NotElf, buildImage(gpa, "not an elf at all, definitely not", .{}));
}
