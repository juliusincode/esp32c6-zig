//! SH1106 128×64 OLED demo over I2C — multi-scene showcase.
//!
//! Wiring (defaults, change below if needed):
//!   SDA → GPIO6,  SCL → GPIO7
//!   VCC → 3V3,   GND → GND
//!   Address usually 0x3C (sometimes 0x3D)
//!
//! Build / run:
//!   zig build
//!   zig build run -Dapp=sh1106    # emulator → clean SKIP (no panel)
//!
//! Scenes on real hardware:
//!   1. splash          2. geometry showcase
//!   3. checker / bars  4. scrolling banner
//!   5. starfield       6. multi-ball physics
//!   7. progress + pct  8. invert blink → DONE
const std = @import("std");
const c6 = @import("c6");
const i2c = c6.i2c;
const sh1106 = c6.sh1106;

comptime {
    _ = c6;
}
pub const panic = c6.panic;
pub const std_options: std.Options = .{ .logFn = c6.log.logFn };

// ---- pin / address config ---------------------------------------------------
const sda_pin: u5 = 6;
const scl_pin: u5 = 7;
const i2c_hz: u32 = 400_000;
const prefer_addr: u7 = 0x3C;

// ---- tiny PRNG (xorshift32) -------------------------------------------------
var rng_state: u32 = 0xC0FFEE42;

fn seedRng(s: u32) void {
    rng_state = if (s == 0) 1 else s;
}

fn randU32() u32 {
    var x = rng_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    rng_state = x;
    return x;
}

fn randRange(lo: i32, hi: i32) i32 {
    if (hi <= lo) return lo;
    const span: u32 = @intCast(hi - lo);
    return lo + @as(i32, @intCast(randU32() % span));
}

fn findDisplay() ?u7 {
    if (sh1106.Display.probe(prefer_addr)) return prefer_addr;
    if (prefer_addr != 0x3D and sh1106.Display.probe(0x3D)) return 0x3D;
    if (prefer_addr != 0x3C and sh1106.Display.probe(0x3C)) return 0x3C;
    return null;
}

fn centerText(d: *sh1106.Display, y: i32, text: []const u8) void {
    // 5px glyph + 1px gap → 6px advance
    const w: i32 = @intCast(text.len * 6);
    const x = @divTrunc(@as(i32, 128) - w, 2);
    d.drawText(x, y, text, true);
}

// =============================================================================
// Scene 1 — splash
// =============================================================================
fn sceneSplash(d: *sh1106.Display) !void {
    c6.print("scene: splash\n", .{});
    d.clear();
    d.drawRect(0, 0, 128, 64, true);
    d.drawRect(3, 3, 122, 58, true);
    centerText(d, 14, "ESP32-C6");
    centerText(d, 28, "bare-metal Zig");
    centerText(d, 44, "SH1106 OLED");
    try d.flush();
    c6.time.delayMs(1500);

    // expand rings from center
    var r: i32 = 2;
    while (r < 40) : (r += 3) {
        d.clear();
        d.drawCircle(64, 32, r, true);
        if (r > 8) d.drawCircle(64, 32, r - 8, true);
        if (r > 16) d.drawCircle(64, 32, r - 16, true);
        centerText(d, 28, "SH1106");
        try d.flush();
        c6.time.delayMs(40);
    }
}

// =============================================================================
// Scene 2 — geometry
// =============================================================================
fn sceneGeometry(d: *sh1106.Display) !void {
    c6.print("scene: geometry\n", .{});
    d.clear();
    d.drawRect(0, 0, 128, 64, true);
    d.drawText(4, 2, "geometry", true);
    d.drawHLine(4, 12, 120, true);

    // lines fan
    var i: i32 = 0;
    while (i <= 8) : (i += 1) {
        d.drawLine(4, 60, 4 + i * 15, 16, true);
    }
    // nested rects
    i = 0;
    while (i < 4) : (i += 1) {
        d.drawRect(70 + i * 3, 18 + i * 3, 50 - i * 6, 40 - i * 6, true);
    }
    // circles
    d.drawCircle(40, 40, 14, true);
    d.fillCircle(40, 40, 5, true);
    try d.flush();
    c6.time.delayMs(1800);
}

// =============================================================================
// Scene 3 — patterns (checker + bars)
// =============================================================================
fn scenePatterns(d: *sh1106.Display) !void {
    c6.print("scene: patterns\n", .{});

    // checkerboard 8x8
    d.clear();
    d.drawText(4, 0, "checker 8px", true);
    var y: i32 = 10;
    while (y < 64) : (y += 8) {
        var x: i32 = 0;
        while (x < 128) : (x += 8) {
            if (((x >> 3) + (y >> 3)) & 1 == 0) d.fillRect(x, y, 8, 8, true);
        }
    }
    try d.flush();
    c6.time.delayMs(900);

    // horizontal gray bars (dither)
    d.clear();
    d.drawText(4, 0, "dither bars", true);
    const levels = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7 };
    for (levels, 0..) |lv, li| {
        const yy: i32 = 10 + @as(i32, @intCast(li)) * 6;
        var x: i32 = 0;
        while (x < 128) : (x += 1) {
            const t = @as(u8, @intCast((x + yy) & 7));
            if (t < lv) {
                d.setPixel(x, yy, true);
                d.setPixel(x, yy + 1, true);
                d.setPixel(x, yy + 2, true);
                d.setPixel(x, yy + 3, true);
                d.setPixel(x, yy + 4, true);
            }
        }
    }
    try d.flush();
    c6.time.delayMs(900);

    // vertical stripe sweep
    var phase: i32 = 0;
    while (phase < 32) : (phase += 1) {
        d.clear();
        d.drawText(4, 0, "stripes", true);
        var x: i32 = 0;
        while (x < 128) : (x += 1) {
            if (@divTrunc(x + phase, 4) & 1 == 0) d.drawVLine(x, 12, 52, true);
        }
        try d.flush();
        c6.time.delayMs(25);
    }
}

// =============================================================================
// Scene 4 — scrolling banner
// =============================================================================
fn sceneScroll(d: *sh1106.Display) !void {
    c6.print("scene: scroll\n", .{});
    const msg = "  *** ESP32-C6 + Zig + SH1106  bare-metal I2C OLED demo  ***  ";
    const tw: i32 = @intCast(msg.len * 6);
    var offset: i32 = 128;
    const end = -tw;
    while (offset > end) : (offset -= 2) {
        d.clear();
        d.drawRect(0, 0, 128, 64, true);
        d.drawText(offset, 12, msg, true);
        d.drawText(offset, 28, msg, true);
        d.drawText(offset, 44, msg, true);
        // side masks so text does not bleed over the border
        d.fillRect(0, 1, 2, 62, false);
        d.fillRect(126, 1, 2, 62, false);
        d.drawRect(0, 0, 128, 64, true);
        try d.flush();
        c6.time.delayMs(20);
    }
}

// =============================================================================
// Scene 5 — starfield
// =============================================================================
const Star = struct { x: i32, y: i32, z: i32 };

fn sceneStarfield(d: *sh1106.Display) !void {
    c6.print("scene: starfield\n", .{});
    var stars: [40]Star = undefined;
    for (&stars) |*s| {
        s.* = .{
            .x = randRange(-64, 64),
            .y = randRange(-32, 32),
            .z = randRange(8, 64),
        };
    }

    var frame: u32 = 0;
    while (frame < 90) : (frame += 1) {
        d.clear();
        centerText(d, 2, "starfield");
        for (&stars) |*s| {
            s.z -= 2;
            if (s.z <= 1) {
                s.x = randRange(-64, 64);
                s.y = randRange(-32, 32);
                s.z = 64;
            }
            const sx = 64 + @divTrunc(s.x * 48, s.z);
            const sy = 36 + @divTrunc(s.y * 28, s.z);
            if (s.z < 20) {
                d.fillRect(sx - 1, sy - 1, 3, 3, true);
            } else {
                d.setPixel(sx, sy, true);
            }
        }
        try d.flush();
        c6.time.delayMs(30);
    }
}

// =============================================================================
// Scene 6 — multi-ball
// =============================================================================
const Ball = struct { x: i32, y: i32, vx: i32, vy: i32, r: i32 };

fn sceneBalls(d: *sh1106.Display) !void {
    c6.print("scene: balls\n", .{});
    var balls = [_]Ball{
        .{ .x = 20, .y = 30, .vx = 3, .vy = 2, .r = 5 },
        .{ .x = 60, .y = 40, .vx = -2, .vy = 3, .r = 4 },
        .{ .x = 100, .y = 25, .vx = 2, .vy = -2, .r = 6 },
        .{ .x = 40, .y = 50, .vx = -3, .vy = -1, .r = 3 },
    };
    const left: i32 = 2;
    const right: i32 = 126;
    const top: i32 = 12;
    const bottom: i32 = 62;

    var frame: u32 = 0;
    while (frame < 100) : (frame += 1) {
        d.clear();
        d.drawRect(0, 0, 128, 64, true);
        d.drawText(4, 2, "balls", true);
        d.drawHLine(0, 11, 128, true);

        for (&balls) |*b| {
            b.x += b.vx;
            b.y += b.vy;
            if (b.x - b.r <= left) {
                b.x = left + b.r;
                b.vx = -b.vx;
            }
            if (b.x + b.r >= right) {
                b.x = right - b.r;
                b.vx = -b.vx;
            }
            if (b.y - b.r <= top) {
                b.y = top + b.r;
                b.vy = -b.vy;
            }
            if (b.y + b.r >= bottom) {
                b.y = bottom - b.r;
                b.vy = -b.vy;
            }
            d.fillCircle(b.x, b.y, b.r, true);
        }
        try d.flush();
        c6.time.delayMs(28);
    }
}

// =============================================================================
// Scene 7 — progress bar
// =============================================================================
fn sceneProgress(d: *sh1106.Display) !void {
    c6.print("scene: progress\n", .{});
    var i: i32 = 0;
    while (i <= 100) : (i += 2) {
        d.clear();
        d.drawRect(0, 0, 128, 64, true);
        centerText(d, 10, "loading...");

        d.drawRect(14, 30, 100, 12, true);
        if (i > 0) d.fillRect(16, 32, i, 8, true);

        var buf: [8]u8 = undefined;
        const pct = std.fmt.bufPrint(&buf, "{d}%", .{i}) catch "?";
        centerText(d, 48, pct);

        try d.flush();
        c6.time.delayMs(25);
    }
    c6.time.delayMs(400);
}

// =============================================================================
// Scene 8 — invert blink + finale
// =============================================================================
fn sceneFinale(d: *sh1106.Display) !void {
    c6.print("scene: finale\n", .{});
    d.clear();
    d.drawRect(0, 0, 128, 64, true);
    centerText(d, 18, "SH1106 DONE");
    centerText(d, 34, "bare-metal Zig");
    try d.flush();

    var n: u32 = 0;
    while (n < 6) : (n += 1) {
        try d.setInvert(n % 2 == 0);
        c6.time.delayMs(180);
    }
    try d.setInvert(false);
    c6.time.delayMs(600);
}

// =============================================================================
pub fn main() !void {
    c6.print("SH1106 demo (I2C OLED 128x64)\n", .{});
    c6.print("pins: SDA=GPIO{d} SCL=GPIO{d} @ {d} Hz\n", .{ sda_pin, scl_pin, i2c_hz });

    try i2c.init(.{
        .sda = .init(sda_pin),
        .scl = .init(scl_pin),
        .freq_hz = i2c_hz,
        .internal_pullup = true,
    });

    const found = i2c.scan();
    c6.print("scan:", .{});
    var any = false;
    var a: u8 = 0x08;
    while (a < 0x78) : (a += 1) {
        if ((found >> @intCast(a)) & 1 != 0) {
            c6.print(" 0x{x}", .{a});
            any = true;
        }
    }
    if (!any) c6.print(" (none)", .{});
    c6.print("\n", .{});

    const addr = findDisplay() orelse {
        c6.print("no SH1106 at 0x3C/0x3D — connect panel or ignore in emulator\n", .{});
        c6.print("SH1106 SKIP\n", .{});
        return;
    };
    c6.print("found SH1106 at 0x{x}\n", .{addr});

    var disp = try sh1106.Display.init(.{ .addr = addr, .contrast = 0xCF });
    c6.print("init OK\n", .{});

    seedRng(@truncate(c6.time.micros() ^ 0xA5A5_5A5A));

    try sceneSplash(&disp);
    try sceneGeometry(&disp);
    try scenePatterns(&disp);
    try sceneScroll(&disp);
    try sceneStarfield(&disp);
    try sceneBalls(&disp);
    try sceneProgress(&disp);
    try sceneFinale(&disp);

    c6.print("SH1106 DONE\n", .{});
}
