// SPDX-License-Identifier: GPL-2.0-or-later
//! A socket for tests to ask the compositor what is there, and to wait until
//! something has happened instead of sleeping and hoping. It is only in a
//! compositor built with `-Dtest-ipc`: a release has none of this.
//!
//! It only looks. Tests send input through the ordinary protocols
//! (virtual keyboard and pointer), and take pictures with screencopy.
//!
//! `$XDG_RUNTIME_DIR/dkde-compositor-test.<display>.sock`, named in
//! `DKDE_TEST_SOCKET` for what the compositor starts. One JSON object a line,
//! one line back for each, with the same `id`:
//!
//!   {"id":1,"get":"windows"}     the windows, bottom to top
//!   {"id":2,"get":"outputs"}     the screens
//!   {"id":3,"get":"state"}       locked, workspace, whether anything is moving
//!   {"id":4,"wait":"window","app_id":"dkde-calc","timeout_ms":10000}
//!   {"id":5,"wait":"settled","timeout_ms":5000}   no animation running
//!
//! A reply is {"id":N,"ok":...} or {"id":N,"error":"..."}. While the screen is
//! locked every request but `state` is refused, and `state` says only that it
//! is. Only this user may connect.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;
const max_line = 4096;
const max_clients = 8;
const max_waits = 32;
const poll_ms = 15;

/// What the compositor tells the socket. `windows`, `outputs` and `state` write
/// one JSON value.
pub const Host = struct {
    locked: *const fn () bool,
    settled: *const fn () bool,
    hasWindow: *const fn (app_id: []const u8) bool,
    write: *const fn (what: What, out: *std.ArrayList(u8)) anyerror!void,

    pub const What = enum { windows, outputs, state };
};

const Request = struct {
    id: i64 = 0,
    get: ?[]const u8 = null,
    wait: ?[]const u8 = null,
    app_id: ?[]const u8 = null,
    timeout_ms: u32 = 5000,
};

const Wait = struct {
    id: i64,
    kind: enum { window, settled },
    app_id: []u8,
    until_ms: i64,
};

const Client = struct {
    fd: c_int,
    source: ?*c.wl_event_source = null,
    buf: [max_line]u8 = undefined,
    len: usize = 0,
    waits: std.ArrayList(Wait) = .empty,
};

const SockaddrUn = extern struct { family: u16 = 1, path: [108]u8 = @splat(0) };
const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

extern fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern fn bind(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern fn listen(fd: c_int, backlog: c_int) c_int;
extern fn accept4(fd: c_int, addr: ?*anyopaque, len: ?*u32, flags: c_int) c_int;
extern fn getsockopt(fd: c_int, level: c_int, name: c_int, value: *anyopaque, len: *u32) c_int;
extern fn send(fd: c_int, buf: [*]const u8, count: usize, flags: c_int) isize;
extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern fn close(fd: c_int) c_int;
extern fn unlink(path: [*:0]const u8) c_int;
extern fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
extern fn getuid() c_uint;

const sock_stream = 1;
const sock_nonblock = 0o4000;
const sock_cloexec = 0o2000000;
const sol_socket = 1;
const so_peercred = 17;
const msg_nosignal = 0x4000;

var host: Host = undefined;
var loop: *c.wl_event_loop = undefined;
var timer: ?*c.wl_event_source = null;
var clients: std.ArrayList(*Client) = .empty;
var listener: c_int = -1;
var path_buf: [108]u8 = undefined;
var path: [:0]u8 = undefined;

pub fn start(event_loop: *c.wl_event_loop, from: Host, runtime_dir: []const u8, display: []const u8) !void {
    host = from;
    loop = event_loop;
    path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/dkde-compositor-test.{s}.sock", .{ runtime_dir, display }, 0);
    const fd = socket(1, sock_stream | sock_nonblock | sock_cloexec, 0);
    if (fd < 0) return error.Socket;
    errdefer _ = close(fd);
    var addr: SockaddrUn = .{};
    @memcpy(addr.path[0..path.len], path);
    _ = unlink(path.ptr);
    if (bind(fd, &addr, @sizeOf(SockaddrUn)) != 0) return error.Bind;
    // The runtime folder is the user's alone already; the socket says so too.
    if (chmod(path.ptr, 0o600) != 0 or listen(fd, 4) != 0) return error.Listen;
    listener = fd;
    _ = c.wl_event_loop_add_fd(loop, fd, c.WL_EVENT_READABLE, onConnect, null) orelse return error.EventLoop;
    _ = c.setenv("DKDE_TEST_SOCKET", path.ptr, 1);
    c._wlr_log(c.WLR_INFO, "test socket: %s (this is a test build)", path.ptr);
}

pub fn stop() void {
    if (listener < 0) return;
    while (clients.items.len > 0) drop(clients.items[0]);
    _ = close(listener);
    _ = unlink(path.ptr);
    listener = -1;
}

fn onConnect(fd: c_int, _: u32, _: ?*anyopaque) callconv(.c) c_int {
    const conn = accept4(fd, null, null, sock_nonblock | sock_cloexec);
    if (conn < 0) return 0;
    var cred: Ucred = undefined;
    var len: u32 = @sizeOf(Ucred);
    if (getsockopt(conn, sol_socket, so_peercred, &cred, &len) != 0 or cred.uid != getuid() or clients.items.len >= max_clients) {
        _ = close(conn);
        return 0;
    }
    const client = gpa.create(Client) catch {
        _ = close(conn);
        return 0;
    };
    client.* = .{ .fd = conn };
    client.source = c.wl_event_loop_add_fd(loop, conn, c.WL_EVENT_READABLE, onReadable, client);
    clients.append(gpa, client) catch drop(client);
    return 0;
}

fn drop(client: *Client) void {
    if (client.source) |s| _ = c.wl_event_source_remove(s);
    _ = close(client.fd);
    for (client.waits.items) |w| gpa.free(w.app_id);
    client.waits.deinit(gpa);
    for (clients.items, 0..) |other, i| if (other == client) {
        _ = clients.swapRemove(i);
        break;
    };
    gpa.destroy(client);
}

fn onReadable(_: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
    const client: *Client = @ptrCast(@alignCast(data.?));
    const n = read(client.fd, client.buf[client.len..].ptr, client.buf.len - client.len);
    if (n <= 0) {
        if (n == 0 or mask & (c.WL_EVENT_HANGUP | c.WL_EVENT_ERROR) != 0) drop(client);
        return 0;
    }
    client.len += @intCast(n);
    while (std.mem.indexOfScalar(u8, client.buf[0..client.len], '\n')) |end| {
        if (!request(client, client.buf[0..end])) {
            drop(client);
            return 0;
        }
        std.mem.copyForwards(u8, &client.buf, client.buf[end + 1 .. client.len]);
        client.len -= end + 1;
    }
    // A line longer than any request.
    if (client.len == client.buf.len) drop(client);
    return 0;
}

fn nowMs() i64 {
    var at: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &at);
    return @as(i64, at.sec) * 1000 + @divTrunc(@as(i64, at.nsec), std.time.ns_per_ms);
}

/// False when the client is to be dropped.
fn request(client: *Client, line: []const u8) bool {
    var parsed = std.json.parseFromSlice(Request, gpa, line, .{}) catch return failed(client, 0, "not a request");
    defer parsed.deinit();
    const r = parsed.value;
    if (r.get) |what_name| {
        const what = std.meta.stringToEnum(Host.What, what_name) orelse return failed(client, r.id, "no such thing to get");
        if (host.locked() and what != .state) return failed(client, r.id, "the screen is locked");
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        out.print(gpa, "{{\"id\":{d},\"ok\":", .{r.id}) catch return false;
        if (host.locked()) out.appendSlice(gpa, "{\"locked\":true}") catch return false else host.write(what, &out) catch return false;
        out.appendSlice(gpa, "}\n") catch return false;
        return reply(client, out.items);
    }
    const kind = r.wait orelse return failed(client, r.id, "neither get nor wait");
    if (host.locked()) return failed(client, r.id, "the screen is locked");
    if (client.waits.items.len >= max_waits) return failed(client, r.id, "too many waits");
    const is_window = std.mem.eql(u8, kind, "window");
    if (!is_window and !std.mem.eql(u8, kind, "settled")) return failed(client, r.id, "no such thing to wait for");
    if (is_window and r.app_id == null) return failed(client, r.id, "which app_id?");
    const app_id = gpa.dupe(u8, r.app_id orelse "") catch return false;
    client.waits.append(gpa, .{ .id = r.id, .kind = if (is_window) .window else .settled, .app_id = app_id, .until_ms = nowMs() + @min(r.timeout_ms, 120_000) }) catch {
        gpa.free(app_id);
        return false;
    };
    // Looked at on the next tick, never from inside whatever changed things.
    if (timer == null) timer = c.wl_event_loop_add_timer(loop, onTick, null);
    if (timer) |t| _ = c.wl_event_source_timer_update(t, poll_ms);
    return true;
}

fn failed(client: *Client, id: i64, why: []const u8) bool {
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{{\"id\":{d},\"error\":\"{s}\"}}\n", .{ id, why }) catch return false;
    return reply(client, text);
}

/// A test that does not read its replies is dropped: the compositor never waits.
fn reply(client: *Client, text: []const u8) bool {
    return send(client.fd, text.ptr, text.len, msg_nosignal) == @as(isize, @intCast(text.len));
}

/// Looks at what is being waited for. The timer runs only while something is.
fn onTick(_: ?*anyopaque) callconv(.c) c_int {
    var waiting = false;
    var ci: usize = 0;
    next_client: while (ci < clients.items.len) {
        const client = clients.items[ci];
        var i: usize = 0;
        while (i < client.waits.items.len) {
            const w = client.waits.items[i];
            const met = !host.locked() and switch (w.kind) {
                .window => host.hasWindow(w.app_id),
                .settled => host.settled(),
            };
            if (!met and nowMs() < w.until_ms) {
                waiting = true;
                i += 1;
                continue;
            }
            var buf: [96]u8 = undefined;
            const sent = if (met)
                reply(client, std.fmt.bufPrint(&buf, "{{\"id\":{d},\"ok\":true}}\n", .{w.id}) catch unreachable)
            else
                failed(client, w.id, "timed out");
            gpa.free(w.app_id);
            _ = client.waits.orderedRemove(i);
            if (!sent) {
                drop(client);
                continue :next_client;
            }
        }
        ci += 1;
    }
    if (waiting) if (timer) |t| {
        _ = c.wl_event_source_timer_update(t, poll_ms);
    };
    return 0;
}
