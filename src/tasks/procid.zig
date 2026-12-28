// SPDX-License-Identifier: GPL-2.0-or-later
//! Which process is meant. A number alone is not enough: while a question or
//! the password window is open, the process can end and its number go to
//! another one. A process is its number and the time it started, and that is
//! compared again right before anything is done to it.

const std = @import("std");
const linux = std.os.linux;
const proc = @import("proc.zig");
const fsio = @import("common").fsio;

pub const Id = struct { pid: u32, start: u64 };

fn readStat(pid: u32, buf: []u8) ?proc.Stat {
    var path: [48]u8 = undefined;
    const p = std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}) catch return null;
    const text = std.Io.Dir.cwd().readFile(fsio.io(), p, buf) catch return null;
    return proc.parseStat(text);
}

/// The process with that number now.
pub fn current(pid: u32) ?Id {
    var buf: [1024]u8 = undefined;
    const stat = readStat(pid, &buf) orelse return null;
    return .{ .pid = pid, .start = stat.start_ticks };
}

/// Whether `id` is still running (or not yet collected).
pub fn still(id: Id) bool {
    const now = current(id.pid) orelse return false;
    return now.start == id.start;
}

pub const Sent = enum { ok, gone, denied };

/// Sends `sig` to `id` and to no process that took its number: the signal goes
/// through a handle taken before the start time is compared.
pub fn signal(id: Id, sig: u32) Sent {
    const opened = linux.syscall2(.pidfd_open, id.pid, 0);
    const handle: ?i32 = switch (linux.errno(opened)) {
        .SUCCESS => @intCast(opened),
        // A kernel older than 5.3: compare, then use the number.
        .NOSYS => null,
        else => return .gone,
    };
    defer if (handle) |fd| {
        _ = linux.close(fd);
    };
    if (!still(id)) return .gone;
    const result = if (handle) |fd|
        linux.syscall4(.pidfd_send_signal, @intCast(fd), sig, 0, 0)
    else
        linux.syscall2(.kill, id.pid, sig);
    return switch (linux.errno(result)) {
        .SUCCESS => .ok,
        .PERM => .denied,
        else => .gone,
    };
}

/// Run as root with the process number, its start time, how many thread ids
/// end the command, and the command: it runs only if that process still has
/// that start time, checked after the password has been typed, and only with
/// the thread ids that still belong to the process.
pub const root_script =
    \\now=$(tr '\n' ' ' < "/proc/$1/stat" 2>/dev/null | awk '{ sub(/^.*\) /, ""); print $20 }')
    \\if [ "$now" != "$2" ]; then
    \\    echo "That process has ended; nothing was done." >&2
    \\    exit 3
    \\fi
    \\pid=$1
    \\shift 2
    \\n=$1
    \\shift
    \\keep=$(( $# - n ))
    \\total=$#
    \\i=0
    \\while [ "$i" -lt "$total" ]; do
    \\    a=$1
    \\    shift
    \\    if [ "$i" -lt "$keep" ] || [ -d "/proc/$pid/task/$a" ]; then set -- "$@" "$a"; fi
    \\    i=$(( i + 1 ))
    \\done
    \\if [ "$n" -gt 0 ] && [ "$#" -le "$keep" ]; then
    \\    echo "That process has ended; nothing was done." >&2
    \\    exit 3
    \\fi
    \\exec "$@"
    \\
;

/// `root` and everything it started, as they are now, children before their
/// parents. Empty when `root` has ended. The caller frees it.
pub fn liveTree(gpa: std.mem.Allocator, root: Id) ![]Id {
    const Seen = struct { id: Id, ppid: u32 };
    var all: std.ArrayList(Seen) = .empty;
    defer all.deinit(gpa);
    const io = fsio.io();
    var dir = try std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        var buf: [1024]u8 = undefined;
        const stat = readStat(pid, &buf) orelse continue;
        try all.append(gpa, .{ .id = .{ .pid = pid, .start = stat.start_ticks }, .ppid = @intCast(@max(stat.ppid, 0)) });
    }
    var out: std.ArrayList(Id) = .empty;
    errdefer out.deinit(gpa);
    if (!still(root)) return out.toOwnedSlice(gpa);
    try out.append(gpa, root);
    var i: usize = 0;
    while (i < out.items.len) : (i += 1) {
        for (all.items) |s| {
            // A child starts after its parent: one that did not belongs to an earlier owner of the number.
            if (s.ppid != out.items[i].pid or s.id.start < out.items[i].start) continue;
            for (out.items) |have| {
                if (have.pid == s.id.pid) break;
            } else try out.append(gpa, s.id);
        }
    }
    std.mem.reverse(Id, out.items);
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn sleeper() !std.process.Child {
    return std.process.spawn(testing.io, .{ .argv = &.{ "sleep", "30" } });
}

test "a signal reaches the process meant, never another with its number" {
    var child = try sleeper();
    defer child.kill(testing.io);
    const id = current(@intCast(child.id.?)).?;
    try testing.expect(still(id));
    // The same number, another start time: an earlier owner of it.
    const stale: Id = .{ .pid = id.pid, .start = id.start - 1 };
    try testing.expect(!still(stale));
    try testing.expectEqual(Sent.gone, signal(stale, 9));
    try testing.expect(still(id));
    try testing.expectEqual(Sent.ok, signal(id, 9));
    const term = try child.wait(testing.io);
    try testing.expect(term == .signal);
    try testing.expectEqual(Sent.gone, signal(id, 9));
}

test "the root script runs its command only for the same process" {
    const gpa = testing.allocator;
    var child = try sleeper();
    defer child.kill(testing.io);
    const id = current(@intCast(child.id.?)).?;
    var pid_buf: [16]u8 = undefined;
    var start_buf: [24]u8 = undefined;
    var wrong_buf: [24]u8 = undefined;
    const pid = try std.fmt.bufPrint(&pid_buf, "{d}", .{id.pid});
    const start = try std.fmt.bufPrint(&start_buf, "{d}", .{id.start});
    const wrong = try std.fmt.bufPrint(&wrong_buf, "{d}", .{id.start + 1});
    const cases = [_]struct { start: []const u8, ends: u8, prints: []const u8 }{
        .{ .start = wrong, .ends = 3, .prints = "" },
        .{ .start = start, .ends = 0, .prints = "ran\n" },
    };
    for (cases) |c| {
        const result = try std.process.run(gpa, testing.io, .{ .argv = &.{ "/bin/sh", "-c", root_script, "sh", pid, c.start, "0", "echo", "ran" } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try testing.expectEqual(c.ends, result.term.exited);
        try testing.expectEqualStrings(c.prints, result.stdout);
    }
}

test "the root script drops thread ids that no longer belong to the process" {
    const gpa = testing.allocator;
    var child = try sleeper();
    defer child.kill(testing.io);
    const id = current(@intCast(child.id.?)).?;
    var pid_buf: [16]u8 = undefined;
    var start_buf: [24]u8 = undefined;
    const pid = try std.fmt.bufPrint(&pid_buf, "{d}", .{id.pid});
    const start = try std.fmt.bufPrint(&start_buf, "{d}", .{id.start});
    const cases = [_]struct { ids: []const []const u8, ends: u8, prints: []const u8 }{
        .{ .ids = &.{ "4194999", pid }, .ends = 0, .prints = "x\n" },
        .{ .ids = &.{"4194999"}, .ends = 3, .prints = "" },
    };
    for (cases) |c| {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        var count: [4]u8 = undefined;
        const n = try std.fmt.bufPrint(&count, "{d}", .{c.ids.len});
        try argv.appendSlice(gpa, &.{ "/bin/sh", "-c", root_script, "sh", pid, start, n, "echo", "x" });
        try argv.appendSlice(gpa, c.ids);
        const result = try std.process.run(gpa, testing.io, .{ .argv = argv.items });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try testing.expectEqual(c.ends, result.term.exited);
        // `echo x <ids>`: the surviving id is the process's own number.
        if (c.ends == 0) try testing.expect(std.mem.startsWith(u8, result.stdout, "x ") and std.mem.indexOf(u8, result.stdout, "4194999") == null);
    }
}

test "the root script finds a process whose name holds a newline" {
    const gpa = testing.allocator;
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "/bin/sh", "-c", "printf 'a\\nb) c' > /proc/$$/comm; sleep 30" } });
    defer child.kill(testing.io);
    const pid_n: u32 = @intCast(child.id.?);
    var path: [48]u8 = undefined;
    const stat_path = try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid_n});
    var tries: u16 = 0;
    while (tries < 200) : (tries += 1) {
        var buf: [1024]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(fsio.io(), stat_path, &buf) catch "";
        if (std.mem.indexOf(u8, text, "a\nb) c") != null) break;
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    const id = current(pid_n).?;
    var pid_buf: [16]u8 = undefined;
    var start_buf: [24]u8 = undefined;
    const pid = try std.fmt.bufPrint(&pid_buf, "{d}", .{id.pid});
    const start = try std.fmt.bufPrint(&start_buf, "{d}", .{id.start});
    const result = try std.process.run(gpa, testing.io, .{ .argv = &.{ "/bin/sh", "-c", root_script, "sh", pid, start, "0", "echo", "ran" } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try testing.expectEqual(@as(u8, 0), result.term.exited);
    try testing.expectEqualStrings("ran\n", result.stdout);
}

test "the tree is read as it is now, children first" {
    const gpa = testing.allocator;
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & wait" } });
    defer child.kill(testing.io);
    const id = current(@intCast(child.id.?)).?;
    var tree: []Id = &.{};
    // The shell takes a moment to start its sleep.
    var tries: u8 = 0;
    while (tries < 100) : (tries += 1) {
        gpa.free(tree);
        tree = try liveTree(gpa, id);
        if (tree.len == 2) break;
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    defer gpa.free(tree);
    try testing.expectEqual(@as(usize, 2), tree.len);
    try testing.expectEqual(id.pid, tree[1].pid);
    // The child first, then the shell.
    for (tree) |p| try testing.expectEqual(Sent.ok, signal(p, 9));
    const none = try liveTree(gpa, .{ .pid = id.pid, .start = id.start + 1 });
    defer gpa.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}
