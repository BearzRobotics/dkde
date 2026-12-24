// SPDX-License-Identifier: GPL-2.0-or-later
//! A small CalDAV server for the tests: in memory, on this computer's loopback, one collection at /cal/, Basic
//! sign-in, PROPFIND / GET / PUT / DELETE with ETags and If-Match / If-None-Match. It is only compiled into tests.

const std = @import("std");

pub const Entry = struct { body: []u8, etag: u64 };

pub const Server = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    server: std.Io.net.Server,
    thread: std.Thread = undefined,
    stopping: bool = false,
    /// name (like "a.ics") -> entry.
    store: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    counter: u64 = 100,
    user: []const u8 = "ann",
    password: []const u8 = "s3cret",
    /// Leave the ETag header off the answer to a PUT (some servers do), to test that the client asks again.
    omit_put_etag: bool = false,
    /// Answers to PROPFIND with this status instead (0 = normal).
    propfind_status: u16 = 0,
    /// Refuses every PUT with this status (0 = normal).
    put_status: u16 = 0,
    /// Lists items without their ETags.
    omit_list_etag: bool = false,
    requests: usize = 0,
    puts: usize = 0,
    gets: usize = 0,
    deletes: usize = 0,

    pub fn start(allocator: std.mem.Allocator) !*Server {
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .threaded = std.Io.Threaded.init(allocator, .{}), .server = undefined };
        errdefer self.threaded.deinit();
        const tio = self.threaded.io();
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try address.listen(tio, .{});
        errdefer self.server.deinit(tio);
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
        return self;
    }

    pub fn io(self: *Server) std.Io {
        return self.threaded.io();
    }

    pub fn port(self: *Server) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn url(self: *Server, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/cal/", .{self.port()}) catch "";
    }

    pub fn stop(self: *Server) void {
        const io_ = self.threaded.io();
        self.stopping = true;
        // Wake the accept.
        const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port()) catch unreachable;
        if (address.connect(io_, .{ .mode = .stream })) |s| s.close(io_) else |_| {}
        self.thread.join();
        for (self.store.keys(), self.store.values()) |k, v| {
            self.allocator.free(k);
            self.allocator.free(v.body);
        }
        self.store.deinit(self.allocator);
        self.server.deinit(io_);
        self.threaded.deinit();
        self.allocator.destroy(self);
    }

    /// Puts a resource as another client would have.
    pub fn seed(self: *Server, name: []const u8, body: []const u8) !void {
        try self.put(name, body);
    }

    fn put(self: *Server, name: []const u8, body: []const u8) !void {
        self.counter += 1;
        const copy = try self.allocator.dupe(u8, body);
        if (self.store.getPtr(name)) |e| {
            self.allocator.free(e.body);
            e.* = .{ .body = copy, .etag = self.counter };
        } else {
            try self.store.put(self.allocator, try self.allocator.dupe(u8, name), .{ .body = copy, .etag = self.counter });
        }
    }

    pub fn remove(self: *Server, name: []const u8) void {
        if (self.store.fetchOrderedRemove(name)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.body);
        }
    }

    pub fn get(self: *Server, name: []const u8) ?[]const u8 {
        return if (self.store.get(name)) |e| e.body else null;
    }
};

fn loop(self: *Server) void {
    const io = self.threaded.io();
    while (true) {
        const stream = self.server.accept(io) catch return;
        if (self.stopping) {
            stream.close(io);
            return;
        }
        handle(self, stream) catch {};
        stream.close(io);
    }
}

const Req = struct {
    method: []const u8,
    path: []const u8,
    auth: []const u8 = "",
    if_match: []const u8 = "",
    if_none_match: []const u8 = "",
    content_length: usize = 0,
};

fn handle(self: *Server, stream: std.Io.net.Stream) !void {
    const io = self.threaded.io();
    const a = self.allocator;
    var rbuf: [8192]u8 = undefined;
    var wbuf: [8192]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    const r = &reader.interface;
    const w = &writer.interface;

    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(a);
    while (true) {
        const line = try r.takeDelimiterInclusive('\n');
        try head.appendSlice(a, line);
        if (std.mem.eql(u8, line, "\r\n")) break;
    }
    var req: Req = .{ .method = "", .path = "" };
    var lines = std.mem.splitSequence(u8, head.items, "\r\n");
    const first = lines.next() orelse return;
    var parts = std.mem.tokenizeScalar(u8, first, ' ');
    req.method = parts.next() orelse return;
    req.path = parts.next() orelse return;
    while (lines.next()) |l| {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const name = l[0..colon];
        const value = std.mem.trim(u8, l[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(name, "authorization")) req.auth = value;
        if (std.ascii.eqlIgnoreCase(name, "if-match")) req.if_match = value;
        if (std.ascii.eqlIgnoreCase(name, "if-none-match")) req.if_none_match = value;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) req.content_length = std.fmt.parseInt(usize, value, 10) catch 0;
    }
    const body = if (req.content_length > 0) try r.readAlloc(a, req.content_length) else try a.alloc(u8, 0);
    defer a.free(body);
    self.requests += 1;

    // Sign-in.
    var expect_raw: [128]u8 = undefined;
    const raw = try std.fmt.bufPrint(&expect_raw, "{s}:{s}", .{ self.user, self.password });
    var enc: [200]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&enc, raw);
    var expect: [220]u8 = undefined;
    const want = try std.fmt.bufPrint(&expect, "Basic {s}", .{b64});
    if (!std.mem.eql(u8, req.auth, want)) {
        try respond(w, 401, "Unauthorized", "", "");
        return;
    }
    // Discovery: the root names the principal, the principal names the calendar folder, which holds two calendars
    // and an ordinary folder.
    if (std.mem.eql(u8, req.method, "PROPFIND") and (std.mem.eql(u8, req.path, "/") or std.mem.eql(u8, req.path, "/principals/ann/") or std.mem.startsWith(u8, req.path, "/home/"))) {
        const ns = "<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\" xmlns:C=\"urn:ietf:params:xml:ns:caldav\">";
        const ok = "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>";
        const body_xml = if (std.mem.eql(u8, req.path, "/"))
            ns ++ "<D:response><D:href>/</D:href><D:propstat><D:prop><D:current-user-principal><D:href>/principals/ann/</D:href></D:current-user-principal><D:resourcetype><D:collection/></D:resourcetype></D:prop>" ++ ok ++ "</D:multistatus>"
        else if (std.mem.eql(u8, req.path, "/principals/ann/"))
            ns ++ "<D:response><D:href>/principals/ann/</D:href><D:propstat><D:prop><C:calendar-home-set><D:href>/home/</D:href></C:calendar-home-set></D:prop>" ++ ok ++ "</D:multistatus>"
        else
            ns ++ "<D:response><D:href>/home/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>" ++ ok ++
                "<D:response><D:href>/home/work/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/><C:calendar/></D:resourcetype><D:displayname>Work</D:displayname></D:prop>" ++ ok ++
                "<D:response><D:href>/home/personal/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/><C:calendar/></D:resourcetype></D:prop>" ++ ok ++
                "<D:response><D:href>/home/inbox/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>" ++ ok ++ "</D:multistatus>";
        try respond(w, 207, "Multi-Status", "Content-Type: application/xml\r\n", body_xml);
        return;
    }
    const prefix = "/cal/";
    if (!std.mem.startsWith(u8, req.path, prefix)) {
        try respond(w, 404, "Not Found", "", "");
        return;
    }
    const name = req.path[prefix.len..];

    if (std.mem.eql(u8, req.method, "PROPFIND")) {
        if (self.propfind_status != 0) {
            try respond(w, self.propfind_status, "Error", "", "");
            return;
        }
        var xml: std.ArrayList(u8) = .empty;
        defer xml.deinit(a);
        try xml.appendSlice(a, "<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\" xmlns:C=\"urn:ietf:params:xml:ns:caldav\">");
        try xml.appendSlice(a, "<D:response><D:href>/cal/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/><C:calendar/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>");
        for (self.store.keys(), self.store.values()) |k, v| {
            if (self.omit_list_etag) {
                try xml.print(a, "<D:response><D:href>/cal/{s}</D:href><D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>", .{k});
                continue;
            }
            try xml.print(a, "<D:response><D:href>/cal/{s}</D:href><D:propstat><D:prop><D:getetag>\"{d}\"</D:getetag><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>", .{ k, v.etag });
        }
        try xml.appendSlice(a, "</D:multistatus>");
        try respond(w, 207, "Multi-Status", "Content-Type: application/xml\r\n", xml.items);
    } else if (std.mem.eql(u8, req.method, "GET")) {
        self.gets += 1;
        const e = self.store.get(name) orelse return respond(w, 404, "Not Found", "", "");
        var h: [64]u8 = undefined;
        try respond(w, 200, "OK", try std.fmt.bufPrint(&h, "ETag: \"{d}\"\r\n", .{e.etag}), e.body);
    } else if (std.mem.eql(u8, req.method, "PUT")) {
        self.puts += 1;
        if (self.put_status != 0) return respond(w, self.put_status, "Refused", "", "");
        const existing = self.store.get(name);
        if (std.mem.eql(u8, req.if_none_match, "*") and existing != null) return respond(w, 412, "Precondition Failed", "", "");
        if (req.if_match.len > 0) {
            const e = existing orelse return respond(w, 412, "Precondition Failed", "", "");
            var cur: [32]u8 = undefined;
            const cur_etag = try std.fmt.bufPrint(&cur, "\"{d}\"", .{e.etag});
            if (!std.mem.eql(u8, req.if_match, cur_etag)) return respond(w, 412, "Precondition Failed", "", "");
        }
        try self.put(name, body);
        var h: [64]u8 = undefined;
        const etag_header = if (self.omit_put_etag) "" else try std.fmt.bufPrint(&h, "ETag: \"{d}\"\r\n", .{self.counter});
        try respond(w, if (existing == null) 201 else 204, if (existing == null) "Created" else "No Content", etag_header, "");
    } else if (std.mem.eql(u8, req.method, "DELETE")) {
        self.deletes += 1;
        const e = self.store.get(name) orelse return respond(w, 404, "Not Found", "", "");
        if (req.if_match.len > 0) {
            var cur: [32]u8 = undefined;
            const cur_etag = try std.fmt.bufPrint(&cur, "\"{d}\"", .{e.etag});
            if (!std.mem.eql(u8, req.if_match, cur_etag)) return respond(w, 412, "Precondition Failed", "", "");
        }
        self.remove(name);
        try respond(w, 204, "No Content", "", "");
    } else {
        try respond(w, 405, "Method Not Allowed", "", "");
    }
}

fn respond(w: *std.Io.Writer, status: u16, text: []const u8, extra: []const u8, body: []const u8) !void {
    try w.print("HTTP/1.1 {d} {s}\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, text, extra, body.len });
    try w.writeAll(body);
    try w.flush();
}
