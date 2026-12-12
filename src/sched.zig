//! Cooperative scheduler: statically allocated tasks, round-robin, sleep,
//! events (ISR-safe), mutex, bounded queue.
//!
//! Model
//!  * `run()` turns the calling (boot) context into the dispatcher and returns
//!    when every task has finished. Tasks always switch *back to the dispatcher*,
//!    so idle handling lives in exactly one place.
//!  * Tasks are only switched out on `yield`, `sleep*`, a blocking primitive or
//!    on return. Interrupts are enabled while tasks run; ISRs borrow the stack
//!    of the running task (a trap frame is 144 bytes, budget ~300).
//!  * Anything touching scheduler state runs with machine interrupts disabled,
//!    so `Event.signal` can be called from an ISR. The idle path checks for work
//!    with interrupts off and then executes `wfi` (which wakes on a pending
//!    interrupt even when MIE=0), so wake-ups cannot be lost.
//!  * Deadlines are served by SYSTIMER alarm 1, which this module owns.
const std = @import("std");
const time = @import("time.zig");
const system = @import("system.zig");
const console = @import("console.zig");
const trap = @import("trap.zig");
const pmp = @import("pmp.zig");

pub const max_tasks = 16;
pub const min_stack = 768;

const canary_word: u32 = 0xDEAD_BEEF;
const canary_words = 4;
const fill_byte: u8 = 0xA5;

/// Callee-saved state, exactly what a function call has to preserve.
pub const Context = extern struct {
    ra: u32 = 0,
    sp: u32 = 0,
    s: [12]u32 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(Context) == 56);
    asm (
        \\ .section .text._sched_switch,"ax",@progbits
        \\ .balign 4
        \\ .global _sched_switch
        \\_sched_switch:
        \\ sw ra, 0(a0)
        \\ sw sp, 4(a0)
        \\ .irp i, 0,1,2,3,4,5,6,7,8,9,10,11
        \\ sw s\i, 8+4*\i(a0)
        \\ .endr
        \\ lw ra, 0(a1)
        \\ lw sp, 4(a1)
        \\ .irp i, 0,1,2,3,4,5,6,7,8,9,10,11
        \\ lw s\i, 8+4*\i(a1)
        \\ .endr
        \\ ret
        \\
        \\ .global _sched_resume
        \\_sched_resume:
        \\ sw ra, 0(a0)
        \\ sw sp, 4(a0)
        \\ .irp i, 0,1,2,3,4,5,6,7,8,9,10,11
        \\ sw s\i, 8+4*\i(a0)
        \\ .endr
        \\ mv t1, a1
        \\ lw t0, 128(t1)
        \\ csrw mepc, t0
        \\ lw t0, 140(t1)
        \\ csrw mstatus, t0
        \\ .irp r, 1,3,4,5,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        \\ lw x\r, 4*\r(t1)
        \\ .endr
        \\ lw sp, 8(t1)
        \\ lw t1, 24(t1)
        \\ mret
    );
}
extern fn _sched_switch(from: *Context, to: *Context) callconv(.c) void;
/// Save the dispatcher's callee-saved state in `from`, then continue a *preempted* task: load all
/// registers from the saved trap frame and `mret` (which also re-enables interrupts atomically).
extern fn _sched_resume(from: *Context, frame: *const trap.Frame) callconv(.c) void;

pub const State = enum { ready, running, waiting, finished };
pub const Entry = *const fn (?*anyopaque) void;

pub const Task = struct {
    ctx: Context = .{},
    state: State = .finished,
    /// absolute SYSTIMER tick at which a waiting task becomes ready (0 = none)
    deadline: u64 = 0,
    wait_obj: ?*const anyopaque = null,
    timed_out: bool = false,
    stack: []align(16) u8 = &.{},
    entry: Entry = undefined,
    arg: ?*anyopaque = null,
    name: []const u8 = "",
    /// a no-access PMP guard sits directly below this task's stack (see `spawnStack`)
    hw_guarded: bool = false,
    /// Scheduling priority, higher runs first (equal priorities share the CPU round-robin).
    /// This is the *effective* priority; it is raised temporarily by `Mutex` priority inheritance.
    priority: u8 = 0,
    base_priority: u8 = 0,
    /// set when the task was preempted: its full register state is in `pframe`, not in `ctx`
    preempted: bool = false,
    pframe: trap.Frame = undefined,

    /// Bytes of stack that were never touched (0xA5 fill intact): the
    /// complement is the high-water mark.
    pub fn stackUsed(t: *const Task) usize {
        var free: usize = 0;
        var i: usize = canary_words * 4;
        while (i < t.stack.len and t.stack[i] == fill_byte) : (i += 1) free += 1;
        return t.stack.len - canary_words * 4 - free;
    }
};

/// Size of the no-access guard below a `Stack` (a power of two, also the alignment).
pub const guard_size = 256;

/// Aligned stack storage with a guard region right below it (`extern`: the field order, and so the
/// "guard is directly below the stack" property, is guaranteed):
///     var st: sched.Stack(2048) = undefined;
///     try sched.spawnStack(&task, &st, entry, null, "name");
/// `spawnStack` locks the guard in the PMP, so any access below the stack faults immediately and
/// names the task. A frame larger than the guard can still jump over it. The older `spawn` takes a
/// plain byte slice and has no hardware guard.
pub fn Stack(comptime size: usize) type {
    return extern struct {
        guard: [guard_size]u8 align(guard_size) = undefined,
        bytes: [size]u8 align(16) = undefined,
    };
}

var tasks: [max_tasks]?*Task = @splat(null);
var current: ?*Task = null;
var sched_ctx: Context = .{};
var alive: u32 = 0;
var last_index: usize = max_tasks - 1;

pub const SpawnError = error{ TooManyTasks, StackTooSmall };

/// Start a task on a plain stack slice (canary + sp checks only, no hardware guard).
pub fn spawn(t: *Task, stack: []align(16) u8, entry: Entry, arg: ?*anyopaque, name: []const u8) SpawnError!void {
    return spawnImpl(t, stack, null, entry, arg, name);
}

/// Start a task on a `Stack(N)` object: like `spawn`, plus a PMP guard below the stack. If no PMP
/// entry is left the task still runs, just without the guard (`task.hw_guarded == false`).
pub fn spawnStack(t: *Task, stack: anytype, entry: Entry, arg: ?*anyopaque, name: []const u8) SpawnError!void {
    return spawnImpl(t, &stack.bytes, &stack.guard, entry, arg, name);
}

fn spawnImpl(t: *Task, stack: []align(16) u8, guard: ?*align(guard_size) [guard_size]u8, entry: Entry, arg: ?*anyopaque, name: []const u8) SpawnError!void {
    if (stack.len < min_stack) return error.StackTooSmall;
    const was = system.irqDisable();
    defer if (was) system.irqEnable();
    var slot: ?usize = null;
    for (tasks, 0..) |s, i| {
        if (s == null or s.?.state == .finished) {
            slot = i;
            break;
        }
    }
    const i = slot orelse return error.TooManyTasks;

    @memset(stack, fill_byte);
    const words: [*]u32 = @ptrCast(@alignCast(stack.ptr));
    for (0..canary_words) |k| words[k] = canary_word;

    const top = (@intFromPtr(stack.ptr) + stack.len) & ~@as(usize, 15);
    t.* = .{
        .ctx = .{ .ra = @intCast(@intFromPtr(&taskTrampoline)), .sp = @intCast(top) },
        .state = .ready,
        .stack = stack,
        .entry = entry,
        .arg = arg,
        .name = name,
    };
    if (guard) |g| {
        t.hw_guarded = if (pmp.lockNapot(@intFromPtr(g), guard_size, .{}, .stack_guard, name)) |_| true else |_| false;
    }
    tasks[i] = t;
    alive += 1;
}

/// First code every task executes (entered via `ret` from `_sched_switch`).
fn taskTrampoline() callconv(.c) noreturn {
    const t = current.?;
    t.entry(t.arg);
    _ = system.irqDisable();
    t.state = .finished;
    alive -= 1;
    _sched_switch(&t.ctx, &sched_ctx);
    unreachable;
}

pub fn currentTask() ?*Task {
    return current;
}

/// Iterate the registered tasks: `taskAt(0)`, `taskAt(1)`, ... until it returns null.
pub fn taskAt(i: usize) ?*Task {
    if (i >= max_tasks) return null;
    return tasks[i];
}

fn checkStack(t: *const Task) void {
    const words: [*]const u32 = @ptrCast(@alignCast(t.stack.ptr));
    for (0..canary_words) |k| {
        if (words[k] != canary_word) {
            console.print("\nsched: stack overflow in task '{s}'\n", .{t.name});
            @panic("task stack overflow");
        }
    }
}

/// Runs on the trap stack for every interrupt: if the interrupted `sp` has
/// dropped below the running task's stack, report it *now* instead of at the
/// next switch-out. (`sp` above the stack is the dispatcher's own stack, e.g.
/// during the hand-over, and fine.)
fn spCheck(f: *trap.Frame) void {
    const t = current orelse return;
    const sp = f.x[2];
    const low = @intFromPtr(t.stack.ptr) + canary_words * 4;
    if (sp < low) {
        console.print("\nsched: sp=0x{x:0>8} below stack of task '{s}' (pc=0x{x:0>8})\n", .{ sp, t.name, f.mepc });
        @panic("task stack overflow");
    }
}

// ---------------------------------------------------------------- preemption

var slice_ticks: u64 = 0; // 0 = cooperative (default)
var slice_deadline: u64 = 0;
/// Number of times a running task was preempted (diagnostics/tests).
pub var preemptions: u32 = 0;

fn tickNop() void {}

/// Turn on time slicing: a task that runs for `slice_us` while another task is ready is preempted
/// (anywhere, not only at yield points), and sleepers wake on time even if the running task never
/// yields. Takes effect at the next `run()`; 0 switches back to cooperative scheduling.
/// Uses SYSTIMER alarm 2 for the tick. Shared data now needs a `Mutex` (or interrupts disabled):
/// a task can be interrupted between any two instructions.
pub fn enablePreemption(slice_us: u32) void {
    // A slice must outlast the dispatcher's register-restore sequence (see run()): refuse tiny values.
    slice_ticks = if (slice_us == 0) 0 else @as(u64, @max(slice_us, min_slice_us)) * time.ticks_per_us;
}

/// Smallest accepted time slice.
pub const min_slice_us = 20;

/// Is a task of strictly higher priority ready / one of equal priority?
fn readyAbove(self: *const Task) bool {
    for (tasks) |s| {
        const t = s orelse continue;
        if (t != self and t.state == .ready and t.priority > self.priority) return true;
    }
    return false;
}
fn readyEqual(self: *const Task) bool {
    for (tasks) |s| {
        const t = s orelse continue;
        if (t != self and t.state == .ready and t.priority == self.priority) return true;
    }
    return false;
}

/// Runs on the trap stack after every interrupt handler. If the interrupted code is a task and its
/// slice is used up while another task waits, swap the frame: save the task's complete register
/// state and make `mret` resume the dispatcher as if `_sched_switch` had just returned.
fn preemptHook(f: *trap.Frame) void {
    const t = current orelse return;
    // the interrupted code must run on the task's own stack (not mid hand-over in the dispatcher)
    const sp = f.x[2];
    const lo = @intFromPtr(t.stack.ptr);
    if (sp < lo or sp > lo + t.stack.len) return;

    const now = time.ticks();
    wakeExpired(now);
    // a task of higher priority became ready (tick wake-up, or an ISR signalled an event): switch
    // at once. Otherwise only an expired slice rotates the CPU, and only among equals.
    if (!readyAbove(t)) {
        if (now < slice_deadline) return;
        if (!readyEqual(t)) {
            slice_deadline = now + slice_ticks;
            return;
        }
    }

    t.pframe = f.*;
    t.preempted = true;
    t.state = .ready;
    preemptions +%= 1;

    var nf: trap.Frame = std.mem.zeroes(trap.Frame);
    nf.x[1] = sched_ctx.ra;
    nf.x[2] = sched_ctx.sp;
    nf.x[3] = f.x[3]; // gp and tp are global constants
    nf.x[4] = f.x[4];
    nf.x[8] = sched_ctx.s[0];
    nf.x[9] = sched_ctx.s[1];
    for (0..10) |k| nf.x[18 + k] = sched_ctx.s[2 + k];
    nf.mepc = sched_ctx.ra;
    nf.mcause = f.mcause;
    nf.mstatus = f.mstatus | 0x80; // MPIE: the dispatcher resumes with interrupts on (it disables them itself)
    f.* = nf;
}

// ---------------------------------------------------------------- dispatcher

fn wakeExpired(now: u64) void {
    for (tasks) |s| {
        const t = s orelse continue;
        if (t.state == .waiting and t.deadline != 0 and now >= t.deadline) {
            if (t.wait_obj != null) t.timed_out = true;
            t.state = .ready;
        }
    }
}

fn pickNext() ?*Task {
    // strict priorities: only the highest priority that has a ready task competes ...
    var best: ?u8 = null;
    for (tasks) |sl| {
        const t = sl orelse continue;
        if (t.state == .ready and (best == null or t.priority > best.?)) best = t.priority;
    }
    const want = best orelse return null;
    // ... and those share the CPU round-robin
    var k: usize = 1;
    while (k <= max_tasks) : (k += 1) {
        const i = (last_index + k) % max_tasks;
        const t = tasks[i] orelse continue;
        if (t.state == .ready and t.priority == want) {
            last_index = i;
            return t;
        }
    }
    return null;
}

fn nop() void {}

/// Interrupts are disabled on entry and on exit.
fn idle(now: u64) void {
    var earliest: u64 = 0;
    for (tasks) |s| {
        const t = s orelse continue;
        if (t.state == .waiting and t.deadline != 0 and (earliest == 0 or t.deadline < earliest)) earliest = t.deadline;
    }
    if (earliest != 0) time.alarm1.startOneShotAt(@max(earliest, now), &nop) catch {};
    system.wfi(); // wakes on any pending+enabled interrupt even though MIE=0
}

/// Run until all tasks have finished.
pub fn run() void {
    trap.interrupt_hook = &spCheck;
    defer trap.interrupt_hook = null;
    if (slice_ticks != 0) {
        trap.post_interrupt_hook = &preemptHook;
        const period: u26 = @intCast(@min(slice_ticks, (1 << 26) - 1));
        time.alarm2.startPeriodic(period, &tickNop) catch {};
    }
    defer if (slice_ticks != 0) {
        time.alarm2.stop();
        trap.post_interrupt_hook = null;
    };
    while (alive > 0) {
        _ = system.irqDisable();
        const now = time.ticks();
        wakeExpired(now);
        if (pickNext()) |t| {
            current = t;
            t.state = .running;
            slice_deadline = now + slice_ticks;
            if (t.preempted) {
                // Interrupts stay off until the mret inside _sched_resume re-enables them atomically.
                // (Defence in depth: the slice was just renewed, so even an interrupt in that window
                // would not preempt; enabling them earlier is therefore not caught by any test.)
                t.preempted = false;
                _sched_resume(&sched_ctx, &t.pframe);
            } else {
                system.irqEnable();
                _sched_switch(&sched_ctx, &t.ctx);
            }
            current = null;
            checkStack(t);
            if (t.state == .running) t.state = .ready;
        } else {
            idle(now);
            system.irqEnable(); // let the waking ISR run
        }
    }
    system.irqEnable();
    time.alarm1.stop();
}

// ---------------------------------------------------------------- task API

fn switchOut() void {
    _sched_switch(&current.?.ctx, &sched_ctx);
}

/// Let other ready tasks run.
pub fn yield() void {
    const t = current orelse return;
    _ = system.irqDisable();
    t.state = .ready;
    switchOut();
}

/// Block until `now + us`.
pub fn sleepUs(us: u64) void {
    const t = current orelse return time.delayUs(us);
    _ = system.irqDisable();
    t.deadline = time.ticks() + us * time.ticks_per_us;
    t.wait_obj = null;
    t.state = .waiting;
    switchOut();
    t.deadline = 0;
}

pub fn sleepMs(ms: u64) void {
    sleepUs(ms * 1000);
}

/// Interrupts must be disabled. Returns (interrupts enabled) after being woken.
fn blockOn(obj: *const anyopaque, deadline: u64) void {
    const t = current.?;
    t.wait_obj = obj;
    t.deadline = deadline;
    t.timed_out = false;
    t.state = .waiting;
    switchOut();
    t.wait_obj = null;
    t.deadline = 0;
}

/// Make the highest-priority waiter of `obj` ready and return it. Interrupts must be disabled.
fn wakeOne(obj: *const anyopaque) ?*Task {
    var best: ?*Task = null;
    for (tasks) |s| {
        const t = s orelse continue;
        if (t.state == .waiting and t.wait_obj == obj and (best == null or t.priority > best.?.priority)) best = t;
    }
    if (best) |t| {
        t.wait_obj = null;
        t.state = .ready;
    }
    return best;
}

/// After waking `woken` from task context: if it outranks the caller, let it run now. (From an
/// ISR the post-interrupt hook does the same job, so never yield there.)
fn yieldIfHigher(woken: *const Task) void {
    if (trap.in_interrupt) return;
    const c = current orelse return;
    if (woken.priority > c.priority) yield();
}

/// Change a task's base priority at any time. Takes effect at the next scheduling decision.
pub fn setPriority(t: *Task, p: u8) void {
    const was = system.irqDisable();
    const boosted = t.priority > t.base_priority; // inherited priority stays while it is higher
    t.base_priority = p;
    t.priority = if (boosted) @max(p, t.priority) else p;
    if (was) system.irqEnable();
    if (current) |c| if (c == t and was) yield(); // the caller itself may have been demoted
}

/// Counting event / semaphore. `signal` may be called from an ISR.
pub const Event = struct {
    count: u32 = 0,

    pub fn signal(e: *Event) void {
        const was = system.irqDisable();
        e.count += 1;
        const woken = wakeOne(e);
        if (was) system.irqEnable();
        if (woken) |t| if (was) yieldIfHigher(t);
    }

    pub fn tryWait(e: *Event) bool {
        const was = system.irqDisable();
        defer if (was) system.irqEnable();
        if (e.count == 0) return false;
        e.count -= 1;
        return true;
    }

    pub fn wait(e: *Event) void {
        _ = e.waitInner(0);
    }

    /// Returns false on timeout.
    pub fn timedWait(e: *Event, us: u64) bool {
        return e.waitInner(time.ticks() + us * time.ticks_per_us);
    }

    fn waitInner(e: *Event, deadline: u64) bool {
        while (true) {
            const was = system.irqDisable();
            if (e.count > 0) {
                e.count -= 1;
                if (was) system.irqEnable();
                return true;
            }
            if (deadline != 0 and time.ticks() >= deadline) {
                if (was) system.irqEnable();
                return false;
            }
            const t = current.?;
            blockOn(e, deadline);
            if (t.timed_out) {
                t.timed_out = false;
                // a signal may have raced with the timeout: prefer the signal
                _ = system.irqDisable();
                defer system.irqEnable();
                if (e.count > 0) {
                    e.count -= 1;
                    return true;
                }
                return false;
            }
        }
    }
};

/// Mutual exclusion with **priority inheritance**: when a higher-priority task blocks on the mutex,
/// the owner runs at that priority until it unlocks (no priority inversion through a medium task).
/// Limitation: the owner's priority drops back to its base priority at `unlock`, even if it still
/// holds another contended mutex.
pub const Mutex = struct {
    locked: bool = false,
    owner: ?*Task = null,

    pub fn lock(m: *Mutex) void {
        while (true) {
            _ = system.irqDisable();
            if (!m.locked) {
                m.locked = true;
                m.owner = current;
                system.irqEnable();
                return;
            }
            if (m.owner) |o| {
                if (current) |c| {
                    if (c.priority > o.priority) o.priority = c.priority; // inherit
                }
            }
            blockOn(m, 0); // returns with interrupts enabled
        }
    }

    pub fn unlock(m: *Mutex) void {
        const was = system.irqDisable();
        m.locked = false;
        if (m.owner) |o| o.priority = o.base_priority; // drop what was inherited
        m.owner = null;
        const woken = wakeOne(m);
        if (was) system.irqEnable();
        if (woken) |t| if (was) yieldIfHigher(t);
    }
};

/// Bounded FIFO. `push`/`pop` block; `tryPush` is ISR-safe.
pub fn Queue(comptime T: type, comptime N: usize) type {
    return struct {
        const Self = @This();
        buf: [N]T = undefined,
        head: usize = 0,
        tail: usize = 0,
        items: Event = .{},
        space: Event = .{ .count = N },

        pub fn push(q: *Self, v: T) void {
            q.space.wait();
            q.store(v);
        }

        pub fn tryPush(q: *Self, v: T) bool {
            if (!q.space.tryWait()) return false;
            q.store(v);
            return true;
        }

        fn store(q: *Self, v: T) void {
            const was = system.irqDisable();
            q.buf[q.tail] = v;
            q.tail = (q.tail + 1) % N;
            if (was) system.irqEnable();
            q.items.signal();
        }

        pub fn pop(q: *Self) T {
            q.items.wait();
            const was = system.irqDisable();
            const v = q.buf[q.head];
            q.head = (q.head + 1) % N;
            if (was) system.irqEnable();
            q.space.signal();
            return v;
        }
    };
}
