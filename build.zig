//! ESP32-C6 bare-metal bring-up framework — build script.
//!
//!   zig build                 build all examples → zig-out/firmware/*.{elf,bin}
//!   zig build run -Dapp=hello run one example interactively in the emulator (what you type reaches UART0)
//!   zig build test            host unit tests + emulator integration tests
//!   zig build regs            install the generated regs.zig for inspection
//!
//! Options: -Demu=/path/to/esp-emu (default: `esp-emu` from PATH)
const std = @import("std");

/// One firmware example plus what the emulator console must show.
const Example = struct {
    name: []const u8,
    expect: []const []const u8,
    forbid: []const []const u8 = &.{},
    timeout: []const u8 = "5",
    /// extra arguments for esp-emu (e.g. `--i2c-dev`), forwarded by emurun
    emu_args: []const []const u8 = &.{},
    /// `SIZE,cs=PIN`: attach a generated SD card image (see tools/emurun.zig)
    sd_pattern: ?[]const u8 = null,
};

const examples = [_]Example{
    .{ .name = "hello", .expect = &.{ "dirtied bss, restarting runtime...", "Hello from Zig on ESP32-C6!", "data=12345678 bss_clear=true", "[I] log works: 2 + 40 = 42", "[W] (demo) scoped log, 0xC0FFEE", "HELLO DONE" }, .forbid = &.{ "PANIC", "EXCEPTION" } },
    .{ .name = "traps", .expect = &.{ "ecall: hits=1 cause=11 a0=0xbeef s1=0x51515151", "ebreak: hits=2 cause=3", "TRAPS OK", "*** EXCEPTION: illegal instruction (mcause=0x00000002)", "c6: halted" }, .forbid = &.{ "TRAPS FAIL", "UNREACHABLE" } },
    .{ .name = "irq", .expect = &.{ "SWI OK line=", "count=3", "PRIO OK order=21", "DELAY OK", "ONESHOT OK hits=1", "PERIODIC OK", "RESTART OK good_rounds=6/6", "IRQ ALL OK" }, .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" } },
    .{ .name = "probe", .expect = &.{ "PLIC_MX present: true", "CLINT present: true", "no CLIC (memory): true", "no CLIC (CSRs): true", "mstatus.MIE cleared by _start: true", "PROBE OK" }, .forbid = &.{"FAIL"} },
    .{ .name = "gpio", .expect = &.{ "LOOPBACK OK low=false high=true toggled=false", "PULL OK up=true down=false", "EDGE OK hits=2 pin=5", "ANYEDGE OK hits=4", "GPIO ALL OK" }, .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" } },
    .{ .name = "reset", .expect = &.{
        "RESET stage=0 reason=power_on(0x1) OK",
        "RESET stage=1 reason=sw_cpu(0xc) OK",
        "WDT IRQ OK elapsed_ms=",
        "FED WATCHDOG survived",
        "RESET stage=2 reason=mwdt0_cpu(0xb) OK",
        "RESET stage=3 reason=mwdt0_core(0x7) OK",
        "RESET ALL OK",
    }, .forbid = &.{ "MISMATCH", "RESET FAILED", "PANIC", "WDT IRQ BAD" }, .timeout = "15" },
    .{ .name = "tasks", .expect = &.{ "RR OK log=ABCABCABC", "SLEEP OK order=231 timing_ok=true", "ISREVENT OK n=5", "QUEUE OK sum=1275", "MUTEX OK counter=10", "TIMEDWAIT OK timeout=true signaled=true", "STACK OK", "TASKS ALL OK" }, .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" }, .timeout = "10" },
    .{ .name = "overflow", .expect = &.{ "smash: overrunning my stack", "sched: stack overflow in task 'smasher'", "*** PANIC: task stack overflow", "c6: halted" }, .forbid = &.{"UNREACHABLE"} },
    .{ .name = "trapstack", .expect = &.{ "ISR STACK OK", "BAD SP OK frame_sp=0xdead0001 handler_on_trap_stack=true", "NESTED OK traps=2", "MSCRATCH OK rearmed=true sp_restored=true", "TRAPSTACK ALL OK" }, .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" } },
    .{ .name = "stackcheck", .expect = &.{ "below stack of task 'victim'", "*** PANIC: task stack overflow", "c6: halted" }, .forbid = &.{"UNREACHABLE"} },
    .{
        .name = "i2c",
        .emu_args = &.{ "--i2c-dev", "0:0x20", "--i2c-dev", "0:0x34,reg=0x03=0x4a", "--i2c-dev", "0:0x5a,width=2,fill=0,reg=0xd006=0xab" },
        .expect = &.{ "[poll] SCAN OK found: 0x20 0x34 0x50 0x5a", "[poll] REGFILE OK ab cd ff", "[poll] CHIPID OK 0x4a", "[poll] REG16 OK ab 0", "[poll] NACK OK nack=true probe_absent=false recovered=true", "[poll] LONG OK n=100", "[poll] LONG OK n=250", "[poll] LIMITS OK", "[poll] EEPROM OK 11 22 33", "[poll] SUITE OK", "[task] SCAN OK found: 0x20 0x34 0x50 0x5a", "[task] REGFILE OK ab cd ff", "[task] CHIPID OK 0x4a", "[task] REG16 OK ab 0", "[task] NACK OK nack=true probe_absent=false recovered=true", "[task] LONG OK n=100", "[task] LONG OK n=250", "[task] LIMITS OK", "[task] EEPROM OK 11 22 33", "[task] SUITE OK", "TASKMODE OK", "CPUFREE OK", "SHARED OK peer0=true peer1=true long_ok=true", "I2C ALL OK" },
        .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" },
        .timeout = "15",
    },
    .{
        // No panel in the emulator → clean SKIP path. On real hardware with an
        // SH1106 at 0x3C/0x3D the same binary runs the full animation and ends
        // with "SH1106 DONE".
        .name = "sh1106",
        .expect = &.{ "SH1106 demo (I2C OLED 128x64)", "scan:", "SH1106 SKIP" },
        .forbid = &.{ "PANIC", "EXCEPTION" },
        .timeout = "10",
    },
    .{
        .name = "spi",
        .sd_pattern = "4194304,cs=10",
        .expect = &.{ "CLOCK OK ratio_100k_400k=", "[poll] SDINIT OK", "[poll] SDREAD OK blocks=4", "[poll] SDWRITE OK wrote=true readback=true neighbour_intact=true", "[poll] SUITE OK", "[task] SDINIT OK", "[task] SDREAD OK blocks=4", "[task] SDWRITE OK wrote=true readback=true neighbour_intact=true", "[task] SUITE OK", "TASKMODE OK", "SHARED OK reader0=true reader1=true", "CPUFREE OK", "SPI ALL OK" },
        .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" },
        .timeout = "15",
    },
    .{
        .name = "uart",
        .emu_args = &.{
            "--inject", "hello world\r\n", "--inject-on", "LINE>",
            "--inject", "second\n",        "--inject-on", "LINE2>",
            "--inject", "ping 123\n",      "--inject-on", "READY>",
            "--inject", "01234567890123456789012345678901234567890123456789\n", "--inject-on", "FLOOD>",
            "--inject", "abc\n",           "--inject-on", "PUMP>",
            "--inject", "go\n",            "--inject-on", "WAKE>",
        },
        .expect = &.{ "BAUD OK rates=11", "FRAME OK combos=4 rejects_9_bits=true", "LINE OK 'hello world' 'second'", "ISR OK queued_by_isr=5", "LOOPBACK OK bytes=2000 mismatches=0 dropped=0 hw_overflows=0", "INJECT OK line='ping 123'", "FLOOD OK kept=32 dropped=", "PUMP OK got=4", "WAKE OK byte=g latency_under_500ms=true", "UART ALL OK" },
        .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" },
        .timeout = "20",
    },
    .{
        .name = "guard",
        .expect = &.{ "CODE OK faults=1 cause=7 region='read-only code/rodata' word_unchanged=true still_runs=true", "RODATA OK faults=1 value_unchanged=true", "NORMAL OK", "SPAWN OK hw_guarded=true", "GUARD OK fault=", "region='stack guard of task 'victim'' in_guard=true neighbour_intact=true", "GUARD ALL OK" },
        .forbid = &.{ "FAIL", "PANIC", "UNREACHABLE" },
    },
    .{ .name = "pmpfull", .expect = &.{ "PMPFULL OK free_before=14 guarded=14 unguarded=2 free_after=0 all_ran=true", "DEDUP OK still_guarded=true free=0 ran=2", "PMPFULL ALL OK" }, .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" } },
    .{ .name = "overrun", .expect = &.{ "job: 8 x 512 B", "*** EXCEPTION: store/AMO access fault", "c6: halted" }, .forbid = &.{"UNREACHABLE"} },
    .{ .name = "preempt", .expect = &.{ "FAIR OK", "WAKE OK", "CHECKSUM OK tasks=3 all_match=true", "STRESS OK all_match=true", "MUTEX OK locked=6000", "COOP OK yields=6 preemptions_added=0", "PREEMPT ALL OK" }, .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" }, .timeout = "30" },
    .{ .name = "prio", .expect = &.{ "ORDER OK log=BBBCDCDCDAAA", "WAKEYIELD OK log=1H2", "ISRLAT OK higher_prio_avg_us=", "STRICT OK low_started_after_high=true", "INHERIT OK", "SETPRIO OK log=aqqqb", "PRIO ALL OK" }, .forbid = &.{ "FAIL", "PANIC", "EXCEPTION" }, .timeout = "30" },
    .{
        .name = "shell",
        .emu_args = &.{
            "--inject", "help\r", "--inject-on", "c6[1]> ",
            "--inject", "echo hello  shell \"two  words\"\r", "--inject-on", "c6[2]> ",
            "--inject", "uptime\r", "--inject-on", "c6[3]> ",
            "--inject", "gpio set 4 1\r", "--inject-on", "c6[4]> ",
            "--inject", "gpio get 4\r", "--inject-on", "c6[5]> ",
            "--inject", "i2c scan\r", "--inject-on", "c6[6]> ",
            "--inject", "i2c rd 34 03 1\r", "--inject-on", "c6[7]> ",
            "--inject", "sd init\r", "--inject-on", "c6[8]> ",
            "--inject", "sd read 3\r", "--inject-on", "c6[9]> ",
            "--inject", "sd read 100\r", "--inject-on", "c6[10]> ",
            "--inject", "tasks\r", "--inject-on", "c6[11]> ",
            "--inject", "load\r", "--inject-on", "c6[12]> ",
            "--inject", "bogus\r", "--inject-on", "c6[13]> ",
            "--inject", "gpio\r", "--inject-on", "c6[14]> ",
            "--inject", "pmp\r", "--inject-on", "c6[15]> ",
            "--inject", "halt\r", "--inject-on", "c6[16]> ",
            "--inject", "exit\r", "--inject-on", "c6[17]> ",
            "--i2c-dev", "0:0x20", "--i2c-dev", "0:0x34,reg=0x03=0x4a", "--i2c-dev", "0:0x5a,width=2,fill=0",
        },
        .sd_pattern = "4194304,cs=10",
        .expect = &.{ "esp32c6-zig shell", "gpio  ", "i2c   ", "sd    ", "hello shell two  words", "uptime: ", "gpio4=1", "gpio4=1", "found: 0x20 0x34 0x50 0x5a", "read: 0x4a", "sd: ready sdhc=true", "block 3: 2a 49 68 87 a6 c5 e4 03 ...", "block 100: 78 97 b6 d5 f4 13 32 51 ...", "shell", "blinker", "burner", "load: blinker toggled ", "unknown command: bogus", "usage: gpio get", "pmp: ", "shutting down background tasks", "bye", "RESPONSIVE OK session_ms=", "SHELL DONE" },
        .forbid = &.{ "PANIC", "EXCEPTION", "FAIL", "failed", "no card" },
        .timeout = "40",
    },
    .{ .name = "panic", .expect = &.{ "about to trip", "*** PANIC: index out of bounds", "c6: halted" }, .forbid = &.{"UNREACHABLE"} },
};

pub fn build(b: *std.Build) void {
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "debug | safe | small (default) | fast") orelse .small;
    const emu = b.option([]const u8, "emu", "path to the esp-emu binary (default: esp-emu from PATH)") orelse "esp-emu";
    const app_name = b.option([]const u8, "app", "example for `zig build run` (default: hello)") orelse "hello";
    const emu_extra = b.option([]const u8, "emu-args", "extra arguments for `zig build run`, space separated (e.g. \"--i2c-dev 0:0x20 --sd card.img,cs=10\")") orelse "";

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv32,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
        // ESP32-C6 HP core: rv32imac + Zicsr + Zifencei
        .cpu_features_add = std.Target.riscv.featureSet(&.{ .m, .a, .c, .zicsr, .zifencei }),
    });
    const host = b.graph.host;

    // ---- host tools -------------------------------------------------------
    const elf2image = hostTool(b, "elf2image", "tools/elf2image.zig", host);
    const svd2zig = hostTool(b, "svd2zig", "tools/svd2zig.zig", host);
    const emurun = hostTool(b, "emurun", "tools/emurun.zig", host);

    // ---- generated registers ---------------------------------------------
    const gen = b.addRunArtifact(svd2zig);
    gen.addFileArg(b.path("svd/esp32c6.svd"));
    const regs_src = gen.addOutputFileArg("regs.zig");

    const mmio_src = b.path("src/mmio.zig");
    const mmio = b.createModule(.{ .root_source_file = mmio_src, .target = target, .optimize = optimize });
    const regs = b.createModule(.{
        .root_source_file = regs_src,
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mmio", .module = mmio }},
    });
    const c6 = b.createModule(.{
        .root_source_file = b.path("src/c6.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
        .imports = &.{
            .{ .name = "regs", .module = regs },
            .{ .name = "mmio", .module = mmio },
        },
    });

    const regs_step = b.step("regs", "install the generated regs.zig into zig-out/");
    regs_step.dependOn(&b.addInstallFileWithDir(regs_src, .prefix, "regs.zig").step);

    // ---- firmware ----------------------------------------------------------
    const test_step = b.step("test", "host unit tests + emulator integration tests");
    const run_step = b.step("run", "run -Dapp=<name> in the emulator");

    for (examples) |ex| {
        const root = b.createModule(.{
            .root_source_file = b.path(b.fmt("examples/{s}/main.zig", .{ex.name})),
            .target = target,
            .optimize = optimize,
            .strip = false,
            .single_threaded = true,
            .imports = &.{.{ .name = "c6", .module = c6 }},
        });
        const exe = b.addExecutable(.{ .name = ex.name, .root_module = root });
        exe.setLinkerScript(b.path("link/esp32c6.ld"));
        exe.entry = .{ .symbol_name = "_start" };

        const img = b.addRunArtifact(elf2image);
        img.addArgs(&.{ "--flash-mode", "dio", "--flash-freq", "80m", "--flash-size", "2MB", "-o" });
        const bin = img.addOutputFileArg(b.fmt("{s}.bin", .{ex.name}));
        img.addArtifactArg(exe);

        const to_fw: std.Build.InstallDir = .{ .custom = "firmware" };
        b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = to_fw } }).step);
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(bin, to_fw, b.fmt("{s}.bin", .{ex.name})).step);

        // integration test
        const t = b.addRunArtifact(emurun);
        t.addArg(emu);
        t.addFileArg(bin);
        for (ex.expect) |s| t.addArgs(&.{ "--expect", s });
        for (ex.forbid) |s| t.addArgs(&.{ "--forbid", s });
        t.addArgs(&.{ "--timeout", ex.timeout });
        for (ex.emu_args) |a| t.addArgs(&.{ "--emu-arg", a });
        if (ex.sd_pattern) |spec| t.addArgs(&.{ "--sd-pattern", spec });
        t.has_side_effects = true; // emulator is an external dependency: always re-run
        test_step.dependOn(&t.step);

        if (std.mem.eql(u8, ex.name, app_name)) {
            const r = b.addSystemCommand(&.{ emu, "--chip", "esp32c6", "--net", "user", "--firmware" });
            r.addFileArg(bin);
            var extra = std.mem.tokenizeScalar(u8, emu_extra, ' ');
            while (extra.next()) |a| r.addArg(a);
            run_step.dependOn(&r.step);
        }
    }

    // ---- host unit tests ---------------------------------------------------
    inline for (.{ "tools/elf2image.zig", "tools/svd2zig.zig", "src/spi_clock.zig", "src/baud.zig", "src/line.zig" }) |src| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = host,
        }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // generated register layouts must resolve and match the SVD (host-side check)
    const host_mmio = b.createModule(.{ .root_source_file = mmio_src, .target = host });
    const host_regs = b.createModule(.{
        .root_source_file = regs_src,
        .target = host,
        .imports = &.{.{ .name = "mmio", .module = host_mmio }},
    });
    const layout = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/regs_layout.zig"),
        .target = host,
        .imports = &.{.{ .name = "regs", .module = host_regs }},
    }) });
    test_step.dependOn(&b.addRunArtifact(layout).step);
}

fn hostTool(b: *std.Build, name: []const u8, src: []const u8, host: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = host,
            .optimize = .safe,
        }),
    });
}
