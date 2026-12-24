// SPDX-License-Identifier: GPL-2.0-or-later
//! What Settings > For developers asks for, for the compositor and the X11 window manager (which do not use
//! `common`). The same file and keys that common/log.zig reads: `~/.config/dkde/developer.toml`, [developer]
//! `log-level`, `log-files`. `DKDE_DEBUG` in the environment still forces debug.

const std = @import("std");

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern fn close(fd: c_int) c_int;
extern fn dup2(old: c_int, new: c_int) c_int;
extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern fn rename(from: [*:0]const u8, to: [*:0]const u8) c_int;
extern fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
extern fn getpid() c_int;
extern fn ftruncate(fd: c_int, length: i64) c_int;
extern fn time(t: ?*i64) i64;
const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern fn localtime_r(t: *const i64, out: *Tm) ?*Tm;

/// How large a log may grow before a new one is begun (as common/log.zig).
const rotate_bytes = 4 << 20;

fn now() Tm {
    var seconds: i64 = time(null);
    var tm: Tm = undefined;
    if (localtime_r(&seconds, &tm) == null) tm = std.mem.zeroes(Tm);
    return tm;
}

fn part(value: c_int) u32 {
    return @intCast(@max(value, 0));
}

/// "HH:MM:SS", local time, for the start of a log line.
pub fn stamp(buf: *[8]u8) []const u8 {
    const tm = now();
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ part(tm.hour), part(tm.min), part(tm.sec) }) catch "";
}

fn env(name: [*:0]const u8) []const u8 {
    return if (getenv(name)) |v| std.mem.span(v) else "-";
}

/// Renames `path` to `path.1` when it holds more than `limit` bytes.
fn rotate(path: [:0]const u8, limit: i64) void {
    const fd = open(path.ptr, 0);
    if (fd < 0) return;
    const size = lseek(fd, 0, 2);
    _ = close(fd);
    if (size <= limit) return;
    var buf: [520]u8 = undefined;
    const old = std.fmt.bufPrintSentinel(&buf, "{s}.1", .{path}, 0) catch return;
    _ = rename(path.ptr, old.ptr);
}

/// The log being written, once stderr goes to it.
var log_path: [500]u8 = undefined;
var log_path_len: usize = 0;

/// Keeps the log from growing for as long as the session lasts: past the limit its newest part goes to
/// `path.1` and the file is emptied in place. It is not renamed, because programs started from here write to
/// the same open file (it is in append mode, so they go on at the new end).
pub fn keepSmall() void {
    if (log_path_len == 0) return;
    trim(log_path[0..log_path_len :0], rotate_bytes);
}

fn trim(path: [:0]const u8, limit: i64) void {
    const fd = open(path.ptr, 0o2);
    if (fd < 0) return;
    defer _ = close(fd);
    const size = lseek(fd, 0, 2);
    if (size <= limit) return;
    var buf: [520]u8 = undefined;
    const old = std.fmt.bufPrintSentinel(&buf, "{s}.1", .{path}, 0) catch return;
    const out = open(old.ptr, 0o1 | 0o100 | 0o1000, @as(c_uint, 0o644));
    if (out >= 0) {
        defer _ = close(out);
        _ = lseek(fd, size - limit, 0);
        var block: [16384]u8 = undefined;
        var left = limit;
        while (left > 0) {
            const n = read(fd, &block, @intCast(@min(left, block.len)));
            if (n <= 0 or write(out, &block, @intCast(n)) != n) break;
            left -= n;
        }
    }
    _ = ftruncate(fd, 0);
}

/// What a report needs to make sense of the rest of a run: when it was, and on what.
fn writeContext(fd: c_int, name: []const u8) void {
    const tm = now();
    var uts: std.c.utsname = undefined;
    const have_uts = std.c.uname(&uts) == 0;
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "---- {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} {s}[{d}]: kernel {s}; session {s}, XDG_SEAT={s} XDG_VTNR={s}, WAYLAND_DISPLAY={s} DISPLAY={s}\n", .{
        part(tm.year + 1900),
        part(tm.mon + 1),
        part(tm.mday),
        part(tm.hour),
        part(tm.min),
        name,
        getpid(),
        if (have_uts) std.mem.sliceTo(&uts.release, 0) else "-",
        env("XDG_SESSION_TYPE"),
        env("XDG_SEAT"),
        env("XDG_VTNR"),
        env("WAYLAND_DISPLAY"),
        env("DISPLAY"),
    }) catch return;
    _ = write(fd, line.ptr, line.len);
}

pub const Level = enum { default, err, warn, info, debug };

/// The parts whose detailed messages can be turned on one at a time. common/log.zig has the same list.
pub const Area = enum { pointer, keyboard, windows, compositing, startmenu, login };

pub fn areaBits(list: []const u8) u32 {
    var bits: u32 = 0;
    var it = std.mem.tokenizeAny(u8, list, ", ");
    while (it.next()) |name| if (std.meta.stringToEnum(Area, name)) |a| {
        bits |= @as(u32, 1) << @intFromEnum(a);
    };
    return bits;
}

var areas_now: u32 = 0;
var all_now = false;
var checked: i64 = 0;

/// Whether an area's detail is wanted: its switch, debug level, or DKDE_DEBUG. developer.toml is looked at
/// again every couple of seconds, so a running program follows the switch.
pub fn on(area: Area) bool {
    const t = time(null);
    if (t -% checked >= 2) {
        checked = t;
        const dev = read_file();
        all_now = dev.debug();
        areas_now = if (getenv("DKDE_DEBUG_AREAS")) |v| areaBits(std.mem.span(v)) else dev.areas;
    }
    return all_now or areas_now & (@as(u32, 1) << @intFromEnum(area)) != 0;
}

/// A line in the program's log when the area is on.
pub fn log(area: Area, comptime program: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (!on(area)) return;
    var time_buf: [8]u8 = undefined;
    std.debug.print("{s} " ++ program ++ ": debug({s}): " ++ fmt ++ "\n", .{ stamp(&time_buf), @tagName(area) } ++ args);
}

pub const Developer = struct {
    level: Level = .default,
    files: bool = false,
    areas: u32 = 0,

    pub fn debug(self: Developer) bool {
        return self.level == .debug or getenv("DKDE_DEBUG") != null;
    }
};

pub fn parse(text: []const u8) Developer {
    var out: Developer = .{};
    var in_group = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, line, "[developer]");
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, std.mem.trim(u8, line[eq + 1 ..], " \t"), "\"");
        if (std.mem.eql(u8, key, "log-level")) out.level = std.meta.stringToEnum(Level, if (std.mem.eql(u8, value, "error")) "err" else value) orelse .default;
        if (std.mem.eql(u8, key, "log-files")) out.files = std.mem.eql(u8, value, "true");
        if (std.mem.eql(u8, key, "debug-areas")) out.areas = areaBits(value);
    }
    return out;
}

pub fn read_file() Developer {
    var path_buf: [400]u8 = undefined;
    const path = if (getenv("XDG_CONFIG_HOME")) |c|
        std.fmt.bufPrintSentinel(&path_buf, "{s}/dkde/developer.toml", .{std.mem.span(c)}, 0) catch return .{}
    else if (getenv("HOME")) |h|
        std.fmt.bufPrintSentinel(&path_buf, "{s}/.config/dkde/developer.toml", .{std.mem.span(h)}, 0) catch return .{}
    else
        return .{};
    const fd = open(path, 0);
    if (fd < 0) return .{};
    defer _ = close(fd);
    var text: [2048]u8 = undefined;
    const n = read(fd, &text, text.len);
    if (n <= 0) return .{};
    return parse(text[0..@intCast(n)]);
}

/// Makes the folder `path` and any missing above it: a new account may not have
/// `~/.local` yet.
fn makeFolders(path: []const u8) void {
    var buf: [512]u8 = undefined;
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end < path.len and path[end] != '/') continue;
        const folder = std.fmt.bufPrintSentinel(&buf, "{s}", .{path[0..end]}, 0) catch return;
        _ = mkdir(folder.ptr, 0o755);
    }
}

/// Sends everything the program writes to stderr (log lines, panics, library warnings) to
/// `$XDG_STATE_HOME/dkde/<name>.log` as well, when the settings ask for log files.
pub fn redirectStderr(dev: Developer, name: []const u8) void {
    if (!dev.files) return;
    var state_buf: [300]u8 = undefined;
    const state = if (getenv("XDG_STATE_HOME")) |s| std.mem.span(s) else if (getenv("HOME")) |h| (std.fmt.bufPrint(&state_buf, "{s}/.local/state", .{std.mem.span(h)}) catch return) else return;
    var dir_buf: [400]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}/dkde", .{state}, 0) catch return;
    makeFolders(dir);
    var path_buf: [500]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}.log", .{ dir, name }, 0) catch return;
    rotate(path, rotate_bytes);
    const fd = open(path, 0o1 | 0o100 | 0o2000, @as(c_uint, 0o644));
    if (fd < 0) return;
    writeContext(fd, name);
    @memcpy(log_path[0 .. path.len + 1], path.ptr[0 .. path.len + 1]);
    log_path_len = path.len;
    _ = dup2(fd, 2);
    _ = close(fd);
}

test "developer.toml" {
    const d = parse("[developer]\nlog-level = \"error\"\nlog-files = true\n");
    try std.testing.expectEqual(Level.err, d.level);
    try std.testing.expect(d.files);
    try std.testing.expectEqual(Level.default, parse("").level);
}

test "a log that has grown too large is emptied, its end kept" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "x.log", .data = "old old old NEW" });
    var buf: [200]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/x.log", .{tmp.sub_path}, 0);
    trim(path, 3);
    var got: [32]u8 = undefined;
    try t.expectEqualStrings("", try tmp.dir.readFile(t.io, "x.log", &got));
    try t.expectEqualStrings("NEW", try tmp.dir.readFile(t.io, "x.log.1", &got));
}
