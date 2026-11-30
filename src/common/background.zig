// SPDX-License-Identifier: GPL-2.0-or-later
//! Work that must not hold up a window. It runs on a thread of its own; the
//! caller waits a moment for it, so that what is quick (nearly everything)
//! behaves as if it had been done in place, with no flicker. What takes longer
//! finishes on the main loop later, while the window goes on answering.
//!
//! The rules for using it:
//!  - `work` touches only what the job owns. Not the window, not anything the
//!    window may change meanwhile: copy what it needs before `start`.
//!  - `finish` runs on the window's thread, exactly once, and frees the job.
//!    When `abandoned` is set (Cancel, or the window has gone) it must free the
//!    job and touch nothing else.
//!  - Memory the job owns comes from an allocator that outlives the window and
//!    works from any thread (`std.heap.c_allocator`).
//!  - Cancelling cannot stop a thread. It gives up on the answer at once; set a
//!    flag the work looks at as well, if it can, so that it ends soon.

const std = @import("std");
const glib = @import("glib2");

pub const Job = struct {
    work: *const fn (*Job) void,
    finish: *const fn (*Job) void,
    /// Set and read on the window's thread only.
    abandoned: bool = false,
    state: std.atomic.Value(State) = .init(.running),
    /// Of a job left running: its thread, and the main loop's call to come.
    thread: ?std.Thread = null,
    idle: c_uint = 0,

    const State = enum(u8) {
        /// The caller is still waiting for it.
        running,
        /// The caller has gone on; the thread sends `finish` to the main loop.
        left,
        done,
    };

    /// What `start` did: `finished`, and `finish` has already run (the job may
    /// be gone); or `running`, and `finish` will come from the main loop.
    pub const Started = enum { finished, running };

    /// Runs `work` and waits up to `quick_ms` for it. With no thread to be had,
    /// the work is done here.
    pub fn start(job: *Job, quick_ms: u32) Started {
        job.state.store(.running, .release);
        const thread = std.Thread.spawn(.{}, runThread, .{job}) catch {
            job.work(job);
            job.finish(job);
            return .finished;
        };
        const until = glib.getMonotonicTime() + @as(i64, quick_ms) * 1000;
        while (job.state.load(.acquire) != .done and glib.getMonotonicTime() < until) glib.usleep(200);
        // Whoever changes the state first decides who calls `finish`.
        job.thread = thread;
        if (job.state.cmpxchgStrong(.running, .left, .acq_rel, .acquire) == null) return .running;
        thread.join();
        job.finish(job);
        return .finished;
    }

    fn runThread(job: *Job) void {
        job.work(job);
        if (job.state.swap(.done, .acq_rel) == .left) job.idle = glib.idleAdd(onIdle, job);
    }

    fn onIdle(data: ?*anyopaque) callconv(.c) c_int {
        const job: *Job = @ptrCast(@alignCast(data.?));
        if (job.thread) |t| t.join();
        job.finish(job);
        return 0;
    }

    /// For a job `start` left running, when it cannot wait for the main loop (a
    /// window closing, with memory the job borrows from it): waits for the work
    /// to end and calls `finish` now. Only for work that is sure to end soon.
    pub fn finishNow(job: *Job) void {
        if (job.thread) |t| t.join();
        if (job.idle != 0) _ = glib.Source.remove(job.idle);
        job.finish(job);
    }
};

const Probe = struct {
    job: Job = .{ .work = work, .finish = finish },
    sleep_ms: u32,
    worked: bool = false,
    finished: *u32,
    on_thread: std.Thread.Id = undefined,
    finished_on: *std.Thread.Id,

    fn work(job: *Job) void {
        const self: *Probe = @fieldParentPtr("job", job);
        glib.usleep(self.sleep_ms * 1000);
        self.worked = true;
    }

    fn finish(job: *Job) void {
        const self: *Probe = @fieldParentPtr("job", job);
        std.debug.assert(self.worked);
        self.finished.* += 1;
        self.finished_on.* = std.Thread.getCurrentId();
    }
};

test "quick work is finished before start returns" {
    var count: u32 = 0;
    var where: std.Thread.Id = 0;
    var probe: Probe = .{ .sleep_ms = 1, .finished = &count, .finished_on = &where };
    try std.testing.expectEqual(Job.Started.finished, probe.job.start(5000));
    try std.testing.expectEqual(@as(u32, 1), count);
    try std.testing.expectEqual(std.Thread.getCurrentId(), where);
}

test "slow work finishes once, later, on the main loop" {
    var count: u32 = 0;
    var where: std.Thread.Id = 0;
    var probe: Probe = .{ .sleep_ms = 150, .finished = &count, .finished_on = &where };
    try std.testing.expectEqual(Job.Started.running, probe.job.start(5));
    try std.testing.expectEqual(@as(u32, 0), count);
    const until = glib.getMonotonicTime() + 5 * std.time.us_per_s;
    while (count == 0 and glib.getMonotonicTime() < until) _ = glib.MainContext.iteration(null, 0);
    // Anything sent twice would arrive now.
    for (0..20) |_| _ = glib.MainContext.iteration(null, 0);
    try std.testing.expectEqual(@as(u32, 1), count);
    try std.testing.expectEqual(std.Thread.getCurrentId(), where);
}

test "a job left running can be waited for, and is then not finished twice" {
    var count: u32 = 0;
    var where: std.Thread.Id = 0;
    var probe: Probe = .{ .sleep_ms = 100, .finished = &count, .finished_on = &where };
    try std.testing.expectEqual(Job.Started.running, probe.job.start(1));
    probe.job.finishNow();
    for (0..20) |_| _ = glib.MainContext.iteration(null, 0);
    try std.testing.expectEqual(@as(u32, 1), count);
}
