//! SH1106 128×64 OLED driver over I2C (page addressing).
//!
//! Typical modules sit at address 0x3C (sometimes 0x3D). Column addressing is
//! offset by 2 relative to SSD1306 — the visible 128 columns start at RAM
//! column 2.
//!
//! Usage:
//!   try i2c.init(.{ .sda = .init(6), .scl = .init(7), .freq_hz = 400_000 });
//!   var disp = try sh1106.Display.init(.{ .addr = 0x3C });
//!   disp.clear();
//!   disp.fillRect(10, 10, 40, 20, true);
//!   try disp.flush();
const std = @import("std");
const i2c = @import("i2c.zig");
const time = @import("time.zig");

pub const width: u8 = 128;
pub const height: u8 = 64;
pub const pages: u8 = height / 8; // 8
pub const fb_size: usize = @as(usize, width) * pages; // 1024

/// SH1106 stores the first visible column at RAM column 2 (not 0).
const col_offset: u8 = 2;

pub const Config = struct {
    /// 7-bit I2C address (usually 0x3C or 0x3D)
    addr: u7 = 0x3C,
    /// Contrast 0..255 (panel-dependent; ~0x80 is a safe default)
    contrast: u8 = 0x80,
};

pub const Error = i2c.Error;

pub const Display = struct {
    addr: u7,
    fb: [fb_size]u8 = @splat(0),

    pub fn init(c: Config) Error!Display {
        var d: Display = .{ .addr = c.addr };
        try d.sendCommands(&.{
            0xAE, // display off
            0xD5, 0x80, // clock divide
            0xA8, 0x3F, // multiplex 1/64
            0xD3, 0x00, // display offset
            0x40, // start line 0
            0xAD, 0x8B, // DC-DC control (SH1106): pump on
            0xA1, // segment remap (column 127 → SEG0)
            0xC8, // COM scan direction remapped
            0xDA, 0x12, // COM pins sequential, alternative
            0x81, c.contrast, // contrast
            0xD9, 0x1F, // pre-charge
            0xDB, 0x40, // VCOMH
            0x33, // pump voltage 8.0 V (SH1106)
            0xA4, // resume from RAM
            0xA6, // normal (not inverted)
            0xAF, // display on
        });
        // brief settle after power-up sequence
        time.delayMs(10);
        d.clear();
        try d.flush();
        return d;
    }

    /// Probe whether a device answers at `addr` (does not configure it).
    pub fn probe(addr: u7) bool {
        return i2c.probe(addr);
    }

    pub fn clear(d: *Display) void {
        @memset(&d.fb, 0);
    }

    pub fn fill(d: *Display, on: bool) void {
        @memset(&d.fb, if (on) 0xFF else 0x00);
    }

    pub fn setPixel(d: *Display, x: i32, y: i32, on: bool) void {
        if (x < 0 or y < 0 or x >= width or y >= height) return;
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        const page = uy / 8;
        const bit: u8 = @as(u8, 1) << @intCast(uy % 8);
        const i = page * width + ux;
        if (on) d.fb[i] |= bit else d.fb[i] &= ~bit;
    }

    pub fn getPixel(d: *const Display, x: i32, y: i32) bool {
        if (x < 0 or y < 0 or x >= width or y >= height) return false;
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        const page = uy / 8;
        const bit: u8 = @as(u8, 1) << @intCast(uy % 8);
        return (d.fb[page * width + ux] & bit) != 0;
    }

    pub fn fillRect(d: *Display, x: i32, y: i32, w: i32, h: i32, on: bool) void {
        var yy = y;
        while (yy < y + h) : (yy += 1) {
            var xx = x;
            while (xx < x + w) : (xx += 1) d.setPixel(xx, yy, on);
        }
    }

    pub fn drawRect(d: *Display, x: i32, y: i32, w: i32, h: i32, on: bool) void {
        if (w <= 0 or h <= 0) return;
        var i: i32 = 0;
        while (i < w) : (i += 1) {
            d.setPixel(x + i, y, on);
            d.setPixel(x + i, y + h - 1, on);
        }
        i = 0;
        while (i < h) : (i += 1) {
            d.setPixel(x, y + i, on);
            d.setPixel(x + w - 1, y + i, on);
        }
    }

    pub fn drawHLine(d: *Display, x: i32, y: i32, w: i32, on: bool) void {
        var i: i32 = 0;
        while (i < w) : (i += 1) d.setPixel(x + i, y, on);
    }

    pub fn drawVLine(d: *Display, x: i32, y: i32, h: i32, on: bool) void {
        var i: i32 = 0;
        while (i < h) : (i += 1) d.setPixel(x, y + i, on);
    }

    /// Bresenham line.
    pub fn drawLine(d: *Display, x0: i32, y0: i32, x1: i32, y1: i32, on: bool) void {
        var x = x0;
        var y = y0;
        const dx: i32 = @intCast(@abs(x1 - x0));
        const sx: i32 = if (x0 < x1) 1 else -1;
        const dy: i32 = -@as(i32, @intCast(@abs(y1 - y0)));
        const sy: i32 = if (y0 < y1) 1 else -1;
        var err = dx + dy;
        while (true) {
            d.setPixel(x, y, on);
            if (x == x1 and y == y1) break;
            const e2 = 2 * err;
            if (e2 >= dy) {
                err += dy;
                x += sx;
            }
            if (e2 <= dx) {
                err += dx;
                y += sy;
            }
        }
    }

    /// Midpoint circle (outline).
    pub fn drawCircle(d: *Display, cx: i32, cy: i32, r: i32, on: bool) void {
        if (r < 0) return;
        var x: i32 = -r;
        var y: i32 = 0;
        var err: i32 = 2 - 2 * r;
        while (x < 0) {
            d.setPixel(cx - x, cy + y, on);
            d.setPixel(cx - y, cy - x, on);
            d.setPixel(cx + x, cy - y, on);
            d.setPixel(cx + y, cy + x, on);
            const r_err = err;
            if (r_err <= y) {
                y += 1;
                err += y * 2 + 1;
            }
            if (r_err > x or err > y) {
                x += 1;
                err += x * 2 + 1;
            }
        }
    }

    pub fn fillCircle(d: *Display, cx: i32, cy: i32, r: i32, on: bool) void {
        if (r < 0) return;
        var y: i32 = -r;
        while (y <= r) : (y += 1) {
            // for each scanline find the half-width via integer sqrt approx (walk in)
            var x: i32 = r;
            const yy = y * y;
            const rr = r * r;
            while (x * x + yy > rr) : (x -= 1) {}
            if (x >= 0) d.drawHLine(cx - x, cy + y, 2 * x + 1, on);
        }
    }

    /// 5×7 font, one glyph per printable ASCII 0x20..0x7E (basic).
    /// Returns advance (always 6 = 5 + 1 space).
    pub fn drawChar(d: *Display, x: i32, y: i32, ch: u8, on: bool) i32 {
        const c = if (ch < 0x20 or ch > 0x7E) '?' else ch;
        const idx = c - 0x20;
        const glyph = font5x7[idx];
        var col: u8 = 0;
        while (col < 5) : (col += 1) {
            var bits = glyph[col];
            var row: u8 = 0;
            while (row < 7) : (row += 1) {
                if ((bits & 1) != 0) d.setPixel(x + @as(i32, col), y + @as(i32, row), on);
                bits >>= 1;
            }
        }
        return 6;
    }

    pub fn drawText(d: *Display, x: i32, y: i32, text: []const u8, on: bool) void {
        var cx = x;
        for (text) |ch| {
            if (ch == '\n') {
                cx = x;
                continue;
            }
            cx += d.drawChar(cx, y, ch, on);
        }
    }

    pub fn setContrast(d: *Display, value: u8) Error!void {
        try d.sendCommands(&.{ 0x81, value });
    }

    pub fn setInvert(d: *Display, inverted: bool) Error!void {
        try d.sendCommands(&.{if (inverted) @as(u8, 0xA7) else 0xA6});
    }

    pub fn displayOn(d: *Display, on: bool) Error!void {
        try d.sendCommands(&.{if (on) @as(u8, 0xAF) else 0xAE});
    }

    /// Push the whole framebuffer to the panel (page addressing).
    pub fn flush(d: *Display) Error!void {
        var page: u8 = 0;
        while (page < pages) : (page += 1) {
            try d.sendCommands(&.{
                0xB0 | page,
                0x00 | (col_offset & 0x0F), // lower column
                0x10 | (col_offset >> 4), // higher column
            });
            const slice = d.fb[@as(usize, page) * width ..][0..width];
            try d.sendData(slice);
        }
    }

    /// Flush a single page (0..7). Useful for partial updates.
    pub fn flushPage(d: *Display, page: u8) Error!void {
        if (page >= pages) return;
        try d.sendCommands(&.{
            0xB0 | page,
            0x00 | (col_offset & 0x0F),
            0x10 | (col_offset >> 4),
        });
        const slice = d.fb[@as(usize, page) * width ..][0..width];
        try d.sendData(slice);
    }

    // ---- low-level I2C helpers ------------------------------------------------

    fn sendCommands(d: *Display, cmds: []const u8) Error!void {
        // Co = 0, D/C# = 0 → control byte 0x00, then command bytes.
        var buf: [1 + 32]u8 = undefined;
        var i: usize = 0;
        while (i < cmds.len) {
            const n = @min(cmds.len - i, 32);
            buf[0] = 0x00;
            @memcpy(buf[1 .. 1 + n], cmds[i .. i + n]);
            try i2c.write(d.addr, buf[0 .. 1 + n]);
            i += n;
        }
    }

    fn sendData(d: *Display, data: []const u8) Error!void {
        // Co = 0, D/C# = 1 → control byte 0x40, then data.
        const chunk_max = 128; // 1 control + 128 data = 129 ≤ i2c.max_write (254)
        var i: usize = 0;
        var buf: [1 + chunk_max]u8 = undefined;
        while (i < data.len) {
            const n = @min(data.len - i, chunk_max);
            buf[0] = 0x40;
            @memcpy(buf[1 .. 1 + n], data[i .. i + n]);
            try i2c.write(d.addr, buf[0 .. 1 + n]);
            i += n;
        }
    }
};

// -----------------------------------------------------------------------------
// 5×7 bitmap font (columns, LSB = top row). Printable ASCII 0x20..0x7E.
// -----------------------------------------------------------------------------
const font5x7 = [_][5]u8{
    .{ 0x00, 0x00, 0x00, 0x00, 0x00 }, //  
    .{ 0x00, 0x00, 0x5F, 0x00, 0x00 }, // !
    .{ 0x00, 0x07, 0x00, 0x07, 0x00 }, // "
    .{ 0x14, 0x7F, 0x14, 0x7F, 0x14 }, // #
    .{ 0x24, 0x2A, 0x7F, 0x2A, 0x12 }, // $
    .{ 0x23, 0x13, 0x08, 0x64, 0x62 }, // %
    .{ 0x36, 0x49, 0x55, 0x22, 0x50 }, // &
    .{ 0x00, 0x05, 0x03, 0x00, 0x00 }, // '
    .{ 0x00, 0x1C, 0x22, 0x41, 0x00 }, // (
    .{ 0x00, 0x41, 0x22, 0x1C, 0x00 }, // )
    .{ 0x08, 0x2A, 0x1C, 0x2A, 0x08 }, // *
    .{ 0x08, 0x08, 0x3E, 0x08, 0x08 }, // +
    .{ 0x00, 0x50, 0x30, 0x00, 0x00 }, // ,
    .{ 0x08, 0x08, 0x08, 0x08, 0x08 }, // -
    .{ 0x00, 0x60, 0x60, 0x00, 0x00 }, // .
    .{ 0x20, 0x10, 0x08, 0x04, 0x02 }, // /
    .{ 0x3E, 0x51, 0x49, 0x45, 0x3E }, // 0
    .{ 0x00, 0x42, 0x7F, 0x40, 0x00 }, // 1
    .{ 0x42, 0x61, 0x51, 0x49, 0x46 }, // 2
    .{ 0x21, 0x41, 0x45, 0x4B, 0x31 }, // 3
    .{ 0x18, 0x14, 0x12, 0x7F, 0x10 }, // 4
    .{ 0x27, 0x45, 0x45, 0x45, 0x39 }, // 5
    .{ 0x3C, 0x4A, 0x49, 0x49, 0x30 }, // 6
    .{ 0x01, 0x71, 0x09, 0x05, 0x03 }, // 7
    .{ 0x36, 0x49, 0x49, 0x49, 0x36 }, // 8
    .{ 0x06, 0x49, 0x49, 0x29, 0x1E }, // 9
    .{ 0x00, 0x36, 0x36, 0x00, 0x00 }, // :
    .{ 0x00, 0x56, 0x36, 0x00, 0x00 }, // ;
    .{ 0x00, 0x08, 0x14, 0x22, 0x41 }, // <
    .{ 0x14, 0x14, 0x14, 0x14, 0x14 }, // =
    .{ 0x41, 0x22, 0x14, 0x08, 0x00 }, // >
    .{ 0x02, 0x01, 0x51, 0x09, 0x06 }, // ?
    .{ 0x32, 0x49, 0x79, 0x41, 0x3E }, // @
    .{ 0x7E, 0x11, 0x11, 0x11, 0x7E }, // A
    .{ 0x7F, 0x49, 0x49, 0x49, 0x36 }, // B
    .{ 0x3E, 0x41, 0x41, 0x41, 0x22 }, // C
    .{ 0x7F, 0x41, 0x41, 0x22, 0x1C }, // D
    .{ 0x7F, 0x49, 0x49, 0x49, 0x41 }, // E
    .{ 0x7F, 0x09, 0x09, 0x01, 0x01 }, // F
    .{ 0x3E, 0x41, 0x41, 0x51, 0x32 }, // G
    .{ 0x7F, 0x08, 0x08, 0x08, 0x7F }, // H
    .{ 0x00, 0x41, 0x7F, 0x41, 0x00 }, // I
    .{ 0x20, 0x40, 0x41, 0x3F, 0x01 }, // J
    .{ 0x7F, 0x08, 0x14, 0x22, 0x41 }, // K
    .{ 0x7F, 0x40, 0x40, 0x40, 0x40 }, // L
    .{ 0x7F, 0x02, 0x04, 0x02, 0x7F }, // M
    .{ 0x7F, 0x04, 0x08, 0x10, 0x7F }, // N
    .{ 0x3E, 0x41, 0x41, 0x41, 0x3E }, // O
    .{ 0x7F, 0x09, 0x09, 0x09, 0x06 }, // P
    .{ 0x3E, 0x41, 0x51, 0x21, 0x5E }, // Q
    .{ 0x7F, 0x09, 0x19, 0x29, 0x46 }, // R
    .{ 0x46, 0x49, 0x49, 0x49, 0x31 }, // S
    .{ 0x01, 0x01, 0x7F, 0x01, 0x01 }, // T
    .{ 0x3F, 0x40, 0x40, 0x40, 0x3F }, // U
    .{ 0x1F, 0x20, 0x40, 0x20, 0x1F }, // V
    .{ 0x7F, 0x20, 0x18, 0x20, 0x7F }, // W
    .{ 0x63, 0x14, 0x08, 0x14, 0x63 }, // X
    .{ 0x03, 0x04, 0x78, 0x04, 0x03 }, // Y
    .{ 0x61, 0x51, 0x49, 0x45, 0x43 }, // Z
    .{ 0x00, 0x7F, 0x41, 0x41, 0x00 }, // [
    .{ 0x02, 0x04, 0x08, 0x10, 0x20 }, // \
    .{ 0x00, 0x41, 0x41, 0x7F, 0x00 }, // ]
    .{ 0x04, 0x02, 0x01, 0x02, 0x04 }, // ^
    .{ 0x40, 0x40, 0x40, 0x40, 0x40 }, // _
    .{ 0x00, 0x01, 0x02, 0x04, 0x00 }, // `
    .{ 0x20, 0x54, 0x54, 0x54, 0x78 }, // a
    .{ 0x7F, 0x48, 0x44, 0x44, 0x38 }, // b
    .{ 0x38, 0x44, 0x44, 0x44, 0x20 }, // c
    .{ 0x38, 0x44, 0x44, 0x48, 0x7F }, // d
    .{ 0x38, 0x54, 0x54, 0x54, 0x18 }, // e
    .{ 0x08, 0x7E, 0x09, 0x01, 0x02 }, // f
    .{ 0x08, 0x14, 0x54, 0x54, 0x3C }, // g
    .{ 0x7F, 0x08, 0x04, 0x04, 0x78 }, // h
    .{ 0x00, 0x44, 0x7D, 0x40, 0x00 }, // i
    .{ 0x20, 0x40, 0x44, 0x3D, 0x00 }, // j
    .{ 0x00, 0x7F, 0x10, 0x28, 0x44 }, // k
    .{ 0x00, 0x41, 0x7F, 0x40, 0x00 }, // l
    .{ 0x7C, 0x04, 0x18, 0x04, 0x78 }, // m
    .{ 0x7C, 0x08, 0x04, 0x04, 0x78 }, // n
    .{ 0x38, 0x44, 0x44, 0x44, 0x38 }, // o
    .{ 0x7C, 0x14, 0x14, 0x14, 0x08 }, // p
    .{ 0x08, 0x14, 0x14, 0x18, 0x7C }, // q
    .{ 0x7C, 0x08, 0x04, 0x04, 0x08 }, // r
    .{ 0x48, 0x54, 0x54, 0x54, 0x20 }, // s
    .{ 0x04, 0x3F, 0x44, 0x40, 0x20 }, // t
    .{ 0x3C, 0x40, 0x40, 0x20, 0x7C }, // u
    .{ 0x1C, 0x20, 0x40, 0x20, 0x1C }, // v
    .{ 0x3C, 0x40, 0x30, 0x40, 0x3C }, // w
    .{ 0x44, 0x28, 0x10, 0x28, 0x44 }, // x
    .{ 0x0C, 0x50, 0x50, 0x50, 0x3C }, // y
    .{ 0x44, 0x64, 0x54, 0x4C, 0x44 }, // z
    .{ 0x00, 0x08, 0x36, 0x41, 0x00 }, // {
    .{ 0x00, 0x00, 0x7F, 0x00, 0x00 }, // |
    .{ 0x00, 0x41, 0x36, 0x08, 0x00 }, // }
    .{ 0x08, 0x04, 0x08, 0x10, 0x08 }, // ~
};
