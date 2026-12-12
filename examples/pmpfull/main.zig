//! PMP entries are scarce (16) and permanent. Running out must degrade gracefully: tasks still run,
//! just without a hardware guard, and respawning on an already guarded stack costs nothing.
const std = @import("std");
const c6 = @import("c6");
const sched = c6.sched;

comptime {
    _ = c6;
}
pub const panic = c6.panic;

const n = sched.max_tasks; // 16 tasks: more than the 14 PMP entries that are left after the code region
var tasks: [n]sched.Task = undefined;
var stacks: [n]sched.Stack(1024) = undefined;
var ran: u32 = 0;

fn work(_: ?*anyopaque) void {
    ran += 1;
    sched.yield();
    ran += 1;
}

pub fn main() !void {
    const free0 = c6.pmp.entriesFree();
    for (0..n) |i| try sched.spawnStack(&tasks[i], &stacks[i], work, null, "w");
    sched.run();

    var guarded: u32 = 0;
    for (tasks) |t| guarded += @intFromBool(t.hw_guarded);
    const free1 = c6.pmp.entriesFree();
    // every free entry was used for a guard, the rest of the tasks still ran
    const full_ok = guarded == free0 and free1 == 0 and ran == 2 * n;
    c6.print("PMPFULL {s} free_before={d} guarded={d} unguarded={d} free_after={d} all_ran={}\n", .{ if (full_ok) "OK" else "FAIL", free0, guarded, n - guarded, free1, ran == 2 * n });

    // respawn the first task on its (already guarded) stack: de-duplicated, still guarded, no entry needed
    ran = 0;
    try sched.spawnStack(&tasks[0], &stacks[0], work, null, "w");
    const dedup_ok = tasks[0].hw_guarded and c6.pmp.entriesFree() == 0;
    sched.run();
    c6.print("DEDUP {s} still_guarded={} free={d} ran={d}\n", .{ if (dedup_ok and ran == 2) "OK" else "FAIL", tasks[0].hw_guarded, c6.pmp.entriesFree(), ran });
    // an unguarded task can be respawned too, and stays unguarded
    const last = n - 1;
    const was_guarded = tasks[last].hw_guarded;
    try sched.spawnStack(&tasks[last], &stacks[last], work, null, "w");
    sched.run();
    c6.print("{s}\n", .{if (full_ok and dedup_ok and !was_guarded and !tasks[last].hw_guarded) "PMPFULL ALL OK" else "PMPFULL FAILED"});
}
