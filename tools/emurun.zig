//! emurun — run a firmware image in esp-emu and judge the console output.
//!
//! esp-emu exits 0 both on `--exit-on` hit *and* on timeout, so its exit code
//! carries no verdict. This tool does: every `--expect` string must appear on
//! the console in order, no `--forbid` string may appear.
//!
//! usage: emurun EMU IMAGE.bin [--timeout SECS] [--expect S]... [--forbid S]... [--emu-arg A]... [-v]
//! `--sd-pattern SIZE,cs=PIN` creates an SD card image next to IMAGE whose byte i is
//! `(i*31 + (i>>8)*7) & 0xFF` and attaches it (`--sd FILE,cs=PIN`).
//! `--emu-arg` forwards one argument to the emulator (e.g. `--emu-arg --i2c-dev --emu-arg 0:0x20`).
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    // short-lived process: everything lives in the arena, freed at exit
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3) {
        std.debug.print("usage: emurun EMU IMAGE.bin [--timeout SECS] [--expect S]... [--forbid S]... [-v]\n", .{});
        std.process.exit(2);
    }
    const emu = args[1];
    const image = args[2];
    var timeout: []const u8 = "5";
    var verbose = false;
    var expects: std.ArrayList([]const u8) = .empty;
    var forbids: std.ArrayList([]const u8) = .empty;
    var emu_args: std.ArrayList([]const u8) = .empty;
    var sd_pattern: ?[]const u8 = null;

    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-v")) {
            verbose = true;
        } else if (i + 1 < args.len and std.mem.eql(u8, a, "--timeout")) {
            i += 1;
            timeout = args[i];
        } else if (i + 1 < args.len and std.mem.eql(u8, a, "--expect")) {
            i += 1;
            try expects.append(gpa, args[i]);
        } else if (i + 1 < args.len and std.mem.eql(u8, a, "--sd-pattern")) {
            i += 1;
            sd_pattern = args[i];
        } else if (i + 1 < args.len and std.mem.eql(u8, a, "--emu-arg")) {
            i += 1;
            try emu_args.append(gpa, args[i]);
        } else if (i + 1 < args.len and std.mem.eql(u8, a, "--forbid")) {
            i += 1;
            try forbids.append(gpa, args[i]);
        } else {
            std.debug.print("emurun: bad argument '{s}'\n", .{a});
            std.process.exit(2);
        }
    }

    const tmo = try std.fmt.allocPrint(gpa, "{s}s", .{timeout});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ emu, "--chip", "esp32c6", "--net", "user", "--firmware", image, "--timeout", tmo });
    try argv.appendSlice(gpa, emu_args.items);
    if (sd_pattern) |spec| {
        const comma = std.mem.indexOfScalar(u8, spec, ',') orelse spec.len;
        const size = try std.fmt.parseInt(usize, spec[0..comma], 0);
        const data = try gpa.alloc(u8, size);
        for (data, 0..) |*b, k| b.* = @truncate(k *% 31 +% (k >> 8) *% 7);
        const dir = std.fs.path.dirname(image) orelse ".";
        const path = try std.fmt.allocPrint(gpa, "{s}/sd-pattern.img", .{dir});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
        try argv.append(gpa, "--sd");
        try argv.append(gpa, try std.fmt.allocPrint(gpa, "{s}{s}", .{ path, spec[comma..] }));
    }
    if (expects.items.len > 0) try argv.appendSlice(gpa, &.{ "--exit-on", expects.items[expects.items.len - 1] });

    const res = std.process.run(gpa, io, .{ .argv = argv.items }) catch |e| {
        std.debug.print("emurun: cannot run '{s}': {t}\n", .{ emu, e });
        std.process.exit(1);
    };

    var ok = true;
    var why: []const u8 = "";
    var cursor: usize = 0;
    for (expects.items) |ex| {
        if (std.mem.indexOfPos(u8, res.stdout, cursor, ex)) |p| {
            cursor = p + ex.len;
        } else {
            ok = false;
            why = ex;
            break;
        }
    }
    var forbidden: ?[]const u8 = null;
    for (forbids.items) |fb| {
        if (std.mem.indexOf(u8, res.stdout, fb) != null) {
            ok = false;
            forbidden = fb;
        }
    }

    if (!ok or verbose) {
        std.debug.print("---- console ----\n{s}\n---- emulator stderr ----\n{s}\n-----------------\n", .{ res.stdout, res.stderr });
    }
    if (ok) {
        std.debug.print("emurun: PASS {s} ({d} expectations)\n", .{ std.fs.path.basename(image), expects.items.len });
    } else if (forbidden) |fb| {
        std.debug.print("emurun: FAIL {s}: forbidden text appeared: \"{s}\"\n", .{ std.fs.path.basename(image), fb });
        std.process.exit(1);
    } else {
        std.debug.print("emurun: FAIL {s}: expected text not found (in order): \"{s}\"\n", .{ std.fs.path.basename(image), why });
        std.process.exit(1);
    }
}
