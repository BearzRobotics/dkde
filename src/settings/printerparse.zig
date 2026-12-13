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
    return if (name.len == 0) null else name;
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

test "queue names" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Brother_HL_L2350DW", queueName(&buf, "Brother HL-L2350DW"));
    try std.testing.expectEqualStrings("Printer", queueName(&buf, "---"));
    try std.testing.expectEqualStrings("a_b", queueName(&buf, "  a  b  "));
    try std.testing.expectEqualStrings("Out of paper", alertText("media-empty-error"));
}
