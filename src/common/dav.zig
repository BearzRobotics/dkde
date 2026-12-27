// SPDX-License-Identifier: GPL-2.0-or-later
//! The HTTP side of CalDAV: one request at a time, with Basic sign-in, the methods WebDAV needs (PROPFIND, REPORT,
//! PUT, DELETE, GET) and a time limit. The standard client has no PROPFIND, so the request is written by hand over a
//! connection the standard client opens (which does the TLS), and the answer is read by hand (Content-Length,
//! chunked, or until the server closes).
//!
//! Rules that protect the password: only https is used, except to this computer itself (127.0.0.1, ::1,
//! localhost: for a server on this machine and for the tests); a redirect is never followed (the password would go
//! wherever it points); and nothing in a header or path may hold a line break.

const std = @import("std");
const davxml = @import("davxml.zig");

pub const max_body_bytes: usize = davxml.max_xml_bytes;
const timeout_ms = 30_000;

pub const Creds = struct { user: []const u8, password: []const u8 };

pub const Request = struct {
    method: []const u8,
    url: []const u8,
    creds: ?Creds = null,
    body: []const u8 = "",
    content_type: []const u8 = "",
    depth: ?u8 = null,
    if_match: []const u8 = "",
    if_none_match: []const u8 = "",
};

pub const Response = struct {
    status: u16,
    etag: []u8,
    body: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Response) void {
        self.allocator.free(self.etag);
        self.allocator.free(self.body);
    }
};

pub const Error = error{
    NotHttps,
    BadUrl,
    BadHeader,
    Redirected,
    TooLarge,
    BadResponse,
    TimedOut,
} || std.mem.Allocator.Error;

pub const Target = struct { host: []const u8, port: u16, tls: bool, path: []const u8 };

pub fn isLoopbackHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]")) return true;
    if (std.mem.startsWith(u8, host, "127.")) {
        var parts = std.mem.splitScalar(u8, host, '.');
        var n: usize = 0;
        while (parts.next()) |p| : (n += 1) _ = std.fmt.parseInt(u8, p, 10) catch return false;
        return n == 4;
    }
    return false;
}

fn clean(text: []const u8) bool {
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Where a URL goes: https, or http to this computer. The path keeps its query.
pub fn target(url: []const u8) Error!Target {
    if (!clean(url) or std.mem.indexOfScalar(u8, url, ' ') != null) return error.BadUrl;
    const after_scheme = std.mem.indexOf(u8, url, "://") orelse return error.BadUrl;
    const scheme = url[0..after_scheme];
    const rest = url[after_scheme + 3 ..];
    const slash = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const hostport = rest[0..slash];
    if (std.mem.indexOfScalar(u8, hostport, '@') != null) return error.BadUrl; // no user:password@ in the address
    var host: []const u8 = hostport;
    var port_text: []const u8 = "";
    if (hostport.len > 0 and hostport[0] == '[') {
        const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.BadUrl;
        host = hostport[1..close];
        const after = hostport[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.BadUrl;
            port_text = after[1..];
        }
    } else if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c| {
        host = hostport[0..c];
        port_text = hostport[c + 1 ..];
    }
    if (host.len == 0 or host.len > 253) return error.BadUrl;
    const tls = std.ascii.eqlIgnoreCase(scheme, "https");
    if (!tls and !(std.ascii.eqlIgnoreCase(scheme, "http") and isLoopbackHost(host))) return error.NotHttps;
    const port: u16 = if (port_text.len == 0) (if (tls) 443 else 80) else std.fmt.parseInt(u16, port_text, 10) catch return error.BadUrl;
    var path: []const u8 = rest[slash..];
    if (std.mem.indexOfScalar(u8, path, '#')) |h| path = path[0..h];
    if (path.len == 0 or path[0] == '?') path = "/";
    return .{ .host = host, .port = port, .tls = tls, .path = path };
}

fn basic(allocator: std.mem.Allocator, c: Creds) ![]u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ c.user, c.password });
    defer {
        std.crypto.secureZero(u8, raw);
        allocator.free(raw);
    }
    const enc = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, "Basic ".len + enc.calcSize(raw.len));
    @memcpy(out[0.."Basic ".len], "Basic ");
    _ = enc.encode(out["Basic ".len..], raw);
    return out;
}

/// The bytes of the request head (and no body).
pub fn requestHead(allocator: std.mem.Allocator, req: Request, t: Target) Error![]u8 {
    if (!clean(req.method) or !clean(req.content_type) or !clean(req.if_match) or !clean(req.if_none_match) or !clean(t.path)) return error.BadHeader;
    if (req.creds) |c| if (!clean(c.user) or std.mem.indexOfScalar(u8, c.user, ':') != null) return error.BadHeader;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // An IPv6 address is written in brackets in a Host header.
    const brackets = std.mem.indexOfScalar(u8, t.host, ':') != null;
    try out.print(allocator, "{s} {s} HTTP/1.1\r\nHost: {s}{s}{s}", .{ req.method, t.path, if (brackets) "[" else "", t.host, if (brackets) "]" else "" });
    if ((t.tls and t.port != 443) or (!t.tls and t.port != 80)) try out.print(allocator, ":{d}", .{t.port});
    try out.appendSlice(allocator, "\r\nUser-Agent: dkde-calendar\r\nConnection: close\r\nAccept-Encoding: identity\r\n");
    if (req.creds) |c| {
        const auth = try basic(allocator, c);
        defer {
            std.crypto.secureZero(u8, auth);
            allocator.free(auth);
        }
        try out.print(allocator, "Authorization: {s}\r\n", .{auth});
    }
    if (req.content_type.len > 0) try out.print(allocator, "Content-Type: {s}\r\n", .{req.content_type});
    if (req.depth) |d| try out.print(allocator, "Depth: {d}\r\n", .{d});
    if (req.if_match.len > 0) try out.print(allocator, "If-Match: {s}\r\n", .{req.if_match});
    if (req.if_none_match.len > 0) try out.print(allocator, "If-None-Match: {s}\r\n", .{req.if_none_match});
    if (req.body.len > 0 or !(std.mem.eql(u8, req.method, "GET") or std.mem.eql(u8, req.method, "DELETE")))
        try out.print(allocator, "Content-Length: {d}\r\n", .{req.body.len});
    try out.appendSlice(allocator, "\r\n");
    return out.toOwnedSlice(allocator);
}

/// What a response head says that matters here.
pub const Head = struct { status: u16, content_length: ?usize = null, chunked: bool = false, etag: []const u8 = "" };

pub fn parseHead(lines: []const u8) ?Head {
    var it = std.mem.splitSequence(u8, lines, "\r\n");
    const first = it.next() orelse return null;
    if (!std.mem.startsWith(u8, first, "HTTP/1.")) return null;
    var parts = std.mem.tokenizeScalar(u8, first, ' ');
    _ = parts.next();
    const code = std.fmt.parseInt(u16, parts.next() orelse return null, 10) catch return null;
    var head: Head = .{ .status = code };
    while (it.next()) |l| {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const name = l[0..colon];
        const value = std.mem.trim(u8, l[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            head.content_length = std.fmt.parseInt(usize, value, 10) catch return null;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (std.ascii.findIgnoreCase(value, "chunked") != null) head.chunked = true;
        } else if (std.ascii.eqlIgnoreCase(name, "etag")) {
            head.etag = value;
        }
    }
    return head;
}

/// One request, with a time limit.
pub fn send(allocator: std.mem.Allocator, io: std.Io, req: Request) Error!Response {
    const Race = union(enum) { body: Error!Response, clock: std.Io.Cancelable!void };
    var results: [2]Race = undefined;
    var race: std.Io.Select(Race) = .init(io, &results);
    defer while (race.cancel()) |late| switch (late) {
        .body => |b| if (b) |*r| {
            var rr = r.*;
            rr.deinit();
        } else |_| {},
        .clock => {},
    };
    race.concurrent(.clock, std.Io.sleep, .{ io, std.Io.Duration.fromMilliseconds(timeout_ms), .awake }) catch return error.TimedOut;
    race.concurrent(.body, exchange, .{ allocator, io, req }) catch return error.TimedOut;
    return switch (race.await() catch return error.TimedOut) {
        .body => |b| b,
        .clock => error.TimedOut,
    };
}

fn exchange(allocator: std.mem.Allocator, io: std.Io, req: Request) Error!Response {
    const t = try target(req.url);
    const head_bytes = try requestHead(allocator, req, t);
    defer allocator.free(head_bytes);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const host = std.Io.net.HostName.init(t.host) catch return error.BadUrl;
    // `Client.request` loads the certificates and the time on first use; `connect` does not, and needs both for TLS.
    if (t.tls) {
        const now = std.Io.Clock.real.now(io);
        client.ca_bundle.rescan(allocator, io, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadResponse,
        };
        client.now = now;
    }
    const conn = client.connect(host, t.port, if (t.tls) .tls else .plain) catch return error.BadResponse;
    // One request on this connection; it is closed rather than kept.
    conn.closing = true;
    defer client.connection_pool.release(conn, io);
    const w = conn.writer();
    w.writeAll(head_bytes) catch return error.BadResponse;
    if (req.body.len > 0) w.writeAll(req.body) catch return error.BadResponse;
    conn.flush() catch return error.BadResponse;

    const r = conn.reader();
    // The head: lines up to an empty one.
    var head_text: std.ArrayList(u8) = .empty;
    defer head_text.deinit(allocator);
    var interim: u8 = 0;
    const head = while (true) {
        head_text.clearRetainingCapacity();
        while (true) {
            const line = r.takeDelimiterInclusive('\n') catch return error.BadResponse;
            try head_text.appendSlice(allocator, line);
            if (head_text.items.len > 64 * 1024) return error.BadResponse;
            if (line.len <= 2 and (std.mem.eql(u8, line, "\r\n") or std.mem.eql(u8, line, "\n"))) break;
        }
        const h = parseHead(head_text.items) orelse return error.BadResponse;
        // An interim answer (100 Continue, 102 Processing) is followed by the real one.
        if (h.status >= 100 and h.status < 200 and h.status != 101) {
            interim += 1;
            if (interim > 8) return error.BadResponse;
            continue;
        }
        break h;
    };
    if (head.status >= 300 and head.status < 400) return error.Redirected;
    const etag = try allocator.dupe(u8, head.etag);
    errdefer allocator.free(etag);

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    if (head.chunked) {
        while (true) {
            const size_line = r.takeDelimiterInclusive('\n') catch return error.BadResponse;
            const hex = std.mem.trim(u8, size_line[0 .. std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len], " \r\n");
            const n = std.fmt.parseInt(usize, hex, 16) catch return error.BadResponse;
            if (n == 0) break;
            if (n > max_body_bytes - body.items.len) return error.TooLarge;
            const chunk = r.readAlloc(allocator, n) catch return error.BadResponse;
            defer allocator.free(chunk);
            try body.appendSlice(allocator, chunk);
            _ = r.takeDelimiterInclusive('\n') catch return error.BadResponse; // the line break after a chunk
        }
    } else if (head.content_length) |n| {
        if (n > max_body_bytes) return error.TooLarge;
        if (n > 0) {
            const bytes = r.readAlloc(allocator, n) catch return error.BadResponse;
            defer allocator.free(bytes);
            try body.appendSlice(allocator, bytes);
        }
    } else if (head.status != 204 and head.status != 304) {
        const rest = r.allocRemaining(allocator, .limited(max_body_bytes)) catch |e| switch (e) {
            error.StreamTooLong => return error.TooLarge,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadResponse,
        };
        defer allocator.free(rest);
        try body.appendSlice(allocator, rest);
    }
    return .{ .status = head.status, .etag = etag, .body = try body.toOwnedSlice(allocator), .allocator = allocator };
}

// ---- tests --------------------------------------------------------------------------------------------------

test "target: https and this computer only; no credentials in the address" {
    const t = try target("https://cal.example.org/dav/user/work/?x=1#frag");
    try std.testing.expectEqualStrings("cal.example.org", t.host);
    try std.testing.expectEqual(@as(u16, 443), t.port);
    try std.testing.expect(t.tls);
    try std.testing.expectEqualStrings("/dav/user/work/?x=1", t.path);
    const l = try target("http://127.0.0.1:5232/user/cal/");
    try std.testing.expectEqual(@as(u16, 5232), l.port);
    try std.testing.expect(!l.tls);
    _ = try target("http://localhost/x");
    _ = try target("http://[::1]:8080/x");
    try std.testing.expectError(error.NotHttps, target("http://cal.example.org/x"));
    try std.testing.expectError(error.NotHttps, target("http://127.0.0.1.evil.example/x"));
    try std.testing.expectError(error.NotHttps, target("ftp://cal.example.org/x"));
    try std.testing.expectError(error.BadUrl, target("https://user:pw@cal.example.org/x"));
    try std.testing.expectError(error.BadUrl, target("https://cal.example.org/a\r\nX: y"));
    try std.testing.expectError(error.BadUrl, target("https://cal.example.org/a b"));
    try std.testing.expectError(error.BadUrl, target("https:///x"));
    const bare = try target("https://cal.example.org");
    try std.testing.expectEqualStrings("/", bare.path);
}

test "request head: auth, depth, conditions, and refused line breaks" {
    const a = std.testing.allocator;
    const t = try target("http://127.0.0.1:5232/u/cal/ev.ics");
    const head = try requestHead(a, .{ .method = "PUT", .url = "", .creds = .{ .user = "ann", .password = "s3cret" }, .body = "xyz", .content_type = "text/calendar", .if_match = "\"e1\"", .depth = null }, t);
    defer a.free(head);
    try std.testing.expect(std.mem.startsWith(u8, head, "PUT /u/cal/ev.ics HTTP/1.1\r\nHost: 127.0.0.1:5232\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, head, "Authorization: Basic YW5uOnMzY3JldA==\r\n") != null);
    const v6 = try requestHead(a, .{ .method = "GET", .url = "" }, try target("http://[::1]:5232/x"));
    defer a.free(v6);
    try std.testing.expect(std.mem.indexOf(u8, v6, "Host: [::1]:5232\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, head, "If-Match: \"e1\"\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, head, "Content-Length: 3\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));
    try std.testing.expectError(error.BadHeader, requestHead(a, .{ .method = "GET", .url = "", .if_match = "a\r\nX: 1" }, t));
    try std.testing.expectError(error.BadHeader, requestHead(a, .{ .method = "GET", .url = "", .creds = .{ .user = "a:b", .password = "x" } }, t));
    const dep = try requestHead(a, .{ .method = "PROPFIND", .url = "", .depth = 1, .body = "<x/>" }, t);
    defer a.free(dep);
    try std.testing.expect(std.mem.indexOf(u8, dep, "Depth: 1\r\n") != null);
}

fn hangUp(server: *std.Io.net.Server, io: std.Io) void {
    const stream = server.accept(io) catch return;
    stream.close(io);
}

test "an https request reaches the TLS handshake instead of crashing" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const thread = try std.Thread.spawn(.{}, hangUp, .{ &server, io });
    defer thread.join();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/", .{server.socket.address.ip4.port});
    try std.testing.expectError(error.BadResponse, send(std.testing.allocator, io, .{ .method = "GET", .url = url }));
}

test "response head" {
    const h = parseHead("HTTP/1.1 201 Created\r\nETag: \"abc\"\r\nContent-Length: 0\r\n\r\n").?;
    try std.testing.expectEqual(@as(u16, 201), h.status);
    try std.testing.expectEqualStrings("\"abc\"", h.etag);
    try std.testing.expectEqual(@as(?usize, 0), h.content_length);
    const c = parseHead("HTTP/1.0 207 Multi-Status\r\ntransfer-encoding: Chunked\r\n\r\n").?;
    try std.testing.expect(c.chunked);
    try std.testing.expect(parseHead("garbage") == null);
    try std.testing.expect(parseHead("HTTP/1.1 abc\r\n") == null);
    try std.testing.expect(parseHead("HTTP/1.1 200 OK\r\nContent-Length: -5\r\n") == null);
}

test "fuzz: heads and targets never misbehave" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [200]u8 = undefined;
            const n = smith.slice(&buf);
            _ = parseHead(buf[0..n]);
            if (target(buf[0..n])) |t| {
                // A target that is accepted is https or this computer, with a clean path.
                try std.testing.expect(t.tls or isLoopbackHost(t.host));
                try std.testing.expect(t.path.len > 0 and t.path[0] == '/');
                try std.testing.expect(clean(t.path));
            } else |_| {}
        }
    }.run, .{ .corpus = &.{ "", "https://a/b", "http://127.0.0.1/", "HTTP/1.1 200 OK\r\n\r\n", "https://[::1]:1/" } });
}
