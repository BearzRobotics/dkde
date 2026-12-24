// SPDX-License-Identifier: GPL-2.0-or-later
//! The XML that CalDAV speaks: a reader for a WebDAV "multistatus" answer, built on the xml-zig library
//! (well-formedness checked, namespaces resolved so any prefix works, no DTD or external entity ever read), and
//! the request bodies the client sends.

const std = @import("std");

pub const max_xml_bytes: usize = 16 * 1024 * 1024;
pub const max_responses: usize = 50_000;

/// One `<response>` of a multistatus: a resource and the properties the server said were fine (2xx).
pub const Item = struct {
    href: []const u8 = "",
    etag: []const u8 = "",
    displayname: []const u8 = "",
    /// Has `<collection/>` in its resourcetype.
    is_collection: bool = false,
    /// Has `<calendar/>` in its resourcetype (a calendar collection).
    is_calendar: bool = false,
    /// The address of the user's principal (`current-user-principal`), and of the folder holding their calendars
    /// (`calendar-home-set`), when the answer has them.
    principal: []const u8 = "",
    home_set: []const u8 = "",
    /// The `<calendar-data>` of a REPORT answer.
    calendar_data: []const u8 = "",
    /// The status line of the whole response (for a deleted resource in a sync report), if it has one.
    status: u16 = 0,
};

pub const Multistatus = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item,
    /// `<sync-token>` or `<getctag>` of the collection, when the answer has one.
    token: []const u8 = "",

    pub fn deinit(self: *Multistatus) void {
        self.arena.deinit();
    }
};

const xml = @import("xml");

const dav_ns = "DAV:";
const caldav_ns = "urn:ietf:params:xml:ns:caldav";

/// The text of an element, trimmed, copied into `a`; empty when there is none.
fn textOf(a: std.mem.Allocator, e: *const xml.Element) ![]const u8 {
    const raw = try e.textContent(a);
    return std.mem.trim(u8, raw, " \t\r\n");
}

fn statusCode(line: []const u8) u16 {
    // "HTTP/1.1 200 OK"
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next() orelse return 0;
    return std.fmt.parseInt(u16, it.next() orelse return 0, 10) catch 0;
}

/// Reads a multistatus answer with the xml-zig library: well-formed XML, namespaces resolved, no DTD ever read.
/// An answer that is not a multistatus (a login page, an error) gives no items; malformed XML is an error.
pub fn parseMultistatus(allocator: std.mem.Allocator, bytes: []const u8) !Multistatus {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var doc = xml.Document.parse(allocator, bytes, .{ .reader = .{
        .doctype = .reject,
        .max_depth = 64,
        .max_input_bytes = max_xml_bytes,
    }, .keep_comments = false }, null) catch return error.BadXml;
    defer doc.deinit();

    var items: std.ArrayList(Item) = .empty;
    var token: []const u8 = "";
    if (!doc.root.name.is(dav_ns, "multistatus")) return .{ .arena = arena, .items = &.{} };
    // A sync report or a collection's own properties can carry the token at the top.
    if (doc.root.childNs(dav_ns, "sync-token")) |t| token = try a.dupe(u8, try textOf(a, t));

    var it = doc.root.elements();
    while (it.next()) |resp| {
        if (!resp.name.is(dav_ns, "response")) continue;
        if (items.items.len >= max_responses) break;
        var item: Item = .{};
        if (resp.childNs(dav_ns, "href")) |h| item.href = try a.dupe(u8, try textOf(a, h));
        if (item.href.len == 0) continue;
        if (resp.childNs(dav_ns, "status")) |st| item.status = statusCode(try textOf(a, st));
        var children = resp.elements();
        while (children.next()) |ps| {
            if (!ps.name.is(dav_ns, "propstat")) continue;
            const code = if (ps.childNs(dav_ns, "status")) |st| statusCode(try textOf(a, st)) else 200;
            if (code < 200 or code >= 300) continue;
            const prop = ps.childNs(dav_ns, "prop") orelse continue;
            var props = prop.elements();
            while (props.next()) |p| {
                if (p.name.is(dav_ns, "getetag")) {
                    item.etag = try a.dupe(u8, try textOf(a, p));
                } else if (p.name.is(dav_ns, "displayname")) {
                    item.displayname = try a.dupe(u8, try textOf(a, p));
                } else if (p.name.is(caldav_ns, "calendar-data")) {
                    const raw = try p.textContent(a);
                    item.calendar_data = try a.dupe(u8, std.mem.trim(u8, raw, "\r\n"));
                } else if (p.name.is(dav_ns, "current-user-principal")) {
                    if (p.childNs(dav_ns, "href")) |h| item.principal = try a.dupe(u8, try textOf(a, h));
                } else if (p.name.is(caldav_ns, "calendar-home-set")) {
                    if (p.childNs(dav_ns, "href")) |h| item.home_set = try a.dupe(u8, try textOf(a, h));
                } else if (p.name.is(dav_ns, "resourcetype")) {
                    item.is_collection = p.childNs(dav_ns, "collection") != null;
                    item.is_calendar = p.childNs(caldav_ns, "calendar") != null;
                } else if (std.mem.eql(u8, p.name.local, "getctag") or p.name.is(dav_ns, "sync-token")) {
                    if (token.len == 0) token = try a.dupe(u8, try textOf(a, p));
                }
            }
        }
        try items.append(a, item);
    }
    return .{ .arena = arena, .items = try items.toOwnedSlice(a), .token = token };
}

// ---- request bodies ---------------------------------------------------------------------------------------

/// PROPFIND for the names, etags and kinds of what is in a collection (Depth: 1).
pub const propfind_collection =
    "<?xml version=\"1.0\" encoding=\"utf-8\"?>" ++
    "<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\" xmlns:cs=\"http://calendarserver.org/ns/\">" ++
    "<d:prop><d:getetag/><d:resourcetype/><d:displayname/><cs:getctag/></d:prop></d:propfind>";

/// PROPFIND (Depth: 0) asking where the user's principal and calendars are, and whether this is a calendar.
pub const propfind_discover =
    "<?xml version=\"1.0\" encoding=\"utf-8\"?>" ++
    "<d:propfind xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\">" ++
    "<d:prop><d:current-user-principal/><c:calendar-home-set/><d:resourcetype/><d:displayname/></d:prop></d:propfind>";

/// A calendar-query REPORT for the etags of every VEVENT and VTODO of a collection.
pub const report_etags =
    "<?xml version=\"1.0\" encoding=\"utf-8\"?>" ++
    "<c:calendar-query xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\">" ++
    "<d:prop><d:getetag/></d:prop>" ++
    "<c:filter><c:comp-filter name=\"VCALENDAR\"/></c:filter></c:calendar-query>";

// ---- tests ------------------------------------------------------------------------------------------------

test "a multistatus with different prefixes, entities and a failed property" {
    const a = std.testing.allocator;
    const body =
        "<?xml version=\"1.0\"?>\n<D:multistatus xmlns:D=\"DAV:\" xmlns:C=\"urn:ietf:params:xml:ns:caldav\">\n" ++
        "<D:response><D:href>/cal/user/work/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/><C:calendar/></D:resourcetype>" ++
        "<D:displayname>Work &amp; Co</D:displayname><CS:getctag xmlns:CS=\"x\">ctag-7</CS:getctag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>\n" ++
        "<d:response xmlns:d=\"DAV:\"><d:href>/cal/user/work/a%20b.ics</d:href><d:propstat><d:prop><d:getetag>&quot;e1&quot;</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>" ++
        "<d:propstat><d:prop><d:displayname/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>" ++
        "<response xmlns=\"DAV:\"><href>/cal/user/work/gone.ics</href><status>HTTP/1.1 404 Not Found</status></response>" ++
        "</D:multistatus>";
    var m = try parseMultistatus(a, body);
    defer m.deinit();
    try std.testing.expectEqual(@as(usize, 3), m.items.len);
    try std.testing.expect(m.items[0].is_collection and m.items[0].is_calendar);
    try std.testing.expectEqualStrings("Work & Co", m.items[0].displayname);
    try std.testing.expectEqualStrings("ctag-7", m.token);
    try std.testing.expectEqualStrings("/cal/user/work/a%20b.ics", m.items[1].href);
    try std.testing.expectEqualStrings("\"e1\"", m.items[1].etag);
    try std.testing.expect(!m.items[1].is_collection);
    try std.testing.expectEqual(@as(u16, 404), m.items[2].status);
}

test "principal and calendar home are read" {
    const a = std.testing.allocator;
    var m = try parseMultistatus(a, "<d:multistatus xmlns:d=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><d:response><d:href>/</d:href><d:propstat><d:prop>" ++
        "<d:current-user-principal><d:href>/principals/ann/</d:href></d:current-user-principal>" ++
        "<c:calendar-home-set><d:href>/home/ann/</d:href></c:calendar-home-set></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>");
    defer m.deinit();
    try std.testing.expectEqualStrings("/principals/ann/", m.items[0].principal);
    try std.testing.expectEqualStrings("/home/ann/", m.items[0].home_set);
}

test "calendar-data in CDATA and with entities" {
    const a = std.testing.allocator;
    const body = "<multistatus xmlns=\"DAV:\" xmlns:c=\"urn:ietf:params:xml:ns:caldav\"><response><href>/a.ics</href><propstat><prop><getetag>\"1\"</getetag>" ++
        "<c:calendar-data><![CDATA[BEGIN:VCALENDAR\r\nSUMMARY:a & b <c>\r\nEND:VCALENDAR\r\n]]></c:calendar-data></prop><status>HTTP/1.1 200 OK</status></propstat></response>" ++
        "<response><href>/b.ics</href><propstat><prop><c:calendar-data>SUMMARY:x &amp; y &#233;</c:calendar-data></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>";
    var m = try parseMultistatus(a, body);
    defer m.deinit();
    try std.testing.expectEqual(@as(usize, 2), m.items.len);
    try std.testing.expect(std.mem.indexOf(u8, m.items[0].calendar_data, "SUMMARY:a & b <c>") != null);
    try std.testing.expectEqualStrings("SUMMARY:x & y \u{e9}", m.items[1].calendar_data);
}

test "not a multistatus, broken XML, and hostile input" {
    const a = std.testing.allocator;
    var none = try parseMultistatus(a, "<html><body>Login</body></html>");
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
    try std.testing.expectError(error.BadXml, parseMultistatus(a, "<a><b></a>"));
    try std.testing.expectError(error.BadXml, parseMultistatus(a, ""));
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(a);
    for (0..200) |_| try deep.appendSlice(a, "<a>");
    try std.testing.expectError(error.BadXml, parseMultistatus(a, deep.items));
    // A DTD (and so any entity bomb) is refused outright.
    try std.testing.expectError(error.BadXml, parseMultistatus(a, "<!DOCTYPE d [<!ENTITY x \"y\">]><multistatus xmlns=\"DAV:\"/>"));
}

test "the namespace decides, not the prefix" {
    const a = std.testing.allocator;
    // "D:" bound to something else is not DAV: and gives nothing.
    var m = try parseMultistatus(a, "<D:multistatus xmlns:D=\"urn:other\"><D:response><D:href>/x</D:href></D:response></D:multistatus>");
    defer m.deinit();
    try std.testing.expectEqual(@as(usize, 0), m.items.len);
}

test "fuzz: any bytes parse without failing or running away" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [400]u8 = undefined;
            const n = smith.slice(&buf);
            if (parseMultistatus(std.testing.allocator, buf[0..n])) |*m| {
                var mm = m.*;
                mm.deinit();
            } else |_| {}
        }
    }.run, .{ .corpus = &.{
        "", "<multistatus xmlns=\"DAV:\"><response><href>/x</href></response></multistatus>", "<![CDATA[", "<a b=\"", "<!--", "&#x;&",
    } });
}
