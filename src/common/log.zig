// SPDX-License-Identifier: GPL-2.0-or-later
//! Logging for every dkde program (SPEC.md 6.4). Each program's `main.zig` has
//!
//!     pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };
//!
//! and the level is chosen at run time from the environment:
//!
//!     DKDE_LOG=debug|info|warn|error   default: warn (errors and warnings)
//!     DKDE_LOG_FILE=/path/file.log     also append to this file
//!     DKDE_LOG_FILE=auto               ... to $XDG_STATE_HOME/dkde/<program>.log
//!     DKDE_DEBUG_AREAS=pointer,login   everything from those parts, whatever the level
//!
//! The Developer page of Settings writes the same choices to `developer.toml` ([developer] `log-level`,
//! `log-files`, `glib-debug`), which programs started afterwards read when the environment names none.
//!
//! With a log file, stderr itself is sent to it, so a crash trace and GTK's own warnings are kept too.
//! Every start writes a header there whatever the level (messages of the `startup` scope), saying
//! which version ran, when, and in what kind of session. A file past `rotate_bytes` is renamed to
//! `<name>.log.1`, replacing the older one, at start and every few hundred lines of our own after.
//!
//! Lines go to stderr (which is lost when the session starts a program, hence
//! the file) as "HH:MM:SS level(scope) program[pid]: message". GLib and GTK
//! have their own switch: `G_MESSAGES_DEBUG=all` shows their debug messages.

const std = @import("std");

extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern fn close(fd: c_int) c_int;
extern fn dup2(old: c_int, new: c_int) c_int;
extern fn getpid() c_int;
extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern fn time(t: ?*i64) i64;
extern fn rename(from: [*:0]const u8, to: [*:0]const u8) c_int;
extern fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern fn localtime_r(t: *const i64, out: *Tm) ?*Tm;
extern const program_invocation_short_name: [*:0]const u8;

const Settings = struct {
    level: std.log.Level = .warn,
    /// A descriptor, opened on the first message, or -1 for none, -2 for "not yet tried".
    fd: c_int = -2,
    /// stderr itself goes to the file (a crash trace, GTK's own warnings), so lines are written once, to stderr.
    redirected: bool = false,
};

var settings: Settings = .{};
/// 0: not read, 1: being read by some thread, 2: read. Two threads logging first would open the log twice.
var env_state: std.atomic.Value(u8) = .init(0);
threadlocal var in_init = false;

fn levelFromName(name: []const u8) ?std.log.Level {
    if (std.mem.eql(u8, name, "debug")) return .debug;
    if (std.mem.eql(u8, name, "info")) return .info;
    if (std.mem.eql(u8, name, "warn") or std.mem.eql(u8, name, "warning")) return .warn;
    if (std.mem.eql(u8, name, "error") or std.mem.eql(u8, name, "err")) return .err;
    return null;
}

/// The parts of the desktop whose detailed messages can be turned on one at a time (Settings > For developers;
/// [developer] debug-areas, or DKDE_DEBUG_AREAS). compositor/src/developer.zig has the same list.
pub const Area = enum { pointer, keyboard, windows, compositing, startmenu, login };

/// The area a logging scope belongs to, when it belongs to one.
fn areaOf(comptime scope: []const u8) ?Area {
    if (std.mem.eql(u8, scope, "osk")) return .keyboard;
    if (std.mem.eql(u8, scope, "greeter") or std.mem.eql(u8, scope, "greetersync")) return .login;
    if (std.mem.eql(u8, scope, "taskbar_pins")) return .startmenu;
    return std.meta.stringToEnum(Area, scope);
}

/// "pointer, keyboard" as one bit per area; unknown names are passed over.
pub fn areaBits(list: []const u8) u32 {
    var bits: u32 = 0;
    var it = std.mem.tokenizeAny(u8, list, ", ");
    while (it.next()) |name| if (std.meta.stringToEnum(Area, name)) |a| {
        bits |= @as(u32, 1) << @intFromEnum(a);
    };
    return bits;
}

var areas: std.atomic.Value(u32) = .init(0);
var areas_read: std.atomic.Value(i64) = .init(0);

/// Whether an area is turned on. developer.toml is looked at again every couple of seconds, so a running
/// program follows the switch.
fn areaOn(area: Area) bool {
    const now = time(null);
    if (now -% areas_read.load(.monotonic) >= 2) {
        areas_read.store(now, .monotonic);
        areas.store(if (getenv("DKDE_DEBUG_AREAS")) |v| areaBits(std.mem.span(v)) else readDeveloper().areas, .monotonic);
    }
    return areas.load(.monotonic) & (@as(u32, 1) << @intFromEnum(area)) != 0;
}

/// What developer.toml asks for.
pub const Developer = struct {
    level: ?std.log.Level = null,
    files: bool = false,
    glib_debug: bool = false,
    areas: u32 = 0,
};

/// The line up to a `#` that starts a comment: one inside a quoted string is text.
fn withoutComment(line: []const u8) []const u8 {
    var quoted = false;
    for (line, 0..) |c, i| {
        if (c == '"') quoted = !quoted;
        if (c == '#' and !quoted) return line[0..i];
    }
    return line;
}

/// Reads the `[developer]` keys out of the text of developer.toml. Only what logging needs, so no TOML library.
pub fn parseDeveloper(text: []const u8) Developer {
    var out: Developer = .{};
    var in_group = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, withoutComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, line, "[developer]");
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, std.mem.trim(u8, line[eq + 1 ..], " \t"), "\"");
        if (std.mem.eql(u8, key, "log-level")) out.level = levelFromName(value);
        if (std.mem.eql(u8, key, "log-files")) out.files = std.mem.eql(u8, value, "true");
        if (std.mem.eql(u8, key, "glib-debug")) out.glib_debug = std.mem.eql(u8, value, "true");
        if (std.mem.eql(u8, key, "debug-areas")) out.areas = areaBits(value);
    }
    return out;
}

fn readDeveloper() Developer {
    var path_buf: [400]u8 = undefined;
    const path = if (getenv("XDG_CONFIG_HOME")) |c|
        std.fmt.bufPrintSentinel(&path_buf, "{s}/dkde/developer.toml", .{std.mem.span(c)}, 0) catch return .{}
    else if (getenv("HOME")) |h|
        std.fmt.bufPrintSentinel(&path_buf, "{s}/.config/dkde/developer.toml", .{std.mem.span(h)}, 0) catch return .{}
    else
        return .{};
    const fd = open(path, 0); // O_RDONLY
    if (fd < 0) return .{};
    defer _ = close(fd);
    var text: [2048]u8 = undefined;
    const n = read(fd, &text, text.len);
    if (n <= 0) return .{};
    return parseDeveloper(text[0..@intCast(n)]);
}

/// This program's GTK and GLib debug messages only. The environment variable would be inherited by
/// every program started from here, and GLib prints those messages on stdout: into the lists that
/// dkde reads from `flatpak` and others. Weak, for a program that does not link GLib.
fn showGlibDebug() void {
    const Set = fn ([*]const ?[*:0]const u8) callconv(.c) void;
    // dlsym, not a weak extern: on musl the weak symbol of a program that does not link glib was called
    // through a null pointer (dkde-pointer crashed on its first log line).
    const found = dlsym(null, "g_log_writer_default_set_debug_domains") orelse return;
    const set: *const Set = @ptrCast(found);
    const all = [_]?[*:0]const u8{ "all", null };
    set(&all);
}

/// Reads the settings once; a thread that finds another doing it waits (a message from inside `initOnce`
/// itself goes on with the defaults).
fn ensureInit() void {
    if (env_state.load(.acquire) == 2 or in_init) return;
    if (env_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        in_init = true;
        initOnce();
        in_init = false;
        env_state.store(2, .release);
        return;
    }
    while (env_state.load(.acquire) != 2) std.atomic.spinLoopHint();
}

fn initOnce() void {
    const dev = readDeveloper();
    if (dev.level) |l| settings.level = l;
    if (getenv("DKDE_LOG")) |v| {
        if (levelFromName(std.mem.span(v))) |l| settings.level = l;
    }
    if (dev.glib_debug) showGlibDebug();
    if (getenv("DKDE_LOG_FILE")) |v| {
        settings.fd = openLogFile(std.mem.span(v));
    } else if (dev.files) {
        settings.fd = openLogFile("auto");
    } else settings.fd = -1;
    // With a log file, everything the program prints on stderr goes there too: a crash's stack trace and the
    // toolkit's warnings are what a bug report needs most.
    if (settings.fd >= 0 and dup2(settings.fd, 2) >= 0) settings.redirected = true;
    if (settings.fd >= 0) writeContext(settings.fd);
}

/// Makes the folder `path` and any missing above it: a new account may not have
/// `~/.local` yet.
fn makeFolders(path: []const u8) void {
    var buf: [512]u8 = undefined;
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end < path.len and path[end] != '/') continue;
        const folder = std.fmt.bufPrintSentinel(&buf, "{s}", .{path[0..end]}, 0) catch return;
        _ = mkdir(folder.ptr, if (end >= path.len) 0o700 else 0o755);
    }
}

fn openLogFile(spec: []const u8) c_int {
    var buf: [512]u8 = undefined;
    const path: [:0]const u8 = if (std.mem.eql(u8, spec, "auto")) blk: {
        const state = if (getenv("XDG_STATE_HOME")) |s| std.mem.span(s) else home: {
            const h = if (getenv("HOME")) |h| std.mem.span(h) else return -1;
            break :home std.fmt.bufPrint(buf[256..], "{s}/.local/state", .{h}) catch return -1;
        };
        var dir_buf: [300]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}/dkde", .{state}, 0) catch return -1;
        makeFolders(dir);
        break :blk std.fmt.bufPrintSentinel(&buf, "{s}/{s}.log", .{ dir, std.mem.span(program_invocation_short_name) }, 0) catch return -1;
    } else std.fmt.bufPrintSentinel(&buf, "{s}", .{spec}, 0) catch return -1;
    if (path.len >= log_path.len) return -1;
    @memcpy(log_path[0..path.len], path);
    log_path[path.len] = 0;
    log_path_len = path.len;
    rotate(path, rotate_bytes);
    const fd = appendTo(path);
    // Tighten a log an earlier version or the compositor left readable; not a file the user named.
    if (fd >= 0 and std.mem.eql(u8, spec, "auto")) _ = std.c.fchmod(fd, 0o600);
    return fd;
}

fn appendTo(path: [:0]const u8) c_int {
    // O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC: programs started from here do not get the descriptor.
    return open(path.ptr, 0o1 | 0o100 | 0o2000 | 0o2000000, @as(c_uint, 0o600));
}

/// The open log's path, to begin a new one while running.
var log_path: [512]u8 = undefined;
var log_path_len: usize = 0;
var lines_written: u32 = 0;

/// Begins a new file when the one open as `fd` has grown past `limit`, also for stderr when it is redirected.
fn rotateWhileRunning(fd: c_int, path: [:0]const u8, limit: i64, redirected: bool) void {
    if (lseek(fd, 0, 2) <= limit) return;
    // Does nothing when another copy of the program has already begun a new file; either way reopen.
    rotate(path, limit);
    const new = appendTo(path);
    if (new < 0) return;
    defer _ = close(new);
    // dup2 keeps the descriptors' numbers, so no other thread sees them closed.
    _ = dup2(new, fd);
    _ = fcntl(fd, 2, @as(c_int, 1)); // F_SETFD, FD_CLOEXEC, which dup2 does not copy
    if (redirected) _ = dup2(new, 2);
}

/// How large a log may grow before a new one is begun.
const rotate_bytes = 4 << 20;

/// Renames `path` to `path.1` when it holds more than `limit` bytes.
fn rotate(path: [:0]const u8, limit: i64) void {
    const fd = open(path.ptr, 0); // O_RDONLY
    if (fd < 0) return;
    const size = lseek(fd, 0, 2);
    _ = close(fd);
    if (size <= limit) return;
    var buf: [520]u8 = undefined;
    const old = std.fmt.bufPrintSentinel(&buf, "{s}.1", .{path}, 0) catch return;
    _ = rename(path.ptr, old.ptr);
}

/// The scope whose messages are always written to a log file, whatever the level.
const startup_scope = .startup;

fn env(name: [*:0]const u8) []const u8 {
    return if (getenv(name)) |v| std.mem.span(v) else "-";
}

/// What a report needs to make sense of the rest of a run: when it was, and
/// on what. Written to a log file as soon as it is opened.
fn writeContext(fd: c_int) void {
    var now_s: i64 = time(null);
    var tm: Tm = undefined;
    if (localtime_r(&now_s, &tm) == null) tm = std.mem.zeroes(Tm);
    var uts: std.c.utsname = undefined;
    const have_uts = std.c.uname(&uts) == 0;
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "---- {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} {s}[{d}]: kernel {s}; session {s}, compositor {s}, WAYLAND_DISPLAY={s} DISPLAY={s}; log level {s}\n", .{
        @as(u32, @intCast(@max(tm.year + 1900, 0))),
        @as(u32, @intCast(@max(tm.mon + 1, 0))),
        @as(u32, @intCast(@max(tm.mday, 0))),
        @as(u32, @intCast(@max(tm.hour, 0))),
        @as(u32, @intCast(@max(tm.min, 0))),
        std.mem.span(program_invocation_short_name),
        getpid(),
        if (have_uts) std.mem.sliceTo(&uts.release, 0) else "-",
        env("XDG_SESSION_TYPE"),
        env("DKDE_SESSION_COMPOSITOR"),
        env("WAYLAND_DISPLAY"),
        env("DISPLAY"),
        @tagName(settings.level),
    }) catch return;
    _ = write(fd, line.ptr, line.len);
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    ensureInit();
    // A log file always says what started; a terminal is not told unless asked.
    const header = scope == startup_scope and settings.fd >= 0;
    if (!header and @backingInt(level) > @backingInt(settings.level)) {
        const area = comptime areaOf(@tagName(scope));
        if (area == null or !areaOn(area.?)) return;
    }

    // Local time, as the clock on the desktop shows it.
    const now_s: i64 = time(null);
    var tm: Tm = undefined;
    const have_local = localtime_r(&now_s, &tm) != null;
    var buf: [2048]u8 = undefined;
    const prefix = std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}:{d:0>2} {s}({s}) {s}[{d}]: ", .{
        if (have_local) @as(u32, @intCast(tm.hour)) else @as(u32, @intCast(@divTrunc(@mod(now_s, 86400), 3600))),
        if (have_local) @as(u32, @intCast(tm.min)) else @as(u32, @intCast(@divTrunc(@mod(now_s, 3600), 60))),
        if (have_local) @as(u32, @intCast(tm.sec)) else @as(u32, @intCast(@mod(now_s, 60))),
        level.asText(),
        @tagName(scope),
        std.mem.span(program_invocation_short_name),
        getpid(),
    }) catch return;
    const line = buf[0 .. prefix.len + formatBody(buf[prefix.len..], format, args)];

    std.debug.print("{s}", .{line});
    if (settings.fd >= 0 and !settings.redirected) _ = write(settings.fd, line.ptr, line.len);
    if (settings.fd >= 0 and @atomicRmw(u32, &lines_written, .Add, 1, .monotonic) % 256 == 255)
        rotateWhileRunning(settings.fd, log_path[0..log_path_len :0], rotate_bytes, settings.redirected);
}

/// Writes the message and its newline into `out` and returns how much was
/// written. One too long is cut, and says so; nothing unwritten is counted.
fn formatBody(out: []u8, comptime format: []const u8, args: anytype) usize {
    const cut = "[...]\n";
    var w: std.Io.Writer = .fixed(out[0 .. out.len - cut.len]);
    if (w.print(format ++ "\n", args)) |_| return w.end else |_| {}
    @memcpy(out[w.end..][0..cut.len], cut);
    return w.end + cut.len;
}

test "a long message is cut and nothing unwritten is shown" {
    var out: [32]u8 = @splat('?');
    try std.testing.expectEqualStrings("hi 5\n", out[0..formatBody(&out, "hi {d}", .{5})]);
    @memset(&out, '?');
    const n = formatBody(&out, "path {s}!", .{&@as([80]u8, @splat('x'))});
    try std.testing.expect(std.mem.endsWith(u8, out[0..n], "[...]\n"));
    try std.testing.expect(std.mem.indexOfScalar(u8, out[0..n], '?') == null);
}

/// Whether debug messages are being written.
pub fn wantsDebug() bool {
    ensureInit();
    return settings.level == .debug;
}

/// Closes the log file; programs may call it just before they exit.
pub fn deinit() void {
    if (settings.fd >= 0) _ = close(settings.fd);
    settings.fd = -1;
}

test "developer.toml" {
    const d = parseDeveloper("[other]\nlog-level = \"error\"\n[developer]\nlog-level = \"debug\"\nlog-files = true\nglib-debug = false\n");
    try std.testing.expectEqual(std.log.Level.debug, d.level.?);
    try std.testing.expect(d.files and !d.glib_debug);
    try std.testing.expect(parseDeveloper("").level == null);
}

test "developer.toml accepts comments after headers and values" {
    const a = parseDeveloper("[developer] # logging\nlog-level = \"debug\" # why\nlog-files = true # on\nglib-debug = true#x\n");
    try std.testing.expectEqual(std.log.Level.debug, a.level.?);
    try std.testing.expect(a.files and a.glib_debug);
    // A # inside a quoted value is not a comment, and a commented-out group is not entered.
    const b = parseDeveloper("# [developer]\n[other] # x\nlog-level = \"debug\"\n");
    try std.testing.expect(b.level == null);
}

test "debug areas" {
    try std.testing.expectEqual(@as(u32, 0b11), areaBits("pointer, keyboard,nonsense"));
    try std.testing.expectEqual(areaBits("login"), parseDeveloper("[developer]\ndebug-areas = \"login\"\n").areas);
    try std.testing.expectEqual(Area.keyboard, areaOf("osk").?);
    try std.testing.expect(areaOf("files") == null);
}

test "level names" {
    try std.testing.expectEqual(std.log.Level.debug, levelFromName("debug").?);
    try std.testing.expectEqual(std.log.Level.warn, levelFromName("warning").?);
    try std.testing.expect(levelFromName("loud") == null);
}

test "a log past its limit is set aside, and a small one is not" {
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/dkde-rotate-test-{d}.log", .{getpid()}, 0);
    var old_buf: [100]u8 = undefined;
    const old = try std.fmt.bufPrintSentinel(&old_buf, "{s}.1", .{path}, 0);
    defer _ = std.c.unlink(path.ptr);
    defer _ = std.c.unlink(old.ptr);
    const fd = open(path.ptr, 0o1 | 0o100 | 0o1000, @as(c_uint, 0o600));
    try std.testing.expect(fd >= 0);
    _ = write(fd, "0123456789", 10);
    _ = close(fd);
    rotate(path, 10);
    try std.testing.expect(std.c.access(path.ptr, 0) == 0);
    try std.testing.expect(std.c.access(old.ptr, 0) != 0);
    rotate(path, 9);
    try std.testing.expect(std.c.access(path.ptr, 0) != 0);
    try std.testing.expect(std.c.access(old.ptr, 0) == 0);
}

test "a log that grows past its limit while open is set aside" {
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/dkde-grow-test-{d}.log", .{getpid()}, 0);
    var old_buf: [100]u8 = undefined;
    const old = try std.fmt.bufPrintSentinel(&old_buf, "{s}.1", .{path}, 0);
    defer _ = std.c.unlink(path.ptr);
    defer _ = std.c.unlink(old.ptr);
    const fd = appendTo(path);
    try std.testing.expect(fd >= 0);
    defer _ = close(fd);
    _ = write(fd, "0123456789", 10);
    rotateWhileRunning(fd, path, 10, false);
    try std.testing.expect(std.c.access(old.ptr, 0) != 0);
    rotateWhileRunning(fd, path, 9, false);
    try std.testing.expect(std.c.access(old.ptr, 0) == 0);
    // Writing goes on in the new file.
    _ = write(fd, "x", 1);
    try std.testing.expectEqual(@as(i64, 1), lseek(fd, 0, 2));
}

test "folders are made however many are missing" {
    var path_buf: [128]u8 = undefined;
    const base = try std.fmt.bufPrint(&path_buf, "/tmp/dkde-mkdirs-{d}", .{getpid()});
    var deep_buf: [160]u8 = undefined;
    const deep = try std.fmt.bufPrintSentinel(&deep_buf, "{s}/a/b/c", .{base}, 0);
    makeFolders(deep);
    try std.testing.expect(std.c.access(deep.ptr, 0) == 0);
    var rm_buf: [160]u8 = undefined;
    for ([_][]const u8{ "/a/b/c", "/a/b", "/a", "" }) |tail| {
        const z = try std.fmt.bufPrintSentinel(&rm_buf, "{s}{s}", .{ base, tail }, 0);
        _ = std.c.rmdir(z.ptr);
    }
}
