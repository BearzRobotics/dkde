// SPDX-License-Identifier: GPL-2.0-or-later
//! Running command-line tools without blocking the UI (SPEC.md 5.5). dkde
//! drives hardware through small tools (`nmcli`, `wpctl`, ...), so several
//! components share this runner.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const log = std.log.scoped(.command);

/// Words after one of these are passwords or keys.
const secret_words = [_][]const u8{ "password", "psk", "passphrase", "wifi-sec.psk", "802-11-wireless-security.psk", "802-1x.password", "sae_password", "wep_key0" };
/// Programs whose arguments are not logged beyond the first: they take secrets
/// in positions that cannot be told apart.
const secret_programs = [_][]const u8{ "wpa_cli", "chpasswd", "wpa_passphrase" };

/// `argv` as one line for the log, with anything secret left out. Shell
/// scripts are shortened: their text says little and their arguments may hold
/// anything.
pub fn describeForLog(buf: []u8, argv: []const []const u8) []const u8 {
    if (argv.len == 0) return "";
    var w: std.Io.Writer = .fixed(buf);
    const program = std.fs.path.basename(argv[0]);
    for (secret_programs) |p| if (std.mem.eql(u8, program, p)) {
        w.print("{s} {s} ...", .{ argv[0], if (argv.len > 1) argv[1] else "" }) catch {};
        return w.buffered();
    };
    if ((std.mem.eql(u8, program, "sh") or std.mem.eql(u8, program, "bash")) and argv.len > 2 and std.mem.eql(u8, argv[1], "-c")) {
        const script = argv[2][0..@min(argv[2].len, 60)];
        w.print("{s} -c '{s}{s}' (+{d} arguments)", .{ argv[0], script, if (argv[2].len > 60) "..." else "", argv.len - 3 }) catch {};
        return w.buffered();
    }
    for (argv, 0..) |word, i| {
        if (i > 0) w.writeAll(" ") catch break;
        writeWord(&w, word) catch break;
        for (secret_words) |s| if (std.ascii.eqlIgnoreCase(word, s) and i + 1 < argv.len) {
            w.writeAll(" ***") catch {};
            return w.buffered();
        };
    }
    return w.buffered();
}

/// The secrets of a command: its standard input when that is one short line (a password; a longer text is
/// a file being written), and the words after a secret word or program. At most `max` are put in `out`.
pub fn secretsOf(out: [][]const u8, argv: []const []const u8, input: ?[]const u8) usize {
    var n: usize = 0;
    if (input) |text| {
        const line = std.mem.trimEnd(u8, text, "\r\n");
        if (line.len > 0 and line.len <= 512 and std.mem.findScalar(u8, line, '\n') == null and n < out.len) {
            out[n] = line;
            n += 1;
        }
    }
    if (argv.len > 0) {
        const program = std.fs.path.basename(argv[0]);
        for (secret_programs) |p| if (std.mem.eql(u8, program, p)) {
            for (argv[@min(2, argv.len)..]) |word| if (word.len > 0 and n < out.len) {
                out[n] = word;
                n += 1;
            };
        };
        for (argv[0 .. argv.len - 1], 0..) |word, i| {
            for (secret_words) |sw| if (std.ascii.eqlIgnoreCase(word, sw) and argv[i + 1].len > 0 and n < out.len) {
                out[n] = argv[i + 1];
                n += 1;
            };
        }
    }
    return n;
}

/// Overwrites every occurrence of a secret in `text` with `*`, so that no message, log line or dialog can
/// show a password a command was given and then repeated in an error. Same length, nothing allocated.
pub fn scrubSecrets(text: []u8, secrets: []const []const u8) void {
    for (secrets) |secret| {
        if (secret.len == 0) continue;
        var at: usize = 0;
        while (std.mem.findPos(u8, text, at, secret)) |i| {
            @memset(text[i .. i + secret.len], '*');
            at = i + secret.len;
        }
    }
}

extern "c" fn prctl(option: c_int, ...) c_int;
extern "c" fn setrlimit(resource: c_int, limit: *const extern struct { cur: c_ulong, max: c_ulong }) c_int;

var memory_protected = false;

/// Called when this process is about to hold a password (a sudo password, a new account's, a Wi-Fi key, a login):
/// it may then not be dumped into a core file when it crashes, and another process of the same user may not
/// read its memory with a debugger. Cannot be undone, which is the point. Safe to call again.
pub fn protectMemory() void {
    if (memory_protected) return;
    memory_protected = true;
    _ = prctl(4, @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)); // PR_SET_DUMPABLE = 0
    _ = setrlimit(4, &.{ .cur = 0, .max = 0 }); // RLIMIT_CORE
}

extern fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) ?*anyopaque;
extern fn munmap(addr: *anyopaque, len: usize) c_int;
extern fn mlock(addr: *const anyopaque, len: usize) c_int;
extern fn madvise(addr: *anyopaque, len: usize, advice: c_int) c_int;

/// Room for a password that is kept a while (an unlocked padlock): a page of its own that is locked into
/// memory, so it is never written to swap, and left out of any dump. Not the general-purpose heap, where the
/// bytes sit among other data and can be paged out. `lockedFree` wipes it. If the system refuses the lock
/// (a low limit) the page is still private to the program, only swappable.
pub fn lockedDupe(bytes: []const u8) ![]u8 {
    if (bytes.len == 0 or bytes.len > 4096) return error.OutOfMemory;
    const prot_read_write = 3;
    const map_private_anonymous = 0x22;
    const raw = mmap(null, 4096, prot_read_write, map_private_anonymous, -1, 0) orelse return error.OutOfMemory;
    if (@intFromPtr(raw) == std.math.maxInt(usize)) return error.OutOfMemory; // MAP_FAILED
    _ = mlock(raw, 4096);
    _ = madvise(raw, 4096, 16); // MADV_DONTDUMP
    const page: [*]u8 = @ptrCast(raw);
    @memcpy(page[0..bytes.len], bytes);
    return page[0..bytes.len];
}

/// Wipes and gives back what `lockedDupe` made.
pub fn lockedFree(slice: []u8) void {
    std.crypto.secureZero(u8, slice);
    _ = munmap(@ptrCast(slice.ptr), 4096);
}

test "a kept password lives in a page of its own and is wiped" {
    const kept = try lockedDupe("secret");
    try std.testing.expectEqualStrings("secret", kept);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(kept.ptr) % 4096);
    lockedFree(kept);
}

/// An address may carry a name and password (`smb://who:secret@host`); those
/// are left out, wherever in the word it is.
fn writeWord(w: *std.Io.Writer, word: []const u8) !void {
    const scheme = std.mem.find(u8, word, "://") orelse return w.writeAll(word);
    const start = scheme + 3;
    const end = std.mem.findScalarPos(u8, word, start, '/') orelse word.len;
    const at = std.mem.findScalarLast(u8, word[start..end], '@') orelse return w.writeAll(word);
    try w.writeAll(word[0..start]);
    try w.writeAll("***");
    try w.writeAll(word[start + at ..]);
}

/// What the command that finished last said on standard error (its last line, "Error: " dropped),
/// kept so the callback that runs next can show a person why it failed instead of "it failed".
/// Valid only inside that callback: the next command to finish replaces it.
var last_error_buf: [400:0]u8 = std.mem.zeroes([400:0]u8);
var last_error_len: usize = 0;

/// Why the command whose callback is running failed, or "" when it said nothing.
pub fn lastError() []const u8 {
    return last_error_buf[0..last_error_len];
}

/// `lastError()` for a dialog or label, or `fallback` when the command said nothing.
pub fn lastErrorOr(fallback: [:0]const u8) [:0]const u8 {
    return if (last_error_len == 0) fallback else last_error_buf[0..last_error_len :0];
}

/// `lastError()` as the detail of an error dialog, or none when the command said nothing.
pub fn lastErrorDetail() ?[:0]const u8 {
    return if (last_error_len == 0) null else last_error_buf[0..last_error_len :0];
}

/// "`what`: why it failed" for a label or dialog, built in `buf`; just `what` when the command said
/// nothing (or `buf` is too small).
pub fn explain(buf: []u8, what: [:0]const u8) [:0]const u8 {
    if (last_error_len == 0) return what;
    return std.fmt.bufPrintSentinel(buf, "{s}: {s}", .{ what, lastError() }, 0) catch what;
}

/// "`what`: why" where `why` is what an elevated command said (the `message` of an `elevate` callback, or
/// the `out` of a failed `runCapture`): its last line, without "Error: ". Just `what` when it said nothing.
pub fn explainWith(buf: []u8, what: [:0]const u8, why: []const u8) [:0]const u8 {
    const line = reasonLine(why);
    if (line.len == 0) return what;
    return std.fmt.bufPrintSentinel(buf, "{s}: {s}", .{ what, line }, 0) catch what;
}

/// What an elevated command said, as the detail of an error dialog (built in `buf`); none when it said nothing.
pub fn reasonDetail(buf: []u8, why: []const u8) ?[:0]const u8 {
    const line = reasonLine(why);
    if (line.len == 0) return null;
    return std.fmt.bufPrintSentinel(buf, "{s}", .{line}, 0) catch null;
}

/// The last non-empty line of `text`, without a leading "Error: ".
fn reasonLine(text: []const u8) []const u8 {
    var it = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, text, " \t\r\n"), '\n');
    var line = std.mem.trim(u8, it.next() orelse return "", " \t\r");
    for ([_][]const u8{ "Error: ", "error: " }) |prefix| {
        if (std.mem.startsWith(u8, line, prefix)) line = line[prefix.len..];
    }
    return line;
}

/// Keeps the reason line of `text` for `lastError()`.
fn rememberError(text: []const u8) void {
    last_error_len = 0;
    last_error_buf[0] = 0;
    const line = reasonLine(text);
    const n = @min(line.len, last_error_buf.len);
    @memcpy(last_error_buf[0..n], line[0..n]);
    last_error_buf[n] = 0;
    last_error_len = n;
}

/// Programs that have already been reported as failing, so one that is polled
/// does not fill the log.
var failing: std.StringHashMapUnmanaged(void) = .empty;

fn noteResult(line: []const u8, ok: bool, status: c_int, why: []const u8) void {
    var words = std.mem.splitScalar(u8, line, ' ');
    const program = words.first();
    if (ok) {
        if (failing.fetchRemove(program)) |old| std.heap.c_allocator.free(old.key);
        return;
    }
    if (failing.contains(program)) return log.debug("failed again ({d}): {s}{s}{s}", .{ status, line, if (why.len > 0) ": " else "", why });
    log.warn("failed ({d}): {s}{s}{s}", .{ status, line, if (why.len > 0) ": " else "", why });
    const key = std.heap.c_allocator.dupe(u8, program) catch return;
    failing.put(std.heap.c_allocator, key, {}) catch std.heap.c_allocator.free(key);
}

pub fn hasProgram(name: [:0]const u8) bool {
    const found = glib.findProgramInPath(name) orelse return false;
    glib.free(found);
    return true;
}

/// Lets a page's callbacks outlive the page safely: commands finish after the
/// user may have closed the window. The state frees itself once the page is
/// gone and nothing is pending.
pub fn Guard(comptime Page: type) type {
    return struct {
        page: *Page,
        pending: u32 = 0,
        dead: bool = false,

        const Self = @This();

        pub fn create(page: *Page) *Self {
            const g = std.heap.c_allocator.create(Self) catch @panic("OOM");
            g.* = .{ .page = page };
            return g;
        }

        /// For something else that keeps the guard to ask `dead` later: it is
        /// not freed before the matching `release`.
        pub fn hold(self: *Self) void {
            self.pending += 1;
        }

        pub fn release(self: *Self) void {
            self.pending -= 1;
            if (self.dead and self.pending == 0) std.heap.c_allocator.destroy(self);
        }

        /// Call from the page's destroy handler.
        pub fn kill(self: *Self) void {
            self.dead = true;
            if (self.pending == 0) std.heap.c_allocator.destroy(self);
        }
    };
}

const Run = struct {
    /// Adapts the page's own callback type; `target` is that callback.
    callback: *const fn (*anyopaque, *const anyopaque, bool, []const u8) void,
    target: *const anyopaque,
    data: *anyopaque,
    alive: *bool,
    release: *const fn (*anyopaque) void,
    /// The command as the log names it.
    line: []u8,
    /// Copies of what must not be shown if the command repeats it; wiped after use.
    secrets: [][]u8 = &.{},
};

/// Runs `argv` and calls `callback(guard.page, ok, stdout)` when it ends; `ok`
/// is false if it could not start or exited non-zero. The callback is skipped
/// if the page was destroyed meanwhile.
pub fn run(
    comptime Page: type,
    guard: *Guard(Page),
    argv: []const []const u8,
    callback: *const fn (*Page, bool, []const u8) void,
) void {
    runInput(Page, guard, argv, null, callback);
}

/// Like `run`, with `input` written to the program's standard input (for a
/// secret that must not appear in the process list).
pub fn runInput(
    comptime Page: type,
    guard: *Guard(Page),
    argv: []const []const u8,
    input: ?[]const u8,
    callback: *const fn (*Page, bool, []const u8) void,
) void {
    const a = std.heap.c_allocator;
    const G = Guard(Page);
    const Thunk = struct {
        fn call(raw: *anyopaque, target: *const anyopaque, ok: bool, out: []const u8) void {
            const g: *G = @ptrCast(@alignCast(raw));
            const f: *const fn (*Page, bool, []const u8) void = @ptrCast(@alignCast(target));
            f(g.page, ok, out);
        }
        fn release(raw: *anyopaque) void {
            const g: *G = @ptrCast(@alignCast(raw));
            g.pending -= 1;
            if (g.dead and g.pending == 0) std.heap.c_allocator.destroy(g);
        }
        fn dead(raw: *anyopaque) *bool {
            const g: *G = @ptrCast(@alignCast(raw));
            return &g.dead;
        }
    };
    const z = a.alloc(?[*:0]u8, argv.len + 1) catch return;
    defer a.free(z);
    var made: usize = 0;
    defer for (z[0..made]) |p| a.free(std.mem.span(p.?));
    for (argv, 0..) |arg, i| {
        z[i] = (a.dupeSentinel(u8, arg, 0) catch return).ptr;
        made += 1;
    }
    z[argv.len] = null;

    var line_buf: [400]u8 = undefined;
    const line = describeForLog(&line_buf, argv);
    log.debug("run: {s}", .{line});
    // Its error output is read with the rest (see `lastError`); debug logging keeps all of it.
    var err: ?*glib.Error = null;
    // What the program prints is read as data: GLib debug messages the user asked for must not be in it.
    const launcher = gio.SubprocessLauncher.new(.{ .stdout_pipe = true, .stderr_pipe = true, .stdin_pipe = input != null });
    defer launcher.as(gobject.Object).unref();
    launcher.unsetenv("G_MESSAGES_DEBUG");
    const proc = launcher.spawnv(@ptrCast(z.ptr), &err) orelse {
        log.warn("could not start: {s}: {s}", .{ line, if (err) |e| std.mem.span(e.f_message orelse "?") else "?" });
        if (err) |e| e.free();
        callback(guard.page, false, "");
        return;
    };
    const job = a.create(Run) catch {
        // No room to track it: stop the program, release it, and say that it failed.
        proc.forceExit();
        proc.as(gobject.Object).unref();
        if (!guard.dead) callback(guard.page, false, "");
        return;
    };
    job.* = .{ .callback = Thunk.call, .target = @ptrCast(callback), .data = guard, .alive = Thunk.dead(guard), .release = Thunk.release, .line = a.dupe(u8, line) catch &.{} };
    var found: [8][]const u8 = undefined;
    const count = secretsOf(&found, argv, input);
    if (count > 0) if (a.alloc([]u8, count)) |copies| {
        var kept: usize = 0;
        for (found[0..count]) |word| {
            copies[kept] = a.dupe(u8, word) catch continue;
            kept += 1;
        }
        job.secrets = copies[0..kept];
    } else |_| {};
    guard.pending += 1;
    // The bytes GIO writes are the buffer itself, not a copy: g_bytes_new would leave a copy of a password in the
    // GLib heap. The buffer is wiped and freed when the last reference to the Bytes goes.
    var stdin_bytes: ?*glib.Bytes = null;
    if (input) |text| if (a.alloc(u8, text.len + 1)) |buf| {
        @memcpy(buf[0..text.len], text);
        buf[text.len] = 0;
        if (a.create(WipeOnFree)) |wipe| {
            wipe.* = .{ .buf = buf };
            stdin_bytes = glib.Bytes.newWithFreeFunc(buf.ptr, text.len, wipeOnFree, wipe);
        } else |_| {
            std.crypto.secureZero(u8, buf);
            a.free(buf);
        }
    } else |_| {};
    // Bytes, not text: one byte that is not UTF-8 would fail the whole call and lose all of the output.
    proc.communicateAsync(stdin_bytes, null, &onDone, job);
    if (stdin_bytes) |bytes| bytes.unref();
}

const WipeOnFree = struct { buf: []u8 };

/// The free function of the Bytes that carry input to a program.
fn wipeOnFree(data: ?*anyopaque) callconv(.c) void {
    const wipe: *WipeOnFree = @ptrCast(@alignCast(data.?));
    std.crypto.secureZero(u8, wipe.buf);
    std.heap.c_allocator.free(wipe.buf);
    std.heap.c_allocator.destroy(wipe);
}

/// What a program printed, as text: a byte that is not valid UTF-8 (or a NUL) becomes '?'. From the C
/// allocator.
fn asText(bytes: []const u8) std.mem.Allocator.Error![:0]u8 {
    const out = try std.heap.c_allocator.dupeSentinel(u8, bytes, 0);
    var i: usize = 0;
    while (i < out.len) {
        const n: usize = std.unicode.utf8ByteSequenceLength(out[i]) catch 0;
        if (n > 0 and out[i] != 0 and i + n <= out.len and std.unicode.utf8ValidateSlice(out[i .. i + n])) {
            i += n;
        } else {
            out[i] = '?';
            i += 1;
        }
    }
    return out;
}

fn textOf(bytes: ?*glib.Bytes) ?[:0]u8 {
    const b = bytes orelse return null;
    var len: usize = 0;
    const data: ?[*]const u8 = @ptrCast(b.getData(&len));
    return asText(if (data) |d| d[0..len] else "") catch null;
}

test "one bad byte does not lose a program's output" {
    const got = try asText("ok \xe9 x\x00y \xc3\xa9");
    defer std.heap.c_allocator.free(got);
    try std.testing.expectEqualStrings("ok ? x?y \u{e9}", got);
}

fn onDone(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const job: *Run = @ptrCast(@alignCast(data.?));
    const proc: *gio.Subprocess = @ptrCast(@alignCast(source.?));
    defer {
        proc.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(job);
    }
    var out_bytes: ?*glib.Bytes = null;
    var err_bytes: ?*glib.Bytes = null;
    var err: ?*glib.Error = null;
    const finished = proc.communicateFinish(result, @ptrCast(&out_bytes), @ptrCast(&err_bytes), &err) != 0;
    defer if (out_bytes) |b| b.unref();
    defer if (err_bytes) |b| b.unref();
    const err_text = textOf(err_bytes);
    defer if (err_text) |e| std.heap.c_allocator.free(e);
    if (err) |e| e.free();
    defer {
        for (job.secrets) |word| {
            std.crypto.secureZero(u8, word);
            std.heap.c_allocator.free(word);
        }
        if (job.secrets.len > 0) std.heap.c_allocator.free(job.secrets);
    }
    // A command that was given a password may print it back in an error: nothing downstream sees it.
    const said: []const u8 = if (err_text) |e| e else "";
    if (err_text) |e| scrubSecrets(e, job.secrets);
    rememberError(said);
    if (said.len > 0) log.debug("stderr of {s}: {s}", .{ job.line, std.mem.trim(u8, said, " \r\n") });
    const out: ?[:0]u8 = if (finished) textOf(out_bytes) else null;
    defer if (out) |o| std.heap.c_allocator.free(o);
    if (out) |o| scrubSecrets(o, job.secrets);
    const exited = finished and proc.getIfExited() != 0;
    const ok = exited and proc.getExitStatus() == 0;
    noteResult(job.line, ok, if (exited) proc.getExitStatus() else -1, lastError());
    std.heap.c_allocator.free(job.line);
    const dead = job.alive.*;
    const text: []const u8 = if (out) |o| o else "";
    if (!dead) job.callback(job.data, job.target, ok, text);
    job.release(job.data);
}

test "passwords are left out of the log" {
    var buf: [400]u8 = undefined;
    try std.testing.expectEqualStrings("nmcli device wifi connect Home password ***", describeForLog(&buf, &.{ "nmcli", "device", "wifi", "connect", "Home", "password", "hunter2" }));
    try std.testing.expectEqualStrings("/sbin/wpa_cli -i ...", describeForLog(&buf, &.{ "/sbin/wpa_cli", "-i", "wlan0", "set_network", "0", "psk", "hunter2" }));
    const script = describeForLog(&buf, &.{ "sh", "-c", "echo \"$1\" | chpasswd", "sh", "hunter2" });
    try std.testing.expect(std.mem.indexOf(u8, script, "hunter2") == null);
    try std.testing.expectEqualStrings("lsblk -J", describeForLog(&buf, &.{ "lsblk", "-J" }));
    try std.testing.expectEqualStrings("lpadmin -v smb://***@server/queue", describeForLog(&buf, &.{ "lpadmin", "-v", "smb://who:p@ss@server/queue" }));
    try std.testing.expectEqualStrings("open https://host/a@b", describeForLog(&buf, &.{ "open", "https://host/a@b" }));
}

test "a password a command repeats is never shown" {
    var found: [8][]const u8 = undefined;
    const n = secretsOf(&found, &.{ "nmcli", "device", "wifi", "connect", "Home", "password", "hunter2" }, "sw0rdfish\n");
    try std.testing.expectEqual(@as(usize, 2), n);
    var text = "Error: bad password sw0rdfish for hunter2 (hunter2)".*;
    scrubSecrets(&text, found[0..n]);
    try std.testing.expect(std.mem.find(u8, &text, "sw0rdfish") == null);
    try std.testing.expect(std.mem.find(u8, &text, "hunter2") == null);
    try std.testing.expectEqualStrings("Error: bad password ********* for ******* (*******)", &text);
    // A file written through stdin is not a secret.
    try std.testing.expectEqual(@as(usize, 0), secretsOf(&found, &.{"tee"}, "line one\nline two\n"));
    try std.testing.expectEqual(@as(usize, 1), secretsOf(&found, &.{ "chpasswd", "-e", "x" }, null));
    try std.testing.expectEqual(@as(usize, 0), secretsOf(&found, &.{}, null));
}

test "a process that holds a password cannot be dumped" {
    protectMemory();
    protectMemory();
    try std.testing.expectEqual(@as(c_int, 0), prctl(3, @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0))); // PR_GET_DUMPABLE
}

test "the reason a command failed is the last line it said, without Error:" {
    rememberError("warning: scanning is slow\nError: Not authorized to control networking.\n");
    try std.testing.expectEqualStrings("Not authorized to control networking.", lastError());
    var buf: [100]u8 = undefined;
    try std.testing.expectEqualStrings("Could not connect: Not authorized to control networking.", explain(&buf, "Could not connect"));
    rememberError("  \n");
    try std.testing.expectEqualStrings("", lastError());
    try std.testing.expectEqualStrings("Could not connect", explain(&buf, "Could not connect"));
    try std.testing.expect(lastErrorDetail() == null);
    try std.testing.expectEqualStrings("Could not read: sudo: a password is required", explainWith(&buf, "Could not read", "x\nError: sudo: a password is required\n"));
    try std.testing.expectEqualStrings("Could not read", explainWith(&buf, "Could not read", " \n"));
    try std.testing.expectEqualStrings("sudo: no tty", reasonDetail(&buf, "Error: sudo: no tty\n").?);
    try std.testing.expect(reasonDetail(&buf, "") == null);
}

test "a command's output arrives, bad bytes and all, and its input is passed on" {
    const Page = struct {
        done: bool = false,
        ok: bool = false,
        got: [32]u8 = undefined,
        len: usize = 0,

        fn finished(self: *@This(), ok: bool, out: []const u8) void {
            self.done = true;
            self.ok = ok;
            self.len = @min(out.len, self.got.len);
            @memcpy(self.got[0..self.len], out[0..self.len]);
        }
    };
    var page: Page = .{};
    const guard = Guard(Page).create(&page);
    defer guard.kill();
    runInput(Page, guard, &.{ "sh", "-c", "cat; printf ' \\351'" }, "hi\nho", Page.finished);
    while (!page.done) _ = glib.MainContext.default().iteration(1);
    try std.testing.expect(page.ok);
    // Two lines: a single one is taken for a password and starred out.
    try std.testing.expectEqualStrings("hi\nho ?", page.got[0..page.len]);
}
