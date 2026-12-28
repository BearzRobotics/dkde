// SPDX-License-Identifier: GPL-2.0-or-later
//! The Language Server Protocol, the part the editor uses: message framing (`Content-Length` headers over a pipe),
//! building the few requests and notifications it sends, and reading diagnostics, locations and hover text out of
//! what the server answers. Plain functions over bytes and JSON; the process and the screen are in lspui.zig.

const std = @import("std");

pub const max_message = 16 * 1024 * 1024;

/// A message ready to write: header and body.
pub fn frame(gpa: std.mem.Allocator, body: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// Collects what the server writes and hands out whole messages.
pub const Reader = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Reader {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Reader) void {
        self.buf.deinit(self.gpa);
    }

    pub fn feed(self: *Reader, bytes: []const u8) !void {
        // A server that never finishes a message must not take all memory.
        if (self.buf.items.len + bytes.len > max_message + 1024) return error.BadFrame;
        try self.buf.appendSlice(self.gpa, bytes);
    }

    /// The next whole message body (owned by the caller), or null when more bytes are needed. `error.BadFrame`
    /// means the stream is not LSP and cannot be used further.
    pub fn next(self: *Reader) !?[]u8 {
        const data = self.buf.items;
        const end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse {
            if (data.len > 4096) return error.BadFrame;
            return null;
        };
        var length: ?usize = null;
        var lines = std.mem.splitSequence(u8, data[0..end], "\r\n");
        while (lines.next()) |l| {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse return error.BadFrame;
            const name = std.mem.trim(u8, l[0..colon], " \t");
            if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                length = std.fmt.parseInt(usize, std.mem.trim(u8, l[colon + 1 ..], " \t"), 10) catch return error.BadFrame;
            }
        }
        const n = length orelse return error.BadFrame;
        if (n > max_message) return error.BadFrame;
        const start = end + 4;
        if (data.len < start + n) return null;
        const body = try self.gpa.dupe(u8, data[start .. start + n]);
        self.buf.replaceRangeAssumeCapacity(0, start + n, &.{});
        return body;
    }
};

// ---- building messages ---------------------------------------------------------

fn jsonString(w: *std.Io.Writer, s: []const u8) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

/// "file:///path" for an absolute path, percent-coding what a URI needs.
pub fn pathToUri(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '/' or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(gpa, c);
        } else try out.print(gpa, "%{X:0>2}", .{c});
    }
    return out.toOwnedSlice(gpa);
}

/// The path of a "file://" URI; null for another kind.
pub fn uriToPath(gpa: std.mem.Allocator, uri: []const u8) !?[]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    var rest = uri[prefix.len..];
    // "file://localhost/path" and "file:///path".
    if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
    if (rest.len == 0 or rest[0] != '/') return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        // Exactly two hex digits: parseInt would also take a sign ("%+1").
        if (rest[i] == '%' and i + 2 < rest.len and std.ascii.isHex(rest[i + 1]) and std.ascii.isHex(rest[i + 2])) {
            try out.append(gpa, std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch unreachable);
            i += 2;
        } else try out.append(gpa, rest[i]);
    }
    return try out.toOwnedSlice(gpa);
}

pub fn initializeRequest(gpa: std.mem.Allocator, id: u32, root_uri: ?[]const u8, pid: i64) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"processId\":{d},\"clientInfo\":{{\"name\":\"dkde-edit\"}},\"rootUri\":", .{ id, pid });
    if (root_uri) |r| try jsonString(w, r) else try w.writeAll("null");
    try w.writeAll(",\"capabilities\":{\"textDocument\":{\"synchronization\":{\"didSave\":false},\"publishDiagnostics\":{},\"hover\":{\"contentFormat\":[\"plaintext\",\"markdown\"]},\"definition\":{\"linkSupport\":false}}}}}");
    return aw.toOwnedSlice();
}

pub fn notification(gpa: std.mem.Allocator, method: []const u8, params_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}", .{ method, params_json });
}

pub fn didOpen(gpa: std.mem.Allocator, uri: []const u8, language_id: []const u8, version: u32, text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":");
    try jsonString(w, uri);
    try w.writeAll(",\"languageId\":");
    try jsonString(w, language_id);
    try w.print(",\"version\":{d},\"text\":", .{version});
    try jsonString(w, text);
    try w.writeAll("}}}");
    return aw.toOwnedSlice();
}

/// A change that replaces the whole text (the simplest sync every server supports).
pub fn didChange(gpa: std.mem.Allocator, uri: []const u8, version: u32, text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":");
    try jsonString(w, uri);
    try w.print(",\"version\":{d}}},\"contentChanges\":[{{\"text\":", .{version});
    try jsonString(w, text);
    try w.writeAll("}]}}");
    return aw.toOwnedSlice();
}

pub fn didClose(gpa: std.mem.Allocator, uri: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":");
    try jsonString(w, uri);
    try w.writeAll("}}}");
    return aw.toOwnedSlice();
}

/// A request at a position ("textDocument/hover", "textDocument/definition").
pub fn positionRequest(gpa: std.mem.Allocator, id: u32, method: []const u8, uri: []const u8, line: u32, character: u32) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{{\"textDocument\":{{\"uri\":", .{ id, method });
    try jsonString(w, uri);
    try w.print("}},\"position\":{{\"line\":{d},\"character\":{d}}}}}}}", .{ line, character });
    return aw.toOwnedSlice();
}

pub fn simpleRequest(gpa: std.mem.Allocator, id: u32, method: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\"}}", .{ id, method });
}

/// The reply to a request the server made (it expects one): a null result.
pub fn nullReply(gpa: std.mem.Allocator, id_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":null}}", .{id_json});
}

// ---- reading messages ----------------------------------------------------------

pub const Severity = enum(u8) { err = 1, warning = 2, info = 3, hint = 4 };

pub const Diagnostic = struct {
    line: u32,
    column: u32,
    end_line: u32,
    end_column: u32,
    severity: Severity,
    message: []const u8,
};

pub const Location = struct { uri: []const u8, line: u32, column: u32 };

pub const Message = union(enum) {
    /// The answer to request `id`; `result` is the JSON value (or .null), `failed` when the server said error.
    response: struct { id: u32, result: std.json.Value, failed: bool },
    /// A notification: textDocument/publishDiagnostics and the like.
    notification: struct { method: []const u8, params: std.json.Value },
    /// The server asks something; `id_json` is its id as JSON text, to be answered.
    request: struct { id_json: []const u8, method: []const u8 },
    ignored,
};

/// The deepest nesting of `[` and `{` a message may have: the JSON parser recurses, and a server's message is
/// not to be able to use up the stack.
const max_json_depth = 128;

/// True when `body` nests arrays or objects deeper than `limit` (text inside strings does not count).
fn tooDeep(body: []const u8, limit: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const ch = body[i];
        if (in_string) {
            if (ch == '\\') i += 1 else if (ch == '"') in_string = false;
            continue;
        }
        switch (ch) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limit) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// Reads one message; everything it returns lives in `arena`.
pub fn parseMessage(arena: std.mem.Allocator, body: []const u8) !Message {
    if (tooDeep(body, max_json_depth)) return error.BadMessage;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return error.BadMessage;
    if (root != .object) return .ignored;
    const obj = root.object;
    const method: ?[]const u8 = if (obj.get("method")) |m| (if (m == .string) m.string else null) else null;
    const id = obj.get("id");
    if (method) |m| {
        if (id) |i| {
            var aw: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(i, .{}, &aw.writer);
            return .{ .request = .{ .id_json = aw.written(), .method = m } };
        }
        return .{ .notification = .{ .method = m, .params = obj.get("params") orelse .null } };
    }
    if (id) |i| {
        const n: u32 = switch (i) {
            .integer => |x| std.math.cast(u32, x) orelse return .ignored,
            else => return .ignored,
        };
        if (obj.get("error") != null) return .{ .response = .{ .id = n, .result = .null, .failed = true } };
        return .{ .response = .{ .id = n, .result = obj.get("result") orelse .null, .failed = false } };
    }
    return .ignored;
}

test "a message nested too deeply is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const deep = try a.alloc(u8, 1 << 20);
    @memset(deep, '[');
    try std.testing.expectError(error.BadMessage, parseMessage(a, deep));
    try std.testing.expect(!tooDeep("{\"a\": \"[[[[\\\"[[\", \"b\": [1, [2]]}", 4));
    try std.testing.expect(tooDeep("[[[[[1]]]]]", 4));
}

fn num(v: ?std.json.Value) u32 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| std.math.cast(u32, i) orelse 0,
        .float => |f| if (f >= 0 and f < 4e9) @intFromFloat(f) else 0,
        else => 0,
    };
}

fn field(v: std.json.Value, name: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(name);
}

/// The diagnostics of a publishDiagnostics notification: its uri and the list (at most `max`).
pub fn diagnostics(arena: std.mem.Allocator, params: std.json.Value, max: usize) !struct { uri: []const u8, list: []Diagnostic } {
    const uri_v = field(params, "uri") orelse return error.BadMessage;
    if (uri_v != .string) return error.BadMessage;
    var out: std.ArrayList(Diagnostic) = .empty;
    if (field(params, "diagnostics")) |d| if (d == .array) {
        for (d.array.items) |item| {
            if (out.items.len >= max) break;
            const range = field(item, "range") orelse continue;
            const s = field(range, "start") orelse continue;
            const e = field(range, "end") orelse continue;
            const msg_v = field(item, "message");
            const msg: []const u8 = if (msg_v) |m| (if (m == .string) m.string else "") else "";
            const sev_n: u32 = num(field(item, "severity"));
            try out.append(arena, .{
                .line = num(field(s, "line")),
                .column = num(field(s, "character")),
                .end_line = num(field(e, "line")),
                .end_column = num(field(e, "character")),
                .severity = if (sev_n >= 1 and sev_n <= 4) @fromBackingInt(@intCast(sev_n)) else .err,
                .message = msg,
            });
        }
    };
    return .{ .uri = uri_v.string, .list = out.items };
}

/// The places of a definition result: a Location, a list of them, or LocationLinks.
pub fn locations(arena: std.mem.Allocator, result: std.json.Value, max: usize) ![]Location {
    var out: std.ArrayList(Location) = .empty;
    const one = struct {
        fn add(a: std.mem.Allocator, list: *std.ArrayList(Location), v: std.json.Value) !void {
            const uri = field(v, "uri") orelse field(v, "targetUri") orelse return;
            if (uri != .string) return;
            const range = field(v, "range") orelse field(v, "targetSelectionRange") orelse field(v, "targetRange") orelse return;
            const start = field(range, "start") orelse return;
            try list.append(a, .{ .uri = uri.string, .line = num(field(start, "line")), .column = num(field(start, "character")) });
        }
    };
    switch (result) {
        .object => try one.add(arena, &out, result),
        .array => |arr| for (arr.items) |v| {
            if (out.items.len >= max) break;
            try one.add(arena, &out, v);
        },
        else => {},
    }
    return out.items;
}

/// The text of a hover result: a string, a MarkedString, a MarkupContent, or a list of those.
pub fn hoverText(arena: std.mem.Allocator, result: std.json.Value) !?[]const u8 {
    const contents = field(result, "contents") orelse return null;
    var out: std.ArrayList(u8) = .empty;
    const add = struct {
        fn piece(a: std.mem.Allocator, o: *std.ArrayList(u8), v: std.json.Value) !void {
            const text: ?[]const u8 = switch (v) {
                .string => |s| s,
                .object => |ob| if (ob.get("value")) |x| (if (x == .string) x.string else null) else null,
                else => null,
            };
            if (text) |t| {
                if (o.items.len > 0) try o.appendSlice(a, "\n\n");
                try o.appendSlice(a, t);
            }
        }
    };
    switch (contents) {
        .array => |arr| for (arr.items) |v| try add.piece(arena, &out, v),
        else => try add.piece(arena, &out, contents),
    }
    if (out.items.len == 0) return null;
    return out.items;
}

test "framing round trips, in pieces" {
    const a = std.testing.allocator;
    const f1 = try frame(a, "{\"a\":1}");
    defer a.free(f1);
    const f2 = try frame(a, "{\"b\":\"é\"}");
    defer a.free(f2);
    var r = Reader.init(a);
    defer r.deinit();
    const all = try std.mem.concat(a, u8, &.{ f1, f2 });
    defer a.free(all);
    // One byte at a time: messages come out whole and in order.
    var got: usize = 0;
    for (all) |c| {
        try r.feed(&.{c});
        while (try r.next()) |m| {
            defer a.free(m);
            if (got == 0) try std.testing.expectEqualStrings("{\"a\":1}", m) else try std.testing.expectEqualStrings("{\"b\":\"é\"}", m);
            got += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), got);
}

test "bad framing is refused" {
    const a = std.testing.allocator;
    var r = Reader.init(a);
    defer r.deinit();
    try r.feed("Content-Length: nope\r\n\r\n");
    try std.testing.expectError(error.BadFrame, r.next());
    var r2 = Reader.init(a);
    defer r2.deinit();
    try r2.feed("Content-Length: 999999999\r\n\r\n");
    try std.testing.expectError(error.BadFrame, r2.next());
    var r3 = Reader.init(a);
    defer r3.deinit();
    try r3.feed("X-Other: 1\r\n\r\n");
    try std.testing.expectError(error.BadFrame, r3.next());
    var r4 = Reader.init(a);
    defer r4.deinit();
    try r4.feed("content-length: 2\r\ncontent-type: x\r\n\r\n{}");
    const m = (try r4.next()).?;
    defer a.free(m);
    try std.testing.expectEqualStrings("{}", m);
}

test "paths and uris" {
    const a = std.testing.allocator;
    const u = try pathToUri(a, "/home/a b/é.zig");
    defer a.free(u);
    try std.testing.expectEqualStrings("file:///home/a%20b/%C3%A9.zig", u);
    const p = (try uriToPath(a, u)).?;
    defer a.free(p);
    try std.testing.expectEqualStrings("/home/a b/é.zig", p);
    try std.testing.expect((try uriToPath(a, "http://x/y")) == null);
    try std.testing.expect((try uriToPath(a, "file://")) == null);
}

test "requests are valid JSON" {
    const a = std.testing.allocator;
    const msgs = [_][]u8{
        try initializeRequest(a, 1, "file:///x", 42),
        try didOpen(a, "file:///x/a.zig", "zig", 1, "line \"1\"\n\ttab"),
        try didChange(a, "file:///x/a.zig", 2, "text"),
        try didClose(a, "file:///x/a.zig"),
        try positionRequest(a, 7, "textDocument/hover", "file:///x/a.zig", 3, 4),
        try simpleRequest(a, 9, "shutdown"),
        try nullReply(a, "12"),
    };
    defer for (msgs) |m| a.free(m);
    for (msgs) |m| {
        const v = try std.json.parseFromSlice(std.json.Value, a, m, .{});
        v.deinit();
    }
}

test "reading diagnostics, locations and hover" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const note = try parseMessage(a,
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///x/a.zig","diagnostics":[
        \\{"range":{"start":{"line":2,"character":4},"end":{"line":2,"character":9}},"severity":2,"message":"unused"},
        \\{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"message":"no severity"},{"bad":1}]}}
    );
    try std.testing.expectEqualStrings("textDocument/publishDiagnostics", note.notification.method);
    const d = try diagnostics(a, note.notification.params, 100);
    try std.testing.expectEqualStrings("file:///x/a.zig", d.uri);
    try std.testing.expectEqual(@as(usize, 2), d.list.len);
    try std.testing.expectEqual(Severity.warning, d.list[0].severity);
    try std.testing.expectEqual(@as(u32, 4), d.list[0].column);
    try std.testing.expectEqual(Severity.err, d.list[1].severity);

    const resp = try parseMessage(a, "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":[{\"uri\":\"file:///y.zig\",\"range\":{\"start\":{\"line\":9,\"character\":1},\"end\":{\"line\":9,\"character\":3}}},{\"targetUri\":\"file:///z.zig\",\"targetSelectionRange\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":3}}}]}");
    try std.testing.expectEqual(@as(u32, 5), resp.response.id);
    const locs = try locations(a, resp.response.result, 10);
    try std.testing.expectEqual(@as(usize, 2), locs.len);
    try std.testing.expectEqual(@as(u32, 9), locs[0].line);
    try std.testing.expectEqualStrings("file:///z.zig", locs[1].uri);

    const hv = try parseMessage(a, "{\"id\":6,\"result\":{\"contents\":[{\"language\":\"zig\",\"value\":\"fn f() void\"},\"docs\"]}}");
    try std.testing.expectEqualStrings("fn f() void\n\ndocs", (try hoverText(a, hv.response.result)).?);
    const none = try parseMessage(a, "{\"id\":7,\"result\":null}");
    try std.testing.expect((try hoverText(a, none.response.result)) == null);

    const failed = try parseMessage(a, "{\"id\":8,\"error\":{\"code\":-1,\"message\":\"x\"}}");
    try std.testing.expect(failed.response.failed);
    const req = try parseMessage(a, "{\"id\":\"abc\",\"method\":\"client/registerCapability\",\"params\":{}}");
    try std.testing.expectEqualStrings("\"abc\"", req.request.id_json);
    try std.testing.expectError(error.BadMessage, parseMessage(a, "{not json"));
}

test "fuzz: frames and messages never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [300]u8 = undefined;
            const n = smith.slice(&buf);
            var r = Reader.init(std.testing.allocator);
            defer r.deinit();
            r.feed(buf[0..n]) catch return;
            while (true) {
                const m = r.next() catch break;
                const body = m orelse break;
                std.testing.allocator.free(body);
            }
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const msg = parseMessage(arena_state.allocator(), buf[0..n]) catch return;
            switch (msg) {
                .notification => |nn| {
                    _ = diagnostics(arena_state.allocator(), nn.params, 50) catch {};
                },
                .response => |rr| {
                    _ = locations(arena_state.allocator(), rr.result, 50) catch {};
                    _ = hoverText(arena_state.allocator(), rr.result) catch {};
                },
                else => {},
            }
        }
    }.run, .{ .corpus = &.{ "", "Content-Length: 2\r\n\r\n{}", "{\"id\":1,\"result\":{\"contents\":1}}", "{\"method\":\"x\",\"params\":{\"uri\":1}}", "[[[[" } });
}
