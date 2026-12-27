// SPDX-License-Identifier: GPL-2.0-or-later
//! Two-way sync of one CalDAV calendar with the local calendar.toml.
//!
//! The server's calendar (a collection URL) is kept as a local calendar of the same id: its events and tasks are
//! in calendar.toml with `calendar = <id>`. A state file remembers, for each UID, the resource it lives in, the
//! ETag it had when last synced and a fingerprint of the local copy then. From that:
//!
//!   new here                    -> PUT (If-None-Match: *)
//!   changed here, same ETag     -> PUT (If-Match: the ETag)
//!   changed here and there      -> a conflict: the server's version is kept (the local one is saved in a file)
//!   new or changed there        -> GET, replacing the local copy
//!   gone there, unchanged here  -> removed here
//!   gone here                   -> DELETE (If-Match: the ETag), unless it changed there meanwhile (then it comes back)
//!
//! Nothing is sent that the user did not make or already had: a resource the sync cannot read is left alone, and
//! one whose address is outside the collection or on another server is ignored.

const std = @import("std");
const config_mod = @import("config.zig");
const events = @import("events.zig");
const todos = @import("todos.zig");
const ics = @import("ics.zig");
const dav = @import("dav.zig");
const davxml = @import("davxml.zig");
const fsio = @import("fsio.zig");

const Config = config_mod.Config;

pub const Account = struct {
    /// The id of the local calendar the server's events are kept in (letters, digits, - and _).
    id: []const u8,
    /// The calendar collection, ending in '/': https://host/dav/user/work/
    url: []const u8,
    user: []const u8,
};

pub const Result = struct {
    pulled: usize = 0,
    pushed: usize = 0,
    deleted_remote: usize = 0,
    deleted_local: usize = 0,
    conflicts: usize = 0,
    /// Resources that could not be read as a calendar (left as they are).
    skipped: usize = 0,
    /// Items fetched again instead of being deleted on the server, because so much was missing here.
    restored: usize = 0,
    /// Items the server refused to take, delete or give. They are tried again at the next sync.
    failed: usize = 0,
};

pub const Error = error{
    AuthFailed,
    NoSuchCalendar,
    ServerError,
    BadAddress,
    MalformedConfig,
    StateUnreadable,
} || dav.Error || std.mem.Allocator.Error || std.Io.Cancelable;

const max_state_bytes = 64 * 1024 * 1024;
/// The most resources one sync handles.
pub const max_resources = 20_000;

// ---- addresses ----------------------------------------------------------------------------------------

/// `scheme://authority` of a URL.
fn originOf(url: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, url, "://") orelse return null;
    const rest = url[i + 3 ..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return url[0 .. i + 3 + slash];
}

fn pathOf(url: []const u8) []const u8 {
    const o = originOf(url) orelse return "/";
    const p = url[o.len..];
    const cut = std.mem.indexOfAny(u8, p, "?#") orelse p.len;
    return if (cut == 0) "/" else p[0..cut];
}

fn percentDecode(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%' and i + 2 < text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16)) |b| {
                try out.append(a, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, text[i]);
    }
    return out.toOwnedSlice(a);
}

fn percentEncode(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '/' or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.toOwnedSlice(a);
}

fn hasControl(text: []const u8) bool {
    for (text) |c| if (c < 0x20 or c == 0x7f) return true;
    return false;
}

/// The decoded path of a resource the server listed, if it is one of this collection's own: under its path, an
/// .ics file, and on the same server when it is a full address.
fn resourcePath(a: std.mem.Allocator, base_url: []const u8, href: []const u8) !?[]u8 {
    var path: []const u8 = href;
    if (std.mem.indexOf(u8, href, "://") != null) {
        const o = originOf(base_url) orelse return null;
        if (!std.mem.startsWith(u8, href, o) or (href.len > o.len and href[o.len] != '/')) return null;
        path = href[o.len..];
    }
    const cut = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
    path = path[0..cut];
    if (path.len == 0 or path[0] != '/') return null;
    const decoded = try percentDecode(a, path);
    errdefer a.free(decoded);
    const base_path = try percentDecode(a, pathOf(base_url));
    defer a.free(base_path);
    if (hasControl(decoded) or std.mem.indexOf(u8, decoded, "/../") != null or std.mem.endsWith(u8, decoded, "/..")) {
        a.free(decoded);
        return null;
    }
    if (!std.mem.startsWith(u8, decoded, base_path) or decoded.len <= base_path.len or !std.ascii.endsWithIgnoreCase(decoded, ".ics")) {
        a.free(decoded);
        return null;
    }
    return decoded;
}

fn urlFor(a: std.mem.Allocator, base_url: []const u8, decoded_path: []const u8) ![]u8 {
    const o = originOf(base_url) orelse return error.BadAddress;
    const enc = try percentEncode(a, decoded_path);
    defer a.free(enc);
    return std.fmt.allocPrint(a, "{s}{s}", .{ o, enc });
}

/// A file name for a UID: letters, digits and - _ . only.
fn nameFor(a: std.mem.Allocator, uid: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (uid) |c| {
        if (out.items.len >= 80) break;
        try out.append(a, if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') c else '_');
    }
    if (out.items.len == 0) try out.appendSlice(a, "event");
    // A name that is only dots would be a path.
    if (std.mem.allEqual(u8, out.items, '.')) out.items[0] = '_';
    try out.appendSlice(a, ".ics");
    return out.toOwnedSlice(a);
}

// ---- local groups -----------------------------------------------------------------------------------------

/// The UID that groups an event with the rest of its series (a changed occurrence is "UID#day").
fn groupUid(a: std.mem.Allocator, ev: *const events.Event) ![]const u8 {
    if (ev.uid.len == 0) return std.fmt.allocPrint(a, "{s}@dkde", .{ev.id});
    if (ev.recurrence.len > 0) if (std.mem.lastIndexOfScalar(u8, ev.uid, '#')) |i| {
        // Only the day number this program adds; a '#' can be part of a real UID.
        const tail = ev.uid[i + 1 ..];
        if (tail.len > 0 and for (tail) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true) return ev.uid[0..i];
    };
    return ev.uid;
}

fn todoUid(a: std.mem.Allocator, t: *const todos.Todo) ![]const u8 {
    if (t.uid.len == 0) return std.fmt.allocPrint(a, "{s}@dkde", .{t.id});
    return t.uid;
}

const Group = struct {
    uid: []const u8,
    ev: std.ArrayList(usize) = .empty,
    td: std.ArrayList(usize) = .empty,
};

const fixed_stamp = "20000101T000000Z";

/// What the group would be on the server: the VCALENDAR text, without the local calendar id.
fn bodyOf(a: std.mem.Allocator, evs: []const events.Event, tds: []const todos.Todo, g: *const Group, stamp: []const u8) ![]u8 {
    var plain_ev: std.ArrayList(events.Event) = .empty;
    for (g.ev.items) |i| {
        var e = evs[i];
        e.calendar = "";
        try plain_ev.append(a, e);
    }
    var plain_td: std.ArrayList(todos.Todo) = .empty;
    for (g.td.items) |i| {
        var t = tds[i];
        t.calendar = "";
        try plain_td.append(a, t);
    }
    const cal = try ics.write(a, plain_ev.items, stamp);
    if (plain_td.items.len == 0) return cal;
    const blocks = try todos.writeBlocks(a, plain_td.items, stamp);
    const end = "END:VCALENDAR";
    const at = std.mem.lastIndexOf(u8, cal, end) orelse return cal;
    return std.mem.concat(a, u8, &.{ cal[0..at], blocks, cal[at..] });
}

fn fingerprintOf(a: std.mem.Allocator, evs: []const events.Event, tds: []const todos.Todo, g: *const Group) !u64 {
    const body = try bodyOf(a, evs, tds, g, fixed_stamp);
    return std.hash.Wyhash.hash(0, body);
}

// ---- the state file ---------------------------------------------------------------------------------------

/// `cancelled`: the resource holds only cancelled events, so there is no local copy of it, on purpose.
const Seen = struct { href: []const u8, etag: []const u8, fp: u64, cancelled: bool = false };

fn readState(a: std.mem.Allocator, path: []const u8) !std.StringHashMapUnmanaged(Seen) {
    var map: std.StringHashMapUnmanaged(Seen) = .empty;
    const text = (fsio.readFile(a, path, max_state_bytes) catch return error.StateUnreadable) orelse return map;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '\t');
        const uid = f.next() orelse continue;
        const href = f.next() orelse continue;
        const etag = f.next() orelse continue;
        const fp_text = f.next() orelse continue;
        if (uid.len == 0 or href.len == 0) continue;
        const cancelled = std.mem.eql(u8, fp_text, "cancelled");
        const fp = if (cancelled) 0 else std.fmt.parseInt(u64, fp_text, 16) catch continue;
        try map.put(a, uid, .{ .href = href, .etag = etag, .fp = fp, .cancelled = cancelled });
    }
    return map;
}

fn writeState(a: std.mem.Allocator, path: []const u8, map: *const std.StringHashMapUnmanaged(Seen)) !void {
    var out: std.ArrayList(u8) = .empty;
    var it = map.iterator();
    while (it.next()) |e| {
        if (hasControl(e.key_ptr.*) or hasControl(e.value_ptr.href) or hasControl(e.value_ptr.etag)) continue;
        try out.print(a, "{s}\t{s}\t{s}\t", .{ e.key_ptr.*, e.value_ptr.href, e.value_ptr.etag });
        if (e.value_ptr.cancelled) try out.appendSlice(a, "cancelled\n") else try out.print(a, "{x}\n", .{e.value_ptr.fp});
    }
    if (std.fs.path.dirname(path)) |dir| fsio.makePath(dir) catch {};
    fsio.writePrivateFile(path, out.items) catch return error.StateUnreadable;
}

/// A resource name as part of a file name: a long one is cut and given a hash, so that the file can be written
/// (a name over about 230 bytes would fail every sync).
fn sidecarName(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (name.len <= 100) return name;
    return std.fmt.allocPrint(a, "{s}-{x}", .{ name[0..64], std.hash.Wyhash.hash(0, name) });
}

/// Keeps the server's copy of what is about to be overwritten, and returns it so that what dkde does not model
/// (attendees, the organizer, links) can be put back into the push (`ics.mergeUnmodeled`). The copy on disk is the
/// way back if that goes wrong. One copy per item.
fn keepReplaced(a: std.mem.Allocator, io: std.Io, url: []const u8, creds: dav.Creds, state_path: []const u8, name: []const u8) ![]const u8 {
    var res = try dav.send(a, io, .{ .method = "GET", .url = url, .creds = creds });
    defer res.deinit();
    if (res.status == 401) return error.AuthFailed;
    if (res.status != 200) return error.Refused;
    const path = try std.fmt.allocPrint(a, "{s}.replaced-{s}", .{ state_path, try sidecarName(a, name) });
    if (std.fs.path.dirname(path)) |dir| fsio.makePath(dir) catch {};
    fsio.writePrivateFile(path, res.body) catch return error.StateUnreadable;
    return try a.dupe(u8, res.body);
}

/// The local version of an item that is about to give way to the server's.
fn keepLocal(a: std.mem.Allocator, state_path: []const u8, name: []const u8, body: []const u8) !void {
    const path = try std.fmt.allocPrint(a, "{s}.conflict-{s}", .{ state_path, try sidecarName(a, name) });
    if (std.fs.path.dirname(path)) |dir| fsio.makePath(dir) catch {};
    fsio.writePrivateFile(path, body) catch return error.StateUnreadable;
}

/// One item the server would not handle: counted, and the rest of the sync goes on. A sign-in that stopped
/// working ends it.
fn refused(status: u16, result: *Result) Error!void {
    if (status == 401) return error.AuthFailed;
    result.failed += 1;
}

// ---- the sync -----------------------------------------------------------------------------------------------

const Remote = struct { href: []const u8, etag: []const u8 };

fn statusError(status: u16) Error {
    return switch (status) {
        401, 403 => error.AuthFailed,
        404, 410 => error.NoSuchCalendar,
        else => error.ServerError,
    };
}

const Listing = struct {
    map: std.StringArrayHashMapUnmanaged(Remote),
    /// Something may be there that the map does not hold, so "not listed" does not mean "deleted".
    incomplete: bool,
};

fn listRemote(a: std.mem.Allocator, io: std.Io, acct: Account, creds: dav.Creds) !Listing {
    var res = try dav.send(a, io, .{ .method = "PROPFIND", .url = acct.url, .creds = creds, .depth = 1, .body = davxml.propfind_collection, .content_type = "application/xml; charset=utf-8" });
    defer res.deinit();
    if (res.status != 207) return statusError(res.status);
    var ms = davxml.parseMultistatus(a, res.body) catch return error.ServerError;
    defer ms.deinit();
    var map: std.StringArrayHashMapUnmanaged(Remote) = .empty;
    var incomplete = ms.items.len >= davxml.max_responses;
    for (ms.items) |item| {
        if (item.is_collection) continue;
        if (item.etag.len == 0) {
            incomplete = true;
            continue;
        }
        if (map.count() >= max_resources) {
            incomplete = true;
            break;
        }
        const decoded = (try resourcePath(a, acct.url, item.href)) orelse {
            // An item under another form of the address, not some other kind of file.
            if (std.ascii.endsWithIgnoreCase(item.href, ".ics")) incomplete = true;
            continue;
        };
        try map.put(a, decoded, .{ .href = decoded, .etag = try a.dupe(u8, item.etag) });
    }
    return .{ .map = map, .incomplete = incomplete };
}

/// Syncs the calendar `acct` with `cfg` (calendar.toml). `state_path` is where the state of this account is
/// kept. `stamp` is the UTC time now as "20261031T120000Z".
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: *Config,
    acct: Account,
    password: []const u8,
    state_path: []const u8,
    utc_to_local: ?ics.UtcToLocal,
    stamp: []const u8,
) !Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var result: Result = .{};

    if (acct.url.len == 0 or acct.url[acct.url.len - 1] != '/') return error.BadAddress;
    _ = try dav.target(acct.url);
    const creds: dav.Creds = .{ .user = acct.user, .password = password };

    cfg.reload() catch return error.MalformedConfig;
    const had_file = cfg.userFileExists() catch return error.MalformedConfig;
    if (cfg.user_malformed) return error.MalformedConfig;

    const listing = try listRemote(a, io, acct, creds);
    var remote = listing.map;
    var state = try readState(a, state_path);
    // Whatever is done is remembered, also when a later step fails.
    defer writeState(a, state_path, &state) catch |e| std.log.warn("dav: the sync state could not be written ({t}); the next sync may fetch some items again", .{e});

    var ev_list = events.load(gpa, cfg) catch return error.MalformedConfig;
    defer ev_list.deinit();
    var td_list = todos.load(gpa, cfg) catch return error.MalformedConfig;
    defer td_list.deinit();

    // The local groups of this calendar.
    var groups: std.StringArrayHashMapUnmanaged(Group) = .empty;
    for (ev_list.items, 0..) |*ev, i| {
        if (!std.mem.eql(u8, ev.calendar, acct.id)) continue;
        const uid = try groupUid(a, ev);
        const e = try groups.getOrPut(a, uid);
        if (!e.found_existing) e.value_ptr.* = .{ .uid = uid };
        try e.value_ptr.ev.append(a, i);
    }
    for (td_list.items, 0..) |*t, i| {
        if (!std.mem.eql(u8, t.calendar, acct.id)) continue;
        const uid = try todoUid(a, t);
        const e = try groups.getOrPut(a, uid);
        if (!e.found_existing) e.value_ptr.* = .{ .uid = uid };
        try e.value_ptr.td.append(a, i);
    }

    // Which uids must be fetched after the pushes (new or changed on the server, or lost conflicts).
    var to_pull: std.StringArrayHashMapUnmanaged(void) = .empty; // decoded hrefs
    var need_etag: std.ArrayList([]const u8) = .empty; // uids pushed without an ETag in the answer
    var taken_names: std.StringHashMapUnmanaged(void) = .empty;
    // Resources this run wrote: what the listing taken before says about them is out of date.
    var pushed_hrefs: std.StringHashMapUnmanaged(void) = .empty;
    for (remote.keys()) |k| try taken_names.put(a, std.fs.path.basename(k), {});

    // -- items with no state that the server already has (a lost or new state file, or a calendar kept
    // elsewhere first): the same UID is the same item. Without this, such an item would be put on the server
    // a second time under a name of its own, and every other client would then show it twice.
    var adopted: std.StringHashMapUnmanaged(void) = .empty;
    {
        var unknown_here = false;
        for (groups.keys()) |uid| {
            if (!state.contains(uid)) {
                unknown_here = true;
                break;
            }
        }
        var known: std.StringHashMapUnmanaged(void) = .empty;
        var sit = state.iterator();
        while (sit.next()) |e| try known.put(a, e.value_ptr.href, {});
        if (unknown_here) for (remote.values()) |r| {
            if (known.contains(r.href)) continue;
            const url = try urlFor(a, acct.url, r.href);
            var res = try dav.send(a, io, .{ .method = "GET", .url = url, .creds = creds });
            defer res.deinit();
            // Anything not fetched or not understood is left to the ordinary steps below.
            if (res.status != 200) continue;
            const peek = (try peekRemote(a, gpa, res.body, utc_to_local)) orelse continue;
            const g = groups.getPtr(peek.uid) orelse continue;
            if (state.contains(peek.uid) or adopted.contains(peek.uid)) continue;
            const fp = try fingerprintOf(a, ev_list.items, td_list.items, g);
            if (fp == peek.fp) {
                // Same on both sides: remember it, change nothing.
                try state.put(a, try a.dupe(u8, peek.uid), .{ .href = r.href, .etag = r.etag, .fp = fp });
            } else {
                // Different: the server's version is kept, as for any conflict, and ours is saved in a file.
                try keepLocal(a, state_path, std.fs.path.basename(r.href), try bodyOf(a, ev_list.items, td_list.items, g, stamp));
                result.conflicts += 1;
                try to_pull.put(a, r.href, {});
            }
            try adopted.put(a, try a.dupe(u8, peek.uid), {});
        };
    }

    // -- here -> there
    for (groups.values()) |*g| {
        const fp = try fingerprintOf(a, ev_list.items, td_list.items, g);
        const seen = state.get(g.uid);
        if (seen == null) {
            if (adopted.contains(g.uid)) continue; // the server has it (see above)
            // New here.
            const name = blk: {
                var n = try nameFor(a, g.uid);
                var k: u32 = 2;
                while (taken_names.contains(n)) : (k += 1) {
                    const stem = n[0 .. n.len - ".ics".len];
                    n = try std.fmt.allocPrint(a, "{s}-{d}.ics", .{ stem, k });
                }
                break :blk n;
            };
            try taken_names.put(a, name, {});
            const href = try std.fmt.allocPrint(a, "{s}{s}", .{ pathOf(acct.url), name });
            const decoded = try percentDecode(a, href);
            const body = try bodyOf(a, ev_list.items, td_list.items, g, stamp);
            const url = try urlFor(a, acct.url, decoded);
            var res = try dav.send(a, io, .{ .method = "PUT", .url = url, .creds = creds, .body = body, .content_type = "text/calendar; charset=utf-8", .if_none_match = "*" });
            defer res.deinit();
            if (res.status == 201 or res.status == 204 or res.status == 200) {
                try state.put(a, try a.dupe(u8, g.uid), .{ .href = decoded, .etag = try a.dupe(u8, res.etag), .fp = fp });
                try pushed_hrefs.put(a, decoded, {});
                if (res.etag.len == 0) try need_etag.append(a, try a.dupe(u8, g.uid));
                result.pushed += 1;
            } else if (res.status == 412) {
                result.conflicts += 1;
            } else try refused(res.status, &result);
            continue;
        }
        const s = seen.?;
        if (s.fp == fp) continue; // unchanged here; the server side is looked at below
        const there = remote.get(s.href);
        if (there != null and !std.mem.eql(u8, there.?.etag, s.etag)) {
            // Changed on both sides: the server's version is kept.
            try keepLocal(a, state_path, std.fs.path.basename(s.href), try bodyOf(a, ev_list.items, td_list.items, g, stamp));
            result.conflicts += 1;
            try to_pull.put(a, s.href, {});
            continue;
        }
        var body = try bodyOf(a, ev_list.items, td_list.items, g, stamp);
        const url = try urlFor(a, acct.url, s.href);
        if (there != null) {
            const theirs = keepReplaced(a, io, url, creds, state_path, std.fs.path.basename(s.href)) catch |err| switch (err) {
                // No copy, no overwrite.
                error.Refused => {
                    result.failed += 1;
                    continue;
                },
                else => return err,
            };
            // What the server has of this item that dkde does not model goes back in with the edit.
            body = ics.mergeUnmodeled(a, body, theirs) catch body;
        }
        var res = if (there != null)
            try dav.send(a, io, .{ .method = "PUT", .url = url, .creds = creds, .body = body, .content_type = "text/calendar; charset=utf-8", .if_match = s.etag })
        else
            try dav.send(a, io, .{ .method = "PUT", .url = url, .creds = creds, .body = body, .content_type = "text/calendar; charset=utf-8", .if_none_match = "*" });
        defer res.deinit();
        if (res.status == 201 or res.status == 204 or res.status == 200) {
            try state.put(a, try a.dupe(u8, g.uid), .{ .href = s.href, .etag = try a.dupe(u8, res.etag), .fp = fp });
            try pushed_hrefs.put(a, s.href, {});
            if (res.etag.len == 0) try need_etag.append(a, try a.dupe(u8, g.uid));
            result.pushed += 1;
        } else if (res.status == 412) {
            result.conflicts += 1;
            if (there != null) {
                try keepLocal(a, state_path, std.fs.path.basename(s.href), body);
                try to_pull.put(a, s.href, {});
            }
        } else try refused(res.status, &result);
    }

    // -- deleted here -> delete there
    var gone_here: std.ArrayList([]const u8) = .empty;
    {
        var it = state.iterator();
        while (it.next()) |e| if (!e.value_ptr.cancelled and !groups.contains(e.key_ptr.*)) try gone_here.append(a, e.key_ptr.*);
    }
    // Losing the whole file, or most of the calendar at once, looks like a reset or a lost file, not like
    // someone deleting events: forget what was synced, so the server's copies come back.
    const lost = gone_here.items.len > 0 and
        (!had_file or (gone_here.items.len >= 3 and gone_here.items.len * 2 > liveCount(&state)));
    if (lost) {
        for (gone_here.items) |uid| {
            if (remote.contains(state.get(uid).?.href)) result.restored += 1;
            _ = state.remove(uid);
        }
        gone_here.clearRetainingCapacity();
    }
    for (gone_here.items) |uid| {
        const s = state.get(uid).?;
        const there = remote.get(s.href);
        if (there == null) {
            if (!listing.incomplete) _ = state.remove(uid); // gone on both sides
            continue;
        }
        if (!std.mem.eql(u8, there.?.etag, s.etag)) {
            // Changed there since: it is not deleted, it comes back.
            result.conflicts += 1;
            try to_pull.put(a, s.href, {});
            _ = state.remove(uid);
            continue;
        }
        const url = try urlFor(a, acct.url, s.href);
        var res = try dav.send(a, io, .{ .method = "DELETE", .url = url, .creds = creds, .if_match = s.etag });
        defer res.deinit();
        if (res.status == 204 or res.status == 200 or res.status == 404) {
            _ = state.remove(uid);
            _ = remote.orderedRemove(s.href);
            result.deleted_remote += 1;
        } else if (res.status == 412) {
            result.conflicts += 1;
            try to_pull.put(a, s.href, {});
            _ = state.remove(uid);
        } else try refused(res.status, &result);
    }

    // -- there -> here: what is new there, changed there, or gone there
    {
        var by_href: std.StringHashMapUnmanaged([]const u8) = .empty; // href -> uid
        var it = state.iterator();
        while (it.next()) |e| try by_href.put(a, e.value_ptr.href, e.key_ptr.*);
        for (remote.values()) |r| {
            if (by_href.get(r.href)) |uid| {
                const s = state.get(uid).?;
                if (pushed_hrefs.contains(r.href)) continue;
                if (!std.mem.eql(u8, s.etag, r.etag)) try to_pull.put(a, r.href, {});
            } else {
                try to_pull.put(a, r.href, {});
            }
        }
        // Gone there while unchanged here: removed here.
        var gone: std.ArrayList([]const u8) = .empty;
        var it2 = state.iterator();
        var forget: std.ArrayList([]const u8) = .empty;
        while (it2.next()) |e| {
            if (listing.incomplete) break;
            if (remote.contains(e.value_ptr.href) or pushed_hrefs.contains(e.value_ptr.href)) continue;
            if (e.value_ptr.cancelled) {
                try forget.append(a, e.key_ptr.*);
                continue;
            }
            const g = groups.getPtr(e.key_ptr.*) orelse continue;
            if ((try fingerprintOf(a, ev_list.items, td_list.items, g)) == e.value_ptr.fp) try gone.append(a, e.key_ptr.*);
        }
        for (forget.items) |uid| _ = state.remove(uid);
        // The server losing most of the calendar at once (an empty or cut-off answer) looks like a fault there,
        // not like deletions: keep the local copies, as the other direction does.
        if (gone.items.len >= 3 and gone.items.len * 2 > liveCount(&state)) {
            std.log.warn("dav: the server lists {d} of {d} synced items as gone; keeping the local copies", .{ gone.items.len, liveCount(&state) });
            gone.clearRetainingCapacity();
        }
        for (gone.items) |uid| {
            const g = groups.getPtr(uid).?;
            try removeGroup(a, cfg, ev_list.items, td_list.items, g);
            _ = state.remove(uid);
            result.deleted_local += 1;
        }
    }

    var pending: Pending = .{ .gpa = gpa };
    defer pending.deinit(a);
    // What was fetched is written also when a later fetch fails; it is remembered only once it is written.
    errdefer pending.flush(a, cfg, &state) catch {};
    for (to_pull.keys()) |href| {
        const url = try urlFor(a, acct.url, href);
        var res = try dav.send(a, io, .{ .method = "GET", .url = url, .creds = creds });
        defer res.deinit();
        if (res.status == 404) continue;
        if (res.status != 200) {
            try refused(res.status, &result);
            continue;
        }
        const etag = if (res.etag.len > 0) try a.dupe(u8, res.etag) else (if (remote.get(href)) |r| r.etag else "");
        switch (try pullOne(a, gpa, cfg, acct, href, etag, res.body, utc_to_local, &state, &groups, ev_list.items, td_list.items, &pending)) {
            .pulled => result.pulled += 1,
            .cancelled => result.deleted_local += 1,
            .unchanged => {},
            .skipped => result.skipped += 1,
        }
        if (pending.items.items.len >= 200) try pending.flush(a, cfg, &state);
    }
    try pending.flush(a, cfg, &state);

    // -- ETags the server did not give with its answers to PUT
    if (need_etag.items.len > 0) {
        var fresh = try listRemote(a, io, acct, creds);
        for (need_etag.items) |uid| {
            const s = state.get(uid) orelse continue;
            if (fresh.map.get(s.href)) |r| try state.put(a, uid, .{ .href = s.href, .etag = r.etag, .fp = s.fp });
        }
    }
    return result;
}

fn removeGroup(a: std.mem.Allocator, cfg: *Config, evs: []const events.Event, tds: []const todos.Todo, g: *const Group) !void {
    var ids: std.ArrayList([]const u8) = .empty;
    for (g.ev.items) |i| try ids.append(a, evs[i].id);
    if (ids.items.len > 0) try events.removeMany(a, cfg, ids.items);
    for (g.td.items) |i| try todos.remove(a, cfg, tds[i].id);
}

fn liveCount(state: *const std.StringHashMapUnmanaged(Seen)) usize {
    var n: usize = 0;
    var it = state.valueIterator();
    while (it.next()) |s| {
        if (!s.cancelled) n += 1;
    }
    return n;
}

/// Fetched items waiting to be written, so that calendar.toml is written once for many of them.
const Pending = struct {
    const Item = struct { events: ics.Parsed, todos: todos.ParsedList, uid: []const u8, seen: Seen };

    gpa: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,

    fn deinit(self: *Pending, a: std.mem.Allocator) void {
        for (self.items.items) |*it| {
            it.events.deinit();
            it.todos.deinit();
        }
        self.items.deinit(a);
    }

    fn flush(self: *Pending, a: std.mem.Allocator, cfg: *Config, state: *std.StringHashMapUnmanaged(Seen)) !void {
        var evs: std.ArrayList(events.Event) = .empty;
        var tds: std.ArrayList(todos.Todo) = .empty;
        for (self.items.items) |*it| {
            try evs.appendSlice(a, it.events.events);
            try tds.appendSlice(a, it.todos.todos);
        }
        // The old local copies were removed when these were queued. If writing the new ones fails, forget that
        // they were seen: the next sync then fetches them again, instead of taking them for deleted here.
        errdefer for (self.items.items) |*it| {
            _ = state.remove(it.uid);
        };
        if (evs.items.len > 0) try events.saveMany(self.gpa, cfg, evs.items);
        if (tds.items.len > 0) try todos.saveMany(self.gpa, cfg, tds.items);
        for (self.items.items) |*it| {
            try state.put(a, it.uid, it.seen);
            it.events.deinit();
            it.todos.deinit();
        }
        self.items.clearRetainingCapacity();
    }
};

const Pulled = enum { pulled, cancelled, unchanged, skipped };

/// The id for a server's item whose own id is taken by something outside this calendar.
fn otherId(a: std.mem.Allocator, calendar: []const u8, key: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "i{x}", .{std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, calendar), key)});
}

/// True when the resource says nothing but that its events are off.
fn onlyCancelled(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var total: usize = 0;
    var off: usize = 0;
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (std.ascii.eqlIgnoreCase(l, "BEGIN:VEVENT")) total += 1;
        if (std.ascii.eqlIgnoreCase(l, "STATUS:CANCELLED")) off += 1;
        if (std.ascii.eqlIgnoreCase(l, "BEGIN:VTODO")) return false;
    }
    return total > 0 and off >= total;
}

/// The UID of the item in a fetched resource and the fingerprint it would have as a local copy, or null when
/// it is not a calendar with a UID (the same rules as `pullOne`).
fn peekRemote(a: std.mem.Allocator, gpa: std.mem.Allocator, text: []const u8, utc_to_local: ?ics.UtcToLocal) !?struct { uid: []const u8, fp: u64 } {
    if (std.mem.indexOf(u8, text, "BEGIN:VCALENDAR") == null) return null;
    var pe = ics.parse(gpa, text, utc_to_local) catch return null;
    defer pe.deinit();
    var pt = todos.parse(gpa, text, utc_to_local) catch return null;
    defer pt.deinit();
    if (pe.events.len == 0 and pt.todos.len == 0) return null;
    for (pe.events) |*ev| {
        if (ev.uid.len == 0) return null;
    }
    const uid: []const u8 = if (pe.events.len > 0) try groupUid(a, &pe.events[0]) else pt.todos[0].uid;
    if (uid.len == 0 or hasControl(uid)) return null;
    var g: Group = .{ .uid = uid };
    for (pe.events, 0..) |_, i| try g.ev.append(a, i);
    for (pt.todos, 0..) |_, i| try g.td.append(a, i);
    return .{ .uid = try a.dupe(u8, uid), .fp = try fingerprintOf(a, pe.events, pt.todos, &g) };
}

/// Reads a resource fetched from the server and queues it as the local copy. `skipped` when it is not a
/// calendar with a UID.
fn pullOne(
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    cfg: *Config,
    acct: Account,
    href: []const u8,
    etag: []const u8,
    text: []const u8,
    utc_to_local: ?ics.UtcToLocal,
    state: *std.StringHashMapUnmanaged(Seen),
    groups: *std.StringArrayHashMapUnmanaged(Group),
    old_evs: []const events.Event,
    old_tds: []const todos.Todo,
    pending: *Pending,
) !Pulled {
    if (std.mem.indexOf(u8, text, "BEGIN:VCALENDAR") == null) return .skipped;
    var pe = ics.parse(gpa, text, utc_to_local) catch return .skipped;
    var queued = false;
    defer if (!queued) pe.deinit();
    var pt = todos.parse(gpa, text, utc_to_local) catch return .skipped;
    defer if (!queued) pt.deinit();

    // The mark left for a resource that was cancelled and unknown until then.
    const mark = try std.fmt.allocPrint(a, "!{s}", .{href});
    if (pe.events.len == 0 and pt.todos.len == 0) {
        if (!onlyCancelled(text)) return .skipped;
        var key: []const u8 = mark;
        var it = state.iterator();
        while (it.next()) |e| if (std.mem.eql(u8, e.value_ptr.href, href)) {
            key = e.key_ptr.*;
        };
        var removed = false;
        if (groups.getPtr(key)) |g| {
            try removeGroup(a, cfg, old_evs, old_tds, g);
            removed = true;
        }
        try state.put(a, key, .{ .href = try a.dupe(u8, href), .etag = try a.dupe(u8, etag), .fp = 0, .cancelled = true });
        return if (removed) .cancelled else .unchanged;
    }

    const arena = pe.arena.allocator();
    for (pe.events) |*ev| {
        if (ev.uid.len == 0) return .skipped; // an event the server cannot tell from another
    }
    try ics.assignIds(arena, pe.events);
    for (pe.events) |*ev| {
        for (old_evs) |*old| {
            if (std.mem.eql(u8, old.id, ev.id) and !std.mem.eql(u8, old.calendar, acct.id)) {
                ev.id = try otherId(arena, acct.id, ev.id);
                break;
            }
        }
        ev.calendar = try arena.dupe(u8, acct.id);
    }
    for (pt.todos) |*t| {
        for (old_tds) |*old| {
            if (std.mem.eql(u8, old.id, t.id) and !std.mem.eql(u8, old.calendar, acct.id)) {
                t.id = try otherId(pt.arena.allocator(), acct.id, t.id);
                break;
            }
        }
        t.calendar = try pt.arena.allocator().dupe(u8, acct.id);
    }

    const uid: []const u8 = if (pe.events.len > 0) try groupUid(arena, &pe.events[0]) else pt.todos[0].uid;
    if (uid.len == 0 or hasControl(uid)) return .skipped;

    // The old local copy goes first; the new one may reuse its ids.
    if (groups.getPtr(uid)) |g| try removeGroup(a, cfg, old_evs, old_tds, g);
    _ = state.remove(mark);

    // The fingerprint of what will be local.
    var g: Group = .{ .uid = uid };
    for (pe.events, 0..) |_, i| try g.ev.append(a, i);
    for (pt.todos, 0..) |_, i| try g.td.append(a, i);
    const fp = try fingerprintOf(a, pe.events, pt.todos, &g);
    const seen: Seen = .{ .href = try a.dupe(u8, href), .etag = try a.dupe(u8, etag), .fp = fp };
    try pending.items.append(a, .{ .events = pe, .todos = pt, .uid = try a.dupe(u8, uid), .seen = seen });
    queued = true;
    return .pulled;
}

// ---- tests -----------------------------------------------------------------------------------------------------

const testing = std.testing;
const davtest = @import("davtest.zig");

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    cfg: Config,
    state: []const u8,
    server: *davtest.Server,
    url: []const u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const folder = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        const cfg: Config = .{
            .allocator = testing.allocator,
            .name = try testing.allocator.dupe(u8, "calendar.toml"),
            .doc = try @import("toml").Document.init(testing.allocator),
            .user_path_override = try std.fmt.allocPrintSentinel(a, "{s}/calendar.toml", .{folder}, 0),
        };
        const server = try davtest.Server.start(testing.allocator);
        var buf: [64]u8 = undefined;
        return .{ .tmp = tmp, .arena = arena, .cfg = cfg, .state = try std.fmt.allocPrint(a, "{s}/dav.state", .{folder}), .server = server, .url = try a.dupe(u8, server.url(&buf)) };
    }

    fn deinit(self: *Fixture) void {
        self.server.stop();
        self.cfg.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn sync(self: *Fixture) !Result {
        return self.syncAs("s3cret");
    }

    fn syncAs(self: *Fixture, password: []const u8) !Result {
        return run(testing.allocator, self.server.io(), &self.cfg, .{ .id = "work", .url = self.url, .user = "ann" }, password, self.state, null, "20261201T000000Z");
    }

    fn day() events.Date {
        return .{ .year = 2026, .month = 12, .day = 30 };
    }

    fn addEvent(self: *Fixture, id: []const u8, title: []const u8) !void {
        try events.save(testing.allocator, &self.cfg, .{ .id = id, .title = title, .date = day(), .end_date = day(), .start = 600, .end = 660, .calendar = "work" });
    }

    fn titleOf(self: *Fixture, id: []const u8) !?[]u8 {
        var list = try events.load(testing.allocator, &self.cfg);
        defer list.deinit();
        const ev = list.find(id) orelse return null;
        return try testing.allocator.dupe(u8, ev.title);
    }

    fn eventCount(self: *Fixture) !usize {
        var list = try events.load(testing.allocator, &self.cfg);
        defer list.deinit();
        return list.items.len;
    }
};

const remote_event = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//other//x//EN\r\nBEGIN:VEVENT\r\nUID:remote-1@other\r\nDTSTAMP:20261201T000000Z\r\nSUMMARY:From the server\r\nDTSTART:20261231T090000\r\nDTEND:20261231T100000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

fn remoteEventWith(a: std.mem.Allocator, title: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//other//x//EN\r\nBEGIN:VEVENT\r\nUID:remote-1@other\r\nDTSTAMP:20261201T000000Z\r\nSUMMARY:{s}\r\nDTSTART:20261231T090000\r\nDTEND:20261231T100000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n", .{title});
}

test "a new local event and task are pushed once" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.addEvent("a1", "Planning");
    try todos.save(testing.allocator, &f.cfg, .{ .id = "t1", .title = "Send invoice", .calendar = "work" });
    const r1 = try f.sync();
    try testing.expectEqual(@as(usize, 2), r1.pushed);
    try testing.expectEqual(@as(usize, 2), f.server.store.count());
    try testing.expect(std.mem.indexOf(u8, f.server.store.values()[0].body, "X-DKDE-CALENDAR") == null);
    try testing.expect(std.mem.indexOf(u8, f.server.store.values()[0].body, "BEGIN:VCALENDAR") != null);
    // Nothing more to say the second time: no write, no read.
    const puts = f.server.puts;
    const gets = f.server.gets;
    const r2 = try f.sync();
    try testing.expectEqual(@as(usize, 0), r2.pushed + r2.pulled + r2.deleted_local + r2.deleted_remote + r2.conflicts);
    try testing.expectEqual(puts, f.server.puts);
    try testing.expectEqual(gets, f.server.gets);
}

test "events of other calendars are not sent" {
    var f = try Fixture.init();
    defer f.deinit();
    try events.save(testing.allocator, &f.cfg, .{ .id = "p1", .title = "Private", .date = Fixture.day(), .end_date = Fixture.day(), .calendar = "" });
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 0), r.pushed);
    try testing.expectEqual(@as(usize, 0), f.server.store.count());
}

test "what is new on the server comes in, and changes both ways travel" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.server.seed("remote-1.ics", remote_event);
    const r1 = try f.sync();
    try testing.expectEqual(@as(usize, 1), r1.pulled);
    var list = try events.load(testing.allocator, &f.cfg);
    var local_id: []u8 = undefined;
    {
        defer list.deinit();
        try testing.expectEqual(@as(usize, 1), list.items.len);
        try testing.expectEqualStrings("From the server", list.items[0].title);
        try testing.expectEqualStrings("work", list.items[0].calendar);
        try testing.expectEqualStrings("remote-1@other", list.items[0].uid);
        local_id = try testing.allocator.dupe(u8, list.items[0].id);
    }
    defer testing.allocator.free(local_id);
    // Quiet when nothing changed.
    const r2 = try f.sync();
    try testing.expectEqual(@as(usize, 0), r2.pushed + r2.pulled);
    // Edited here: goes up with If-Match.
    var ev_copy: events.Event = undefined;
    {
        var l2 = try events.load(testing.allocator, &f.cfg);
        defer l2.deinit();
        ev_copy = l2.items[0];
        ev_copy.title = "Edited here";
        try events.save(testing.allocator, &f.cfg, ev_copy);
    }
    const r3 = try f.sync();
    try testing.expectEqual(@as(usize, 1), r3.pushed);
    try testing.expect(std.mem.indexOf(u8, f.server.get("remote-1.ics").?, "SUMMARY:Edited here") != null);
    // Edited there: comes down.
    const changed = try remoteEventWith(testing.allocator, "Edited there");
    defer testing.allocator.free(changed);
    try f.server.seed("remote-1.ics", changed);
    const r4 = try f.sync();
    try testing.expectEqual(@as(usize, 1), r4.pulled);
    const title = (try f.titleOf(local_id)).?;
    defer testing.allocator.free(title);
    try testing.expectEqualStrings("Edited there", title);
    try testing.expectEqual(@as(usize, 1), try f.eventCount());
}

test "changed on both sides: the server's version is kept and it is counted" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.server.seed("remote-1.ics", remote_event);
    _ = try f.sync();
    {
        var l = try events.load(testing.allocator, &f.cfg);
        defer l.deinit();
        var e = l.items[0];
        e.title = "Mine";
        try events.save(testing.allocator, &f.cfg, e);
    }
    const theirs = try remoteEventWith(testing.allocator, "Theirs");
    defer testing.allocator.free(theirs);
    try f.server.seed("remote-1.ics", theirs);
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 1), r.conflicts);
    var l = try events.load(testing.allocator, &f.cfg);
    defer l.deinit();
    try testing.expectEqualStrings("Theirs", l.items[0].title);
    try testing.expect(std.mem.indexOf(u8, f.server.get("remote-1.ics").?, "SUMMARY:Theirs") != null);
}

test "deletions travel both ways" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.addEvent("a1", "Mine");
    try f.server.seed("remote-1.ics", remote_event);
    _ = try f.sync();
    try testing.expectEqual(@as(usize, 2), f.server.store.count());
    // Deleted here -> deleted there.
    try events.remove(testing.allocator, &f.cfg, "a1");
    const r1 = try f.sync();
    try testing.expectEqual(@as(usize, 1), r1.deleted_remote);
    try testing.expectEqual(@as(usize, 1), f.server.store.count());
    // Deleted there -> deleted here.
    f.server.remove("remote-1.ics");
    const r2 = try f.sync();
    try testing.expectEqual(@as(usize, 1), r2.deleted_local);
    try testing.expectEqual(@as(usize, 0), try f.eventCount());
}

test "a lost or emptied calendar file does not empty the server" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.addEvent("a1", "One");
    try f.addEvent("a2", "Two");
    try f.addEvent("a3", "Three");
    _ = try f.sync();
    for ([_][]const u8{ "a1", "a2", "a3" }) |id| try events.remove(testing.allocator, &f.cfg, id);
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 0), r.deleted_remote);
    try testing.expectEqual(@as(usize, 3), r.restored);
    try testing.expectEqual(@as(usize, 3), f.server.store.count());
    try testing.expectEqual(@as(usize, 3), try f.eventCount());

    // The whole file gone.
    _ = std.c.unlink(f.cfg.user_path_override.?);
    const r2 = try f.sync();
    try testing.expectEqual(@as(usize, 0), r2.deleted_remote);
    try testing.expectEqual(@as(usize, 3), f.server.store.count());
    try testing.expectEqual(@as(usize, 3), try f.eventCount());
}

test "a long resource name does not make the sidecar file unwritable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [300]u8 = @splat('x');
    var other = long;
    other[299] = 'y';
    const short = try sidecarName(a, &long);
    try testing.expect(short.len < 100);
    try testing.expectEqualStrings("item.ics", try sidecarName(a, "item.ics"));
    try testing.expect(!std.mem.eql(u8, short, try sidecarName(a, &other)));
}

test "the server losing most of the calendar does not empty it here" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.addEvent("a1", "One");
    try f.addEvent("a2", "Two");
    try f.addEvent("a3", "Three");
    _ = try f.sync();
    try testing.expectEqual(@as(usize, 3), f.server.store.count());
    while (f.server.store.count() > 0) f.server.remove(f.server.store.keys()[0]);
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 0), r.deleted_local);
    try testing.expectEqual(@as(usize, 3), try f.eventCount());
}

test "the server's copy is kept before it is overwritten" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.server.seed("remote-1.ics", remote_event);
    _ = try f.sync();
    {
        var l = try events.load(testing.allocator, &f.cfg);
        defer l.deinit();
        var ev = l.items[0];
        ev.title = "Renamed here";
        try events.save(testing.allocator, &f.cfg, ev);
    }
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 1), r.pushed);
    const kept = try std.fmt.allocPrint(f.arena.allocator(), "{s}.replaced-remote-1.ics", .{f.state});
    const text = try fsio.readFile(testing.allocator, kept, 64 * 1024);
    defer testing.allocator.free(text.?);
    try testing.expect(std.mem.indexOf(u8, text.?, "PRODID:-//other//x//EN") != null);
}

test "an edit keeps the attendees and the link the server has (CAL-04)" {
    var f = try Fixture.init();
    defer f.deinit();
    const with_people = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//other//x//EN\r\nBEGIN:VEVENT\r\nUID:remote-1@other\r\nDTSTAMP:20261201T000000Z\r\nSUMMARY:From the server\r\n" ++
        "DTSTART:20261231T090000\r\nDTEND:20261231T100000\r\nORGANIZER;CN=Ann:mailto:ann@example.org\r\nATTENDEE;CN=Bob:mailto:bob@example.org\r\nURL:https://example.org/room\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try f.server.seed("remote-1.ics", with_people);
    _ = try f.sync();
    {
        var l = try events.load(testing.allocator, &f.cfg);
        defer l.deinit();
        var ev = l.items[0];
        ev.title = "Renamed here";
        try events.save(testing.allocator, &f.cfg, ev);
    }
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 1), r.pushed);
    const on_server = f.server.get("remote-1.ics").?;
    try testing.expect(std.mem.indexOf(u8, on_server, "SUMMARY:Renamed here") != null);
    try testing.expect(std.mem.indexOf(u8, on_server, "ATTENDEE;CN=Bob:mailto:bob@example.org") != null);
    try testing.expect(std.mem.indexOf(u8, on_server, "ORGANIZER;CN=Ann:mailto:ann@example.org") != null);
    try testing.expect(std.mem.indexOf(u8, on_server, "URL:https://example.org/room") != null);
    // Once more: still there after a second edit, not doubled.
    {
        var l = try events.load(testing.allocator, &f.cfg);
        defer l.deinit();
        var ev = l.items[0];
        ev.title = "Renamed again";
        try events.save(testing.allocator, &f.cfg, ev);
    }
    _ = try f.sync();
    const again = f.server.get("remote-1.ics").?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, again, "ATTENDEE;CN=Bob"));
    try testing.expect(std.mem.indexOf(u8, again, "SUMMARY:Renamed again") != null);
}

test "one refused item does not stop the rest" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.addEvent("a1", "Mine");
    try f.server.seed("remote-1.ics", remote_event);
    f.server.put_status = 403;
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 1), r.failed);
    try testing.expectEqual(@as(usize, 1), r.pulled);
    f.server.put_status = 0;
    try testing.expectEqual(@as(usize, 1), (try f.sync()).pushed);
}

test "an item without an ETag in the listing does not delete the local copy" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.server.seed("remote-1.ics", remote_event);
    _ = try f.sync();
    f.server.omit_list_etag = true;
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 0), r.deleted_local);
    try testing.expectEqual(@as(usize, 1), try f.eventCount());
}

test "a server item with a personal event's id does not take it over" {
    var f = try Fixture.init();
    defer f.deinit();
    try events.save(testing.allocator, &f.cfg, .{ .id = "ab12", .title = "Private", .date = Fixture.day(), .end_date = Fixture.day(), .calendar = "" });
    try f.server.seed("x.ics", "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:ab12@dkde\r\nSUMMARY:Server\r\nDTSTART:20261231T090000\r\nDTEND:20261231T100000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n");
    _ = try f.sync();
    try testing.expectEqual(@as(usize, 2), try f.eventCount());
    const title = (try f.titleOf("ab12")).?;
    defer testing.allocator.free(title);
    try testing.expectEqualStrings("Private", title);
}

/// A fresh state file: what a deleted or lost one leaves.
fn loseState(f: *Fixture) !void {
    f.state = try std.fmt.allocPrint(f.arena.allocator(), "{s}.lost", .{f.state});
}

test "state lost: the same UID on both sides is one item, nothing is put again" {
    var f = try Fixture.init();
    defer f.deinit();
    // The server names its resource as it likes; the UID is what makes it the same item.
    try f.server.seed("server-chose-this-name.ics", remote_event);
    _ = try f.sync();
    try testing.expectEqual(@as(usize, 1), try f.eventCount());
    const puts_before = f.server.puts;
    try loseState(&f);
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 0), r.pushed);
    try testing.expectEqual(@as(usize, 0), r.conflicts);
    try testing.expectEqual(puts_before, f.server.puts);
    try testing.expectEqual(@as(usize, 1), f.server.store.count());
    try testing.expectEqual(@as(usize, 1), try f.eventCount());
    // And it is a known item again: a change made here travels as an edit, not as a second resource.
    var l = try events.load(testing.allocator, &f.cfg);
    var ev = l.items[0];
    ev.title = "Edited after the loss";
    try events.save(testing.allocator, &f.cfg, ev);
    l.deinit();
    const r2 = try f.sync();
    try testing.expectEqual(@as(usize, 1), r2.pushed);
    try testing.expectEqual(@as(usize, 1), f.server.store.count());
    try testing.expect(std.mem.indexOf(u8, f.server.get("server-chose-this-name.ics").?, "SUMMARY:Edited after the loss") != null);
}

test "state lost: the same UID changed here and there keeps the server's, and puts nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.server.seed("server-chose-this-name.ics", remote_event);
    _ = try f.sync();
    var l = try events.load(testing.allocator, &f.cfg);
    var ev = l.items[0];
    ev.title = "Changed here";
    try events.save(testing.allocator, &f.cfg, ev);
    l.deinit();
    const puts_before = f.server.puts;
    try loseState(&f);
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 1), r.conflicts);
    try testing.expectEqual(@as(usize, 0), r.pushed);
    try testing.expectEqual(puts_before, f.server.puts);
    try testing.expectEqual(@as(usize, 1), f.server.store.count());
    try testing.expectEqual(@as(usize, 1), try f.eventCount());
    var l2 = try events.load(testing.allocator, &f.cfg);
    defer l2.deinit();
    try testing.expectEqualStrings("From the server", l2.items[0].title);
}

test "state lost: a UID on one side only still syncs, and nothing is deleted" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.addEvent("ab12", "Only here");
    try f.server.seed("remote-1.ics", remote_event);
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 1), r.pushed);
    try testing.expectEqual(@as(usize, 1), r.pulled);
    try testing.expectEqual(@as(usize, 2), f.server.store.count());
    try testing.expectEqual(@as(usize, 2), try f.eventCount());
    // Lose the state: both items are on both sides, so nothing is sent, fetched or removed.
    const puts_before = f.server.puts;
    try loseState(&f);
    const r2 = try f.sync();
    try testing.expectEqual(@as(usize, 0), r2.pushed + r2.deleted_remote + r2.deleted_local + r2.conflicts);
    try testing.expectEqual(puts_before, f.server.puts);
    try testing.expectEqual(@as(usize, 0), f.server.deletes);
    try testing.expectEqual(@as(usize, 2), f.server.store.count());
    try testing.expectEqual(@as(usize, 2), try f.eventCount());
}

test "a cancelled event removes the local copy and is not fetched again" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.server.seed("remote-1.ics", remote_event);
    _ = try f.sync();
    try f.server.seed("remote-1.ics", "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:remote-1@other\r\nSTATUS:CANCELLED\r\nDTSTART:20261231T090000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n");
    try testing.expectEqual(@as(usize, 1), (try f.sync()).deleted_local);
    try testing.expectEqual(@as(usize, 0), try f.eventCount());
    const gets = f.server.gets;
    const r = try f.sync();
    try testing.expectEqual(gets, f.server.gets);
    try testing.expectEqual(@as(usize, 0), r.deleted_remote);
    try testing.expectEqual(@as(usize, 1), f.server.store.count());
}

test "an event deleted here but changed there comes back" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.server.seed("remote-1.ics", remote_event);
    _ = try f.sync();
    var id: []u8 = undefined;
    {
        var l = try events.load(testing.allocator, &f.cfg);
        defer l.deinit();
        id = try testing.allocator.dupe(u8, l.items[0].id);
    }
    defer testing.allocator.free(id);
    try events.remove(testing.allocator, &f.cfg, id);
    const changed = try remoteEventWith(testing.allocator, "Changed meanwhile");
    defer testing.allocator.free(changed);
    try f.server.seed("remote-1.ics", changed);
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 0), r.deleted_remote);
    try testing.expectEqual(@as(usize, 1), f.server.store.count());
    try testing.expectEqual(@as(usize, 1), try f.eventCount());
}

test "a server that leaves the ETag off a PUT answer does not make the next sync pull" {
    var f = try Fixture.init();
    defer f.deinit();
    f.server.omit_put_etag = true;
    try f.addEvent("a1", "Planning");
    _ = try f.sync();
    const gets = f.server.gets;
    const r = try f.sync();
    try testing.expectEqual(@as(usize, 0), r.pulled + r.pushed);
    try testing.expectEqual(gets, f.server.gets);
}

test "a wrong password and a missing calendar are said, and nothing is changed" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.addEvent("a1", "Planning");
    try testing.expectError(error.AuthFailed, f.syncAs("wrong"));
    try testing.expectEqual(@as(usize, 0), f.server.store.count());
    f.server.propfind_status = 404;
    try testing.expectError(error.NoSuchCalendar, f.sync());
    f.server.propfind_status = 500;
    try testing.expectError(error.ServerError, f.sync());
    try testing.expectEqual(@as(usize, 1), try f.eventCount());
}

test "a series with a changed occurrence and an all-day event survive a round trip" {
    var f = try Fixture.init();
    defer f.deinit();
    const series =
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//other//x//EN\r\nBEGIN:VEVENT\r\nUID:weekly@other\r\nDTSTAMP:20261201T000000Z\r\nSUMMARY:Standup\r\nDTSTART:20261103T100000\r\nDTEND:20261103T110000\r\nRRULE:FREQ=WEEKLY;COUNT=6\r\nEXDATE:20261110T100000\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:weekly@other\r\nDTSTAMP:20261201T000000Z\r\nRECURRENCE-ID:20261117T100000\r\nSUMMARY:Standup (moved)\r\nDTSTART:20261118T120000\r\nDTEND:20261118T130000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try f.server.seed("weekly.ics", series);
    const r1 = try f.sync();
    try testing.expectEqual(@as(usize, 1), r1.pulled);
    try testing.expectEqual(@as(usize, 2), try f.eventCount());
    // Nothing is sent back for what came in.
    const r2 = try f.sync();
    try testing.expectEqual(@as(usize, 0), r2.pushed + r2.pulled + r2.conflicts);
    // Changing the title of the series goes up as one resource with both parts.
    {
        var l = try events.load(testing.allocator, &f.cfg);
        defer l.deinit();
        for (l.items) |e| if (e.recurrence.len == 0) {
            var c = e;
            c.title = "Daily standup";
            try events.save(testing.allocator, &f.cfg, c);
        };
    }
    const r3 = try f.sync();
    try testing.expectEqual(@as(usize, 1), r3.pushed);
    const body = f.server.get("weekly.ics").?;
    try testing.expect(std.mem.indexOf(u8, body, "SUMMARY:Daily standup") != null);
    try testing.expect(std.mem.indexOf(u8, body, "RECURRENCE-ID") != null);
    try testing.expectEqual(@as(usize, 1), f.server.store.count());
}

test "addresses outside the collection are ignored" {
    const a = testing.allocator;
    const base = "https://cal.example.org/dav/ann/work/";
    const ok = (try resourcePath(a, base, "/dav/ann/work/a%20b.ics")).?;
    defer a.free(ok);
    try testing.expectEqualStrings("/dav/ann/work/a b.ics", ok);
    const full = (try resourcePath(a, base, "https://cal.example.org/dav/ann/work/x.ics")).?;
    defer a.free(full);
    try testing.expect((try resourcePath(a, base, "https://evil.example.net/dav/ann/work/x.ics")) == null);
    try testing.expect((try resourcePath(a, base, "https://cal.example.org.evil.net/dav/ann/work/x.ics")) == null);
    try testing.expect((try resourcePath(a, base, "/dav/bob/work/x.ics")) == null);
    try testing.expect((try resourcePath(a, base, "/dav/ann/work/../../bob/x.ics")) == null);
    try testing.expect((try resourcePath(a, base, "/dav/ann/work/%2e%2e/x.ics")) == null);
    try testing.expect((try resourcePath(a, base, "/dav/ann/work/readme.txt")) == null);
    try testing.expect((try resourcePath(a, base, "/dav/ann/work/")) == null);
    try testing.expect((try resourcePath(a, base, "/dav/ann/work/a%0d%0ab.ics")) == null);
    try testing.expect((try resourcePath(a, base, "relative.ics")) == null);
}

test "names for UIDs are safe file names" {
    const a = testing.allocator;
    const n = try nameFor(a, "../../etc/passwd@x y");
    defer a.free(n);
    try testing.expect(std.mem.indexOfScalar(u8, n, '/') == null);
    try testing.expect(std.mem.endsWith(u8, n, ".ics"));
    const dots = try nameFor(a, "..");
    defer a.free(dots);
    try testing.expect(!std.mem.startsWith(u8, dots, ".."));
    const empty = try nameFor(a, "");
    defer a.free(empty);
    try testing.expectEqualStrings("event.ics", empty);
}

test "fuzz: percent coding round-trips and hostile addresses are refused" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const a = testing.allocator;
            var buf: [120]u8 = undefined;
            const n = smith.slice(&buf);
            const enc = try percentEncode(a, buf[0..n]);
            defer a.free(enc);
            const dec = try percentDecode(a, enc);
            defer a.free(dec);
            try testing.expectEqualSlices(u8, buf[0..n], dec);
            if (try resourcePath(a, "https://h/c/", buf[0..n])) |p| {
                defer a.free(p);
                try testing.expect(std.mem.startsWith(u8, p, "/c/"));
                try testing.expect(!hasControl(p));
                try testing.expect(std.mem.indexOf(u8, p, "/../") == null);
            }
        }
    }.run, .{ .corpus = &.{ "", "/c/a.ics", "/c/../x.ics", "%2e%2e", "/c/%", "https://h/c/x.ics" } });
}

// Against a real server: set DKDE_DAV_TEST_URL (a calendar collection, ending in /), DKDE_DAV_TEST_USER and
// DKDE_DAV_TEST_PASS. Skipped otherwise. The calendar must be empty and is left with the test's events in it.
test "a real CalDAV server: push, pull, edit, delete" {
    const url_z = std.c.getenv("DKDE_DAV_TEST_URL") orelse return error.SkipZigTest;
    const user_z = std.c.getenv("DKDE_DAV_TEST_USER") orelse return error.SkipZigTest;
    const pass_z = std.c.getenv("DKDE_DAV_TEST_PASS") orelse return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const threaded_io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var cfg: Config = .{
        .allocator = testing.allocator,
        .name = try testing.allocator.dupe(u8, "calendar.toml"),
        .doc = try @import("toml").Document.init(testing.allocator),
        .user_path_override = try std.fmt.allocPrintSentinel(a, "{s}/calendar.toml", .{folder}, 0),
    };
    defer cfg.deinit();
    const state = try std.fmt.allocPrint(a, "{s}/dav.state", .{folder});
    const acct: Account = .{ .id = "real", .url = std.mem.span(url_z), .user = std.mem.span(user_z) };
    const day: events.Date = .{ .year = 2026, .month = 12, .day = 30 };
    try events.save(testing.allocator, &cfg, .{ .id = "r1", .title = "Real one", .date = day, .end_date = day, .start = 600, .end = 660, .calendar = "real", .location = "Room ä & 1; 2, 3" });
    try todos.save(testing.allocator, &cfg, .{ .id = "rt1", .title = "Real task", .calendar = "real" });
    const r1 = try run(testing.allocator, threaded_io, &cfg, acct, std.mem.span(pass_z), state, null, "20261201T000000Z");
    try testing.expectEqual(@as(usize, 2), r1.pushed);
    const r2 = try run(testing.allocator, threaded_io, &cfg, acct, std.mem.span(pass_z), state, null, "20261201T000000Z");
    try testing.expectEqual(@as(usize, 0), r2.pushed + r2.pulled + r2.conflicts + r2.deleted_local + r2.deleted_remote);
    // A second device: empty local data, same account, gets both back.
    var cfg2: Config = .{
        .allocator = testing.allocator,
        .name = try testing.allocator.dupe(u8, "calendar.toml"),
        .doc = try @import("toml").Document.init(testing.allocator),
        .user_path_override = try std.fmt.allocPrintSentinel(a, "{s}/calendar2.toml", .{folder}, 0),
    };
    defer cfg2.deinit();
    const state2 = try std.fmt.allocPrint(a, "{s}/dav2.state", .{folder});
    const r3 = try run(testing.allocator, threaded_io, &cfg2, acct, std.mem.span(pass_z), state2, null, "20261201T000000Z");
    try testing.expectEqual(@as(usize, 2), r3.pulled);
    {
        var l = try events.load(testing.allocator, &cfg2);
        defer l.deinit();
        try testing.expectEqual(@as(usize, 1), l.items.len);
        try testing.expectEqualStrings("Real one", l.items[0].title);
        try testing.expectEqualStrings("Room ä & 1; 2, 3", l.items[0].location);
        // Edit on device two, delete the task there.
        var e = l.items[0];
        e.title = "Edited on two";
        try events.save(testing.allocator, &cfg2, e);
    }
    {
        var tl = try todos.load(testing.allocator, &cfg2);
        defer tl.deinit();
        try testing.expectEqual(@as(usize, 1), tl.items.len);
        try todos.remove(testing.allocator, &cfg2, tl.items[0].id);
    }
    const r4 = try run(testing.allocator, threaded_io, &cfg2, acct, std.mem.span(pass_z), state2, null, "20261201T000000Z");
    try testing.expectEqual(@as(usize, 1), r4.pushed);
    try testing.expectEqual(@as(usize, 1), r4.deleted_remote);
    // Device one sees both changes.
    const r5 = try run(testing.allocator, threaded_io, &cfg, acct, std.mem.span(pass_z), state, null, "20261201T000000Z");
    try testing.expectEqual(@as(usize, 1), r5.pulled);
    try testing.expectEqual(@as(usize, 1), r5.deleted_local);
    var l1 = try events.load(testing.allocator, &cfg);
    defer l1.deinit();
    try testing.expectEqualStrings("Edited on two", l1.items[0].title);
    // Clean up the server: delete here, sync.
    try events.remove(testing.allocator, &cfg, l1.items[0].id);
    const r6 = try run(testing.allocator, threaded_io, &cfg, acct, std.mem.span(pass_z), state, null, "20261201T000000Z");
    try testing.expectEqual(@as(usize, 1), r6.deleted_remote);
}
