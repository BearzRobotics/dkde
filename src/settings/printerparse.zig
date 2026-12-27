// SPDX-License-Identifier: GPL-2.0-or-later
//! Reads the output of CUPS' command-line tools for the Printers page. Everything here is
//! text in, plain structs out (slices borrow from the text), so it is tested without a print
//! server. The tools' output is untrusted: a printer on the network chooses its own name.

const std = @import("std");

pub const State = enum { idle, printing, paused };

pub const Printer = struct {
    name: []const u8,
    state: State = .idle,
    /// "idle", "now printing Brother-12", "disabled since ..."; the rest of the first line.
    status: []const u8 = "",
    description: []const u8 = "",
    location: []const u8 = "",
    /// "network", "direct" (USB and the like), "file"...
    connection: []const u8 = "",
    /// Why a paused printer stopped, or what it reports (toner-low, media-empty...).
    reason: []const u8 = "",
    alerts: []const u8 = "",
};

/// `lpstat -l -p`: a line "printer NAME ..." and then tab-indented "Key: value" lines.
pub fn parsePrinters(allocator: std.mem.Allocator, text: []const u8) ![]Printer {
    var list: std.ArrayList(Printer) = .empty;
    errdefer list.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const prefix = "printer ";
        if (std.mem.startsWith(u8, line, prefix)) {
            const rest = line[prefix.len..];
            const space = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
            // The name is later an argument of cancel, lp, cupsenable...: one that looks like an option is not a printer.
            if (rest[0] == '-') continue;
            const after = rest[space + 1 ..];
            var p: Printer = .{ .name = rest[0..space] };
            const status = if (std.mem.startsWith(u8, after, "is ")) after[3..] else after;
            const stop = std.mem.indexOf(u8, status, ".  ") orelse status.len;
            p.status = std.mem.trim(u8, status[0..stop], " .");
            if (std.mem.startsWith(u8, status, "now printing")) p.state = .printing;
            if (std.mem.startsWith(u8, status, "disabled")) p.state = .paused;
            try list.append(allocator, p);
            continue;
        }
        if (list.items.len == 0 or line.len == 0 or line[0] != '\t') continue;
        const last = &list.items[list.items.len - 1];
        const body = std.mem.trim(u8, line, "\t ");
        if (std.mem.startsWith(u8, body, "reason unknown")) continue;
        if (field(body, "Description:")) |v| last.description = v;
        if (field(body, "Location:")) |v| last.location = v;
        if (field(body, "Connection:")) |v| last.connection = v;
        if (field(body, "Alerts:")) |v| last.alerts = if (std.mem.eql(u8, v, "none")) "" else v;
        // The line after "disabled since ..." (a name that is not a key) says why.
        if (last.state == .paused and last.reason.len == 0 and std.mem.indexOfScalar(u8, body, ':') == null) last.reason = body;
    }
    return list.toOwnedSlice(allocator);
}

fn field(line: []const u8, key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, key)) return null;
    return std.mem.trim(u8, line[key.len..], " ");
}

/// `lpstat -d`: "system default destination: NAME".
pub fn parseDefault(text: []const u8) ?[]const u8 {
    const key = "system default destination:";
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    const rest = text[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    const name = std.mem.trim(u8, rest[0..end], " \r");
    return if (name.len == 0 or name[0] == '-') null else name;
}

/// `lpstat -v`: "device for NAME: URI". The address of `printer`, or "".
pub fn deviceOf(text: []const u8, printer: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const prefix = "device for ";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const rest = line[prefix.len..];
        const colon = std.mem.indexOf(u8, rest, ": ") orelse continue;
        if (std.mem.eql(u8, rest[0..colon], printer)) return std.mem.trim(u8, rest[colon + 2 ..], " \r");
    }
    return "";
}

pub const Job = struct {
    /// "Brother-12": what `cancel` takes.
    id: []const u8,
    user: []const u8,
    size: []const u8,
    when: []const u8,
};

/// `lpstat -W not-completed -o`: "NAME-ID  USER  SIZE  DATE".
pub fn parseJobs(allocator: std.mem.Allocator, text: []const u8) ![]Job {
    var list: std.ArrayList(Job) = .empty;
    errdefer list.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or raw[0] == ' ' or raw[0] == '\t') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const id = words.next() orelse continue;
        if (id[0] == '-') continue; // would be taken for an option by `cancel`
        const dash = std.mem.lastIndexOfScalar(u8, id, '-') orelse continue;
        _ = std.fmt.parseInt(u32, id[dash + 1 ..], 10) catch continue;
        const user = words.next() orelse continue;
        const size = words.next() orelse continue;
        try list.append(allocator, .{ .id = id, .user = user, .size = size, .when = std.mem.trim(u8, words.rest(), " ") });
    }
    return list.toOwnedSlice(allocator);
}

pub const Option = struct {
    key: []const u8,
    label: []const u8,
    /// Each choice, in the printer's order; `chosen` indexes the one marked with a star.
    choices: [][]const u8,
    chosen: usize,
};

/// `lpoptions -p NAME -l`: "PageSize/Media Size: Letter *A4 Legal". Options with fewer than two
/// choices are left out, and so are the ones that are not for a person to set (custom sizes).
pub fn parseOptions(allocator: std.mem.Allocator, text: []const u8) ![]Option {
    var list: std.ArrayList(Option) = .empty;
    errdefer {
        for (list.items) |o| allocator.free(o.choices);
        list.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        const colon = std.mem.indexOf(u8, line, ": ") orelse continue;
        const head = line[0..colon];
        const slash = std.mem.indexOfScalar(u8, head, '/');
        const key = if (slash) |s| head[0..s] else head;
        if (key.len == 0 or std.mem.indexOfAny(u8, key, " =") != null) continue;
        var choices: std.ArrayList([]const u8) = .empty;
        errdefer choices.deinit(allocator);
        var chosen: usize = 0;
        var words = std.mem.tokenizeScalar(u8, line[colon + 2 ..], ' ');
        while (words.next()) |w| {
            var word = w;
            if (word[0] == '*') {
                chosen = choices.items.len;
                word = word[1..];
            }
            if (word.len == 0 or std.mem.startsWith(u8, word, "Custom")) continue;
            try choices.append(allocator, word);
        }
        if (choices.items.len < 2) {
            choices.deinit(allocator);
            continue;
        }
        const count = choices.items.len;
        try list.append(allocator, .{
            .key = key,
            .label = if (slash) |s| head[s + 1 ..] else key,
            .choices = try choices.toOwnedSlice(allocator),
            .chosen = @min(chosen, count - 1),
        });
    }
    return list.toOwnedSlice(allocator);
}

pub fn freeOptions(allocator: std.mem.Allocator, options: []Option) void {
    for (options) |o| allocator.free(o.choices);
    allocator.free(options);
}

pub const Found = struct {
    /// What the printer calls itself.
    name: []const u8,
    /// ipp://... or ipps://...
    uri: []const u8,
    /// Make and model when it says (the `ty` record).
    model: []const u8,
};

/// `ippfind ... --exec echo '{service_name}|{service_uri}|{txt_ty}' ;`
pub fn parseFound(allocator: std.mem.Allocator, text: []const u8) ![]Found {
    var list: std.ArrayList(Found) = .empty;
    errdefer list.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var parts = std.mem.splitScalar(u8, std.mem.trim(u8, raw, " \r"), '|');
        const name = parts.next() orelse continue;
        const uri = parts.next() orelse continue;
        const model = parts.next() orelse "";
        if (name.len == 0) continue;
        // Only an address a print server takes; anything else a device announces is dropped.
        if (!std.mem.startsWith(u8, uri, "ipp://") and !std.mem.startsWith(u8, uri, "ipps://")) continue;
        var seen = false;
        for (list.items) |f| if (std.mem.eql(u8, f.uri, uri)) {
            seen = true;
        };
        if (!seen) try list.append(allocator, .{ .name = name, .uri = uri, .model = model });
    }
    return list.toOwnedSlice(allocator);
}

pub const Device = struct { uri: []const u8 };

/// `lpinfo -v`: "direct usb://Brother/HL-L2350DW?serial=X". Local devices only.
pub fn parseDevices(allocator: std.mem.Allocator, text: []const u8) ![]Device {
    var list: std.ArrayList(Device) = .empty;
    errdefer list.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (!std.mem.startsWith(u8, line, "direct ")) continue;
        const uri = std.mem.trim(u8, line["direct ".len..], " ");
        if (std.mem.startsWith(u8, uri, "usb://") or std.mem.startsWith(u8, uri, "hp:/")) try list.append(allocator, .{ .uri = uri });
    }
    return list.toOwnedSlice(allocator);
}

/// A printer that can be added: found on the network or on USB, and not set up yet.
pub const Candidate = struct { name: []const u8, uri: []const u8, usb: bool };

/// "usb://HP/ENVY%205000%20series?serial=X" -> "HP ENVY 5000 series".
fn deviceName(allocator: std.mem.Allocator, uri: []const u8) ![]const u8 {
    const after = if (std.mem.indexOf(u8, uri, ":/")) |i| std.mem.trimStart(u8, uri[i + 2 ..], "/") else uri;
    var rest = after[0 .. std.mem.indexOfScalar(u8, after, '?') orelse after.len];
    // hp:/usb/ENVY_5000_series
    if (std.mem.startsWith(u8, uri, "hp:/") and std.mem.startsWith(u8, rest, "usb/")) rest = rest[4..];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            if (std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16)) |c| {
                if (c >= 0x20 and c < 0x7f) try out.append(allocator, c);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(allocator, if (rest[i] == '/' or rest[i] == '_') ' ' else rest[i]);
    }
    return out.toOwnedSlice(allocator);
}

fn containsWords(haystack: []const u8, needle: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, needle, ' ');
    while (words.next()) |w| if (std.ascii.findIgnoreCase(haystack, w) == null) return false;
    return true;
}

/// What to offer: network and USB finds, without the queues that exist (`lpstat -v`) and without a USB
/// entry for a printer that ipp-usb already offers, which is the better way to it.
pub fn candidates(allocator: std.mem.Allocator, net: []const Found, local: []const Device, queues: []const u8) ![]Candidate {
    var list: std.ArrayList(Candidate) = .empty;
    for (net) |f| {
        if (usedBy(queues, f.uri)) continue;
        var seen = false;
        // The same printer announces itself once for ipp and once for ipps.
        for (list.items) |c| seen = seen or std.mem.eql(u8, c.name, f.name);
        if (!seen) try list.append(allocator, .{ .name = f.name, .uri = f.uri, .usb = std.mem.indexOf(u8, f.name, "(USB)") != null });
    }
    for (local) |d| {
        if (usedBy(queues, d.uri)) continue;
        const name = try deviceName(allocator, d.uri);
        var covered = false;
        for (net) |f| covered = covered or (std.mem.indexOf(u8, f.name, "(USB)") != null and containsWords(f.name, name));
        for (list.items) |c| covered = covered or (c.usb and containsWords(c.name, name));
        if (!covered) try list.append(allocator, .{ .name = name, .uri = d.uri, .usb = true });
    }
    return list.toOwnedSlice(allocator);
}

/// Whether a queue prints to `uri` ("device for NAME: URI").
fn usedBy(queues: []const u8, uri: []const u8) bool {
    var lines = std.mem.splitScalar(u8, queues, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, ": ") orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[at + 2 ..], " \r"), uri)) return true;
    }
    return false;
}

/// What was typed as an address: a whole one stays, a bare host or IP address gets the usual IPP path.
pub fn addressUri(buf: []u8, typed: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, typed, " \t");
    if (t.len == 0 or t[0] == '-' or std.mem.indexOfAny(u8, t, " \t") != null) return null;
    if (std.mem.indexOf(u8, t, "://") != null) return t;
    for (t) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != ':') return null;
    // A bare IPv6 address needs brackets.
    const v6 = std.mem.count(u8, t, ":") > 1;
    return std.fmt.bufPrint(buf, "ipp://{s}{s}{s}/ipp/print", .{ if (v6) "[" else "", t, if (v6) "]" else "" }) catch null;
}

test "what is offered to add" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const net = [_]Found{
        .{ .name = "HP ENVY 5000 series [A1] (USB)", .uri = "ipp://localhost:60000/ipp/print", .model = "" },
        .{ .name = "Office", .uri = "ipp://10.0.0.2/ipp/print", .model = "" },
        .{ .name = "Office", .uri = "ipps://10.0.0.2/ipp/print", .model = "" },
        .{ .name = "Old", .uri = "ipp://10.0.0.3/ipp/print", .model = "" },
    };
    const local = [_]Device{ .{ .uri = "usb://HP/ENVY%205000%20series?serial=A1" }, .{ .uri = "usb://Brother/HL-L2350DW?serial=2" } };
    const got = try candidates(a, &net, &local, "device for q: ipp://10.0.0.3/ipp/print\n");
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expect(got[0].usb and !got[1].usb);
    try std.testing.expectEqualStrings("Brother HL-L2350DW", got[2].name);
}

test "a typed address" {
    var buf: [100]u8 = undefined;
    try std.testing.expectEqualStrings("ipp://192.168.1.20/ipp/print", addressUri(&buf, " 192.168.1.20 ").?);
    try std.testing.expectEqualStrings("ipp://[fe80::1]/ipp/print", addressUri(&buf, "fe80::1").?);
    try std.testing.expectEqualStrings("socket://h:9100", addressUri(&buf, "socket://h:9100").?);
    try std.testing.expect(addressUri(&buf, "-x") == null);
    try std.testing.expect(addressUri(&buf, "my printer") == null);
}

/// A queue name CUPS accepts (letters, digits, underscore and dash, not starting with a dash)
/// made from what a printer calls itself. Written into `buf`.
pub fn queueName(buf: []u8, from: []const u8) []const u8 {
    var n: usize = 0;
    var gap = false;
    for (from) |c| {
        if (n >= buf.len) break;
        if (std.ascii.isAlphanumeric(c)) {
            if (gap and n > 0) {
                buf[n] = '_';
                n += 1;
                if (n >= buf.len) break;
            }
            gap = false;
            buf[n] = c;
            n += 1;
        } else gap = true;
    }
    return if (n == 0) "Printer" else buf[0..n];
}

/// `queueName`, with a number added when a queue of that name exists: `lpadmin -p` on an existing name
/// rewrites that queue. CUPS does not tell names apart by case.
pub fn freeQueueName(buf: []u8, from: []const u8, taken: []const []const u8) []const u8 {
    const base = queueName(buf[0 .. buf.len - 4], from);
    if (base.ptr != buf.ptr) @memcpy(buf[0..base.len], base);
    var name: []const u8 = buf[0..base.len];
    var n: u32 = 2;
    while (n < 1000) : (n += 1) {
        for (taken) |t| {
            if (std.ascii.eqlIgnoreCase(t, name)) break;
        } else return name;
        const suffix = std.fmt.bufPrint(buf[base.len..], "_{d}", .{n}) catch return name;
        name = buf[0 .. base.len + suffix.len];
    }
    return name;
}

/// A short reason in words for the codes printers report (`toner-low`, `media-empty`...).
pub fn alertText(code: []const u8) []const u8 {
    const names = [_]struct { []const u8, []const u8 }{
        .{ "toner-low", "Toner is low" },
        .{ "toner-empty", "Out of toner" },
        .{ "marker-supply-low", "Ink or toner is low" },
        .{ "marker-supply-empty", "Out of ink or toner" },
        .{ "media-empty", "Out of paper" },
        .{ "media-needed", "Out of paper" },
        .{ "media-jam", "Paper jam" },
        .{ "cover-open", "A cover is open" },
        .{ "door-open", "A door is open" },
        .{ "offline", "The printer is offline" },
        .{ "connecting-to-device", "Connecting to the printer" },
        .{ "paused", "Paused" },
    };
    for (names) |n| if (std.mem.startsWith(u8, code, n[0])) return n[1];
    return code;
}

// ---- ink, drivers, sharing ------------------------------------------------------------------

/// The value of one attribute in `ipptool -tv` output: "    name (type) = value". Null when absent.
pub fn ippValue(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, name)) continue;
        const rest = line[name.len..];
        if (!std.mem.startsWith(u8, rest, " (")) continue;
        const eq = std.mem.indexOf(u8, rest, ") = ") orelse continue;
        return rest[eq + 4 ..];
    }
    return null;
}

/// ipptool writes a backslash before the characters that are special in its own format.
pub fn unescape(buf: []u8, from: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < from.len and n < buf.len) : (i += 1) {
        if (from[i] == '\\' and i + 1 < from.len) i += 1;
        buf[n] = from[i];
        n += 1;
    }
    return buf[0..n];
}

pub const Marker = struct {
    name: []const u8,
    /// "#RRGGBB" of the (first) colour, or "".
    color: []const u8,
    /// More than one colour in one cartridge (a tri-colour cartridge).
    multi: bool,
    /// 0 to 100, or -1 when the printer does not say (it reports -1, -2 or -3 for that).
    level: i32,
    low: i32,
    /// "ink-cartridge", "toner", "waste-toner"...
    kind: []const u8,
};

/// The ink or toner a printer reports (`marker-*`). Slices borrow from `text`.
pub fn parseMarkers(allocator: std.mem.Allocator, text: []const u8) ![]Marker {
    const levels_text = ippValue(text, "marker-levels") orelse return &.{};
    var list: std.ArrayList(Marker) = .empty;
    errdefer list.deinit(allocator);
    var names = std.mem.splitScalar(u8, ippValue(text, "marker-names") orelse "", ',');
    var colors = std.mem.splitScalar(u8, ippValue(text, "marker-colors") orelse "", ',');
    var kinds = std.mem.splitScalar(u8, ippValue(text, "marker-types") orelse "", ',');
    var lows = std.mem.splitScalar(u8, ippValue(text, "marker-low-levels") orelse "", ',');
    var levels = std.mem.splitScalar(u8, levels_text, ',');
    while (levels.next()) |lv| {
        const name = names.next() orelse "";
        const color = colors.next() orelse "";
        const kind = kinds.next() orelse "";
        const low = std.fmt.parseInt(i32, std.mem.trim(u8, lows.next() orelse "", " "), 10) catch -1;
        var level = std.fmt.parseInt(i32, std.mem.trim(u8, lv, " "), 10) catch -1;
        if (level < 0 or level > 100) level = -1;
        // Waste containers fill up; a person wants ink and toner.
        if (std.mem.startsWith(u8, kind, "waste")) continue;
        try list.append(allocator, .{
            .name = name,
            .color = if (std.mem.indexOfScalar(u8, color, '#')) |h| color[h..@min(color.len, h + 7)] else "",
            .multi = std.mem.count(u8, color, "#") > 1,
            .level = level,
            .low = low,
            .kind = kind,
        });
    }
    return list.toOwnedSlice(allocator);
}

/// The stylesheet class that colours a marker's bar (style.css: .dkde-ink-*).
pub fn inkClass(m: Marker) []const u8 {
    if (m.multi) return "dkde-ink-multi";
    if (m.color.len != 7) return "dkde-ink-other";
    const r = std.fmt.parseInt(u8, m.color[1..3], 16) catch return "dkde-ink-other";
    const g = std.fmt.parseInt(u8, m.color[3..5], 16) catch return "dkde-ink-other";
    const b = std.fmt.parseInt(u8, m.color[5..7], 16) catch return "dkde-ink-other";
    const hi = @max(r, @max(g, b));
    if (hi < 0x60) return "dkde-ink-black";
    if (r > 0xc0 and g > 0xc0 and b > 0xc0) return "dkde-ink-other";
    if (r < 0x60 and g > 0x90 and b > 0x90) return "dkde-ink-cyan";
    if (r > 0x90 and g < 0x80 and b > 0x90) return "dkde-ink-magenta";
    if (r > 0xc0 and g > 0xc0 and b < 0x90) return "dkde-ink-yellow";
    return "dkde-ink-other";
}

pub fn isLow(m: Marker) bool {
    return m.level >= 0 and m.level <= (if (m.low > 0) m.low else 10);
}

pub const Model = struct {
    /// What `lpadmin -m` takes.
    id: []const u8,
    name: []const u8,
};

/// `lpinfo --make-and-model TEXT -m`: "ID  Make Model, driver". Capped at `max`.
pub fn parseModels(allocator: std.mem.Allocator, text: []const u8, max: usize) ![]Model {
    var list: std.ArrayList(Model) = .empty;
    errdefer list.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (list.items.len >= max) break;
        const line = std.mem.trim(u8, raw, " \r");
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const id = line[0..space];
        // An id is a word with no dash in front: it never starts a line of something else.
        if (id.len == 0 or id[0] == '-') continue;
        try list.append(allocator, .{ .id = id, .name = std.mem.trim(u8, line[space + 1 ..], " ") });
    }
    return list.toOwnedSlice(allocator);
}

/// `cupsctl`: "_share_printers=1".
pub fn sharingOn(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, std.mem.trim(u8, line, " \r"), "_share_printers=1")) return true;
    return false;
}

/// A readable label for a value from a print option: "DuplexNoTumble" -> "Long edge",
/// "A4.Borderless" -> "A4, borderless". Written into `buf`.
pub fn choiceLabel(buf: []u8, value: []const u8) []const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "None", "Off" },
        .{ "DuplexNoTumble", "Long edge" },
        .{ "DuplexTumble", "Short edge" },
        .{ "Gray", "Grey" },
        .{ "AutoGray", "Automatic grey" },
        .{ "ProcessGray", "Grey (process)" },
        .{ "RGB", "Colour" },
        .{ "CMYK", "Colour (CMYK)" },
        .{ "auto", "Automatic" },
        .{ "FaceUp", "Face up" },
        .{ "FaceDown", "Face down" },
    };
    for (table) |t| if (std.mem.eql(u8, value, t[0])) return copyInto(buf, t[1]);
    var n: usize = 0;
    var prev: u8 = 0;
    var after_dot = false;
    for (value) |c| {
        if (n + 3 >= buf.len) break;
        if (c == '.') {
            buf[n] = ',';
            buf[n + 1] = ' ';
            n += 2;
            prev = ' ';
            after_dot = true;
            continue;
        }
        if (after_dot) {
            // "A4.Borderless": what follows the dot is a remark on the first part.
            after_dot = false;
            buf[n] = std.ascii.toLower(c);
            n += 1;
            prev = c;
            continue;
        }
        if (c == '-' or c == '_') {
            buf[n] = ' ';
            n += 1;
            prev = ' ';
            continue;
        }
        // A capital after a lower-case letter starts a new word (StationeryLightweight).
        if (std.ascii.isUpper(c) and std.ascii.isLower(prev) and n > 0) {
            buf[n] = ' ';
            n += 1;
            buf[n] = std.ascii.toLower(c);
        } else buf[n] = c;
        prev = c;
        n += 1;
    }
    if (n > 0) buf[0] = std.ascii.toUpper(buf[0]);
    return buf[0..n];
}

fn copyInto(buf: []u8, text: []const u8) []const u8 {
    const n = @min(buf.len, text.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

test "ink levels from a real printer" {
    const a = std.testing.allocator;
    const text =
        "        marker-names (1setOf nameWithoutLanguage) = tri-color ink,black ink\n" ++
        "        marker-colors (1setOf nameWithoutLanguage) = #00FFFF#FF00FF#FFFF00,#000000\n" ++
        "        marker-types (1setOf keyword) = ink-cartridge,ink-cartridge\n" ++
        "        marker-low-levels (1setOf integer) = 20,1\n" ++
        "        marker-levels (1setOf integer) = 20,80\n" ++
        "        printer-make-and-model (textWithoutLanguage) = HP Printer, driverless, 2.1.1\n" ++
        "        printer-is-shared (boolean) = false\n";
    const markers = try parseMarkers(a, text);
    defer a.free(markers);
    try std.testing.expectEqual(@as(usize, 2), markers.len);
    try std.testing.expectEqualStrings("tri-color ink", markers[0].name);
    try std.testing.expect(markers[0].multi);
    try std.testing.expectEqualStrings("dkde-ink-multi", inkClass(markers[0]));
    try std.testing.expectEqualStrings("dkde-ink-black", inkClass(markers[1]));
    try std.testing.expectEqual(@as(i32, 80), markers[1].level);
    try std.testing.expect(isLow(markers[0]));
    try std.testing.expect(!isLow(markers[1]));
    try std.testing.expectEqualStrings("HP Printer, driverless, 2.1.1", ippValue(text, "printer-make-and-model").?);
    try std.testing.expectEqualStrings("false", ippValue(text, "printer-is-shared").?);
    try std.testing.expect(ippValue(text, "printer-info") == null);
    // Unknown levels (-1, -2, -3) and levels over 100 are "not said", and waste is left out.
    const odd = try parseMarkers(a, "marker-names (1setOf nameWithoutLanguage) = K,W,C\nmarker-types (1setOf keyword) = toner,waste-toner,toner\nmarker-levels (1setOf integer) = -3,50,250\n");
    defer a.free(odd);
    try std.testing.expectEqual(@as(usize, 2), odd.len);
    try std.testing.expectEqual(@as(i32, -1), odd[0].level);
    try std.testing.expectEqual(@as(i32, -1), odd[1].level);
    try std.testing.expect(!isLow(odd[0]));
    const none = try parseMarkers(a, "printer-state (enum) = idle\n");
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "models, sharing and labels" {
    const a = std.testing.allocator;
    const models = try parseModels(a, "everywhere IPP Everywhere\nhplip:0/ppd/hplip/HP/hp-envy_5000_series.ppd HP Envy 5000 Series, hpcups 3.24.4\nlpinfo: junk\n", 10);
    defer a.free(models);
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("HP Envy 5000 Series, hpcups 3.24.4", models[1].name);
    const capped = try parseModels(a, "a A\nb B\nc C\n", 2);
    defer a.free(capped);
    try std.testing.expectEqual(@as(usize, 2), capped.len);
    try std.testing.expect(sharingOn("_debug_logging=0\n_share_printers=1\n"));
    try std.testing.expect(!sharingOn("_share_printers=0\n"));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Long edge", choiceLabel(&buf, "DuplexNoTumble"));
    try std.testing.expectEqualStrings("A4, borderless", choiceLabel(&buf, "A4.Borderless"));
    try std.testing.expectEqualStrings("Stationery lightweight", choiceLabel(&buf, "StationeryLightweight"));
    try std.testing.expectEqualStrings("Text and graphics", choiceLabel(&buf, "text-and-graphics"));
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("HP [A6] (USB)", unescape(&out, "HP \\[A6] (USB)"));
}

// ---- paper trays and maintenance --------------------------------------------------------------

pub const Tray = struct {
    name: []const u8,
    /// 0 to 100, or -1 when the printer does not say how full the tray is.
    percent: i32,
    /// The printer's own word for it: "sheetFeedAutoRemovableTray", "bin"...
    kind: []const u8,
};

/// `printer-input-tray`: "type=sheetFeedAutoRemovableTray;maxcapacity=250;level=100;name=Tray 1,..."
/// (RFC 3805). Levels -1, -2 and -3 mean "other", "unknown" and "some paper left".
pub fn parseTrays(allocator: std.mem.Allocator, text: []const u8) ![]Tray {
    const value = ippValue(text, "printer-input-tray") orelse return &.{};
    var list: std.ArrayList(Tray) = .empty;
    errdefer list.deinit(allocator);
    var entries = std.mem.splitScalar(u8, value, ',');
    while (entries.next()) |entry| {
        var tray: Tray = .{ .name = "", .percent = -1, .kind = "" };
        var level: i32 = -2;
        var capacity: i32 = -2;
        var parts = std.mem.splitScalar(u8, entry, ';');
        while (parts.next()) |part| {
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const key = std.mem.trim(u8, part[0..eq], " ");
            const val = std.mem.trim(u8, part[eq + 1 ..], " ");
            if (std.mem.eql(u8, key, "name")) tray.name = val;
            if (std.mem.eql(u8, key, "type")) tray.kind = val;
            if (std.mem.eql(u8, key, "level")) level = std.fmt.parseInt(i32, val, 10) catch -2;
            if (std.mem.eql(u8, key, "maxcapacity")) capacity = std.fmt.parseInt(i32, val, 10) catch -2;
        }
        if (tray.name.len == 0 and tray.kind.len == 0) continue;
        if (level >= 0 and capacity > 0) tray.percent = @intCast(@min(100, @divTrunc(@as(i64, level) * 100, capacity)));
        try list.append(allocator, tray);
    }
    return list.toOwnedSlice(allocator);
}

/// A comma-separated attribute as words: "media-ready" -> "na_letter_8.5x11in", "iso_a4_210x297mm".
pub fn parseList(allocator: std.mem.Allocator, text: []const u8, name: []const u8) ![][]const u8 {
    const value = ippValue(text, name) orelse return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    var words = std.mem.splitScalar(u8, value, ',');
    while (words.next()) |w| {
        const t = std.mem.trim(u8, w, " ");
        if (t.len > 0 and !std.mem.eql(u8, t, "none")) try list.append(allocator, t);
    }
    return list.toOwnedSlice(allocator);
}

pub fn listHas(list: []const []const u8, word: []const u8) bool {
    for (list) |w| if (std.ascii.eqlIgnoreCase(w, word)) return true;
    return false;
}

/// "na_letter_8.5x11in" -> "Letter (8.5 x 11 in)", "iso_a4_210x297mm" -> "A4 (210 x 297 mm)".
pub fn mediaLabel(buf: []u8, name: []const u8) []const u8 {
    var parts = std.mem.splitScalar(u8, name, '_');
    const class = parts.next() orelse return copyInto(buf, name);
    const middle = parts.next() orelse return copyInto(buf, name);
    if (std.mem.eql(u8, class, "custom")) return copyInto(buf, name);
    const size = parts.next() orelse return copyInto(buf, name);
    if (parts.next() != null or std.mem.indexOfScalar(u8, size, 'x') == null) return copyInto(buf, name);
    const in_mm = std.mem.endsWith(u8, size, "mm");
    if (!in_mm and !std.mem.endsWith(u8, size, "in")) return copyInto(buf, name);
    const digits = size[0 .. size.len - 2];
    const x = std.mem.indexOfScalar(u8, digits, 'x').?;
    var word: [48]u8 = undefined;
    var w: []const u8 = copyInto(&word, middle);
    // "a4" is "A4" and "letter" is "Letter"; "index-4x6" is an index card.
    if (std.mem.eql(u8, class, "iso") or std.mem.eql(u8, class, "jis") or std.mem.eql(u8, class, "roc")) {
        for (word[0..w.len]) |*c| c.* = std.ascii.toUpper(c.*);
    } else if (w.len > 0) {
        word[0] = std.ascii.toUpper(word[0]);
        for (word[0..w.len]) |*c| if (c.* == '-') {
            c.* = ' ';
        };
    }
    w = word[0..w.len];
    return std.fmt.bufPrint(buf, "{s} ({s} x {s} {s})", .{ w, digits[0..x], digits[x + 1 ..], if (in_mm) "mm" else "in" }) catch copyInto(buf, name);
}

/// What a printer can be asked to do about itself, from the words it reports.
pub const Maintenance = struct {
    /// "Identify-Printer" is supported: it can flash or beep so it can be found.
    identify: bool = false,
    /// CUPS command files (`printer-commands`): clean, alignment page, self-test page.
    clean: bool = false,
    alignment: bool = false,
    self_test: bool = false,

    pub fn any(self: Maintenance) bool {
        return self.identify or self.clean or self.alignment or self.self_test;
    }
};

pub fn maintenance(allocator: std.mem.Allocator, text: []const u8) Maintenance {
    var m: Maintenance = .{};
    const actions = parseList(allocator, text, "identify-actions-supported") catch &.{};
    defer if (actions.len > 0) allocator.free(actions);
    m.identify = actions.len > 0;
    const commands = parseList(allocator, text, "printer-commands") catch &.{};
    defer if (commands.len > 0) allocator.free(commands);
    m.clean = listHas(commands, "Clean");
    m.alignment = listHas(commands, "PrintAlignmentPage");
    m.self_test = listHas(commands, "PrintSelfTestPage");
    return m;
}

/// The printer's own address, which the page notes ahead of what the printer itself said:
/// "#direct-uri=ipp://host:60000/ipp/print".
pub fn directUri(text: []const u8) ?[]const u8 {
    const key = "#direct-uri=";
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    const rest = text[at + key.len ..];
    const uri = std.mem.trim(u8, rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len], " \r");
    return if (uri.len == 0) null else uri;
}

/// HPLIP's tools take over the maintenance of an HP printer: the ones its own driver has no
/// command file for.
pub fn isHp(make_and_model: []const u8, device_name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(make_and_model, "HP ") or std.ascii.startsWithIgnoreCase(device_name, "HP ") or
        std.ascii.startsWithIgnoreCase(make_and_model, "Hewlett");
}

test "paper trays and media" {
    const a = std.testing.allocator;
    const text =
        "        printer-input-tray (1setOf octetString) = type=sheetFeedAutoRemovableTray;mediafeed=0;maxcapacity=250;level=125;name=Tray 1,type=sheetFeedManual;maxcapacity=-2;level=-2;name=Manual feed\n" ++
        "        media-ready (1setOf keyword|name) = na_letter_8.5x11in,iso_a4_210x297mm\n" ++
        "        identify-actions-supported (1setOf keyword) = flash,sound\n" ++
        "        printer-commands (1setOf keyword) = Clean,PrintAlignmentPage,ReportLevels\n";
    const trays = try parseTrays(a, text);
    defer a.free(trays);
    try std.testing.expectEqual(@as(usize, 2), trays.len);
    try std.testing.expectEqualStrings("Tray 1", trays[0].name);
    try std.testing.expectEqual(@as(i32, 50), trays[0].percent);
    try std.testing.expectEqual(@as(i32, -1), trays[1].percent);
    const ready = try parseList(a, text, "media-ready");
    defer a.free(ready);
    try std.testing.expectEqual(@as(usize, 2), ready.len);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Letter (8.5 x 11 in)", mediaLabel(&buf, ready[0]));
    try std.testing.expectEqualStrings("A4 (210 x 297 mm)", mediaLabel(&buf, ready[1]));
    try std.testing.expectEqualStrings("Index 4x6 (4 x 6 in)", mediaLabel(&buf, "na_index-4x6_4x6in"));
    try std.testing.expectEqualStrings("custom_min_3x5in", mediaLabel(&buf, "custom_min_3x5in"));
    const m = maintenance(a, text);
    try std.testing.expect(m.identify and m.clean and m.alignment and !m.self_test and m.any());
    try std.testing.expect(!maintenance(a, "printer-state (enum) = idle\n").any());
    try std.testing.expectEqualStrings("ipp://h:60000/ipp/print", directUri("x\n#direct-uri=ipp://h:60000/ipp/print\ny").?);
    try std.testing.expect(directUri("nothing") == null);
    try std.testing.expect(isHp("HP Printer, driverless", "") and isHp("", "HP ENVY 5000 series") and !isHp("Canon TS", "Canon"));
    // A tray with no name and no type is not one.
    const none = try parseTrays(a, "printer-input-tray (1setOf octetString) = level=5\n");
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

// ---- tests --------------------------------------------------------------------------------

test "lpstat -l -p" {
    const a = std.testing.allocator;
    const text =
        "printer Brother_HL is idle.  enabled since Sat 12 Dec 2026 10:00:00 AM EST\n" ++
        "\tForm mounted:\n\tDescription: Brother HL-L2350DW\n\tAlerts: toner-low\n\tLocation: Office\n\tConnection: network\n" ++
        "printer Old disabled since Sat 12 Dec 2026 10:00:00 AM EST -\n\tPaused\n\tDescription: Old one\n\tAlerts: none\n" ++
        "printer Busy now printing Busy-4.  enabled since Sat 12 Dec 2026\n";
    const printers = try parsePrinters(a, text);
    defer a.free(printers);
    try std.testing.expectEqual(@as(usize, 3), printers.len);
    try std.testing.expectEqualStrings("Brother_HL", printers[0].name);
    try std.testing.expectEqual(State.idle, printers[0].state);
    try std.testing.expectEqualStrings("Brother HL-L2350DW", printers[0].description);
    try std.testing.expectEqualStrings("Office", printers[0].location);
    try std.testing.expectEqualStrings("toner-low", printers[0].alerts);
    try std.testing.expectEqual(State.paused, printers[1].state);
    try std.testing.expectEqualStrings("Paused", printers[1].reason);
    try std.testing.expectEqualStrings("", printers[1].alerts);
    try std.testing.expectEqual(State.printing, printers[2].state);
}

test "default, device and jobs" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("Brother", parseDefault("system default destination: Brother\n").?);
    try std.testing.expect(parseDefault("no system default destination\n") == null);
    try std.testing.expectEqualStrings("ipp://10.0.0.5/ipp/print", deviceOf("device for A: usb://x\ndevice for B: ipp://10.0.0.5/ipp/print\n", "B"));
    try std.testing.expectEqualStrings("", deviceOf("device for A: usb://x\n", "B"));
    const jobs = try parseJobs(a, "Brother_HL-12   dakota   1024   Sat 12 Dec 2026 10:00:00 AM EST\nOld-3 bob 5 Mon\n\tstatus text\n");
    defer a.free(jobs);
    try std.testing.expectEqual(@as(usize, 2), jobs.len);
    try std.testing.expectEqualStrings("Brother_HL-12", jobs[0].id);
    try std.testing.expectEqualStrings("dakota", jobs[0].user);
    try std.testing.expectEqualStrings("Sat 12 Dec 2026 10:00:00 AM EST", jobs[0].when);
}

test "options" {
    const a = std.testing.allocator;
    const options = try parseOptions(a, "PageSize/Media Size: Letter *A4 Legal Custom.WxH\nDuplex/2-Sided Printing: *None DuplexNoTumble\nOne/Only: *x\nnot an option line\n");
    defer freeOptions(a, options);
    try std.testing.expectEqual(@as(usize, 2), options.len);
    try std.testing.expectEqualStrings("PageSize", options[0].key);
    try std.testing.expectEqualStrings("Media Size", options[0].label);
    try std.testing.expectEqual(@as(usize, 3), options[0].choices.len);
    try std.testing.expectEqual(@as(usize, 1), options[0].chosen);
    try std.testing.expectEqualStrings("A4", options[0].choices[options[0].chosen]);
}

test "discovery" {
    const a = std.testing.allocator;
    const found = try parseFound(a, "Office Printer|ipps://office.local:631/ipp/print|Brother HL\nOffice Printer|ipps://office.local:631/ipp/print|Brother HL\nodd|http://x/|\n|ipp://a/|\n");
    defer a.free(found);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("Brother HL", found[0].model);
    const devices = try parseDevices(a, "network socket\ndirect usb://Brother/HL?serial=1\ndirect cups-brf:/\n");
    defer a.free(devices);
    try std.testing.expectEqual(@as(usize, 1), devices.len);
}

test "a new queue does not take an existing queue's name" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("server", freeQueueName(&buf, "server", &.{"other"}));
    try std.testing.expectEqualStrings("server_2", freeQueueName(&buf, "server", &.{"Server"}));
    try std.testing.expectEqualStrings("server_3", freeQueueName(&buf, "server", &.{ "server", "server_2" }));
    try std.testing.expectEqualStrings("Printer_2", freeQueueName(&buf, "---", &.{"Printer"}));
    const long: [80]u8 = @splat('a');
    try std.testing.expectEqual(@as(usize, 62), freeQueueName(&buf, &long, &.{long[0..60]}).len);
}

test "queue names" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Brother_HL_L2350DW", queueName(&buf, "Brother HL-L2350DW"));
    try std.testing.expectEqualStrings("Printer", queueName(&buf, "---"));
    try std.testing.expectEqualStrings("a_b", queueName(&buf, "  a  b  "));
    try std.testing.expectEqualStrings("Out of paper", alertText("media-empty-error"));
}

test "a name that would be an option is not a printer or a job" {
    const a = std.testing.allocator;
    const printers = try parsePrinters(a, "printer -h is idle.  enabled since today\nprinter Real is idle.  enabled since today\n");
    defer a.free(printers);
    try std.testing.expectEqual(@as(usize, 1), printers.len);
    try std.testing.expectEqualStrings("Real", printers[0].name);
    const jobs = try parseJobs(a, "-h-12  ann  1024  Mon\nReal-13  ann  1024  Mon\n");
    defer a.free(jobs);
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(parseDefault("system default destination: -x\n") == null);
}
