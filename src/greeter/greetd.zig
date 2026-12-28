// SPDX-License-Identifier: GPL-2.0-or-later
//! The greetd greeter protocol: a 32-bit native-endian length, then a JSON
//! message, over the Unix socket named by $GREETD_SOCK (see greetd-ipc(7)).
//! Message building and parsing are pure so they can be tested; the socket
//! code is at the bottom.

const std = @import("std");

/// Appends `text` as a JSON string, with quotes and escapes.
pub fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(allocator, '"');
    for (text) |c| switch (c) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        0...8, 11, 12, 14...31 => {
            var escaped: [6]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&escaped, "\\u{x:0>4}", .{c}) catch unreachable);
        },
        else => try out.append(allocator, c),
    };
    try out.append(allocator, '"');
}

pub fn createSession(allocator: std.mem.Allocator, username: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"type\":\"create_session\",\"username\":");
    try appendJsonString(allocator, &out, username);
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

const response_head = "{\"type\":\"post_auth_message_response\",\"response\":";

/// `response` is null to acknowledge an informational or error message.
///
/// The response may be a password. The whole buffer is reserved before any of
/// it is copied in, so that the list never moves and leaves a copy behind; the
/// part not used is zeros. `secureZero` the message before freeing it with
/// `freeResponse`.
pub fn postAuthResponse(allocator: std.mem.Allocator, response: ?[]const u8) !Response {
    // At worst each byte becomes the six of a \u escape.
    const most = response_head.len + 3 + 6 * (if (response) |r| r.len else 1);
    var out: std.ArrayList(u8) = try .initCapacity(allocator, most);
    errdefer out.deinit(allocator);
    out.appendSliceAssumeCapacity(response_head);
    if (response) |r| try appendJsonString(allocator, &out, r) else out.appendSliceAssumeCapacity("null");
    out.appendAssumeCapacity('}');
    return .{ .buffer = out.allocatedSlice(), .len = out.items.len };
}

pub const Response = struct {
    buffer: []u8,
    len: usize,

    pub fn text(self: Response) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn deinit(self: Response, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.buffer);
        allocator.free(self.buffer);
    }
};

/// A session's Exec line as the one word that `/bin/sh -c` must be given.
///
/// greetd does not run the `cmd` array as it is: it joins it with spaces and
/// gives `exec <joined>` to a shell (greetd 0.10.3, session/worker.rs). Not
/// quoted, `env X=y dkde-session` became `sh -c env`, which printed the
/// environment and ended, so the login screen came straight back.
pub fn shellWord(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (text) |c| if (c == '\'') {
        try out.appendSlice(allocator, "'\\''");
    } else try out.append(allocator, c);
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

pub fn startSession(allocator: std.mem.Allocator, argv: []const []const u8, env: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"type\":\"start_session\",\"cmd\":[");
    for (argv, 0..) |arg, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendJsonString(allocator, &out, arg);
    }
    try out.appendSlice(allocator, "],\"env\":[");
    for (env, 0..) |item, i| {
        if (i > 0) try out.append(allocator, ',');
        try appendJsonString(allocator, &out, item);
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

pub const cancel_session = "{\"type\":\"cancel_session\"}";

pub const Reply = struct {
    type: []const u8,
    auth_message_type: ?[]const u8 = null,
    auth_message: ?[]const u8 = null,
    error_type: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

pub fn parseReply(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(Reply) {
    return std.json.parseFromSlice(Reply, allocator, text, .{ .ignore_unknown_fields = true });
}

// ---- the socket -----------------------------------------------------------------------

extern fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
const c_send = @extern(*const fn (c_int, [*]const u8, usize, c_int) callconv(.c) isize, .{ .name = "send" });
/// Linux MSG_NOSIGNAL: a socket whose other end is gone gives an error, not SIGPIPE (which this program does not ignore).
const msg_nosignal: c_int = 0x4000;
extern fn close(fd: c_int) c_int;

/// What to do about each of greetd's replies while someone is being signed in.
pub const Talk = struct {
    /// The password has been given to a prompt. It answers only the first
    /// hidden one: later ones ask for something else (a new password, a code).
    password_used: bool = false,

    pub const Next = union(enum) {
        send_password,
        /// A message from the sign-in system: show it, and answer with nothing.
        show: []const u8,
        /// A question for the person, hidden or not.
        ask: struct { prompt: []const u8, secret: bool },
        done,
        refused: struct { bad_password: bool, why: ?[]const u8 },
    };

    pub fn next(self: *Talk, reply: Reply) Next {
        if (std.mem.eql(u8, reply.type, "success")) return .done;
        if (std.mem.eql(u8, reply.type, "auth_message")) {
            const kind = reply.auth_message_type orelse "info";
            const text = reply.auth_message orelse "";
            const secret = std.mem.eql(u8, kind, "secret");
            if (secret and !self.password_used) {
                self.password_used = true;
                return .send_password;
            }
            if (secret or std.mem.eql(u8, kind, "visible")) {
                // The field is cleared for the question, so the password typed before it is gone:
                // a later hidden prompt is asked too.
                self.password_used = true;
                return .{ .ask = .{ .prompt = text, .secret = secret } };
            }
            return .{ .show = text };
        }
        return .{ .refused = .{
            .bad_password = std.mem.eql(u8, reply.error_type orelse "", "auth_error"),
            .why = reply.description,
        } };
    }
};

test "after a visible question the password prompt is asked, not answered with nothing" {
    var talk: Talk = .{};
    try std.testing.expect(talk.next(.{ .type = "auth_message", .auth_message_type = "visible", .auth_message = "Token: " }) == .ask);
    const next = talk.next(.{ .type = "auth_message", .auth_message_type = "secret", .auth_message = "Password: " });
    try std.testing.expect(next == .ask and next.ask.secret);
}

test "the password answers only the first hidden prompt" {
    const a = std.testing.allocator;
    var talk: Talk = .{};
    const replies = [_][]const u8{
        "{\"type\":\"auth_message\",\"auth_message_type\":\"secret\",\"auth_message\":\"Password: \"}",
        "{\"type\":\"auth_message\",\"auth_message_type\":\"error\",\"auth_message\":\"Your password has expired.\"}",
        "{\"type\":\"auth_message\",\"auth_message_type\":\"secret\",\"auth_message\":\"New password: \"}",
        "{\"type\":\"auth_message\",\"auth_message_type\":\"visible\",\"auth_message\":\"Code: \"}",
        "{\"type\":\"success\"}",
    };
    const want = [_]std.meta.Tag(Talk.Next){ .send_password, .show, .ask, .ask, .done };
    for (replies, want) |text, tag| {
        var parsed = try parseReply(a, text);
        defer parsed.deinit();
        try std.testing.expectEqual(tag, std.meta.activeTag(talk.next(parsed.value)));
    }
    // A visible question first never gets the password.
    var other: Talk = .{};
    var first = try parseReply(a, replies[3]);
    defer first.deinit();
    try std.testing.expect(other.next(first.value) == .ask);
    var locked = try parseReply(a, "{\"type\":\"error\",\"error_type\":\"error\",\"description\":\"account locked\"}");
    defer locked.deinit();
    try std.testing.expect(!other.next(locked.value).refused.bad_password);
}

extern fn __errno_location() *c_int;

/// The last call was cut short by a signal and should simply be repeated.
fn interrupted() bool {
    return __errno_location().* == 4; // EINTR
}

const PollFd = extern struct { fd: c_int, events: i16, revents: i16 };
extern fn poll(fds: *PollFd, count: c_ulong, timeout: c_int) c_int;

const SockaddrUn = extern struct { family: u16 = 1, path: [108]u8 = @splat(0) };

pub const Connection = struct {
    fd: c_int,
    /// How long greetd may stall in the middle of a message. Waiting for a message to begin has no limit: the
    /// answer to a password can take as long as PAM does.
    stall_ms: c_int = 5000,

    pub fn open(path: []const u8) !Connection {
        if (path.len >= 108) return error.PathTooLong;
        const fd = socket(1, 1 | 0o2000000, 0); // AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC: programs the greeter starts must not inherit the connection
        if (fd < 0) return error.Socket;
        var addr: SockaddrUn = .{};
        @memcpy(addr.path[0..path.len], path);
        if (connect(fd, &addr, @sizeOf(SockaddrUn)) != 0) {
            _ = close(fd);
            return error.Connect;
        }
        return .{ .fd = fd };
    }

    pub fn deinit(self: Connection) void {
        _ = close(self.fd);
    }

    fn writeAll(self: Connection, bytes: []const u8) !void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = c_send(self.fd, bytes.ptr + done, bytes.len - done, msg_nosignal);
            if (n < 0 and interrupted()) continue;
            if (n <= 0) return error.WriteFailed;
            done += @intCast(n);
        }
    }

    /// Reads exactly `buf.len` bytes. Once `midway` is true, or any byte has come, each wait is limited.
    fn readAll(self: Connection, buf: []u8, midway: bool) !void {
        var done: usize = 0;
        while (done < buf.len) {
            if (midway or done > 0) {
                var p: PollFd = .{ .fd = self.fd, .events = 1, .revents = 0 }; // POLLIN
                const ready = poll(&p, 1, self.stall_ms);
                if (ready < 0 and interrupted()) continue;
                if (ready <= 0) return error.Stalled;
            }
            const n = read(self.fd, buf.ptr + done, buf.len - done);
            if (n < 0 and interrupted()) continue;
            if (n <= 0) return error.ReadFailed;
            done += @intCast(n);
        }
    }

    pub fn send(self: Connection, message: []const u8) !void {
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(message.len), .native);
        try self.writeAll(&header);
        try self.writeAll(message);
    }

    /// Returns the next message; the caller frees it.
    pub fn receive(self: Connection, allocator: std.mem.Allocator) ![]u8 {
        var header: [4]u8 = undefined;
        try self.readAll(&header, false);
        const len = std.mem.readInt(u32, &header, .native);
        if (len > 1 << 20) return error.MessageTooLarge;
        const buf = try allocator.alloc(u8, len);
        errdefer allocator.free(buf);
        try self.readAll(buf, true);
        return buf;
    }
};

test "requests are valid json with escaping" {
    const a = std.testing.allocator;
    const msg = try createSession(a, "da\"ko\\ta");
    defer a.free(msg);
    try std.testing.expectEqualStrings("{\"type\":\"create_session\",\"username\":\"da\\\"ko\\\\ta\"}", msg);
    const pw = try postAuthResponse(a, "p\nw\x01");
    defer pw.deinit(a);
    try std.testing.expectEqualStrings("{\"type\":\"post_auth_message_response\",\"response\":\"p\\nw\\u0001\"}", pw.text());
    const none = try postAuthResponse(a, null);
    defer none.deinit(a);
    try std.testing.expectEqualStrings("{\"type\":\"post_auth_message_response\",\"response\":null}", none.text());
    // Text that is all escapes still fits what was reserved.
    const worst = try postAuthResponse(a, &@as([300]u8, @splat(1)));
    defer worst.deinit(a);
    try std.testing.expect(worst.len > 1800 and worst.len <= worst.buffer.len);
    const start = try startSession(a, &.{ "dkde-session", "--x" }, &.{"A=b"});
    defer a.free(start);
    try std.testing.expectEqualStrings("{\"type\":\"start_session\",\"cmd\":[\"dkde-session\",\"--x\"],\"env\":[\"A=b\"]}", start);
}

test "replies" {
    const a = std.testing.allocator;
    var ok = try parseReply(a, "{\"type\":\"success\"}");
    defer ok.deinit();
    try std.testing.expectEqualStrings("success", ok.value.type);
    var ask = try parseReply(a, "{\"type\":\"auth_message\",\"auth_message_type\":\"secret\",\"auth_message\":\"Password: \"}");
    defer ask.deinit();
    try std.testing.expectEqualStrings("secret", ask.value.auth_message_type.?);
    var bad = try parseReply(a, "{\"type\":\"error\",\"error_type\":\"auth_error\",\"description\":\"pam_authenticate: AUTH_ERR\"}");
    defer bad.deinit();
    try std.testing.expectEqualStrings("auth_error", bad.value.error_type.?);
}

/// What greetd 0.10.3 hands `/bin/sh -c` for a session's `cmd`.
fn greetdShellCommand(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    const joined = try std.mem.join(allocator, " ", argv);
    defer allocator.free(joined);
    return std.fmt.allocPrint(allocator, "exec {s}", .{joined});
}

test "a session's Exec line reaches the shell whole, through greetd's joining" {
    const a = std.testing.allocator;
    const cases = [_]struct { exec: []const u8, prints: []const u8 }{
        // The shapes of the shipped entries: variables, then a program and its options.
        .{ .exec = "env DKDE_T=wayland printenv DKDE_T", .prints = "wayland\n" },
        .{ .exec = "env DKDE_T=a DKDE_U=labwc printenv DKDE_T DKDE_U", .prints = "a\nlabwc\n" },
        .{ .exec = "printf '%s\\n' --x11", .prints = "--x11\n" },
        // Quotes and shell syntax in an entry stay the entry's own.
        .{ .exec = "echo 'two  spaces' \"it's\"; echo $((1+1))", .prints = "two  spaces it's\n2\n" },
    };
    for (cases) |case| {
        const word = try shellWord(a, case.exec);
        defer a.free(word);
        const command = try greetdShellCommand(a, &.{ "/bin/sh", "-c", word });
        defer a.free(command);
        const result = try std.process.run(a, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", command } });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        try std.testing.expectEqualStrings(case.prints, result.stdout);
    }
}

extern fn socketpair(domain: c_int, kind: c_int, protocol: c_int, fds: *[2]c_int) c_int;

test "framing over a socket pair" {
    const a = std.testing.allocator;
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), socketpair(1, 1, 0, &fds));
    const client: Connection = .{ .fd = fds[0] };
    const server: Connection = .{ .fd = fds[1] };
    defer client.deinit();
    defer server.deinit();

    const request = try createSession(a, "dakota");
    defer a.free(request);
    try client.send(request);
    const got = try server.receive(a);
    defer a.free(got);
    try std.testing.expectEqualStrings(request, got);

    try server.send("{\"type\":\"success\"}");
    const reply = try client.receive(a);
    defer a.free(reply);
    var parsed = try parseReply(a, reply);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("success", parsed.value.type);
}

test "greetd stalling in the middle of a message is an error, not a hang" {
    const a = std.testing.allocator;
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), socketpair(1, 1, 0, &fds));
    const client: Connection = .{ .fd = fds[0], .stall_ms = 50 };
    const server: Connection = .{ .fd = fds[1] };
    defer client.deinit();
    defer server.deinit();
    // The header promises 10 bytes and only 3 come.
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, 10, .native);
    try server.writeAll(&header);
    try server.writeAll("abc");
    try std.testing.expectError(error.Stalled, client.receive(a));
    // A header cut short stalls the same way.
    var fds2: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), socketpair(1, 1, 0, &fds2));
    const c2: Connection = .{ .fd = fds2[0], .stall_ms = 50 };
    const s2: Connection = .{ .fd = fds2[1] };
    defer c2.deinit();
    defer s2.deinit();
    try s2.writeAll("ab");
    try std.testing.expectError(error.Stalled, c2.receive(a));
}
