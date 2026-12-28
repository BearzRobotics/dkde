// SPDX-License-Identifier: GPL-2.0-or-later
//! What can be done to a process, from the Processes and Details pages:
//! end it (or its whole tree), force it to quit, suspend and resume it,
//! efficiency mode, CPU and disk priority, which CPUs it may run on, its
//! properties; and running a new task.
//!
//! A user may lower the priority of their own programs; raising it, or
//! changing another user's program, needs administrator rights: then the
//! change is made through `renice`/`ionice`/`taskset` run as root, after
//! asking for the password (common.elevate).

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const sampler_mod = @import("sampler.zig");
const columns = @import("columns.zig");
const procid = @import("procid.zig");
const Sampler = sampler_mod.Sampler;

const t = common.tr;
const linux = std.os.linux;

extern fn setpriority(which: c_int, who: c_uint, prio: c_int) c_int;
extern fn getpriority(which: c_int, who: c_uint) c_int;

pub const SIGTERM = 15;
pub const SIGKILL = 9;
pub const SIGSTOP = 19;
pub const SIGCONT = 18;

const IOPRIO_WHO_PROCESS = 1;
const IOPRIO_CLASS_SHIFT = 13;
pub const IoClass = enum(u3) { none = 0, realtime = 1, best_effort = 2, idle = 3 };

pub fn ioprio(class: IoClass, level: u3) usize {
    return (@as(usize, @backingInt(class)) << IOPRIO_CLASS_SHIFT) | level;
}

/// Priority, disk priority and processor choice belong to each thread on
/// Linux: setting a process's id changes only its first.
pub fn threadsOf(gpa: std.mem.Allocator, pid: u32) ![]u32 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    var buf: [48]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/proc/{d}/task", .{pid});
    if (std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| try out.append(gpa, std.fmt.parseInt(u32, entry.name, 10) catch continue);
    } else |_| {}
    if (out.items.len == 0) try out.append(gpa, pid);
    return out.toOwnedSlice(gpa);
}

/// Applies a setting to every thread; false when any that is still there
/// refused. One that has just ended is no refusal.
fn onEvery(threads: []const u32, value: anytype, apply: fn (@TypeOf(value), u32) linux.E) bool {
    var ok = true;
    for (threads) |tid| switch (apply(value, tid)) {
        .SUCCESS, .SRCH => {},
        else => ok = false,
    };
    return ok;
}

const Nice = struct {
    value: c_int,

    fn apply(self: Nice, tid: u32) linux.E {
        if (setpriority(0, tid, self.value) == 0) return .SUCCESS;
        return @fromBackingInt(@intCast(std.c._errno().*));
    }
};

fn ioApply(value: usize, tid: u32) linux.E {
    return linux.errno(linux.syscall3(.ioprio_set, IOPRIO_WHO_PROCESS, tid, value));
}

fn affinityApply(set: *const linux.cpu_set_t, tid: u32) linux.E {
    return linux.errno(linux.syscall3(.sched_setaffinity, tid, @sizeOf(linux.cpu_set_t), @intFromPtr(set)));
}

fn waitForRelease(release: *std.atomic.Value(bool), tid: *std.atomic.Value(u32)) void {
    tid.store(@intCast(linux.gettid()), .release);
    while (!release.load(.acquire)) std.Thread.yield() catch {};
}

/// The processors ticked in `active` as a CPU set and as the "0,2,3" list that
/// `taskset -c` takes. False when none is ticked.
fn affinitySet(gpa: std.mem.Allocator, active: []const bool, set: *linux.cpu_set_t, list: *std.ArrayList(u8)) bool {
    var any = false;
    for (active, 0..) |on, i| if (on) {
        if (i >= @bitSizeOf(linux.cpu_set_t)) break;
        set[i / @bitSizeOf(usize)] |= @as(usize, 1) << @intCast(i % @bitSizeOf(usize));
        any = true;
        if (list.items.len > 0) list.append(gpa, ',') catch {};
        list.print(gpa, "{d}", .{i}) catch {};
    };
    return any;
}

test "the ticked processors become a set and a taskset list" {
    const gpa = std.testing.allocator;
    var set: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try std.testing.expect(affinitySet(gpa, &.{ true, false, true, true }, &set, &list));
    try std.testing.expectEqualStrings("0,2,3", list.items);
    try std.testing.expectEqual(@as(usize, 0b1101), set[0]);
    var none: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
    var l2: std.ArrayList(u8) = .empty;
    defer l2.deinit(gpa);
    try std.testing.expect(!affinitySet(gpa, &.{ false, false }, &none, &l2));
}

test "efficiency mode as administrator sets both priorities with one command" {
    const gpa = std.testing.allocator;
    const defs = "ionice() { echo ionice \"$@\"; }; renice() { echo renice \"$@\"; }; s=$1; shift; eval \"$s\"";
    const cases = [_]struct { on: bool, out: []const u8 }{
        .{ .on = true, .out = "ionice -c 3 -p 11 12\nrenice -n 19 -p 11 12\n" },
        .{ .on = false, .out = "ionice -c 2 -n 4 -p 11 12\nrenice -n 0 -p 11 12\n" },
    };
    for (cases) |c| {
        const result = try std.process.run(gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", defs, "sh", Actions.efficiencyArgv(c.on)[2], "11", "12" } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(@as(u8, 0), result.term.exited);
        try std.testing.expectEqualStrings(c.out, result.stdout);
    }
}

test "ending the first process or this program's own tree asks first" {
    const mine = 4242;
    try std.testing.expect(Actions.endNeedsAsking(&.{ .{ .pid = 77, .start = 1 }, .{ .pid = 1, .start = 1 } }, mine));
    try std.testing.expect(Actions.endNeedsAsking(&.{ .{ .pid = 5, .start = 1 }, .{ .pid = mine, .start = 1 } }, mine));
    try std.testing.expect(!Actions.endNeedsAsking(&.{ .{ .pid = 5, .start = 1 }, .{ .pid = 6, .start = 1 } }, mine));
}

test "a priority reaches every thread of a process" {
    const gpa = std.testing.allocator;
    var release: std.atomic.Value(bool) = .init(false);
    var tid: std.atomic.Value(u32) = .init(0);
    const thread = try std.Thread.spawn(.{}, waitForRelease, .{ &release, &tid });
    defer thread.join();
    defer release.store(true, .release);
    while (tid.load(.acquire) == 0) std.Thread.yield() catch {};
    const threads = try threadsOf(gpa, @intCast(linux.getpid()));
    defer gpa.free(threads);
    try std.testing.expect(std.mem.indexOfScalar(u32, threads, tid.load(.acquire)) != null);
    const extra = tid.load(.acquire);
    const main_tid: u32 = @intCast(linux.gettid());
    // The CPU priority, the case users use: lowering it needs no privilege.
    // Every thread must read back the new value, the extra one included.
    const nice_before = getpriority(0, main_tid);
    const lowered: c_int = @min(19, nice_before + 1);
    try std.testing.expect(onEvery(threads, Nice{ .value = lowered }, Nice.apply));
    try std.testing.expectEqual(lowered, getpriority(0, extra));
    try std.testing.expectEqual(lowered, getpriority(0, main_tid));
    // The processors: the set the process already has, applied to every thread.
    var set: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &set)));
    try std.testing.expect(onEvery(threads, @as(*const linux.cpu_set_t, &set), affinityApply));
    // Disk priority may be lowered and raised again by anyone, so the test
    // process is left as it was. A sandbox that refuses ioprio_set skips this.
    const idle = ioprio(.best_effort, 7);
    if (onEvery(threads, idle, ioApply)) {
        try std.testing.expectEqual(@as(?usize, idle), ioprioGet(extra));
        _ = onEvery(threads, ioprio(.none, 0), ioApply);
    }
}

pub fn ioprioGet(pid: u32) ?usize {
    const r = linux.syscall2(.ioprio_get, IOPRIO_WHO_PROCESS, pid);
    if (linux.errno(r) != .SUCCESS) return null;
    return r;
}

pub fn ioprioText(value: usize) []const u8 {
    const class = value >> IOPRIO_CLASS_SHIFT;
    return switch (class) {
        1 => "Realtime",
        3 => "Idle (background)",
        2 => switch (value & 7) {
            0, 1 => "High",
            2, 3 => "Above normal",
            4 => "Normal",
            5, 6 => "Below normal",
            else => "Low",
        },
        else => "Normal",
    };
}

pub const Actions = struct {
    /// Freed with the window that asks for administrator commands: `common.elevate` drops the answer once that window has gone.
    pub const dies_with_window = true;

    gpa: std.mem.Allocator,
    window: *gtk.Window,
    sampler: *Sampler,
    /// Called after a change, so the lists show it at once.
    refreshed: *const fn (*anyopaque) void,
    owner: *anyopaque,
    pending: procid.Id = .{ .pid = 0, .start = 0 },
    pending_sig: c_int = 0,

    fn failed(self: *Actions, title: [:0]const u8, detail: [:0]const u8) void {
        common.dialogs.showError(self.window, title, detail);
    }

    fn name(self: *Actions, pid: u32) []const u8 {
        return if (self.sampler.processes.getPtr(pid)) |p| p.nameSlice() else "this process";
    }

    /// The process the list shows under `pid`: what an action is about, however
    /// long it takes to be carried out. Says so when it is not known.
    fn target(self: *Actions, pid: u32) ?procid.Id {
        if (self.sampler.processes.getPtr(pid)) |p| return .{ .pid = pid, .start = p.start_ticks };
        self.ended();
        return null;
    }

    fn ended(self: *Actions) void {
        self.failed(t("Cannot do this to the process"), t("It may already have ended."));
        self.refreshed(self.owner);
    }

    pub fn signal(self: *Actions, pid: u32, sig: c_int) void {
        const id = self.target(pid) orelse return;
        // The first process: ending or stopping it takes the whole session along.
        if (pid == 1 and sig != SIGCONT) {
            var buf: [200]u8 = undefined;
            const message = std.fmt.bufPrintSentinel(&buf, "End or pause “{s}”?", .{self.name(pid)}, 0) catch return;
            self.pending = id;
            self.pending_sig = sig;
            return common.dialogs.choose(self.window, message, t("This is the first process of the system. Ending or pausing it can end the whole session, and unsaved work in it is lost."), &.{ t("Cancel"), t("Go Ahead") }, 0, Actions, onSignalAnswer, self);
        }
        self.signalProcess(id, sig);
    }

    fn onSignalAnswer(self: *Actions, index: c_int) void {
        if (index == 1) self.signalProcess(self.pending, self.pending_sig);
    }

    /// Whether ending `tree` needs a question first: it holds the first
    /// process (so it is the whole system), or this program itself (so it is
    /// the session this program runs in).
    fn endNeedsAsking(tree: []const procid.Id, own_pid: u32) bool {
        for (tree) |p| if (p.pid == 1 or p.pid == own_pid) return true;
        return false;
    }

    fn signalProcess(self: *Actions, id: procid.Id, sig: c_int) void {
        switch (procid.signal(id, @intCast(sig))) {
            .ok => {},
            .denied => return self.asRoot(id, &.{ "kill", sigName(sig) }, "End or pause another user's process"),
            .gone => return self.ended(),
        }
        self.refreshed(self.owner);
    }

    fn sigName(sig: c_int) []const u8 {
        return switch (sig) {
            SIGKILL => "-KILL",
            SIGSTOP => "-STOP",
            SIGCONT => "-CONT",
            else => "-TERM",
        };
    }

    /// Ends `pid` and everything it started, children first.
    pub fn endTree(self: *Actions, pid: u32) void {
        const id = self.target(pid) orelse return;
        // Read afresh: the sample may be old, hours old with updates paused.
        const all = procid.liveTree(self.gpa, id) catch return;
        defer self.gpa.free(all);
        if (all.len == 0) return self.ended();
        if (all.len > 1 and endNeedsAsking(all, @intCast(linux.getpid()))) {
            var buf: [200]u8 = undefined;
            const message = std.fmt.bufPrintSentinel(&buf, "End “{s}” and everything it started?", .{self.name(pid)}, 0) catch return;
            self.pending = id;
            return common.dialogs.choose(self.window, message, t("This includes the session you are working in, or the whole system. Every program in it is asked to end, and unsaved work in them is lost."), &.{ t("Cancel"), t("End Them") }, 0, Actions, onTreeAnswer, self);
        }
        self.endAll(all);
    }

    fn onTreeAnswer(self: *Actions, index: c_int) void {
        if (index != 1) return;
        // Read afresh: the question may have stood open a while.
        const all = procid.liveTree(self.gpa, self.pending) catch return;
        defer self.gpa.free(all);
        if (all.len == 0) return self.ended();
        self.endAll(all);
    }

    fn endAll(self: *Actions, all: []const procid.Id) void {
        var denied = false;
        for (all) |p| if (procid.signal(p, SIGTERM) == .denied) {
            denied = true;
        };
        if (denied) self.failed(t("Some processes could not be ended"), t("They belong to another user. Ending them needs administrator rights."));
        self.refreshed(self.owner);
    }

    /// Asks first: unsaved work is lost.
    pub fn forceQuit(self: *Actions, pid: u32) void {
        var buf: [200]u8 = undefined;
        const message = std.fmt.bufPrintSentinel(&buf, "Force quit “{s}”?", .{self.name(pid)}, 0) catch return;
        self.pending = self.target(pid) orelse return;
        common.dialogs.choose(self.window, message, t("It ends at once, without saving. Unsaved work in it is lost."), &.{ t("Cancel"), t("Force Quit") }, 0, Actions, onForceAnswer, self);
    }

    fn onForceAnswer(self: *Actions, index: c_int) void {
        if (index == 1) self.signalProcess(self.pending, SIGKILL);
    }

    pub fn setPriority(self: *Actions, pid: u32, nice: c_int) void {
        const id = self.target(pid) orelse return;
        if (!procid.still(id)) return self.ended();
        const threads = threadsOf(self.gpa, pid) catch return;
        defer self.gpa.free(threads);
        if (!onEvery(threads, Nice{ .value = nice }, Nice.apply)) {
            var nb: [8]u8 = undefined;
            const n = std.fmt.bufPrint(&nb, "{d}", .{nice}) catch return;
            return self.asRootFor(id, &.{ "renice", "-n", n, "-p" }, threads, "Raise a process's priority");
        }
        self.refreshed(self.owner);
    }

    pub fn setIoPriority(self: *Actions, pid: u32, class: IoClass, level: u3) void {
        const id = self.target(pid) orelse return;
        if (!procid.still(id)) return self.ended();
        const threads = threadsOf(self.gpa, pid) catch return;
        defer self.gpa.free(threads);
        if (!onEvery(threads, ioprio(class, level), ioApply)) {
            var lb: [4]u8 = undefined;
            const c: []const u8 = switch (class) {
                .realtime => "1",
                .best_effort => "2",
                .idle => "3",
                .none => "0",
            };
            const l = std.fmt.bufPrint(&lb, "{d}", .{level}) catch return;
            if (class == .idle) return self.asRootFor(id, &.{ "ionice", "-c", c, "-p" }, threads, "Change a process's disk priority");
            return self.asRootFor(id, &.{ "ionice", "-c", c, "-n", l, "-p" }, threads, "Change a process's disk priority");
        }
        self.refreshed(self.owner);
    }

    /// Efficiency mode (as in Windows 11): the lowest CPU priority and idle
    /// disk priority; off again gives normal priority back.
    pub fn toggleEfficiency(self: *Actions, pid: u32) void {
        const p = self.sampler.processes.getPtr(pid) orelse return;
        const id: procid.Id = .{ .pid = pid, .start = p.start_ticks };
        if (!procid.still(id)) return self.ended();
        const threads = threadsOf(self.gpa, pid) catch return;
        defer self.gpa.free(threads);
        const on = !p.efficient();
        const io_ok = onEvery(threads, if (on) ioprio(.idle, 0) else ioprio(.best_effort, 4), ioApply);
        const nice_ok = onEvery(threads, Nice{ .value = if (on) 19 else 0 }, Nice.apply);
        // One password for both: another user's process needs both as root.
        if (!io_ok or !nice_ok) return self.asRootFor(id, efficiencyArgv(on), threads, "Raise a process's priority");
        self.refreshed(self.owner);
    }

    /// The command that sets efficiency mode on (or off) for the thread ids
    /// that follow it: disk priority and CPU priority, as one program.
    fn efficiencyArgv(on: bool) []const []const u8 {
        return if (on)
            &.{ "sh", "-c", "ionice -c 3 -p \"$@\" && renice -n 19 -p \"$@\"", "sh" }
        else
            &.{ "sh", "-c", "ionice -c 2 -n 4 -p \"$@\" && renice -n 0 -p \"$@\"", "sh" };
    }

    /// Runs `argv` and the process's number as root, after asking for the
    /// password; the root script first checks the process is still that one.
    fn asRoot(self: *Actions, id: procid.Id, argv: []const []const u8, reason: []const u8) void {
        self.asRootFor(id, argv, &.{}, reason);
    }

    /// `asRoot` for a command that takes several ids: the process's, or every
    /// one of `threads` when given.
    fn asRootFor(self: *Actions, id: procid.Id, argv: []const []const u8, threads: []const u32, reason: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var pb: [16]u8 = undefined;
        var sb: [24]u8 = undefined;
        const pid = std.fmt.bufPrint(&pb, "{d}", .{id.pid}) catch return;
        const start = std.fmt.bufPrint(&sb, "{d}", .{id.start}) catch return;
        var all: std.ArrayList([]const u8) = .empty;
        const count = if (threads.len == 0) 1 else threads.len;
        all.appendSlice(a, &.{ "sh", "-c", procid.root_script, "sh", pid, start }) catch return;
        all.append(a, std.fmt.allocPrint(a, "{d}", .{count}) catch return) catch return;
        all.appendSlice(a, argv) catch return;
        if (threads.len == 0) {
            all.append(a, pid) catch return;
        } else for (threads) |tid| {
            all.append(a, std.fmt.allocPrint(a, "{d}", .{tid}) catch return) catch return;
        }
        if (!common.proc.hasProgram("sudo")) {
            return self.failed(t("This needs administrator rights"), t("You can lower the priority of your own programs, and end or pause them. Changing other users' programs, or raising a priority, needs administrator rights, and sudo is not installed."));
        }
        common.elevate.run(self.window, reason, all.items, "", Actions, onRootDone, self);
    }

    fn onRootDone(self: *Actions, outcome: common.elevate.Outcome, message: []const u8) void {
        if (outcome == .failed) {
            var buf: [300]u8 = undefined;
            self.failed(t("The change was not made"), std.fmt.bufPrintSentinel(&buf, "{s}", .{message}, 0) catch "");
        }
        self.refreshed(self.owner);
    }

    /// Shows the folder of the program in the file manager.
    pub fn openLocation(self: *Actions, pid: u32) void {
        const p = self.sampler.processes.getPtr(pid) orelse return;
        var path_buf: [4096]u8 = undefined;
        const path = sampler_mod.fullPath(p, &path_buf);
        const dir = std.fs.path.dirname(path) orelse "";
        if (dir.len == 0) return self.failed(t("Cannot open the file location"), t("The program file of this process is not known. It may belong to another user, or have no file."));
        common.appinfo.spawnIn(self.gpa, &.{ "dkde-files", dir }, dir);
    }

    // ---- CPU affinity -------------------------------------------------------------

    const Affinity = struct {
        /// Kept apart: this window can outlive the main one (see `setDestroyWithParent`) and still be freed.
        gpa: std.mem.Allocator,
        actions: *Actions,
        id: procid.Id,
        window: *gtk.Window,
        checks: std.ArrayList(*gtk.CheckButton) = .empty,
        /// The CPU number of each box in `checks`.
        cpus: std.ArrayList(u16) = .empty,
    };

    /// Which CPUs the process may run on.
    pub fn affinity(self: *Actions, pid: u32) void {
        const id = self.target(pid) orelse return;
        var set: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
        if (linux.errno(linux.sched_getaffinity(@intCast(pid), @sizeOf(linux.cpu_set_t), &set)) != .SUCCESS) {
            return self.failed(t("Cannot read the process's CPUs"), t("It may already have ended."));
        }
        const st = self.gpa.create(Affinity) catch return;
        st.* = .{ .gpa = self.gpa, .actions = self, .id = id, .window = gtk.Window.new() };
        const win = st.window;
        var title: [200]u8 = undefined;
        win.setTitle(std.fmt.bufPrintSentinel(&title, "Processor affinity: {s}", .{self.name(pid)}, 0) catch "Processor affinity");
        win.setTransientFor(self.window);
        win.setDestroyWithParent(1);
        win.setModal(1);
        common.dialogs.closeOnEscape(win);
        win.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 8);
        inline for (.{ "setMarginStart", "setMarginEnd", "setMarginTop", "setMarginBottom" }) |m| @field(gtk.Widget, m)(box.as(gtk.Widget), 14);
        const intro = gtk.Label.new(t("Which processors may run this process?"));
        intro.setXalign(0);
        box.append(intro.as(gtk.Widget));
        const grid = gtk.FlowBox.new();
        grid.setMaxChildrenPerLine(8);
        grid.setSelectionMode(.none);
        for (self.sampler.online[0..self.sampler.online_n]) |cpu| {
            const i: usize = cpu;
            if (i >= @bitSizeOf(linux.cpu_set_t)) break;
            var lb: [16]u8 = undefined;
            const c = gtk.CheckButton.newWithLabel(std.fmt.bufPrintSentinel(&lb, "CPU {d}", .{i}, 0) catch "CPU");
            const word = set[i / @bitSizeOf(usize)];
            c.setActive(@intFromBool((word >> @intCast(i % @bitSizeOf(usize))) & 1 == 1));
            st.checks.append(self.gpa, c) catch {};
            st.cpus.append(self.gpa, cpu) catch {};
            grid.append(c.as(gtk.Widget));
        }
        box.append(grid.as(gtk.Widget));
        const buttons = gtk.Box.new(.horizontal, 6);
        buttons.as(gtk.Widget).setHalign(.end);
        const all_b = gtk.Button.newWithLabel(t("All"));
        const cancel = gtk.Button.newWithLabel(t("Cancel"));
        const ok = gtk.Button.newWithLabel(t("OK"));
        ok.as(gtk.Widget).addCssClass("suggested-action");
        buttons.append(all_b.as(gtk.Widget));
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(ok.as(gtk.Widget));
        box.append(buttons.as(gtk.Widget));
        win.setChild(box.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(all_b, *Affinity, &onAffinityAll, st, .{});
        _ = gtk.Button.signals.clicked.connect(cancel, *Affinity, &onAffinityCancel, st, .{});
        _ = gtk.Button.signals.clicked.connect(ok, *Affinity, &onAffinityOk, st, .{});
        _ = gtk.Widget.signals.destroy.connect(win, *Affinity, &onAffinityDestroy, st, .{});
        win.present();
    }

    fn onAffinityAll(_: *gtk.Button, st: *Affinity) callconv(.c) void {
        for (st.checks.items) |c| c.setActive(1);
    }

    fn onAffinityCancel(_: *gtk.Button, st: *Affinity) callconv(.c) void {
        st.window.destroy();
    }

    fn onAffinityOk(_: *gtk.Button, st: *Affinity) callconv(.c) void {
        // Everything the rest of this function needs is copied out of `st`
        // first: destroying the window below frees `st`, so nothing (not even
        // a defer) may read it afterwards.
        const gpa = st.actions.gpa;
        var set: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(gpa);
        // Indexed by CPU number: the boxes are the online CPUs only.
        const buf = gpa.alloc(bool, @as(usize, if (st.cpus.items.len > 0) std.mem.max(u16, st.cpus.items) else 0) + 1) catch return;
        defer gpa.free(buf);
        @memset(buf, false);
        for (st.checks.items, st.cpus.items) |c, cpu| buf[cpu] = c.getActive() != 0;
        const any = affinitySet(gpa, buf, &set, &list);
        if (!any) return common.dialogs.showError(st.window, t("Choose at least one processor"), null);
        const actions = st.actions;
        const id = st.id;
        const pid = id.pid;
        st.window.destroy();
        // `list` and `set` are this function's own: the window may go first.
        if (!procid.still(id)) return actions.ended();
        const threads = threadsOf(actions.gpa, pid) catch return;
        defer actions.gpa.free(threads);
        if (!onEvery(threads, @as(*const linux.cpu_set_t, &set), affinityApply)) {
            actions.asRoot(id, &.{ "taskset", "-a", "-p", "-c", list.items }, "Change which processors a process runs on");
        }
    }

    fn onAffinityDestroy(_: *gtk.Window, st: *Affinity) callconv(.c) void {
        const gpa = st.gpa;
        st.checks.deinit(gpa);
        st.cpus.deinit(gpa);
        gpa.destroy(st);
    }

    // ---- run a new task ------------------------------------------------------------------

    const RunTask = struct { gpa: std.mem.Allocator, actions: *Actions, window: *gtk.Window, entry: *gtk.Entry, admin: *gtk.CheckButton };

    /// Windows' "Run new task": a command, optionally as administrator.
    pub fn runNewTask(self: *Actions) void {
        const st = self.gpa.create(RunTask) catch return;
        st.* = .{ .gpa = self.gpa, .actions = self, .window = gtk.Window.new(), .entry = gtk.Entry.new(), .admin = gtk.CheckButton.newWithLabel(t("Create this task with administrative privileges")) };
        const win = st.window;
        win.setTitle(t("Run new task"));
        win.setTransientFor(self.window);
        win.setDestroyWithParent(1);
        win.setModal(1);
        common.dialogs.closeOnEscape(win);
        win.setResizable(0);
        win.setDefaultSize(440, -1);
        win.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 10);
        inline for (.{ "setMarginStart", "setMarginEnd", "setMarginTop", "setMarginBottom" }) |m| @field(gtk.Widget, m)(box.as(gtk.Widget), 14);
        const intro = gtk.Label.new(t("Type the name of a program, folder or file to open."));
        intro.setXalign(0);
        intro.setWrap(1);
        box.append(intro.as(gtk.Widget));
        const row = gtk.Box.new(.horizontal, 6);
        st.entry.as(gtk.Widget).setHexpand(1);
        st.entry.setActivatesDefault(1);
        row.append(st.entry.as(gtk.Widget));
        const browse = gtk.Button.newWithLabel(t("Browse…"));
        _ = gtk.Button.signals.clicked.connect(browse, *RunTask, &onBrowse, st, .{});
        row.append(browse.as(gtk.Widget));
        box.append(row.as(gtk.Widget));
        box.append(st.admin.as(gtk.Widget));
        const buttons = gtk.Box.new(.horizontal, 6);
        buttons.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(t("Cancel"));
        const ok = gtk.Button.newWithLabel(t("OK"));
        ok.as(gtk.Widget).addCssClass("suggested-action");
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(ok.as(gtk.Widget));
        box.append(buttons.as(gtk.Widget));
        win.setChild(box.as(gtk.Widget));
        win.setDefaultWidget(ok.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(cancel, *RunTask, &onRunCancel, st, .{});
        _ = gtk.Button.signals.clicked.connect(ok, *RunTask, &onRunOk, st, .{});
        _ = gtk.Widget.signals.destroy.connect(win, *RunTask, &onRunDestroy, st, .{});
        win.present();
    }

    fn onBrowse(_: *gtk.Button, st: *RunTask) callconv(.c) void {
        common.filepicker.show(.{ .kind = .open, .parent = st.window }, RunTask, onBrowsed, st);
    }

    fn onBrowsed(st: *RunTask, files: []const *gio.File) void {
        if (files.len == 0) return;
        const path = files[0].getPath() orelse return;
        defer glib.free(path);
        const quoted = glib.shellQuote(path);
        defer glib.free(quoted);
        st.entry.as(gtk.Editable).setText(quoted);
    }

    fn onRunCancel(_: *gtk.Button, st: *RunTask) callconv(.c) void {
        st.window.destroy();
    }

    fn onRunOk(_: *gtk.Button, st: *RunTask) callconv(.c) void {
        const text = std.mem.trim(u8, std.mem.span(st.entry.as(gtk.Editable).getText()), " ");
        if (text.len == 0) return;
        const actions = st.actions;
        var argc: c_int = 0;
        var argv: ?[*:null]?[*:0]u8 = null;
        const z = actions.gpa.dupeSentinel(u8, text, 0) catch return;
        defer actions.gpa.free(z);
        if (glib.shellParseArgv(z, &argc, @ptrCast(&argv), null) == 0 or argc == 0) {
            return common.dialogs.showError(st.window, t("That is not a command the system can run"), null);
        }
        defer glib.strfreev(@ptrCast(argv));
        const n: usize = @intCast(argc);
        // Every argument, however many: a command cut short is another command.
        const args = actions.gpa.alloc([]const u8, n) catch return;
        defer actions.gpa.free(args);
        for (0..n) |i| args[i] = std.mem.span(argv.?[i].?);
        const as_admin = st.admin.getActive() != 0;
        // A folder or file (not a program) opens with its usual program.
        const first = args[0];
        // `first` as the shell's rules read it: the box may hold it in quotes.
        const program = glib.findProgramInPath(argv.?[0].?);
        if (program) |p| glib.free(p);
        if (n == 1 and !as_admin and program == null and common.fsio.exists(first)) {
            const file = gio.File.newForCommandlineArg(argv.?[0].?);
            defer file.as(gobject.Object).unref();
            const uri = file.getUri();
            defer glib.free(uri);
            common.appinfo.openUri(uri);
            st.window.destroy();
            return;
        }
        st.window.destroy();
        if (as_admin) {
            common.elevate.runDetached(actions.window, "Run a program as administrator", args, Actions, onRootDone, actions);
        } else {
            common.appinfo.spawn(actions.gpa, args);
        }
    }

    fn onRunDestroy(_: *gtk.Window, st: *RunTask) callconv(.c) void {
        st.gpa.destroy(st);
    }

    // ---- properties ---------------------------------------------------------------------

    /// A window with what the system knows of the process: general facts,
    /// open files, environment, memory maps and limits.
    pub fn properties(self: *Actions, pid: u32) void {
        const p = self.sampler.processes.getPtr(pid) orelse return;
        const win = gtk.Window.new();
        var title: [200]u8 = undefined;
        win.setTitle(std.fmt.bufPrintSentinel(&title, "{s} ({d}) Properties", .{ p.nameSlice(), pid }, 0) catch "Properties");
        win.setTransientFor(self.window);
        win.setDestroyWithParent(1);
        win.setDefaultSize(620, 520);
        win.as(gtk.Widget).addCssClass("dkde");
        const notebook = gtk.Notebook.new();
        _ = notebook.appendPage(self.generalPage(p), gtk.Label.new(t("General")).as(gtk.Widget));
        _ = notebook.appendPage(textPage(self.gpa, openFiles(self.gpa, pid)), gtk.Label.new(t("Open files")).as(gtk.Widget));
        _ = notebook.appendPage(textPage(self.gpa, environment(self.gpa, pid)), gtk.Label.new(t("Environment")).as(gtk.Widget));
        _ = notebook.appendPage(textPage(self.gpa, memoryMaps(self.gpa, pid)), gtk.Label.new(t("Memory maps")).as(gtk.Widget));
        _ = notebook.appendPage(textPage(self.gpa, readOrNote(self.gpa, pid, "limits")), gtk.Label.new(t("Limits")).as(gtk.Widget));
        win.setChild(notebook.as(gtk.Widget));
        win.present();
    }

    fn generalPage(self: *Actions, p: *const sampler_mod.Process) *gtk.Widget {
        const a = self.gpa;
        const grid = gtk.Grid.new();
        grid.setColumnSpacing(14);
        grid.setRowSpacing(6);
        inline for (.{ "setMarginStart", "setMarginEnd", "setMarginTop", "setMarginBottom" }) |m| @field(gtk.Widget, m)(grid.as(gtk.Widget), 14);
        var row: c_int = 0;
        var b: [512]u8 = undefined;
        var path_buf: [4096]u8 = undefined;
        const s = self.sampler;
        const parent = if (s.processes.getPtr(p.ppid)) |pp| std.fmt.allocPrint(a, "{s} ({d})", .{ pp.nameSlice(), p.ppid }) catch "" else std.fmt.allocPrint(a, "{d}", .{p.ppid}) catch "";
        defer a.free(parent);
        const cwd = linkTarget(a, p.pid, "cwd");
        defer if (cwd) |c| a.free(c);
        const io = ioprioGet(p.pid);
        var aff_buf: [128]u8 = undefined;
        const aff = affinityText(&aff_buf, p.pid);
        var cb: [32]u8 = undefined;
        const fields = [_][2][]const u8{
            .{ "Name", p.nameSlice() },
            .{ "Process ID", std.fmt.bufPrint(b[0..16], "{d}", .{p.pid}) catch "" },
            .{ "Parent", parent },
            .{ "User", p.userSlice() },
            .{ "Runs as administrator", if (p.euid == 0) "Yes" else "No" },
            .{ "Status", if (columns.statusText(p).len > 0) columns.statusText(p) else "Sleeping" },
            .{ "Started", columns.text(b[16..80], s, p, .started) },
            .{ "CPU time", columns.text(b[80..112], s, p, .cpu_time) },
            .{ "Priority", columns.priorityText(b[112..160], p.nice) },
            .{ "Disk priority", if (io) |v| ioprioText(v) else "—" },
            .{ "Processors", aff },
            .{ "Memory (private)", columns.text(b[160..192], s, p, .memory) },
            .{ "Memory (resident)", std.fmt.bufPrint(b[192..224], "{d} kB", .{p.rss_kb}) catch "" },
            .{ "Swap", if (p.swap_kb > 0) columns.text(b[224..256], s, p, .swap) else "0" },
            .{ "Threads", std.fmt.bufPrint(&cb, "{d}", .{p.threads}) catch "" },
            .{ "Service", if (p.unit_len > 0) p.unitSlice() else "—" },
            .{ "Program file", if (p.path_len > 0) sampler_mod.fullPath(p, &path_buf) else "— (another user's, or none)" },
            .{ "Working folder", cwd orelse "—" },
            .{ "Command line", p.cmdSlice() },
        };
        for (fields) |f| {
            // The labels keep copies of their text.
            const key_text = a.dupeSentinel(u8, f[0], 0) catch continue;
            defer a.free(key_text);
            const value_text = a.dupeSentinel(u8, f[1], 0) catch continue;
            defer a.free(value_text);
            const k = gtk.Label.new(key_text);
            k.setXalign(1);
            k.setYalign(0);
            k.as(gtk.Widget).addCssClass("dim-label");
            const v = gtk.Label.new(value_text);
            v.setXalign(0);
            v.setSelectable(1);
            v.setWrap(1);
            v.setWrapMode(.word_char);
            v.setMaxWidthChars(60);
            v.as(gtk.Widget).setHexpand(1);
            grid.attach(k.as(gtk.Widget), 0, row, 1, 1);
            grid.attach(v.as(gtk.Widget), 1, row, 1, 1);
            row += 1;
        }
        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(grid.as(gtk.Widget));
        return scroller.as(gtk.Widget);
    }
};

fn affinityText(buf: []u8, pid: u32) []const u8 {
    var set: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
    if (linux.errno(linux.sched_getaffinity(@intCast(pid), @sizeOf(linux.cpu_set_t), &set)) != .SUCCESS) return "—";
    var w: std.Io.Writer = .fixed(buf);
    var first = true;
    var i: usize = 0;
    const total = @bitSizeOf(linux.cpu_set_t);
    while (i < total) : (i += 1) {
        if ((set[i / @bitSizeOf(usize)] >> @intCast(i % @bitSizeOf(usize))) & 1 == 0) continue;
        // Runs of CPUs as ranges: 0-11.
        var j = i;
        while (j + 1 < total and (set[(j + 1) / @bitSizeOf(usize)] >> @intCast((j + 1) % @bitSizeOf(usize))) & 1 == 1) j += 1;
        if (!first) w.writeAll(", ") catch break;
        first = false;
        if (j > i) w.print("{d}–{d}", .{ i, j }) catch break else w.print("{d}", .{i}) catch break;
        i = j;
    }
    return w.buffered();
}

fn linkTarget(gpa: std.mem.Allocator, pid: u32, what: []const u8) ?[]u8 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/{s}", .{ pid, what }, 0) catch return null;
    const target = glib.fileReadLink(path, null) orelse return null;
    defer glib.free(target);
    return gpa.dupe(u8, std.mem.span(target)) catch null;
}

fn readOrNote(gpa: std.mem.Allocator, pid: u32, what: []const u8) []u8 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/{s}", .{ pid, what }, 0) catch return gpa.dupe(u8, "") catch &.{};
    return Sampler.readFile(gpa, path) orelse (gpa.dupe(u8, "Only the process's owner (or an administrator) can see this.") catch &.{});
}

/// The most descriptors Properties lists.
const max_open_listed = 20000;

/// What each open descriptor points to.
fn openFiles(gpa: std.mem.Allocator, pid: u32) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var pb: [64]u8 = undefined;
    const dir_path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/fd", .{pid}, 0) catch return out.items;
    const dir = gio.File.newForPath(dir_path);
    defer dir.as(gobject.Object).unref();
    const children = dir.enumerateChildren("standard::name", .{ .nofollow_symlinks = true }, null, null) orelse
        return gpa.dupe(u8, "Only the process's owner (or an administrator) can see this.") catch &.{};
    defer children.as(gobject.Object).unref();
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    // Properties reads this on the main thread: a process with a million descriptors must not freeze the window.
    var truncated = false;
    while (children.nextFile(null, null)) |info| {
        defer info.as(gobject.Object).unref();
        if (lines.items.len >= max_open_listed) {
            truncated = true;
            break;
        }
        const fd_name = std.mem.span(info.getName());
        var lb: [96]u8 = undefined;
        const link = std.fmt.bufPrintSentinel(&lb, "{s}/{s}", .{ dir_path, fd_name }, 0) catch continue;
        const target = glib.fileReadLink(link, null);
        defer if (target) |x| glib.free(x);
        const line = std.fmt.allocPrint(gpa, "{s:>5}  {s}", .{ fd_name, if (target) |x| std.mem.span(x) else "?" }) catch continue;
        lines.append(gpa, line) catch gpa.free(line);
    }
    std.mem.sort([]u8, lines.items, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            const xa = std.fmt.parseInt(u32, std.mem.trim(u8, x[0..5], " "), 10) catch 0;
            const ya = std.fmt.parseInt(u32, std.mem.trim(u8, y[0..5], " "), 10) catch 0;
            return xa < ya;
        }
    }.lt);
    out.print(gpa, "{d} open{s}\n\n", .{ lines.items.len, if (truncated) " (more not listed)" else "" }) catch {};
    for (lines.items) |l| out.print(gpa, "{s}\n", .{l}) catch {};
    return out.toOwnedSlice(gpa) catch &.{};
}

fn environment(gpa: std.mem.Allocator, pid: u32) []u8 {
    const raw = readOrNote(gpa, pid, "environ");
    // NUL-separated: one variable per line.
    for (raw) |*c| if (c.* == 0) {
        c.* = '\n';
    };
    return raw;
}

/// The memory a process has mapped, summed per file: libraries, the
/// program, the heap and stack.
fn memoryMaps(gpa: std.mem.Allocator, pid: u32) []u8 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/maps", .{pid}, 0) catch return gpa.dupe(u8, "") catch &.{};
    const text = Sampler.readFile(gpa, path) orelse return gpa.dupe(u8, "Only the process's owner (or an administrator) can see this.") catch &.{};
    defer gpa.free(text);
    var sizes: std.StringArrayHashMapUnmanaged(u64) = .empty;
    defer sizes.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const range = it.next() orelse continue;
        const dash = std.mem.indexOfScalar(u8, range, '-') orelse continue;
        const lo = std.fmt.parseInt(u64, range[0..dash], 16) catch continue;
        const hi = std.fmt.parseInt(u64, range[dash + 1 ..], 16) catch continue;
        inline for (0..4) |_| _ = it.next();
        const name = it.rest();
        const key = if (std.mem.trim(u8, name, " ").len == 0) "[anonymous]" else std.mem.trim(u8, name, " ");
        const e = sizes.getOrPut(gpa, key) catch continue;
        if (!e.found_existing) e.value_ptr.* = 0;
        e.value_ptr.* +|= hi -| lo;
    }
    const Ctx = struct {
        values: []u64,
        pub fn lessThan(c: @This(), x: usize, y: usize) bool {
            return c.values[x] > c.values[y];
        }
    };
    sizes.sort(Ctx{ .values = sizes.values() });
    var out: std.ArrayList(u8) = .empty;
    out.print(gpa, "{s:>12}  {s}\n", .{ "Size", "Mapped" }) catch {};
    for (sizes.keys(), sizes.values()) |k, v| out.print(gpa, "{d:>9} kB  {s}\n", .{ v / 1024, k }) catch {};
    return out.toOwnedSlice(gpa) catch &.{};
}

fn textPage(gpa: std.mem.Allocator, owned: []u8) *gtk.Widget {
    defer gpa.free(owned);
    const view = gtk.TextView.new();
    view.setEditable(0);
    view.setMonospace(1);
    view.setLeftMargin(10);
    view.setTopMargin(8);
    const z = gpa.dupeSentinel(u8, owned, 0) catch return view.as(gtk.Widget);
    defer gpa.free(z);
    // Not valid UTF-8 (an odd environment): shown escaped rather than refused.
    if (glib.utf8Validate(z.ptr, @intCast(z.len), null) != 0) {
        view.getBuffer().setText(z, -1);
    } else {
        const fixed = glib.utf8MakeValid(z.ptr, @intCast(z.len));
        defer glib.free(fixed);
        view.getBuffer().setText(fixed, -1);
    }
    const scroller = gtk.ScrolledWindow.new();
    scroller.setChild(view.as(gtk.Widget));
    return scroller.as(gtk.Widget);
}
