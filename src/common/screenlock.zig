// SPDX-License-Identifier: GPL-2.0-or-later
//! Locking the screen and knowing whether it worked, and sleeping only once it
//! has (SPEC.md 5.1). The locker is run and waited for:
//!
//! - it ends with status 0: locked. Known lockers are asked to do this as soon
//!   as the screen is covered, and stay running on their own (`swaylock -f`).
//! - it ends with another status, or cannot be run: not locked.
//! - it is still running after `settle_ms`: it is the lock screen itself.

const std = @import("std");
const builtin = @import("builtin");
const glib = @import("glib2");
const notify = @import("notify.zig");
const power = @import("power.zig");
const fsio = @import("fsio.zig");
const Config = @import("config.zig").Config;

const log = std.log.scoped(.lock);

/// logind waits 5 seconds by default for a program delaying a suspend.
pub const default_settle_ms = 3000;

pub const Outcome = union(enum) {
    locked,
    /// No lock command is set and no known locker is installed.
    no_locker,
    /// What went wrong, for the log and the person.
    failed: []const u8,
};

pub const Done = *const fn (context: ?*anyopaque, outcome: Outcome) void;

// ---- the command -----------------------------------------------------------------------

/// The program a simple command line runs, or null when the line is more than
/// one program with arguments.
fn simpleProgram(command: []const u8) ?[]const u8 {
    if (std.mem.indexOfAny(u8, command, ";&|<>()$`\n\"'\\#") != null) return null;
    var words = std.mem.tokenizeScalar(u8, command, ' ');
    return std.fs.path.basename(words.next() orelse return null);
}

/// The program a command line runs when it runs just that one, though its
/// arguments may be quoted or use variables (`swaylock -i "$HOME/x.png"`).
/// Enough to say which locker it is; not enough to add an option to the line.
fn leadingProgram(command: []const u8) ?[]const u8 {
    if (std.mem.indexOfAny(u8, command, ";&|<>()`\n") != null) return null;
    var words = std.mem.tokenizeScalar(u8, command, ' ');
    const first = words.next() orelse return null;
    if (std.mem.indexOfAny(u8, first, "$\"'\\#") != null) return null;
    return std.fs.path.basename(first);
}

const Ready = struct { program: []const u8, flag: []const u8, already: []const []const u8 };
const ready_flags = [_]Ready{
    .{ .program = "swaylock", .flag = "-f", .already = &.{ "-f", "--daemonize" } },
    .{ .program = "swaylock-effects", .flag = "-f", .already = &.{ "-f", "--daemonize" } },
    .{ .program = "gtklock", .flag = "-d", .already = &.{ "-d", "--daemonize" } },
    .{ .program = "waylock", .flag = "-fork-on-lock", .already = &.{"-fork-on-lock"} },
};

/// `command`, with the option that makes a known locker return once the screen
/// is locked. The caller frees it.
pub fn withReadyFlag(gpa: std.mem.Allocator, command: []const u8) ![]u8 {
    if (simpleProgram(command)) |program| for (ready_flags) |r| {
        if (!std.mem.eql(u8, program, r.program)) continue;
        var words = std.mem.tokenizeScalar(u8, command, ' ');
        while (words.next()) |w| for (r.already) |have| if (std.mem.eql(u8, w, have)) return gpa.dupe(u8, command);
        return std.fmt.allocPrint(gpa, "{s} {s}", .{ command, r.flag });
    };
    return gpa.dupe(u8, command);
}

/// Lockers that run only while the screen is locked: a second one is refused,
/// which must not be taken for a screen left open.
const lockers = [_][]const u8{ "swaylock", "swaylock-effects", "gtklock", "waylock", "xsecurelock", "i3lock", "slock", "xlock" };

fn environmentValue(environment: []const u8, name: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, environment, 0);
    while (it.next()) |item| {
        if (item.len > name.len and item[name.len] == '=' and std.mem.startsWith(u8, item, name)) return item[name.len + 1 ..];
    }
    return "";
}

fn ownValue(name: [:0]const u8) []const u8 {
    return std.mem.span(glib.getenv(name) orelse return "");
}

/// Whether the locker `command` names is already running on this display, as
/// this user.
fn alreadyRunning(gpa: std.mem.Allocator, command: []const u8) bool {
    const program = leadingProgram(command) orelse return false;
    for (lockers) |l| {
        if (std.mem.eql(u8, l, program)) break;
    } else return false;
    const io = fsio.io();
    var proc = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return false;
    defer proc.close(io);
    var it = proc.iterate();
    while (it.next(io) catch null) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        var path: [64]u8 = undefined;
        const comm_path = std.fmt.bufPrint(&path, "{d}/stat", .{pid}) catch continue;
        var stat_buf: [512]u8 = undefined;
        const stat = proc.readFile(io, comm_path, &stat_buf) catch continue;
        const open = std.mem.indexOfScalar(u8, stat, '(') orelse continue;
        const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
        // The kernel keeps 15 bytes of a name. A zombie has locked nothing.
        if (!std.mem.eql(u8, stat[open + 1 .. close], program[0..@min(program.len, 15)])) continue;
        if (close + 2 >= stat.len or stat[close + 2] == 'Z') continue;
        // Readable only for one's own processes.
        const environ_path = std.fmt.bufPrint(&path, "{d}/environ", .{pid}) catch continue;
        const environment = proc.readFileAlloc(io, environ_path, gpa, .limited(1 << 20)) catch continue;
        defer gpa.free(environment);
        if (std.mem.eql(u8, environmentValue(environment, "WAYLAND_DISPLAY"), ownValue("WAYLAND_DISPLAY")) and
            std.mem.eql(u8, environmentValue(environment, "DISPLAY"), ownValue("DISPLAY"))) return true;
    }
    return false;
}

// ---- locking ---------------------------------------------------------------------------

const Job = struct {
    gpa: std.mem.Allocator,
    context: ?*anyopaque,
    done: Done,
    timer: c_uint = 0,
    exited: bool = false,
    reported: bool = false,

    fn report(job: *Job, outcome: Outcome) void {
        if (job.reported) return;
        job.reported = true;
        job.done(job.context, outcome);
    }

    /// The job is needed until the answer is given and the child is reaped.
    fn release(job: *Job) void {
        if (job.reported and job.exited and job.timer == 0) job.gpa.destroy(job);
    }

    fn onExit(pid: glib.Pid, status: c_int, data: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(data.?));
        glib.spawnClosePid(pid);
        job.exited = true;
        if (job.timer != 0) {
            _ = glib.Source.remove(job.timer);
            job.timer = 0;
        }
        if (status == 0) {
            job.report(.locked);
        } else {
            var buf: [96]u8 = undefined;
            const code: u32 = @intCast(status);
            const text = if (code & 0x7f == 0)
                std.fmt.bufPrint(&buf, "the lock command ended with status {d}", .{code >> 8}) catch "the lock command failed"
            else
                std.fmt.bufPrint(&buf, "the lock command was ended by signal {d}", .{code & 0x7f}) catch "the lock command failed";
            job.report(.{ .failed = text });
        }
        job.release();
    }

    fn onSettled(data: ?*anyopaque) callconv(.c) c_int {
        const job: *Job = @ptrCast(@alignCast(data.?));
        job.timer = 0;
        job.report(.locked);
        job.release();
        return 0;
    }
};

/// Starts `command` (a shell command line) as it is. Its messages go where the
/// caller's do, so they are in the session's log.
fn spawnShell(command: [:0]const u8, flags: glib.SpawnFlags, pid: ?*glib.Pid) ?*glib.Error {
    var argv = [_]?[*:0]const u8{ "/bin/sh", "-c", command.ptr, null };
    var err: ?*glib.Error = null;
    if (glib.spawnAsync(null, @ptrCast(&argv), null, flags, null, null, pid, &err) == 0) return err;
    return null;
}

/// Runs the lock command and says through `done`, once, whether the screen is
/// locked. `done` may run before this returns.
pub fn lock(gpa: std.mem.Allocator, command: ?[]const u8, settle_ms: u32, context: ?*anyopaque, done: Done) void {
    const given = command orelse return done(context, .no_locker);
    if (alreadyRunning(gpa, given)) {
        log.info("the screen is already locked", .{});
        return done(context, .locked);
    }
    const flagged = withReadyFlag(gpa, given) catch return done(context, .{ .failed = "out of memory" });
    defer gpa.free(flagged);
    const z = gpa.dupeSentinel(u8, flagged, 0) catch return done(context, .{ .failed = "out of memory" });
    defer gpa.free(z);
    const job = gpa.create(Job) catch return done(context, .{ .failed = "out of memory" });
    job.* = .{ .gpa = gpa, .context = context, .done = done };
    log.info("locking: {s}", .{flagged});
    var pid: glib.Pid = undefined;
    if (spawnShell(z, .{ .do_not_reap_child = true }, &pid)) |err| {
        defer err.free();
        gpa.destroy(job);
        return done(context, .{ .failed = std.mem.span(err.f_message orelse "the lock command could not be started") });
    }
    job.timer = glib.timeoutAdd(settle_ms, Job.onSettled, job);
    _ = glib.childWatchAdd(pid, Job.onExit, job);
}

// ---- what the programs call --------------------------------------------------------------

pub fn lockCommand(gpa: std.mem.Allocator, cfg: *const Config) ?[]u8 {
    return power.resolve(gpa, cfg, "lock-command", power.detectLock);
}

fn tell(outcome: Outcome, consequence: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = switch (outcome) {
        .locked => return,
        .no_locker => std.fmt.bufPrintSentinel(&buf, "No screen locker was found: install swaylock, or set a lock command in Settings > Power & lock. {s}", .{consequence}, 0),
        .failed => |why| std.fmt.bufPrintSentinel(&buf, "The screen could not be locked: {s}. Check the lock command in Settings > Power & lock. {s}", .{ why, consequence }, 0),
    } catch "The screen could not be locked.";
    log.warn("{s}", .{body});
    // Stays until dismissed: nobody may be looking. A test must not reach a real desktop.
    if (!builtin.is_test) notify.sendTimed("Screen not locked", body, "dialog-warning", 0);
}

/// For a suspend that cannot be stopped: says so when the screen stayed open.
pub fn tellAfterSleep(outcome: Outcome) void {
    tell(outcome, "The computer went to sleep unlocked.");
}

fn onLockOnly(_: ?*anyopaque, outcome: Outcome) void {
    tell(outcome, "");
}

/// Locks now. False when there is nothing to lock with (the person is told).
pub fn lockNow(gpa: std.mem.Allocator, cfg: *const Config) bool {
    const command = lockCommand(gpa, cfg);
    defer if (command) |c| gpa.free(c);
    lock(gpa, command, default_settle_ms, null, onLockOnly);
    return command != null;
}

/// What to do when the screen cannot be locked before a sleep.
pub const Unlocked = enum {
    stay_awake,
    /// For a battery about to run out: losing the work is worse.
    sleep_anyway,
};

const Sleep = struct {
    gpa: std.mem.Allocator,
    command: [:0]u8,
    unlocked: Unlocked,
};

/// One sleep at a time: a second request while the screen is locking is the same one.
var sleeping: bool = false;

fn onLockedForSleep(context: ?*anyopaque, outcome: Outcome) void {
    const s: *Sleep = @ptrCast(@alignCast(context.?));
    defer {
        sleeping = false;
        s.gpa.free(s.command);
        s.gpa.destroy(s);
    }
    if (outcome != .locked) {
        if (s.unlocked == .stay_awake) return tell(outcome, "The computer was not put to sleep.");
        tell(outcome, "The computer went to sleep unlocked because the battery was running out.");
    }
    suspendNow(s.command);
}

fn suspendNow(command: [:0]const u8) void {
    log.info("sleeping: {s}", .{command});
    if (spawnShell(command, .{}, null)) |err| {
        log.warn("the sleep command could not be started: {s}", .{err.f_message orelse "unknown error"});
        err.free();
    }
}

/// Runs `sleep_command`, after `lock_command` has locked the screen when
/// `lock_first`. False when it could not even be started.
pub fn sleepWith(gpa: std.mem.Allocator, sleep_command: []const u8, lock_first: bool, lock_command: ?[]const u8, settle_ms: u32, unlocked: Unlocked) bool {
    if (sleeping) return true;
    const z = gpa.dupeSentinel(u8, sleep_command, 0) catch return false;
    if (!lock_first) {
        defer gpa.free(z);
        suspendNow(z);
        return true;
    }
    const s = gpa.create(Sleep) catch {
        gpa.free(z);
        return false;
    };
    s.* = .{ .gpa = gpa, .command = z, .unlocked = unlocked };
    sleeping = true;
    lock(gpa, lock_command, settle_ms, s, onLockedForSleep);
    return true;
}

/// Puts the computer to sleep the way every part of dkde does: locked first,
/// unless `[power] lock-before-sleep` is off. False when there is no sleep command.
pub fn sleep(gpa: std.mem.Allocator, cfg: *const Config, unlocked: Unlocked) bool {
    const command = power.resolve(gpa, cfg, "sleep-command", power.detectSleep) orelse return false;
    defer gpa.free(command);
    const lock_with = lockCommand(gpa, cfg);
    defer if (lock_with) |c| gpa.free(c);
    return sleepWith(gpa, command, cfg.getBool("power", "lock-before-sleep", true), lock_with, default_settle_ms, unlocked);
}

// ---- tests -------------------------------------------------------------------------------

const testing = std.testing;

test "known lockers are asked to return once locked" {
    const gpa = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "swaylock", "swaylock -f" },
        .{ "/usr/bin/swaylock -c 000000", "/usr/bin/swaylock -c 000000 -f" },
        .{ "swaylock --daemonize", "swaylock --daemonize" },
        .{ "swaylock -f", "swaylock -f" },
        .{ "gtklock", "gtklock -d" },
        .{ "waylock", "waylock -fork-on-lock" },
        .{ "i3lock -c 000000", "i3lock -c 000000" },
        // More than one program: left as written.
        .{ "swaylock && echo done", "swaylock && echo done" },
        .{ "my-lock", "my-lock" },
    };
    for (cases) |c| {
        const got = try withReadyFlag(gpa, c[0]);
        defer gpa.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
}

test "which locker a command with quoted arguments runs" {
    try testing.expectEqualStrings("swaylock", leadingProgram("swaylock -i \"$HOME/wall.png\"").?);
    try testing.expectEqualStrings("swaylock", leadingProgram("/usr/bin/swaylock -c '000000'").?);
    try testing.expectEqual(@as(?[]const u8, null), leadingProgram("swaylock && echo done"));
    try testing.expectEqual(@as(?[]const u8, null), leadingProgram("swaylock -i \"$(pick)\""));
    try testing.expectEqual(@as(?[]const u8, null), leadingProgram("\"$LOCKER\" -f"));
}

const Answer = struct {
    outcome: ?std.meta.Tag(Outcome) = null,

    fn done(context: ?*anyopaque, outcome: Outcome) void {
        const self: *Answer = @ptrCast(@alignCast(context.?));
        std.debug.assert(self.outcome == null);
        self.outcome = outcome;
    }
};

fn pump(until_ms: u32, done: *const fn (?*anyopaque) bool, context: ?*anyopaque) void {
    const end = glib.getMonotonicTime() + @as(i64, until_ms) * 1000;
    while (!done(context) and glib.getMonotonicTime() < end) {
        _ = glib.MainContext.iteration(null, 0);
        glib.usleep(5000);
    }
}

fn answered(context: ?*anyopaque) bool {
    const self: *Answer = @ptrCast(@alignCast(context.?));
    return self.outcome != null;
}

test "whether a lock command worked" {
    const cases = [_]struct { command: ?[]const u8, want: std.meta.Tag(Outcome) }{
        .{ .command = "true", .want = .locked },
        .{ .command = "exit 3", .want = .failed },
        .{ .command = "/nonexistent/locker", .want = .failed },
        .{ .command = "kill -TERM $$", .want = .failed },
        // Still running after the wait: it is the lock screen.
        .{ .command = "sleep 1", .want = .locked },
        .{ .command = null, .want = .no_locker },
    };
    for (cases) |c| {
        var answer: Answer = .{};
        lock(testing.allocator, c.command, 300, &answer, Answer.done);
        pump(5000, answered, &answer);
        try testing.expectEqual(@as(?std.meta.Tag(Outcome), c.want), answer.outcome);
        // Let a command that is still running end, so that its job is freed.
        const Never = struct {
            fn done(_: ?*anyopaque) bool {
                return false;
            }
        };
        if (c.command) |command| if (std.mem.eql(u8, command, "sleep 1")) pump(1500, Never.done, null);
    }
}

test "the computer sleeps only once the screen is locked" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    const cases = [_]struct { lock: ?[]const u8, first: bool, unlocked: Unlocked, sleeps: bool, order: []const u8 }{
        // The locker takes a while: the sleep comes after it.
        .{ .lock = "sleep 0.2; echo lock >> {s}/log", .first = true, .unlocked = .stay_awake, .sleeps = true, .order = "lock\nsleep\n" },
        .{ .lock = "exit 1", .first = true, .unlocked = .stay_awake, .sleeps = false, .order = "" },
        .{ .lock = null, .first = true, .unlocked = .stay_awake, .sleeps = false, .order = "" },
        .{ .lock = "exit 1", .first = true, .unlocked = .sleep_anyway, .sleeps = true, .order = "sleep\n" },
        .{ .lock = "exit 1", .first = false, .unlocked = .stay_awake, .sleeps = true, .order = "sleep\n" },
    };
    for (cases) |c| {
        tmp.dir.deleteFile(io, "log") catch {};
        const lock_command = if (c.lock) |l| try std.mem.replaceOwned(u8, gpa, l, "{s}", dir) else null;
        defer if (lock_command) |l| gpa.free(l);
        const sleep_command = try std.fmt.allocPrint(gpa, "echo sleep >> {s}/log", .{dir});
        defer gpa.free(sleep_command);
        try testing.expect(sleepWith(gpa, sleep_command, c.first, lock_command, 2000, c.unlocked));
        const Never = struct {
            fn done(_: ?*anyopaque) bool {
                return false;
            }
        };
        pump(900, Never.done, null);
        var text_buf: [64]u8 = undefined;
        const text = tmp.dir.readFile(io, "log", &text_buf) catch "";
        try testing.expectEqualStrings(c.order, text);
        try testing.expect(!sleeping);
    }
}
