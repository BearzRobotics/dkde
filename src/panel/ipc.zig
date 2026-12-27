// SPDX-License-Identifier: GPL-2.0-or-later
//! Panel IPC (SPEC.md 4.1): a Unix socket at `$XDG_RUNTIME_DIR/dkde/panel.sock`
//! speaking one line of text per command. The reply is one line too.

const std = @import("std");
const gio = @import("gio2");
const giounix = @import("giounix2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const log = std.log.scoped(.ipc);

pub const Handler = *const fn (data: *anyopaque, command: []const u8) []const u8;

fn socketPath(allocator: std.mem.Allocator) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, "{s}/dkde/panel.sock", .{std.mem.span(glib.getUserRuntimeDir())}, 0);
}

pub const Server = struct {
    allocator: std.mem.Allocator,
    listener: *gio.SocketListener,
    path: [:0]u8,
    handler: Handler,
    data: *anyopaque,

    pub fn start(allocator: std.mem.Allocator, handler: Handler, data: *anyopaque) !*Server {
        const path = try socketPath(allocator);
        errdefer allocator.free(path);

        const dir = glib.pathGetDirname(path);
        defer glib.free(dir);
        _ = glib.mkdirWithParents(dir, 0o700);
        // A socket left behind by a crashed panel would make bind fail. One
        // that answers belongs to a panel that is running, and stays.
        if (answers(path)) return error.AlreadyRunning;
        _ = glib.unlink(path);

        const listener = gio.SocketListener.new();
        errdefer listener.as(gobject.Object).unref();
        const address = gio.UnixSocketAddress.new(path);
        defer address.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        if (listener.addAddress(address.as(gio.SocketAddress), .stream, .default, null, null, &err) == 0) {
            log.err("cannot listen on {s}: {s}", .{ path, if (err) |e| e.f_message orelse "unknown" else "unknown" });
            if (err) |e| e.free();
            return error.ListenFailed;
        }

        const self = try allocator.create(Server);
        self.* = .{ .allocator = allocator, .listener = listener, .path = path, .handler = handler, .data = data };
        self.accept();
        return self;
    }

    fn answers(path: [:0]const u8) bool {
        const address = gio.UnixSocketAddress.new(path);
        defer address.as(gobject.Object).unref();
        const client = gio.SocketClient.new();
        defer client.as(gobject.Object).unref();
        const conn = client.connect(address.as(gio.SocketConnectable), null, null) orelse return false;
        _ = conn.as(gio.IOStream).close(null, null);
        conn.as(gobject.Object).unref();
        return true;
    }

    pub fn stop(self: *Server) void {
        self.listener.close();
        _ = glib.unlink(self.path);
        self.listener.as(gobject.Object).unref();
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    fn accept(self: *Server) void {
        self.listener.acceptAsync(null, onAccept, self);
    }

    fn onAccept(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Server = @ptrCast(@alignCast(data.?));
        var err: ?*glib.Error = null;
        const conn = self.listener.acceptFinish(result, null, &err) orelse {
            // Cancelled on shutdown: do not re-arm.
            if (err) |e| e.free();
            return;
        };
        self.accept();

        const pending = self.allocator.create(Pending) catch {
            conn.as(gobject.Object).unref();
            return;
        };
        pending.* = .{ .server = self, .conn = conn, .cancel = gio.Cancellable.new(), .timer = 0 };
        // A command is a few words: read at most max_command bytes, and give a client that sends
        // nothing a few seconds (it would otherwise hold this connection for as long as it lives).
        pending.timer = glib.timeoutAddSeconds(command_seconds, onTimeout, pending);
        conn.as(gio.IOStream).getInputStream().readBytesAsync(max_command, glib.PRIORITY_DEFAULT, pending.cancel, onLine, pending);
    }

    const max_command = 4096;
    const command_seconds = 5;

    const Pending = struct {
        server: *Server,
        conn: *gio.SocketConnection,
        cancel: *gio.Cancellable,
        /// The id of the timeout source, 0 once it has run.
        timer: c_uint,
        /// What has arrived so far: a command split over several writes is read whole.
        buf: [max_command]u8 = undefined,
        len: usize = 0,
    };

    fn onTimeout(data: ?*anyopaque) callconv(.c) c_int {
        const pending: *Pending = @ptrCast(@alignCast(data.?));
        pending.timer = 0;
        pending.cancel.cancel();
        return 0;
    }

    fn onLine(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const pending: *Pending = @ptrCast(@alignCast(data.?));
        const server = pending.server;
        var again = false;
        defer if (!again) {
            if (pending.timer != 0) _ = glib.Source.remove(pending.timer);
            _ = pending.conn.as(gio.IOStream).close(null, null);
            pending.cancel.as(gobject.Object).unref();
            pending.conn.as(gobject.Object).unref();
            server.allocator.destroy(pending);
        };

        var err: ?*glib.Error = null;
        const bytes = pending.conn.as(gio.IOStream).getInputStream().readBytesFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer bytes.unref();
        var size: usize = 0;
        const data_ptr = bytes.getData(&size) orelse return;
        if (size > pending.buf.len - pending.len) return;
        @memcpy(pending.buf[pending.len..][0..size], data_ptr[0..size]);
        pending.len += size;
        const got = pending.buf[0..pending.len];
        // The command ends at a newline or at the end of the stream. Without either, read on
        // (the timer ends a client that never finishes); one that fills the limit is refused.
        const end = std.mem.indexOfScalar(u8, got, '\n') orelse blk: {
            if (size != 0) {
                if (got.len >= max_command) return;
                again = true;
                pending.conn.as(gio.IOStream).getInputStream().readBytesAsync(max_command - got.len, glib.PRIORITY_DEFAULT, pending.cancel, onLine, pending);
                return;
            }
            break :blk got.len;
        };
        if (got.len == 0) return;

        const command = std.mem.trim(u8, got[0..end], " \t\r");
        const reply = server.handler(server.data, command);

        var buf: [128]u8 = undefined;
        const out = std.fmt.bufPrint(&buf, "{s}\n", .{reply}) catch return;
        _ = pending.conn.as(gio.IOStream).getOutputStream().writeAll(out.ptr, out.len, null, null, null);
    }
};

/// `dkde-panel msg <command>`: sends `command` to the running panel and
/// returns its one-line reply (caller frees).
pub fn send(allocator: std.mem.Allocator, command: []const u8) ![]u8 {
    const path = try socketPath(allocator);
    defer allocator.free(path);

    const client = gio.SocketClient.new();
    defer client.as(gobject.Object).unref();
    const address = gio.UnixSocketAddress.new(path);
    defer address.as(gobject.Object).unref();

    var err: ?*glib.Error = null;
    const conn = client.connect(address.as(gio.SocketConnectable), null, &err) orelse {
        if (err) |e| e.free();
        return error.PanelNotRunning;
    };
    defer conn.as(gobject.Object).unref();

    const line = try std.fmt.allocPrint(allocator, "{s}\n", .{command});
    defer allocator.free(line);
    if (conn.as(gio.IOStream).getOutputStream().writeAll(line.ptr, line.len, null, null, &err) == 0) {
        if (err) |e| e.free();
        return error.WriteFailed;
    }

    const input = gio.DataInputStream.new(conn.as(gio.IOStream).getInputStream());
    defer input.as(gobject.Object).unref();
    var length: usize = 0;
    const reply = input.readLine(&length, null, &err) orelse {
        if (err) |e| e.free();
        return error.NoReply;
    };
    defer glib.free(reply);
    return allocator.dupe(u8, reply[0..length]);
}

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

fn echoHandler(_: *anyopaque, command: []const u8) []const u8 {
    return if (std.mem.eql(u8, command, "ping")) "pong" else "other";
}

const Reply = struct {
    text: ?[]u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Reply, command: []const u8) void {
        self.text = send(std.testing.allocator, command) catch null;
        self.done.store(true, .release);
    }
};

const Split = struct {
    text: ?[]u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Split, first: []const u8, second: []const u8) void {
        self.text = sendSplit(first, second) catch null;
        self.done.store(true, .release);
    }
};

fn sendSplit(first: []const u8, second: []const u8) ![]u8 {
    const a = std.testing.allocator;
    const path = try socketPath(a);
    defer a.free(path);
    const client = gio.SocketClient.new();
    defer client.as(gobject.Object).unref();
    const address = gio.UnixSocketAddress.new(path);
    defer address.as(gobject.Object).unref();
    const conn = client.connect(address.as(gio.SocketConnectable), null, null) orelse return error.PanelNotRunning;
    defer conn.as(gobject.Object).unref();
    const out = conn.as(gio.IOStream).getOutputStream();
    if (out.writeAll(@constCast(first.ptr), first.len, null, null, null) == 0) return error.WriteFailed;
    glib.usleep(100_000);
    if (out.writeAll(@constCast(second.ptr), second.len, null, null, null) == 0) return error.WriteFailed;
    const input = gio.DataInputStream.new(conn.as(gio.IOStream).getInputStream());
    defer input.as(gobject.Object).unref();
    var length: usize = 0;
    const reply = input.readLine(&length, null, null) orelse return error.NoReply;
    defer glib.free(reply);
    return a.dupe(u8, reply[0..length]);
}

fn askSplit(first: []const u8, second: []const u8) !?[]u8 {
    var reply: Split = .{};
    const thread = try std.Thread.spawn(.{}, Split.run, .{ &reply, first, second });
    const context = glib.MainContext.default();
    while (!reply.done.load(.acquire)) _ = context.iteration(0);
    thread.join();
    return reply.text;
}

fn ask(command: []const u8) !?[]u8 {
    var reply: Reply = .{};
    const thread = try std.Thread.spawn(.{}, Reply.run, .{ &reply, command });
    const context = glib.MainContext.default();
    while (!reply.done.load(.acquire)) _ = context.iteration(0);
    thread.join();
    return reply.text;
}

test "a command is answered; one that never ends, or is too long, is not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const dirz = try std.testing.allocator.dupeSentinel(u8, dir, 0);
    defer std.testing.allocator.free(dirz);
    _ = setenv("XDG_RUNTIME_DIR", dirz.ptr, 1);
    var unused: u8 = 0;
    const server = try Server.start(std.testing.allocator, echoHandler, &unused);
    defer server.stop();

    const ok = (try ask("ping")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(ok);
    try std.testing.expectEqualStrings("pong", ok);

    // 100 KB in one line: refused without an answer, and the server still serves the next client.
    const long = try std.testing.allocator.alloc(u8, 100_000);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    try std.testing.expect((try ask(long)) == null);
    // A command split over two writes arrives whole.
    const split = (try askSplit("pi", "ng\n")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(split);
    try std.testing.expectEqualStrings("pong", split);
    const again = (try ask("ping")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings("pong", again);
}
