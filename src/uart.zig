//! UART driver (polled). The ROM leaves UART0 configured for the console
//! (115200 8N1), so for now we only need FIFO access.
const regs = @import("regs");

pub const Uart = struct {
    base: *volatile regs.types.UART0,

    /// TX FIFO is 128 bytes deep; keep a little headroom.
    const tx_high_water = 120;

    pub fn writeByte(u: Uart, b: u8) void {
        while (u.base.STATUS.read().TXFIFO_CNT >= tx_high_water) {}
        u.base.FIFO.writeRaw(b);
    }

    pub fn write(u: Uart, bytes: []const u8) void {
        for (bytes) |b| u.writeByte(b);
    }

    /// Wait until the TX FIFO is empty (the last byte may still be shifting out).
    pub fn flush(u: Uart) void {
        while (u.base.STATUS.read().TXFIFO_CNT != 0) {}
    }

    pub fn readByte(u: Uart) ?u8 {
        if (u.base.STATUS.read().RXFIFO_CNT == 0) return null;
        return @truncate(u.base.FIFO.readRaw());
    }
};

pub const uart0: Uart = .{ .base = regs.UART0 };
pub const uart1: Uart = .{ .base = regs.UART1 };

// ====================================================================== full-featured port

const std = @import("std");
const intr = @import("intr.zig");
const sched = @import("sched.zig");
const time = @import("time.zig");
const system = @import("system.zig");
const baud_math = @import("baud.zig");

pub const Parity = enum { none, even, odd };
pub const StopBits = enum { one, one_and_half, two };

pub const Config = struct {
    /// `null` leaves clock, baud rate and frame format untouched (e.g. to add interrupt-driven
    /// RX to the console UART without disturbing the ROM's setup).
    baud: ?u32 = 115_200,
    data_bits: u4 = 8, // 5..8
    parity: Parity = .none,
    stop_bits: StopBits = .one,
    /// RX idle timeout in symbol times: flushes a partly filled FIFO into the ring buffer
    rx_timeout_symbols: u10 = 4,
    /// raise an RX interrupt when this many bytes sit in the hardware FIFO (128 deep)
    rx_fifo_threshold: u8 = 16,
};

pub const Error = baud_math.Error || error{BadFrame};

/// UART `n` with an interrupt-driven RX ring buffer of `rx_size` bytes (power of two).
/// TX stays polled. All state is static per instantiation.
pub fn Port(comptime n: u1, comptime rx_size: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(rx_size));
    const mask = rx_size - 1;
    return struct {
        const hw: *volatile regs.types.UART0 = if (n == 0) regs.UART0 else regs.UART1;
        const src_hz: u32 = 40_000_000; // XTAL
        const source: regs.Interrupt = if (n == 0) .UART0 else .UART1;
        const tx_high_water = 120;

        var ring: [rx_size]u8 = undefined;
        var head: usize = 0; // written by the ISR
        var tail: usize = 0; // written by the reader
        var line: ?intr.Line = null;
        var baud_now: u32 = 0;

        /// bytes dropped because the ring buffer was full
        pub var dropped: u32 = 0;
        pub var frame_errors: u32 = 0;
        pub var parity_errors: u32 = 0;
        /// hardware FIFO overflows (the ISR did not drain fast enough)
        pub var fifo_overflows: u32 = 0;
        /// number of RX interrupts served (diagnostics/tests)
        pub var isr_runs: u32 = 0;
        /// signalled (from the ISR) whenever bytes were added to the ring
        pub var rx_event: sched.Event = .{};

        // ------------------------------------------------------------ setup

        /// Wait for `REG_UPDATE` to be 0, as the TRM asks, around synchronised registers.
        fn syncWait() void {
            var guard: u32 = 0;
            while (hw.REG_UPDATE.read().REG_UPDATE) : (guard += 1) if (guard > 1_000_000) return;
        }
        fn sync() void {
            syncWait();
            hw.REG_UPDATE.write(.{ .REG_UPDATE = true });
            syncWait();
        }

        pub fn init(cfg: Config) Error!void {
            if (cfg.baud) |b| {
                if (cfg.data_bits < 5 or cfg.data_bits > 8) return error.BadFrame;
                if (n == 1) regs.PCR.UART1_CONF.modify(.{ .UART1_CLK_EN = true, .UART1_RST_EN = false });
                // XTAL source (SCLK_SEL = 3); the PLL is not set up yet
                hw.CLK_CONF.modify(.{ .SCLK_SEL = @as(u2, 3), .SCLK_EN = true, .TX_SCLK_EN = true, .RX_SCLK_EN = true });
                flush();
                syncWait();
                hw.CONF0.modifyRt(.{
                    .BIT_NUM = @as(u2, @intCast(cfg.data_bits - 5)),
                    .PARITY_EN = cfg.parity != .none,
                    .PARITY = cfg.parity == .odd,
                    .STOP_BIT_NUM = @as(u2, switch (cfg.stop_bits) {
                        .one => 1,
                        .one_and_half => 2,
                        .two => 3,
                    }),
                });
                _ = try applyBaud(b);
            }

            hw.CONF1.modifyRt(.{ .RXFIFO_FULL_THRHD = cfg.rx_fifo_threshold });
            hw.TOUT_CONF.write(.{ .RX_TOUT_EN = true, .RX_TOUT_THRHD = cfg.rx_timeout_symbols });
            sync();
            hw.CONF0.modify(.{ .RXFIFO_RST = true });
            hw.CONF0.modify(.{ .RXFIFO_RST = false });
            head = 0;
            tail = 0;

            if (line == null) line = intr.attach(source, &isr, .{ .priority = 1 }) catch return error.BadFrame;
            hw.INT_CLR.writeRaw(0xFFFF_FFFF);
            hw.INT_ENA.write(.{
                .RXFIFO_FULL_INT_ENA = true,
                .RXFIFO_TOUT_INT_ENA = true,
                .RXFIFO_OVF_INT_ENA = true,
                .PARITY_ERR_INT_ENA = true,
                .FRM_ERR_INT_ENA = true,
            });
        }

        fn applyBaud(b: u32) Error!u32 {
            const d = try baud_math.compute(src_hz, b);
            syncWait();
            hw.CLK_CONF.modifyRt(.{ .SCLK_DIV_NUM = @as(u8, @intCast(d.sclk_div - 1)), .SCLK_DIV_A = 0, .SCLK_DIV_B = 0 });
            hw.CLKDIV.write(.{ .CLKDIV = d.clkdiv, .FRAG = d.frag });
            sync();
            baud_now = d.actual_baud;
            return d.actual_baud;
        }

        /// Change the baud rate (waits until the transmitter is idle). Returns the real rate.
        pub fn setBaud(b: u32) Error!u32 {
            flush();
            return applyBaud(b);
        }

        pub fn baud() u32 {
            return baud_now;
        }

        /// Connect TX to RX inside the controller (no pins needed).
        pub fn setLoopback(on: bool) void {
            syncWait();
            hw.CONF0.modifyRt(.{ .LOOPBACK = on });
            sync();
        }

        // ------------------------------------------------------------ TX (polled)

        pub fn writeByte(b: u8) void {
            while (hw.STATUS.read().TXFIFO_CNT >= tx_high_water) {}
            hw.FIFO.writeRaw(b);
        }

        pub fn write(bytes: []const u8) void {
            for (bytes) |b| writeByte(b);
        }

        /// Wait until the last stop bit has left the transmitter.
        pub fn flush() void {
            var guard: u32 = 0;
            while (hw.STATUS.read().TXFIFO_CNT != 0 or hw.FSM_STATUS.read().ST_UTX_OUT != 0) : (guard += 1) {
                if (guard > 50_000_000) return;
            }
        }

        // ------------------------------------------------------------ RX (interrupt -> ring)

        /// Move everything from the hardware FIFO into the ring buffer. Runs in the ISR, and from
        /// the reader side (interrupts masked) so that bytes below the FIFO threshold are never
        /// stuck waiting for an RX-timeout interrupt. Returns whether anything moved.
        fn drain() bool {
            var got = false;
            while (hw.STATUS.read().RXFIFO_CNT > 0) {
                const b: u8 = @truncate(hw.FIFO.readRaw());
                const h = head;
                if (h -% @atomicLoad(usize, &tail, .acquire) < rx_size) {
                    ring[h & mask] = b;
                    @atomicStore(usize, &head, h +% 1, .release);
                } else {
                    dropped +%= 1;
                }
                got = true;
            }
            return got;
        }

        fn isr() void {
            isr_runs +%= 1;
            const st = hw.INT_ST.readRaw();
            const got = drain();
            const raw = hw.INT_RAW.read();
            if (raw.PARITY_ERR_INT_RAW) parity_errors +%= 1;
            if (raw.FRM_ERR_INT_RAW) frame_errors +%= 1;
            if (raw.RXFIFO_OVF_INT_RAW) fifo_overflows +%= 1;
            hw.INT_CLR.writeRaw(st | @as(u32, @bitCast(raw)));
            if (got) rx_event.signal();
        }

        fn pump() void {
            if (hw.STATUS.read().RXFIFO_CNT == 0) return;
            const was = system.irqDisable();
            defer if (was) system.irqEnable();
            if (drain()) rx_event.signal();
        }

        /// Bytes in the ring buffer, *without* draining the hardware FIFO first (what the ISR
        /// delivered on its own); mostly useful for diagnostics and tests.
        pub fn queued() usize {
            return @atomicLoad(usize, &head, .acquire) -% tail;
        }

        /// Bytes waiting in the ring buffer.
        pub fn available() usize {
            pump();
            return @atomicLoad(usize, &head, .acquire) -% tail;
        }

        pub fn readByte() ?u8 {
            if (available() == 0) return null; // available() also drains a partly filled FIFO
            const t = tail;
            const b = ring[t & mask];
            @atomicStore(usize, &tail, t +% 1, .release);
            return b;
        }

        /// Copy up to `buf.len` buffered bytes; never blocks. Returns the count.
        pub fn read(buf: []u8) usize {
            var i: usize = 0;
            while (i < buf.len) : (i += 1) buf[i] = readByte() orelse break;
            return i;
        }

        /// Wait up to `timeout_us` for one byte. Inside the scheduler the task sleeps on the RX event;
        /// outside it polls.
        pub fn readBlocking(timeout_us: u64) ?u8 {
            const deadline = time.ticks() + timeout_us * time.ticks_per_us;
            while (true) {
                if (readByte()) |b| return b;
                const now = time.ticks();
                if (now >= deadline) return null;
                if (sched.currentTask() != null) {
                    _ = rx_event.timedWait((deadline - now) / time.ticks_per_us);
                }
            }
        }

        /// Throw away everything received so far.
        pub fn discardRx() void {
            while (readByte() != null) {}
        }
    };
}
