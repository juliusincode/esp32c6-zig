//! A small interactive command shell on top of a UART `Port` (see uart.zig).
//!
//!     const Rx = c6.uart.Port(0, 128);
//!     const Sh = c6.shell.Shell(Rx, &.{
//!         .{ .name = "led", .help = "led on|off", .run = ledCmd },
//!     });
//!     fn shellTask(_: ?*anyopaque) void { Sh.run(.{}); }
//!
//! The shell runs in a scheduler task: it sleeps on the port's RX event while waiting for input.
//! Built-ins: help, echo, uptime, tasks, pmp, exit. Line editing and tokenizing live in line.zig.
const std = @import("std");
const console = @import("console.zig");
const time = @import("time.zig");
const sched = @import("sched.zig");
const pmp = @import("pmp.zig");
const line = @import("line.zig");

/// A command receives its tokens; `args[0]` is the command name.
pub const Command = struct {
    name: []const u8,
    help: []const u8,
    run: *const fn (args: []const []const u8) void,
};

pub const Config = struct {
    prompt: []const u8 = "c6",
    /// prompt `c6[3]> ` instead of `c6> `: handy for scripted sessions (every prompt is unique)
    numbered: bool = false,
    banner: ?[]const u8 = null,
};

pub const max_args = 8;
pub const max_line = 128;

pub fn Shell(comptime Port: type, comptime user_cmds: []const Command) type {
    return struct {
        var quit = false;

        /// Ask the shell to return after the current command.
        pub fn stop() void {
            quit = true;
        }

        pub fn run(cfg: Config) void {
            quit = false;
            var ed: line.Editor(max_line) = .{};
            var n: u32 = 1;
            if (cfg.banner) |b| console.print("{s}\n", .{b});
            while (!quit) {
                if (cfg.numbered) console.print("{s}[{d}]> ", .{ cfg.prompt, n }) else console.print("{s}> ", .{cfg.prompt});
                n += 1;
                readLine: while (!quit) {
                    const c = Port.readBlocking(1_000_000) orelse continue; // wake up once a second to notice stop()
                    switch (ed.feed(c)) {
                        .none => {},
                        .echo => |ch| console.write(&.{ch}),
                        .erase => console.write("\x08 \x08"),
                        .bell => console.write("\x07"),
                        .cancelled => {
                            console.write("^C\n");
                            break :readLine;
                        },
                        .line => |l| {
                            console.write("\n");
                            execute(l);
                            break :readLine;
                        },
                    }
                }
            }
        }

        fn execute(l: []const u8) void {
            var args: [max_args][]const u8 = undefined;
            const n = line.tokenize(l, &args);
            if (n == 0) return;
            const argv = args[0..n];
            const name = argv[0];
            if (std.mem.eql(u8, name, "help")) return help();
            if (std.mem.eql(u8, name, "echo")) return echoCmd(argv);
            if (std.mem.eql(u8, name, "uptime")) return uptime();
            if (std.mem.eql(u8, name, "tasks")) return tasksCmd();
            if (std.mem.eql(u8, name, "pmp")) return pmpCmd();
            if (std.mem.eql(u8, name, "exit")) {
                console.print("bye\n", .{});
                quit = true;
                return;
            }
            inline for (user_cmds) |c| {
                if (std.mem.eql(u8, name, c.name)) return c.run(argv);
            }
            console.print("unknown command: {s} (try 'help')\n", .{name});
        }

        fn help() void {
            console.print("built-in:\n  help          this list\n  echo ...      print the arguments\n  uptime        time since boot\n  tasks         scheduler tasks\n  pmp           memory protection entries\n  exit          leave the shell\n", .{});
            if (user_cmds.len > 0) console.print("commands:\n", .{});
            inline for (user_cmds) |c| console.print("  {s: <13} {s}\n", .{ c.name, c.help });
        }

        fn echoCmd(argv: []const []const u8) void {
            for (argv[1..], 0..) |a, i| console.print("{s}{s}", .{ if (i == 0) "" else " ", a });
            console.print("\n", .{});
        }

        fn uptime() void {
            console.print("uptime: {d} ms\n", .{time.micros() / 1000});
        }

        fn tasksCmd() void {
            console.print("{s: <10} {s: >4} {s: <8} {s}\n", .{ "NAME", "PRIO", "STATE", "STACK(used/size)" });
            var i: usize = 0;
            while (sched.taskAt(i)) |t| : (i += 1) {
                if (t.state == .finished) continue;
                console.print("{s: <10} {d: >4} {s: <8} {d}/{d}{s}\n", .{ t.name, t.priority, @tagName(t.state), t.stackUsed(), t.stack.len, if (t.hw_guarded) " guarded" else "" });
            }
        }

        fn pmpCmd() void {
            console.print("pmp: {d} of {d} entries free\n", .{ pmp.entriesFree(), pmp.entries });
        }
    };
}
