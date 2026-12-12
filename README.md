# esp32c6-zig — bare-metal bring-up framework (Zig 0.17, no ESP-IDF)

Boots on the ESP32-C6 (and the `esp-emu` emulator) straight from the mask ROM:
the ROM loads our image from flash offset 0x0 into HP SRAM and jumps to `_start`.

```
zig build                      # all examples -> zig-out/firmware/*.{elf,bin}
zig build test                 # host unit tests + emulator integration tests
zig build run -Dapp=hello      # run an example interactively
zig build regs                 # inspect the generated register file (zig-out/regs.zig)
# options: -Demu=/path/to/esp-emu   -Doptimize=debug|safe|small|fast
```

## Layout
| path | what |
|---|---|
| `tools/elf2image.zig` | ELF → ESP image (header, segments, checksum, SHA-256). Byte-identical to `esptool elf2image` for our images. |
| `tools/svd2zig.zig` | `svd/esp32c6.svd` → typed registers (`regs.UART0.STATUS.read().TXFIFO_CNT`), run at build time. Every peripheral type carries comptime offset asserts. |
| `tools/emurun.zig` | Test oracle. `esp-emu` exits 0 on timeout too, so verdicts come from console text (`--expect` in order, `--forbid`). |
| `src/start.zig` | `_start`: gp/sp, zero `.bss`, install trap vector, disable watchdogs, call `main`. |
| `src/trap.zig` | Vectored `mtvec` table, dedicated 3 KiB trap stack (via `mscratch`, nest-safe), full 31-register save, exception dump, IRQ dispatch table, `Frame.advance()`. |
| `src/intr.zig`, `src/hw.zig` | Interrupts: matrix routing (`INTERRUPT_CORE0`) + PLIC_MX (line enable/type/priority/threshold), `attach(source, handler, opts)` allocates a line. `hw.zig` holds register blocks missing from the SVD. |
| `src/shell.zig`, `src/line.zig` | Interactive command shell on a UART `Port`: line editor (echo, backspace, CR/LF/CRLF, Ctrl-C), tokenizer with quotes, built-ins (`help echo uptime tasks pmp exit`) plus your own command table. `line.zig` is pure and unit-tested. |
| `src/uart.zig`, `src/baud.zig` | UART: polled console `Uart`, plus `Port(n, rx_size)` with baud/frame config (`REG_UPDATE` protocol), interrupt-driven RX ring buffer (+ reader-side FIFO drain), error counters, loopback, `readBlocking` that sleeps on a scheduler `Event`. `console.readLine()` for UART0. Baud math is a pure, unit-tested module. |
| `src/spi.zig`, `src/spi_clock.zig` | SPI master (GP-SPI2, CPU-controlled, software chip select via `ChipSelect`): `init`, `setFrequency`, `transfer`/`write`/`read`/`transferInPlace`/`exchange`. Divider math is a pure, unit-tested module. |
| `src/i2c.zig` | I2C master (HP I2C0, polled): `init`, `write`, `read`, `writeRead` (repeated start), `probe`, `scan`. Transfers are streamed through the 32-byte FIFOs. |
| `src/gpio.zig` | GPIO + IO_MUX: `configure(pin, .{mode,pull,drive})`, `set/read/toggle`, `onInterrupt(pin, kind, handler)` (one shared ISR dispatches by pin). |
| `src/pmp.zig` | Memory protection: permanent locked PMP entries (NAPOT/TOR), de-duplicated against the hardware state. `_start` makes code + constants read/execute-only; the scheduler guards every `Stack(N)`; fault dumps name the region. |
| `src/sched.zig` | Cooperative scheduler: static `Task`s, round-robin, `yield`/`sleepMs`, ISR-safe `Event` (with timeout), `Mutex`, `Queue(T, N)`, stack canary + high-water mark. Owns SYSTIMER alarm 1. |
| `src/reset.zig`, `src/wdt.zig` | Reset reason (`reset.reason()`), `cpuReset()`/`systemReset()`, MWDT0 as a real watchdog (`mwdt0Start(ms, action)`, `mwdt0Feed()`). |
| `src/time.zig` | SYSTIMER: 52-bit 16 MHz counter (`ticks/micros/delayUs`), one alarm (`startOneShot`, `startPeriodic`). |
| `src/{uart,console,log,panic,wdt,system}.zig` | Polled UART, `std.Io.Writer` console (so `std.fmt`/`std.log` work), panic handler, WDT disable (MWDT/RWDT/SWD). |
| `link/esp32c6.ld` | Everything in HP SRAM; `.noinit` survives a soft restart. |
| `examples/` | `hello`, `traps`, `panic`, `irq`, `gpio`, `i2c`, `spi`, `uart`, `guard`, `pmpfull`, `overrun`, `preempt`, `prio`, `shell`, `reset`, `tasks`, `overflow`, `stackcheck`, `trapstack`, `probe` — each is also an emulator test (expectations live in `build.zig`). |

## App skeleton
```zig
const std = @import("std");
const c6 = @import("c6");
comptime { _ = c6; }                       // link the reset entry
pub const panic = c6.panic;
pub const std_options: std.Options = .{ .logFn = c6.log.logFn };
pub fn main() void { c6.print("hi\n", .{}); }
```

## Hardware facts established empirically (not in TRM v1.2 / SVD)
* The live interrupt controller is **PLIC_MX @ 0x2000_1000** (enable +0x00, type +0x04, clear +0x08, EIP +0x0C, priority n +0x10+4n, threshold +0x90). The SVD's `INTPRI` @ 0x600C_5000 has the same fields but is *not* wired to the core.
* No CLIC on the C6 (`0x2080_0000` faults, `mintthresh`/`mintstatus` CSRs are illegal). CLINT answers at 0x2000_1800.
* Routable CPU lines: 1-2, 5-6, 8-31. Lines with priority < threshold are masked; start-up sets threshold 1, so use priority >= 1.
* The ROM hands over with `mstatus.MIE = 1`; `_start` clears it. `attach()` never enables global interrupts, call `c6.intr.globalEnable()`.
* A SYSTIMER target in the past fires immediately and keeps the level interrupt asserted: one-shots disable the comparator in the ISR.
* `examples/probe` pins these facts as a regression test.

## UART notes
```zig
const Rx = c6.uart.Port(1, 256);                  // UART1, 256-byte RX ring (power of two)
try Rx.init(.{ .baud = 115_200, .parity = .even });
c6.intr.globalEnable();                           // init() attaches the ISR but never enables interrupts globally
if (Rx.readBlocking(1_000_000)) |b| { ... }       // task context: sleeps on an Event, woken by the RX interrupt
```
* `baud = f / (sclk_div * (CLKDIV + FRAG/16))` from the XTAL (40 MHz): 2.5 Mbaud max (divisor >= 16), ~40 baud min. `baud = null` leaves the ROM's console setup untouched and only adds RX interrupts (used on UART0).
* RX: interrupt at `rx_fifo_threshold` bytes (default 16) plus the RX-timeout interrupt for the tail. The reader calls (`available/readByte/read`) also **drain a partly filled hardware FIFO themselves**, so data below the threshold never waits for an interrupt. A full ring drops the *newest* bytes and counts them in `dropped`.
* Capacity of the ISR path is the hardware FIFO (128 B) between interrupts; `fifo_overflows` counts hardware overruns, `frame_errors`/`parity_errors` the line errors.
* **Verified in the emulator:** divider and frame registers (readback against the host-tested math), UART0 internal loopback (2000 bytes), scripted console input (`--inject`), ISR delivery, ring overflow accounting, drain below the threshold, and a task woken by the RX interrupt.
* **Not verifiable in esp-emu v1.4.0:** actual bit timing (TX takes the same ~38 us at every baud rate), data width and parity checking (7N1 loopback returns 0xFF unmasked), the RX-timeout interrupt (never raised: the drain covers the gap but the timeout path itself is untested), UART1 TX/RX without a `--uart1-tcp` peer.
* Writing to UART1/UART0 pins is not routed: both UARTs are used through their default pads; GPIO-matrix routing of UART signals is not implemented.

## SPI notes
```zig
try c6.spi.init(.{ .sclk = .init(6), .mosi = .init(7), .miso = .init(2), .freq_hz = 10_000_000 });
var cs = c6.spi.ChipSelect.init(.init(10));
cs.select(); try c6.spi.transfer(&cmd, &resp, cmd.len); cs.deselect();
```
* Source clock is XTAL (40 MHz); the PLL is not set up yet, so `PLL_F80M` is deliberately not selected. `f = 40 MHz / ((N+1)(PRE+1))`, rounded *down* to what the divider can do; `setFrequency` returns the real value.
* One hardware transaction moves <= 64 bytes (W0..W15); longer buffers are chunked, CS stays asserted (it is a GPIO). No DMA.
* Inside a scheduler task each chunk sleeps on the `TRANS_DONE` interrupt; outside it polls. Chip select is yours, so tasks sharing the bus must hold it for a whole CS sequence: `spi.acquire(); cs.select(); ...; cs.deselect(); spi.release();`.
* **Verified against the emulator's SD card in SPI mode**: init (CMD0/8/55/41/58), CMD17 block reads, CMD24 write + readback, runtime frequency change. Divider programming is checked via transfer-time *ratios*.
* **Not verifiable in esp-emu v1.4.0, so unverified:** (a) SPI modes 1-3 and even the mode 0 edge mapping (the emulator ignores `CK_IDLE_EDGE`/`CK_OUT_EDGE`; edges follow TRM table 28.7-1), (b) the shared-pad loopback (`mosi == miso`), because the emulator does not feed a peripheral-driven pad back to a peripheral input, (c) absolute frequency: the emulator ignores `PCR_SPI2_CLKM_SEL` and always assumes 80 MHz, so wire times appear 2x shorter than the 40 MHz the TRM gives for XTAL.
* `CLK_GATE.MST_CLK_SEL` is not in the TRM; it is set following the IDF convention.

## I2C notes
```zig
try c6.i2c.init(.{ .sda = .init(6), .scl = .init(7), .freq_hz = 100_000 });
try c6.i2c.writeRead(0x34, &.{0x03}, &buf);   // set register pointer, repeated start, read
```
* Pins are routed through the GPIO matrix (SCL = signal 45, SDA = signal 46), open-drain; `gpio.routeInput/routeOutput/setOpenDrain` are public.
* Limits: write <= 254 data bytes, read <= 511 (command-list size); longer transfers would need the END command. SCL 40 kHz..2 MHz.
* Two engines behind one API. Inside a scheduler task the call **sleeps on an interrupt-driven engine** (completion/NACK/error interrupts via an `Event`; other tasks keep running) and a mutex serialises tasks sharing the bus. Outside the scheduler it polls (bounded by a software timeout).
* The interrupt engine also wakes the task every ~8 bytes of bus time to service the FIFOs itself, as a safety net next to the FIFO-watermark interrupts. The emulator never raised those watermark interrupts (TX refill got stuck without the safety net), so only the safety-net path is verified; the watermark path is unverified.
* SCL timing follows the TRM formula; the emulator checks the *protocol*, not the waveform, so the **electrical timing is unverified on hardware**. The weak internal pull-ups are meant for bench use only.
* Only the HP controller I2C0 exists on the C6 (the LP I2C is not emulated).
* The emulator test uses `--i2c-dev` register-file devices (`build.zig` passes them via `emurun --emu-arg`).

## Shell (`examples/shell`)
```
zig build run -Dapp=shell -Demu-args="--i2c-dev 0:0x20 --i2c-dev 0:0x34,reg=0x03=0x4a --sd card.img,cs=10"
c6> help
c6> i2c scan          c6> sd init      c6> sd read 3      c6> tasks      c6> gpio set 4 1
```
It is the integration test of the whole framework: UART0 RX interrupt -> ring -> a priority-3 shell task that sleeps on the RX
event; a blinker (priority 1) and a CPU burner (priority 0) run under preemption; the commands use GPIO, I2C and SPI+SD from task
context (interrupt engines, bus locks) and the scheduler/PMP introspection. `build.zig` replays a 17-command session with
`--inject` (numbered prompts `c6[N]> ` make every trigger unique) and checks the output, including SD block contents against the
known pattern and that the whole session finishes in < 2 s (guards against input only arriving via the 1 s polling timeout).
Your own commands: `c6.shell.Shell(Port, &.{ .{ .name = "led", .help = "...", .run = fn } })`.
Note: the example uses RX FIFO threshold 1, because the emulator never raises the RX-timeout interrupt.

## Priorities
```zig
try sched.spawnStack(&ctl, &sc, control_loop, null, "control");
sched.setPriority(&ctl, 5);          // higher number = more important, default 0
```
* Strict priorities, round-robin among tasks of equal priority (everything at priority 0 behaves exactly like before).
* A task that becomes ready and outranks the running one runs **at once**: after a tick wake-up or an `Event.signal` from an ISR
  (preemptive mode: the post-interrupt hook switches immediately), and when a task wakes a higher-priority one with
  `Event.signal`/`Mutex.unlock` (the caller yields, also in cooperative mode). Time slices only rotate among equals.
* `Event.signal` wakes the highest-priority waiter; `Mutex` has **priority inheritance** (a blocked high-priority task lifts the
  owner to its priority until `unlock`, so a medium-priority spinner cannot starve the owner: `examples/prio` shows 3 ms instead
  of 43 ms). Limitation: the owner drops to its base priority at `unlock` even if it holds another contended mutex.
* A lower priority gets *nothing* while a higher one is ready (strict). Starvation is by design; sleep or block in high tasks.
* Latency in the emulator: higher priority reacts in 124 us, equal priority waits for the slice (avg 466 us, max ~1 ms). The
  absolute 124 us is dominated by the emulator's slow SYSTIMER latch (the path reads the timer three times).

## Preemption
```zig
sched.enablePreemption(1000);      // 1 ms time slices (0 = cooperative, the default); min 20 us
try sched.spawnStack(&a, &sa, spin, null, "a");   // tasks that never yield now share the CPU
sched.run();
```
* Tick = SYSTIMER alarm 2. After every interrupt a hook checks whether the running task used up its slice while another task is
  ready; if so the task's complete trap frame (all 31 registers + `mepc`) is saved in the task and `mret` resumes the dispatcher
  right after its `_sched_switch`. A preempted task continues via `_sched_resume` (register restore + `mret`). Sleepers wake at
  the tick even if the running task never yields. Cooperative `yield`/`sleep`/blocking calls work exactly as before.
* Round-robin among equal priorities (see Priorities). Shared data needs a `Mutex` or a short interrupt-disabled section: a task can now be interrupted
  between any two instructions (`examples/preempt` shows 1400+ lost updates on an unprotected counter, none under the mutex).
* Interleaved `console.print` calls from several tasks may mix their output.
* Verified in the emulator: fairness among tasks that never yield, timely wake-ups, bit-exact results of long computations under
  ~10 000 preemptions at 50 us slices, mutex correctness, cooperative mode unaffected.

## Scheduler notes
```zig
var task: sched.Task = undefined;
var stack: sched.Stack(2048) = .{};
fn blink(_: ?*anyopaque) void { while (true) { c6.gpio.toggle(led); sched.sleepMs(500); } }
pub fn main() !void { try sched.spawn(&task, &stack.bytes, blink, null, "blink"); sched.run(); }
```
* Cooperative by default: a task that never yields/blocks starves the rest unless `enablePreemption()` is on. `run()` returns when all tasks finished.
* All traps run on the dedicated trap stack, so task stacks only hold task frames (`min_stack` = 768). Stack depth of ISR handlers is limited by the 3 KiB trap stack, not by the task.
* Stack overflow detection is *layered but not instant*: (1) every interrupt checks that the interrupted `sp` is not below the running task's stack (`examples/stackcheck`), (2) a canary is verified whenever the task is switched out (`examples/overflow`). A task that overruns and writes below its stack between two such events can still corrupt neighbouring memory first.
* A hardware watchpoint on the canary (RISC-V debug triggers `tselect/tdata1/tdata2`) is *not* used: esp-emu stores those CSRs but never raises the trigger (checked with store, load, execute and NAPOT variants), so it could not be verified. PMP is unsuitable for per-task guards (only locked entries apply to M-mode and cannot be changed).
* If every task blocks without a deadline and no interrupt will ever signal, the dispatcher sleeps in `wfi` forever (no deadlock detector).
* Zig may reorder fields of plain structs: never rely on field order for memory layout.

## Memory protection (PMP)
All code, constants, data and stacks share one writable SRAM and stacks grow *down* into whatever lies below them, so an
unchecked overflow used to be fatal: it overwrote code and strings, including the exception handler (symptom: garbled or
endlessly repeated exception output). The PMP (16 entries) now enforces two things in machine mode:
* **`.text` + `.rodata` are read/execute-only** (2 entries, set in `_start`). A stray write faults with `mcause` 7 instead of
  corrupting the program, and an overflow that reaches code stops there with an intact, readable report (`examples/overrun`).
* **A 256-byte no-access guard below every task stack** created with `sched.Stack(N)` + `spawnStack` (1 entry per stack). The
  first load/store below the stack faults precisely and the dump says `stack guard of task 'name'`; neighbouring memory is
  untouched (`examples/guard`).
```zig
var st: sched.Stack(2048) = undefined;           // guard + stack, layout guaranteed by `extern struct`
try sched.spawnStack(&task, &st, entry, null, "worker");
```
Limits, stated plainly:
* PMP entries are **permanent** (locked entries cannot change until reset) and only 16 exist; 2 go to the code region,
  so 14 stacks can be guarded. Further tasks still run, just without a hardware guard (`task.hw_guarded == false`).
  Re-spawning a task on an already guarded stack is free (de-duplicated, also across a soft restart) (`examples/pmpfull`).
* A guard catches *gradual* growth and any frame smaller than the guard. A single frame larger than 256 bytes, or an array
  written from its low end, can jump over it, and `.data`/`.bss` are not protected. The older `spawn(slice)` has no guard.
* The main (boot) stack and the trap stack have no guard. Locked code is also read-only for a debugger.
* Verified against esp-emu, which enforces locked PMP entries in M-mode with precise faults. The RISC-V semantics are standard,
  but this is **not verified on silicon**.
* The earlier layers remain: sp check at every interrupt (`stackcheck`) and the canary at every switch-out (`overflow`).

## Emulator limits found (esp-emu v1.4.0)
* I2C: FIFO watermark interrupts (`TXFIFO_WM`/`RXFIFO_WM`) were never observed; the RX FIFO accepts more than 32 bytes (hides an overrun real hardware would have). I2C/SPI wire time is compressed (~40x for I2C).
* UART: no byte timing (baud rate cannot be measured), no data-width/parity evaluation, no RX-timeout interrupt; UART1 TX is discarded without a TCP peer. `--inject`/`--inject-on` scripted input to UART0 works.
* SPI: clock polarity/phase and the SPI clock source select are ignored; pads driven by a peripheral are not fed back to inputs (no loopback).
* RISC-V debug triggers (`tdata1/tdata2`) are stored but never fire, so hardware watchpoints are untestable; the **PMP, however, is enforced** (precise access faults).
* `reset.systemReset()` (LP_AON.SYS_CFG.HPSYS_SW_RESET) has no effect in the emulator; it is implemented per TRM but **unverified**. CPU reset and watchdog resets work and are tested.
* SYSTIMER restarts on a CPU reset, so timestamps cannot be carried across resets (keep timing measurements within one boot).

## Gotchas found while bringing this up (all covered by tests)
* `ebreak` is the 2-byte `c.ebreak` with the C extension → use `Frame.advance()`, never `mepc += 4`.
* ReleaseSmall strips safety checks; use `@setRuntimeSafety(true)` where a panic is the point.
* Globals mutated only by trap hooks need `export`/`volatile`/a `memory` clobber or the optimizer folds them.
* ROM does not zero `.bss`; `_start` does (verified by dirtying it and re-entering `_start`).
