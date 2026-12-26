// SPDX-License-Identifier: GPL-2.0-or-later
//! Pseudo-terminal plumbing (SPEC.md 5.3): `openpty`, a child started on the
//! slave side, non-blocking reads and writes, and `TIOCSWINSZ` for resize.
//! `openpty` and the spawn path exist in both glibc and musl.

const std = @import("std");
const glib = @import("glib2");

const log = std.log.scoped(.pty);

const Winsize = extern struct { ws_row: u16, ws_col: u16, ws_xpixel: u16, ws_ypixel: u16 };

extern fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const Winsize) c_int;
extern fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern fn setsid() c_int;
extern fn signal(sig: c_int, handler: ?*const anyopaque) ?*const anyopaque;
extern fn sigemptyset(set: *anyopaque) c_int;
extern fn sigprocmask(how: c_int, set: *const anyopaque, old: ?*anyopaque) c_int;

/// The signals as a program expects to find them: not ignored, none blocked.
fn ordinarySignals() void {
    // HUP, INT, QUIT, PIPE, TERM, CHLD, TSTP, TTIN, TTOU; SIG_DFL is null.
    for ([_]c_int{ 1, 2, 3, 13, 15, 17, 20, 21, 22 }) |sig| _ = signal(sig, null);
    var none: [16]u64 = undefined;
    _ = sigemptyset(&none);
    _ = sigprocmask(2, &none, null);
}
extern fn dup2(old: c_int, new: c_int) c_int;
extern fn close(fd: c_int) c_int;
extern fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern fn __errno_location() *c_int;

const TIOCSWINSZ: c_ulong = 0x5414;
const TIOCSCTTY: c_ulong = 0x540E;
const F_GETFL = 3;
const F_SETFL = 4;
const F_SETFD = 2;
const FD_CLOEXEC = 1;
const O_NONBLOCK = 0o4000;
const EAGAIN = 11;
const EINTR = 4;

/// The outbox cap, as a function of what is waiting and what is to be added.
fn fitsOutbox(waiting: usize, len: usize) bool {
    return waiting + len <= Pty.most_waiting;
}

test "a message that would overflow the outbox is refused whole" {
    try std.testing.expect(fitsOutbox(0, 4 << 20));
    try std.testing.expect(!fitsOutbox(0, (4 << 20) + 1));
    try std.testing.expect(!fitsOutbox(1, 4 << 20));
}

/// Bytes waiting for the child to take them. The front moves by a head index, not by moving the rest down for
/// every write (a large paste to a slow reader was quadratic).
const Outbox = struct {
    bytes: std.ArrayList(u8) = .empty,
    head: usize = 0,

    fn pending(self: *const Outbox) []const u8 {
        return self.bytes.items[self.head..];
    }

    fn consume(self: *Outbox, n: usize) void {
        self.head += n;
        if (self.head >= self.bytes.items.len) self.clear();
    }

    /// Empty, and what was queued (maybe a pasted password) wiped.
    fn clear(self: *Outbox) void {
        // In this order: clearing a list fills what it held with a marker in safe builds.
        self.bytes.clearRetainingCapacity();
        std.crypto.secureZero(u8, self.bytes.allocatedSlice());
        self.head = 0;
    }

    fn deinit(self: *Outbox, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.bytes.allocatedSlice());
        self.bytes.deinit(gpa);
    }
};

test "the outbox hands out what is left, and wipes itself when empty" {
    const gpa = std.testing.allocator;
    var o: Outbox = .{};
    defer o.deinit(gpa);
    try o.bytes.appendSlice(gpa, "hunter2 and more");
    o.consume(8);
    try std.testing.expectEqualStrings("and more", o.pending());
    o.consume(8);
    try std.testing.expectEqual(@as(usize, 0), o.pending().len);
    try std.testing.expectEqual(@as(usize, 0), o.head);
    for (o.bytes.allocatedSlice()) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

pub const Pty = struct {
    allocator: std.mem.Allocator,
    master: c_int,
    pid: glib.Pid = 0,
    /// Bytes waiting for the child to accept them.
    outbox: Outbox = .{},
    /// The watch that waits for the child to take more (only while bytes are queued).
    out_watch: c_uint = 0,

    pub const Size = struct { cols: u16, rows: u16, cell_w: u16 = 0, cell_h: u16 = 0 };

    pub const SpawnOptions = struct {
        /// argv; the first element is searched for in PATH.
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
        /// Extra environment, each "NAME=value".
        env: []const []const u8 = &.{},
        size: Size,
    };

    pub fn spawn(allocator: std.mem.Allocator, opts: SpawnOptions) !*Pty {
        var master: c_int = undefined;
        var slave: c_int = undefined;
        const ws = winsize(opts.size);
        if (openpty(&master, &slave, null, null, &ws) != 0) return error.OpenPtyFailed;
        errdefer _ = close(master);
        defer _ = close(slave);

        // The child must not inherit the master; reads must not block the UI.
        _ = fcntl(master, F_SETFD, @as(c_int, FD_CLOEXEC));
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | @as(c_int, O_NONBLOCK));

        const argv = try allocator.alloc(?[*:0]u8, opts.argv.len + 1);
        defer allocator.free(argv);
        var made: usize = 0;
        defer for (argv[0..made]) |a| allocator.free(std.mem.span(a.?));
        for (opts.argv, 0..) |arg, i| {
            argv[i] = (try allocator.dupeSentinel(u8, arg, 0)).ptr;
            made += 1;
        }
        argv[opts.argv.len] = null;

        var envp = glib.getEnviron();
        envp = glib.environSetenv(envp, "TERM", "xterm-256color", 1);
        envp = glib.environSetenv(envp, "COLORTERM", "truecolor", 1);
        defer glib.strfreev(envp);
        for (opts.env) |entry| {
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
            if (eq == 0) continue;
            const name = try allocator.dupeSentinel(u8, entry[0..eq], 0);
            defer allocator.free(name);
            const value = try allocator.dupeSentinel(u8, entry[eq + 1 ..], 0);
            defer allocator.free(value);
            envp = glib.environSetenv(envp, name, value, 1);
        }

        const cwd_z: ?[:0]u8 = if (opts.cwd) |c| try allocator.dupeSentinel(u8, c, 0) else null;
        defer if (cwd_z) |c| allocator.free(c);

        const self = try allocator.create(Pty);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .master = master };

        var err: ?*glib.Error = null;
        var slave_fd = slave;
        if (glib.spawnAsync(
            if (cwd_z) |c| c.ptr else null,
            @ptrCast(argv.ptr),
            envp,
            // Without "leave descriptors open", everything but the three the
            // terminal gives the shell is closed in it: whatever this program,
            // or what started it, has open is not the shell's to have.
            .{ .search_path = true, .do_not_reap_child = true },
            childSetup,
            &slave_fd,
            &self.pid,
            &err,
        ) == 0) {
            if (err) |e| {
                log.err("cannot start {s}: {s}", .{ opts.argv[0], e.f_message orelse "unknown error" });
                e.free();
            }
            return error.SpawnFailed;
        }
        return self;
    }

    /// Runs in the child between fork and exec: become the session leader
    /// with the slave as controlling terminal and stdio.
    fn childSetup(data: ?*anyopaque) callconv(.c) void {
        const slave: *c_int = @ptrCast(@alignCast(data.?));
        // A shell passes ignored signals on to what it runs: whatever started
        // this terminal, Ctrl+C and the rest must work in it.
        ordinarySignals();
        _ = setsid();
        _ = ioctl(slave.*, TIOCSCTTY, @as(c_int, 0));
        _ = dup2(slave.*, 0);
        _ = dup2(slave.*, 1);
        _ = dup2(slave.*, 2);
        if (slave.* > 2) _ = close(slave.*);
    }

    pub fn deinit(self: *Pty) void {
        if (self.out_watch != 0) _ = glib.Source.remove(self.out_watch);
        _ = close(self.master);
        if (self.pid != 0) glib.spawnClosePid(self.pid);
        self.outbox.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn resize(self: *Pty, size: Size) void {
        const ws = winsize(size);
        _ = ioctl(self.master, TIOCSWINSZ, &ws);
    }

    pub const ReadResult = union(enum) { data: usize, would_block, closed };

    /// Reads whatever is available into `buf`.
    pub fn readSome(self: *Pty, buf: []u8) ReadResult {
        while (true) {
            const n = read(self.master, buf.ptr, buf.len);
            if (n > 0) return .{ .data = @intCast(n) };
            if (n == 0) return .closed;
            switch (__errno_location().*) {
                EINTR => continue,
                EAGAIN => return .would_block,
                else => return .closed, // EIO when the child side closes
            }
        }
    }

    const most_waiting = 4 << 20;

    /// Would `len` more bytes be queued rather than dropped? (A caller sending one message in several
    /// parts asks first, so it never sends half of it.)
    pub fn canQueue(self: *const Pty, len: usize) bool {
        return fitsOutbox(self.outbox.pending().len, len);
    }

    /// Sends bytes to the child, queueing what it will not take yet.
    pub fn send(self: *Pty, bytes: []const u8) void {
        if (bytes.len == 0) return;
        var rest = bytes;
        if (self.outbox.pending().len == 0) {
            while (rest.len > 0) {
                const n = write(self.master, rest.ptr, rest.len);
                if (n > 0) {
                    rest = rest[@intCast(n)..];
                    continue;
                }
                if (n < 0 and __errno_location().* == EINTR) continue;
                break;
            }
        }
        if (rest.len == 0) return;
        // A program that asks questions and never reads the answers would
        // otherwise have them kept without end.
        if (!fitsOutbox(self.outbox.pending().len, rest.len)) return;
        self.outbox.bytes.appendSlice(self.allocator, rest) catch return;
        if (self.out_watch == 0) {
            // Woken when the child can take more, not on a timer.
            const channel = glib.IOChannel.unixNew(self.master);
            defer channel.unref();
            self.out_watch = glib.ioAddWatch(channel, .{ .out = true, .err = true, .hup = true }, onWritable, self);
        }
    }

    fn onWritable(_: *glib.IOChannel, _: glib.IOCondition, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Pty = @ptrCast(@alignCast(data.?));
        while (self.outbox.pending().len > 0) {
            const p = self.outbox.pending();
            const n = write(self.master, p.ptr, p.len);
            if (n > 0) {
                self.outbox.consume(@intCast(n));
                continue;
            }
            if (n < 0 and __errno_location().* == EINTR) continue;
            // Anything but "not just now" will not get better.
            if (n < 0 and __errno_location().* != EAGAIN) self.outbox.clear();
            break;
        }
        if (self.outbox.pending().len == 0) {
            self.out_watch = 0;
            return 0; // done
        }
        return 1; // wait for the next time it can take more
    }
};

fn winsize(size: Pty.Size) Winsize {
    // Saturating: a very wide grid of large cells must not overflow the 16 bits the kernel keeps.
    return .{ .ws_row = size.rows, .ws_col = size.cols, .ws_xpixel = size.cols *| size.cell_w, .ws_ypixel = size.rows *| size.cell_h };
}

test "the window size in pixels saturates instead of overflowing" {
    const ws = winsize(.{ .cols = 1000, .rows = 24, .cell_w = 100, .cell_h = 20 });
    try std.testing.expectEqual(@as(u16, 65535), ws.ws_xpixel);
    try std.testing.expectEqual(@as(u16, 480), ws.ws_ypixel);
    try std.testing.expectEqual(@as(u16, 1000), ws.ws_col);
}

/// Reads from the pty until the child closes it or `needle` appears.
fn collect(pty: *Pty, out: *std.ArrayList(u8), needle: []const u8) !void {
    var buf: [256]u8 = undefined;
    var tries: usize = 0;
    while (tries < 400) : (tries += 1) {
        switch (pty.readSome(&buf)) {
            .data => |n| {
                try out.appendSlice(std.testing.allocator, buf[0..n]);
                if (std.mem.indexOf(u8, out.items, needle) != null) return;
            },
            .closed => return,
            .would_block => {
                const ts: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
                _ = std.c.nanosleep(&ts, null);
            },
        }
    }
}

test "a child sees the pty as its terminal, at the requested size" {
    const a = std.testing.allocator;
    const pty = try Pty.spawn(a, .{
        .argv = &.{ "/bin/sh", "-c", "stty size; echo term=$TERM; tty" },
        .size = .{ .cols = 100, .rows = 30 },
    });
    defer pty.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try collect(pty, &out, "/dev/pts");

    try std.testing.expect(std.mem.indexOf(u8, out.items, "30 100") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "term=xterm-256color") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "/dev/pts/") != null);
}

test "a child gets no other open files of the terminal's" {
    const a = std.testing.allocator;
    // Opened without close-on-exec, as something else's descriptor might be.
    const stray = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
    try std.testing.expect(stray >= 0);
    defer _ = std.c.close(stray);
    var script: [200]u8 = undefined;
    const check = try std.fmt.bufPrint(&script, "if [ -e /proc/$$/fd/{d} ]; then echo leaked; else echo closed; fi; echo done-here", .{stray});
    const pty = try Pty.spawn(a, .{ .argv = &.{ "/bin/sh", "-c", check }, .size = .{ .cols = 80, .rows = 24 } });
    defer pty.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try collect(pty, &out, "done-here\r");
    try std.testing.expect(std.mem.indexOf(u8, out.items, "closed") != null);
}

test "input sent to the pty reaches the child" {
    const a = std.testing.allocator;
    const pty = try Pty.spawn(a, .{
        .argv = &.{ "/bin/sh", "-c", "read line; echo got:$line" },
        .size = .{ .cols = 80, .rows = 24 },
    });
    defer pty.deinit();
    pty.send("hello\n");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try collect(pty, &out, "got:hello");
    try std.testing.expect(std.mem.indexOf(u8, out.items, "got:hello") != null);
}
