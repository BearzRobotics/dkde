// SPDX-License-Identifier: GPL-2.0-or-later
//! Editing labwc's own files without disturbing anything else in them
//! (SPEC.md 5.5). Both editors are textual: only the touched key changes, so
//! comments, ordering and unrelated settings survive.

const std = @import("std");

// ---- reading the XML around its comments -----------------------------------------------------
//
// labwc's example rc.xml is mostly commented-out elements. They are not part of
// the configuration, so every search goes past them; the positions found are
// those of the text itself.

/// Where `needle` next appears from `from`, outside any comment.
fn indexPos(xml: []const u8, from: usize, needle: []const u8) ?usize {
    // From the start: `from` may lie inside a comment.
    var at: usize = 0;
    while (at < xml.len) {
        const comment = std.mem.indexOfPos(u8, xml, at, "<!--") orelse xml.len;
        if (std.mem.indexOfPos(u8, xml, @max(at, from), needle)) |hit| {
            if (hit + needle.len <= comment) return hit;
        } else return null;
        if (comment == xml.len) return null;
        // An unclosed comment takes the rest of the file.
        at = (std.mem.indexOfPos(u8, xml, comment + 4, "-->") orelse return null) + 3;
    }
    return null;
}

fn index(xml: []const u8, needle: []const u8) ?usize {
    return indexPos(xml, 0, needle);
}

fn lastIndex(xml: []const u8, needle: []const u8) ?usize {
    var found: ?usize = null;
    var at: usize = 0;
    while (indexPos(xml, at, needle)) |hit| {
        found = hit;
        at = hit + 1;
    }
    return found;
}

const Tag = struct {
    start: usize,
    /// One past the tag's ">".
    end: usize,
    /// "<x ... />", which holds nothing and has no closing tag.
    empty: bool,
};

/// The next start tag of element `name` from `from`.
fn nextTag(xml: []const u8, from: usize, name: []const u8) ?Tag {
    var buf: [48]u8 = undefined;
    const open = std.fmt.bufPrint(&buf, "<{s}", .{name}) catch return null;
    var at = from;
    while (indexPos(xml, at, open)) |start| {
        var i = start + open.len;
        at = i;
        // "<keybinds" is not "<keybind".
        if (i >= xml.len or std.mem.indexOfScalar(u8, " \t\r\n/>", xml[i]) == null) continue;
        var quote: u8 = 0;
        while (i < xml.len) : (i += 1) {
            const c = xml[i];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '>') return .{ .start = start, .end = i + 1, .empty = xml[i - 1] == '/' };
        }
        return null;
    }
    return null;
}

/// The value of attribute `name` in a start tag, as a range of `xml`.
fn attribute(xml: []const u8, tag: Tag, name: []const u8) ?[2]usize {
    var at = tag.start;
    while (std.mem.indexOfPos(u8, xml[0..tag.end], at, name)) |hit| {
        at = hit + name.len;
        if (std.mem.indexOfScalar(u8, " \t\r\n", xml[hit - 1]) == null) continue;
        if (at + 1 >= tag.end or xml[at] != '=' or (xml[at + 1] != '"' and xml[at + 1] != '\'')) continue;
        const end = std.mem.indexOfScalarPos(u8, xml[0..tag.end], at + 2, xml[at + 1]) orelse return null;
        return .{ at + 2, end };
    }
    return null;
}

/// Writes "<name />" out as an opening and a closing tag, so that something can
/// be put inside it.
fn openUp(allocator: std.mem.Allocator, xml: *std.ArrayList(u8), name: []const u8) !void {
    const tag = nextTag(xml.items, 0, name) orelse return;
    if (!tag.empty) return;
    var slash = tag.end - 2;
    while (slash > tag.start and (xml.items[slash - 1] == ' ' or xml.items[slash - 1] == '\t')) slash -= 1;
    const closing = try std.fmt.allocPrint(allocator, ">\n  </{s}>", .{name});
    defer allocator.free(closing);
    try xml.replaceRange(allocator, slash, tag.end - slash, closing);
}

/// Sets `KEY=value` in the content of labwc's `environment` file. An existing
/// uncommented assignment is replaced in place; otherwise one is appended.
pub fn setEnvVar(allocator: std.mem.Allocator, content: []const u8, key: []const u8, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var replaced = false;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var first = true;
    while (lines.next()) |line| {
        // The final empty element after a trailing newline is not a line.
        if (lines.peek() == null and line.len == 0) break;
        if (!first) try out.append(allocator, '\n');
        first = false;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!replaced and std.mem.startsWith(u8, trimmed, key) and trimmed.len > key.len and trimmed[key.len] == '=') {
            try out.print(allocator, "{s}={s}", .{ key, value });
            replaced = true;
        } else try out.appendSlice(allocator, line);
    }
    if (!replaced) {
        if (!first) try out.append(allocator, '\n');
        try out.print(allocator, "{s}={s}", .{ key, value });
    }
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

const empty_rc =
    \\<?xml version="1.0"?>
    \\<labwc_config>
    \\</labwc_config>
    \\
;

/// Sets `<tag>value</tag>` inside `<libinput><device category="default">` of
/// labwc's rc.xml, creating the enclosing elements as needed.
pub fn setLibinput(allocator: std.mem.Allocator, xml_in: []const u8, tag: []const u8, value: []const u8) ![]u8 {
    var xml: std.ArrayList(u8) = .empty;
    defer xml.deinit(allocator);
    try xml.appendSlice(allocator, if (std.mem.trim(u8, xml_in, " \t\r\n").len == 0) empty_rc else xml_in);

    // 1. <libinput> section.
    try openUp(allocator, &xml, "libinput");
    if (index(xml.items, "<libinput>") == null) {
        const close = lastIndex(xml.items, "</labwc_config>") orelse return error.NotLabwcConfig;
        try xml.insertSlice(allocator, close, "  <libinput>\n  </libinput>\n");
    }
    const lib_open = index(xml.items, "<libinput>") orelse return error.NotLabwcConfig;
    var lib_close = indexPos(xml.items, lib_open, "</libinput>") orelse return error.NotLabwcConfig;

    // 2. <device category="default"> inside it.
    var device: ?Tag = null;
    var from = lib_open;
    while (nextTag(xml.items, from, "device")) |found| {
        if (found.start > lib_close) break;
        from = found.end;
        const category = attribute(xml.items, found, "category") orelse continue;
        if (std.mem.eql(u8, xml.items[category[0]..category[1]], "default")) {
            device = found;
            break;
        }
    }
    if (device) |found| if (found.empty) {
        var slash = found.end - 2;
        while (xml.items[slash - 1] == ' ') slash -= 1;
        const closing = ">\n    </device>";
        try xml.replaceRange(allocator, slash, found.end - slash, closing);
        device = .{ .start = found.start, .end = slash + 1, .empty = false };
    };
    if (device == null) {
        lib_close = indexPos(xml.items, lib_open, "</libinput>").?;
        try xml.insertSlice(allocator, lib_close, "    <device category=\"default\">\n    </device>\n  ");
        device = nextTag(xml.items, lib_close, "device");
    }
    const body_start = device.?.end;
    const device_close = indexPos(xml.items, body_start, "</device>") orelse return error.NotLabwcConfig;

    // 3. The element itself.
    const open_tag = try std.fmt.allocPrint(allocator, "<{s}>", .{tag});
    defer allocator.free(open_tag);
    const close_tag = try std.fmt.allocPrint(allocator, "</{s}>", .{tag});
    defer allocator.free(close_tag);

    if (indexPos(xml.items, body_start, open_tag)) |at| {
        if (at < device_close) {
            const value_start = at + open_tag.len;
            const value_end = indexPos(xml.items, value_start, close_tag) orelse return error.NotLabwcConfig;
            try xml.replaceRange(allocator, value_start, value_end - value_start, value);
            return xml.toOwnedSlice(allocator);
        }
    }
    const element = try std.fmt.allocPrint(allocator, "      {s}{s}{s}\n    ", .{ open_tag, value, close_tag });
    defer allocator.free(element);
    // Insert before the indentation that precedes </device>.
    var at = device_close;
    while (at > body_start and (xml.items[at - 1] == ' ' or xml.items[at - 1] == '\t')) at -= 1;
    try xml.insertSlice(allocator, at, element[0 .. element.len - 4]);
    return xml.toOwnedSlice(allocator);
}

/// Sets the number of virtual desktops: `<desktops><number>N</number></desktops>`.
pub fn setDesktops(allocator: std.mem.Allocator, xml_in: []const u8, count: u32) ![]u8 {
    var xml: std.ArrayList(u8) = .empty;
    defer xml.deinit(allocator);
    try xml.appendSlice(allocator, if (std.mem.trim(u8, xml_in, " \t\r\n").len == 0) empty_rc else xml_in);
    const value = try std.fmt.allocPrint(allocator, "{d}", .{@max(count, 1)});
    defer allocator.free(value);

    try openUp(allocator, &xml, "desktops");
    if (index(xml.items, "<desktops>")) |open| {
        const close = indexPos(xml.items, open, "</desktops>") orelse return error.NotLabwcConfig;
        if (indexPos(xml.items, open, "<number>")) |n| {
            if (n < close) {
                const start = n + "<number>".len;
                const end = indexPos(xml.items, start, "</number>") orelse return error.NotLabwcConfig;
                try xml.replaceRange(allocator, start, end - start, value);
                return xml.toOwnedSlice(allocator);
            }
        }
        const element = try std.fmt.allocPrint(allocator, "    <number>{s}</number>\n  ", .{value});
        defer allocator.free(element);
        try xml.insertSlice(allocator, close, element);
        return xml.toOwnedSlice(allocator);
    }
    const close = lastIndex(xml.items, "</labwc_config>") orelse return error.NotLabwcConfig;
    const block = try std.fmt.allocPrint(allocator, "  <desktops>\n    <number>{s}</number>\n  </desktops>\n", .{value});
    defer allocator.free(block);
    try xml.insertSlice(allocator, close, block);
    return xml.toOwnedSlice(allocator);
}

test "desktops: created, then changed in place" {
    const a = std.testing.allocator;
    const first = try setDesktops(a, "", 4);
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "<number>4</number>") != null);
    const second = try setDesktops(a, first, 6);
    defer a.free(second);
    try std.testing.expect(std.mem.indexOf(u8, second, "<number>6</number>") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, second, "<desktops>"));
    const with_empty = try setDesktops(a, "<labwc_config>\n  <desktops>\n    <popupTime>1000</popupTime>\n  </desktops>\n</labwc_config>\n", 3);
    defer a.free(with_empty);
    try std.testing.expect(std.mem.indexOf(u8, with_empty, "<popupTime>1000</popupTime>") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_empty, "<number>3</number>") != null);
}

test "keybinds: actions with a target are written" {
    const a = std.testing.allocator;
    const out = (try mergeKeybinds(a, "", &dkde_keybinds)).?;
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "<action name=\"GoToDesktop\" to=\"right\"/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "key=\"C-A-S-Left\"") != null);
}

/// A keybinding dkde wants in labwc's rc.xml.
pub const Keybind = struct {
    key: []const u8,
    /// Runs a command; empty when `action` is used instead.
    command: []const u8 = "",
    /// A labwc action, such as GoToDesktop or Close.
    action: []const u8 = "",
    /// Its one attribute (`to` for desktops, `direction` for snapping, `menu`),
    /// with `to` as the value; both empty for an action that takes none.
    attr: []const u8 = "to",
    to: []const u8 = "",
    /// What Settings > Shortcuts calls it.
    name: []const u8 = "",
};

pub const dkde_keybinds = [_]Keybind{
    .{ .name = "Start menu", .key = "Super_L", .command = "dkde-panel msg toggle-menu" },
    .{ .name = "Open a terminal", .key = "C-A-t", .command = "dkde-term" },
    .{ .name = "Lock the screen", .key = "C-A-l", .command = "dkde-panel msg lock" },
    .{ .name = "Task Manager", .key = "C-S-Escape", .command = "dkde-tasks" },
    .{ .name = "Screenshot (choose an area and draw on it)", .key = "Print", .command = "dkde-snip" },
    .{ .name = "Screenshot (whole screen at once)", .key = "S-Print", .command = "dkde-snip --full" },
    // Volume and brightness keys; the panel shows an on-screen display.
    .{ .name = "Volume up", .key = "XF86AudioRaiseVolume", .command = "dkde-panel msg volume-up" },
    .{ .name = "Volume down", .key = "XF86AudioLowerVolume", .command = "dkde-panel msg volume-down" },
    .{ .name = "Mute", .key = "XF86AudioMute", .command = "dkde-panel msg volume-mute" },
    .{ .name = "Brightness up", .key = "XF86MonBrightnessUp", .command = "dkde-panel msg brightness-up" },
    .{ .name = "Brightness down", .key = "XF86MonBrightnessDown", .command = "dkde-panel msg brightness-down" },
    // Virtual desktops: switch, or carry the active window along.
    .{ .name = "Previous desktop", .key = "C-A-Left", .action = "GoToDesktop", .to = "left" },
    .{ .name = "Next desktop", .key = "C-A-Right", .action = "GoToDesktop", .to = "right" },
    .{ .name = "Move window to previous desktop", .key = "C-A-S-Left", .action = "SendToDesktop", .to = "left" },
    .{ .name = "Move window to next desktop", .key = "C-A-S-Right", .action = "SendToDesktop", .to = "right" },
    // The window shortcuts labwc ships. dkde writes them out itself (and drops
    // labwc's `<default />`), so every shortcut is in this one list.
    .{ .name = "Switch to next window", .key = "A-Tab", .action = "NextWindow", .attr = "", .to = "" },
    .{ .name = "Switch to previous window", .key = "A-S-Tab", .action = "PreviousWindow", .attr = "", .to = "" },
    .{ .name = "Close window", .key = "A-F4", .action = "Close", .attr = "", .to = "" },
    .{ .name = "Maximize or restore window", .key = "W-a", .action = "ToggleMaximize", .attr = "", .to = "" },
    .{ .name = "Snap window to the left half", .key = "W-Left", .action = "SnapToEdge", .attr = "direction", .to = "left" },
    .{ .name = "Snap window to the right half", .key = "W-Right", .action = "SnapToEdge", .attr = "direction", .to = "right" },
    .{ .name = "Snap window to the top half", .key = "W-Up", .action = "SnapToEdge", .attr = "direction", .to = "up" },
    .{ .name = "Snap window to the bottom half", .key = "W-Down", .action = "SnapToEdge", .attr = "direction", .to = "down" },
    .{ .name = "Window menu", .key = "A-Space", .action = "ShowMenu", .attr = "menu", .to = "client-menu" },
    // Snap layouts: a picker with the usual arrangements; each zone it offers is one of the regions below.
    .{ .name = "Snap layouts (choose where the window goes)", .key = "W-z", .command = "dkde-snap" },
    .{ .name = "Snap window to the region: left half", .key = "W-C-A-S-a", .action = "SnapToRegion", .attr = "region", .to = "left-half" },
    .{ .name = "Snap window to the region: right half", .key = "W-C-A-S-b", .action = "SnapToRegion", .attr = "region", .to = "right-half" },
    .{ .name = "Snap window to the region: top half", .key = "W-C-A-S-c", .action = "SnapToRegion", .attr = "region", .to = "top-half" },
    .{ .name = "Snap window to the region: bottom half", .key = "W-C-A-S-d", .action = "SnapToRegion", .attr = "region", .to = "bottom-half" },
    .{ .name = "Snap window to the region: left third", .key = "W-C-A-S-e", .action = "SnapToRegion", .attr = "region", .to = "left-third" },
    .{ .name = "Snap window to the region: middle third", .key = "W-C-A-S-f", .action = "SnapToRegion", .attr = "region", .to = "middle-third" },
    .{ .name = "Snap window to the region: right third", .key = "W-C-A-S-g", .action = "SnapToRegion", .attr = "region", .to = "right-third" },
    .{ .name = "Snap window to the region: left two thirds", .key = "W-C-A-S-h", .action = "SnapToRegion", .attr = "region", .to = "left-two-thirds" },
    .{ .name = "Snap window to the region: right two thirds", .key = "W-C-A-S-i", .action = "SnapToRegion", .attr = "region", .to = "right-two-thirds" },
    .{ .name = "Snap window to the region: top left", .key = "W-C-A-S-j", .action = "SnapToRegion", .attr = "region", .to = "top-left" },
    .{ .name = "Snap window to the region: top right", .key = "W-C-A-S-k", .action = "SnapToRegion", .attr = "region", .to = "top-right" },
    .{ .name = "Snap window to the region: bottom left", .key = "W-C-A-S-l", .action = "SnapToRegion", .attr = "region", .to = "bottom-left" },
    .{ .name = "Snap window to the region: bottom right", .key = "W-C-A-S-m", .action = "SnapToRegion", .attr = "region", .to = "bottom-right" },
};

/// What identifies an entry inside a `<keybind>` block, whatever key it is on.
pub fn signature(buf: []u8, k: Keybind) []const u8 {
    if (k.action.len > 0) {
        if (k.attr.len == 0 or k.to.len == 0) return std.fmt.bufPrint(buf, "name=\"{s}\"", .{k.action}) catch "";
        return std.fmt.bufPrint(buf, "name=\"{s}\" {s}=\"{s}\"", .{ k.action, k.attr, k.to }) catch "";
    }
    return std.fmt.bufPrint(buf, "command=\"{s}\"", .{k.command}) catch "";
}

const Block = struct { start: usize, end: usize, key_start: usize, key_end: usize };

/// One `<keybind>` element: its tag, its key's value, and where it ends.
const Bound = struct { tag: Tag, key: [2]usize, end: usize };

/// The next `<keybind>` from `from`. A self-closing one ends with its tag, and
/// does not borrow the next one's closing tag.
fn nextBind(xml: []const u8, from: usize) ?Bound {
    var at = from;
    while (nextTag(xml, at, "keybind")) |tag| {
        at = tag.end;
        const end = if (tag.empty) tag.end else (indexPos(xml, tag.end, "</keybind>") orelse return null) + "</keybind>".len;
        const key = attribute(xml, tag, "key") orelse continue;
        return .{ .tag = tag, .key = key, .end = end };
    }
    return null;
}

/// Whether the block's own text, comments aside, holds `sig`.
fn runs(xml: []const u8, b: Bound, sig: []const u8) bool {
    return indexPos(xml[0..b.end], b.tag.end, sig) != null;
}

/// The `<keybind>` block that runs `k`, wherever it is bound.
fn findBlock(xml: []const u8, k: Keybind) ?Block {
    var sig_buf: [200]u8 = undefined;
    const sig = signature(&sig_buf, k);
    if (sig.len == 0) return null;
    var at: usize = 0;
    while (nextBind(xml, at)) |b| {
        if (runs(xml, b, sig)) return .{ .start = b.tag.start, .end = b.end, .key_start = b.key[0], .key_end = b.key[1] };
        at = b.end;
    }
    return null;
}

/// The key `k` is bound to in `xml`, or null when it is not bound at all.
pub fn currentKey(xml: []const u8, k: Keybind) ?[]const u8 {
    const b = findBlock(xml, k) orelse return null;
    return xml[b.key_start..b.key_end];
}

/// Is `key` bound to something other than `except`?
pub fn keyTakenByOther(xml: []const u8, key: []const u8, except: Keybind) bool {
    var sig_buf: [200]u8 = undefined;
    const sig = signature(&sig_buf, except);
    var at: usize = 0;
    while (nextBind(xml, at)) |b| {
        at = b.end;
        if (!std.mem.eql(u8, xml[b.key[0]..b.key[1]], key)) continue;
        if (sig.len == 0 or !runs(xml, b, sig)) return true;
    }
    return false;
}

/// Rebinds `k` to `new_key`: the existing block's key is changed, or the
/// entry is added when it was not bound.
pub fn setKey(allocator: std.mem.Allocator, xml_in: []const u8, k: Keybind, new_key: []const u8) ![]u8 {
    // The key is written into an attribute as it is: a quote or a bracket would break rc.xml.
    if (new_key.len == 0 or std.mem.indexOfAny(u8, new_key, "\"'<>&\r\n") != null) return error.InvalidKey;
    if (findBlock(xml_in, k)) |b| {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, xml_in[0..b.key_start]);
        try out.appendSlice(allocator, new_key);
        try out.appendSlice(allocator, xml_in[b.key_end..]);
        return out.toOwnedSlice(allocator);
    }
    var moved = k;
    moved.key = new_key;
    const merged = try mergeKeybinds(allocator, xml_in, &.{moved});
    return merged orelse allocator.dupe(u8, xml_in);
}

pub const Mods = struct { ctrl: bool = false, alt: bool = false, shift: bool = false, super: bool = false };

fn isModifierKey(name: []const u8) bool {
    const prefixes = [_][]const u8{ "Shift_", "Control_", "Alt_", "Super_", "Meta_", "Hyper_", "ISO_Level", "Caps_Lock", "Num_Lock", "Scroll_Lock" };
    for (prefixes) |pre| if (std.mem.startsWith(u8, name, pre)) return true;
    return false;
}

/// Keys that make a shortcut on their own: function keys, media keys, Print.
fn standsAlone(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "XF86") or std.mem.eql(u8, name, "Print")) return true;
    if (name.len >= 2 and name[0] == 'F') {
        for (name[1..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    return false;
}

/// Builds labwc's key string ("C-A-t") from what was pressed, or null when it
/// is not a usable shortcut: a lone modifier, or a plain letter with nothing
/// but Shift held (that is just typing).
pub fn composeKey(buf: []u8, m: Mods, name: []const u8) ?[]const u8 {
    if (isModifierKey(name) or name.len == 0) return null;
    if (!m.ctrl and !m.alt and !m.super and !standsAlone(name)) return null;
    var w: std.Io.Writer = .fixed(buf);
    if (m.ctrl) w.writeAll("C-") catch return null;
    if (m.alt) w.writeAll("A-") catch return null;
    if (m.shift) w.writeAll("S-") catch return null;
    if (m.super) w.writeAll("W-") catch return null;
    w.writeAll(name) catch return null;
    return w.buffered();
}

/// "C-A-t" as "Ctrl+Alt+T", for showing to people.
pub fn describeKey(buf: []u8, key: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var parts = std.mem.splitScalar(u8, key, '-');
    var pieces: [8][]const u8 = undefined;
    var n: usize = 0;
    while (parts.next()) |part| {
        if (n < pieces.len) {
            pieces[n] = part;
            n += 1;
        }
    }
    // A key that is itself "-" would split into empty pieces; show it as it is.
    if (n == 0 or pieces[n - 1].len == 0) return key;
    for (pieces[0 .. n - 1]) |m| {
        const label: []const u8 = if (std.mem.eql(u8, m, "C")) "Ctrl" else if (std.mem.eql(u8, m, "A")) "Alt" else if (std.mem.eql(u8, m, "S")) "Shift" else if (std.mem.eql(u8, m, "W")) "Super" else m;
        w.print("{s}+", .{label}) catch return key;
    }
    const last = pieces[n - 1];
    const media = [_][2][]const u8{
        .{ "XF86AudioRaiseVolume", "Volume Up" },
        .{ "XF86AudioLowerVolume", "Volume Down" },
        .{ "XF86AudioMute", "Mute" },
        .{ "XF86MonBrightnessUp", "Brightness Up" },
        .{ "XF86MonBrightnessDown", "Brightness Down" },
    };
    for (media) |m| if (std.mem.eql(u8, last, m[0])) {
        w.writeAll(m[1]) catch return key;
        return w.buffered();
    };
    if (std.mem.eql(u8, last, "<arrow>")) {
        w.writeAll("Arrow keys") catch return key;
    } else if (std.mem.eql(u8, last, "Super_L") or std.mem.eql(u8, last, "Super_R")) {
        w.writeAll("Super") catch return key;
    } else if (last.len == 1) {
        w.writeByte(std.ascii.toUpper(last[0])) catch return key;
    } else w.writeAll(last) catch return key;
    return w.buffered();
}

pub fn hasKey(xml: []const u8, key: []const u8) bool {
    var at: usize = 0;
    while (nextBind(xml, at)) |b| {
        if (std.mem.eql(u8, xml[b.key[0]..b.key[1]], key)) return true;
        at = b.end;
    }
    return false;
}

/// Does `<keyboard>` still load labwc's own default keybinds?
pub fn hasKeyboardDefault(xml: []const u8) bool {
    const open = index(xml, "<keyboard>") orelse return false;
    const close = indexPos(xml, open, "</keyboard>") orelse xml.len;
    const tag = nextTag(xml, open, "default") orelse return false;
    return tag.start < close and tag.empty;
}

/// Removes `<default />` from `<keyboard>`, so labwc binds only what rc.xml
/// lists. Null when there was none.
pub fn removeKeyboardDefault(allocator: std.mem.Allocator, xml_in: []const u8) !?[]u8 {
    if (!hasKeyboardDefault(xml_in)) return null;
    var xml: std.ArrayList(u8) = .empty;
    errdefer xml.deinit(allocator);
    try xml.appendSlice(allocator, xml_in);
    while (hasKeyboardDefault(xml.items)) {
        const open = index(xml.items, "<keyboard>").?;
        const tag = nextTag(xml.items, open, "default").?;
        // Take the whole line when the tag is alone on it.
        var from = tag.start;
        while (from > 0 and (xml.items[from - 1] == ' ' or xml.items[from - 1] == '\t')) from -= 1;
        var to = tag.end;
        if (to < xml.items.len and xml.items[to] == '\n' and (from == 0 or xml.items[from - 1] == '\n')) to += 1;
        try xml.replaceRange(allocator, from, to - from, "");
    }
    return try xml.toOwnedSlice(allocator);
}

/// Makes rc.xml carry every one of dkde's shortcuts and none of labwc's own:
/// missing entries are added and `<default />` is removed. Null when rc.xml
/// already is that way.
pub fn takeOverKeybinds(allocator: std.mem.Allocator, xml_in: []const u8, wanted: []const Keybind) !?[]u8 {
    const merged = try mergeKeybinds(allocator, xml_in, wanted);
    errdefer if (merged) |m| allocator.free(m);
    const base = merged orelse xml_in;
    const stripped = try removeKeyboardDefault(allocator, base);
    const current: ?[]u8 = if (stripped) |st| blk: {
        if (merged) |m| allocator.free(m);
        break :blk st;
    } else merged;
    errdefer if (current) |c| allocator.free(c);
    // The regions the snap layouts use.
    if (try ensureRegions(allocator, current orelse xml_in)) |with_regions| {
        if (current) |c| allocator.free(c);
        return with_regions;
    }
    return current;
}


/// A named screen region for labwc's SnapToRegion, in percent of the output.
pub const SnapRegion = struct { name: []const u8, x: u8, y: u8, w: u8, h: u8 };

/// The zones of the snap layouts (dkde-snap). Thirds are rounded to whole percents.
pub const snap_regions = [_]SnapRegion{
    .{ .name = "left-half", .x = 0, .y = 0, .w = 50, .h = 100 },
    .{ .name = "right-half", .x = 50, .y = 0, .w = 50, .h = 100 },
    .{ .name = "top-half", .x = 0, .y = 0, .w = 100, .h = 50 },
    .{ .name = "bottom-half", .x = 0, .y = 50, .w = 100, .h = 50 },
    .{ .name = "left-third", .x = 0, .y = 0, .w = 33, .h = 100 },
    .{ .name = "middle-third", .x = 33, .y = 0, .w = 34, .h = 100 },
    .{ .name = "right-third", .x = 67, .y = 0, .w = 33, .h = 100 },
    .{ .name = "left-two-thirds", .x = 0, .y = 0, .w = 67, .h = 100 },
    .{ .name = "right-two-thirds", .x = 33, .y = 0, .w = 67, .h = 100 },
    .{ .name = "top-left", .x = 0, .y = 0, .w = 50, .h = 50 },
    .{ .name = "top-right", .x = 50, .y = 0, .w = 50, .h = 50 },
    .{ .name = "bottom-left", .x = 0, .y = 50, .w = 50, .h = 50 },
    .{ .name = "bottom-right", .x = 50, .y = 50, .w = 50, .h = 50 },
};

/// Adds the snap regions to rc.xml when it does not have them. Null when it already does.
pub fn ensureRegions(allocator: std.mem.Allocator, xml_in: []const u8) !?[]u8 {
    var missing: std.ArrayList(SnapRegion) = .empty;
    defer missing.deinit(allocator);
    for (snap_regions) |r| {
        var buf: [96]u8 = undefined;
        const needle = std.fmt.bufPrint(&buf, "<region name=\"{s}\"", .{r.name}) catch continue;
        if (index(xml_in, needle) == null) try missing.append(allocator, r);
    }
    if (missing.items.len == 0) return null;
    var xml: std.ArrayList(u8) = .empty;
    defer xml.deinit(allocator);
    try xml.appendSlice(allocator, if (std.mem.trim(u8, xml_in, " \t\r\n").len == 0) empty_rc else xml_in);
    try openUp(allocator, &xml, "regions");
    if (index(xml.items, "<regions>") == null) {
        const close = lastIndex(xml.items, "</labwc_config>") orelse return error.NotLabwcConfig;
        try xml.insertSlice(allocator, close, "  <regions>\n  </regions>\n");
    }
    const close = index(xml.items, "</regions>") orelse return error.NotLabwcConfig;
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(allocator);
    for (missing.items) |r| try block.print(allocator, "    <region name=\"{s}\" x=\"{d}%\" y=\"{d}%\" width=\"{d}%\" height=\"{d}%\" />\n", .{ r.name, r.x, r.y, r.w, r.h });
    var at = close;
    while (at > 0 and (xml.items[at - 1] == ' ' or xml.items[at - 1] == '\t')) at -= 1;
    try xml.insertSlice(allocator, at, block.items);
    return try xml.toOwnedSlice(allocator);
}

test "regions: added once" {
    const a = std.testing.allocator;
    const first = (try ensureRegions(a, "")).?;
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "<region name=\"top-left\" x=\"0%\" y=\"0%\" width=\"50%\" height=\"50%\" />") != null);
    try std.testing.expect((try ensureRegions(a, first)) == null);
}

/// Adds the keybindings in `wanted` that rc.xml does not already bind,
/// creating `<keyboard>` (with the default bindings) if needed. Existing
/// content is left alone. Returns null when nothing had to change.
pub fn mergeKeybinds(allocator: std.mem.Allocator, xml_in: []const u8, wanted: []const Keybind) !?[]u8 {
    var missing: std.ArrayList(Keybind) = .empty;
    defer missing.deinit(allocator);
    // Skip entries already bound, on their usual key or on one the user chose.
    for (wanted) |k| if (!hasKey(xml_in, k.key) and findBlock(xml_in, k) == null) try missing.append(allocator, k);
    if (missing.items.len == 0) return null;

    var xml: std.ArrayList(u8) = .empty;
    defer xml.deinit(allocator);
    try xml.appendSlice(allocator, if (std.mem.trim(u8, xml_in, " \t\r\n").len == 0) empty_rc else xml_in);

    try openUp(allocator, &xml, "keyboard");
    if (index(xml.items, "<keyboard>") == null) {
        const close = lastIndex(xml.items, "</labwc_config>") orelse return error.NotLabwcConfig;
        // No `<default />`: dkde writes every shortcut itself.
        try xml.insertSlice(allocator, close, "  <keyboard>\n  </keyboard>\n");
    }
    const close = index(xml.items, "</keyboard>") orelse return error.NotLabwcConfig;

    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(allocator);
    for (missing.items) |k| {
        const onrelease = if (std.mem.eql(u8, k.key, "Super_L")) " onRelease=\"yes\"" else "";
        if (k.action.len > 0) {
            if (k.attr.len == 0 or k.to.len == 0) {
                try block.print(allocator, "    <keybind key=\"{s}\">\n      <action name=\"{s}\"/>\n    </keybind>\n", .{ k.key, k.action });
            } else {
                try block.print(allocator, "    <keybind key=\"{s}\">\n      <action name=\"{s}\" {s}=\"{s}\"/>\n    </keybind>\n", .{ k.key, k.action, k.attr, k.to });
            }
        } else {
            try block.print(allocator, "    <keybind key=\"{s}\"{s}>\n      <action name=\"Execute\" command=\"{s}\"/>\n    </keybind>\n", .{ k.key, onrelease, k.command });
        }
    }
    var at = close;
    while (at > 0 and (xml.items[at - 1] == ' ' or xml.items[at - 1] == '\t')) at -= 1;
    try xml.insertSlice(allocator, at, block.items);
    return try xml.toOwnedSlice(allocator);
}

/// Whether a line of the shell script that is not a comment names `program`.
fn startsIt(script: []const u8, program: []const u8) bool {
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trimStart(u8, line, " \t");
        if (t.len > 0 and t[0] != '#' and std.mem.indexOf(u8, t, program) != null) return true;
    }
    return false;
}

/// Makes sure the labwc `autostart` script starts the panel (restarting it
/// if it exits). Returns null when it already does.
pub fn ensureAutostart(allocator: std.mem.Allocator, content: []const u8) !?[]u8 {
    const need_panel = !startsIt(content, "dkde-panel");
    const need_display = !startsIt(content, "display.sh");
    const need_idle = !startsIt(content, "dkde-idle");
    if (!need_panel and !need_display and !need_idle) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, content);
    if (content.len > 0 and content[content.len - 1] != '\n') try out.append(allocator, '\n');
    if (need_panel) try out.appendSlice(allocator, "# dkde: the panel is restarted if it exits.\n(while true; do dkde-panel; sleep 1; done) &\n");
    if (need_display) try out.appendSlice(allocator, "# dkde: the display layout saved by Settings > Display.\n[ -f \"${XDG_CONFIG_HOME:-$HOME/.config}/dkde/display.sh\" ] && sh \"${XDG_CONFIG_HOME:-$HOME/.config}/dkde/display.sh\" &\n");
    if (need_idle) try out.appendSlice(allocator, "# dkde: lock, screen off and sleep after the idle times set in Settings.\ndkde-idle &\n");
    return try out.toOwnedSlice(allocator);
}

test "keybinds: created in an empty config" {
    const a = std.testing.allocator;
    const out = (try mergeKeybinds(a, "", &dkde_keybinds)).?;
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "<default />") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "key=\"Super_L\" onRelease=\"yes\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "dkde-snip --full") != null);
}

test "keybinds: existing ones are kept and only missing ones added" {
    const a = std.testing.allocator;
    const before =
        \\<labwc_config>
        \\  <keyboard>
        \\    <default />
        \\    <keybind key="Print"><action name="Execute" command="my-shot"/></keybind>
        \\  </keyboard>
        \\</labwc_config>
        \\
    ;
    const out = (try mergeKeybinds(a, before, &dkde_keybinds)).?;
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "my-shot") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "key=\"Print\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "key=\"Super_L\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "</keyboard>"));
}

test "keybinds: nothing to do when all are present" {
    const a = std.testing.allocator;
    const first = (try mergeKeybinds(a, "", &dkde_keybinds)).?;
    defer a.free(first);
    try std.testing.expect((try mergeKeybinds(a, first, &dkde_keybinds)) == null);
}

test "autostart: appended once" {
    const a = std.testing.allocator;
    const out = (try ensureAutostart(a, "swaybg -c black &")).?;
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "swaybg") != null);
    try std.testing.expect((try ensureAutostart(a, out)) == null);
}

test "environment: replaces an existing assignment, keeps the rest" {
    const a = std.testing.allocator;
    const before = "# keyboard\nXKB_DEFAULT_LAYOUT=us\nXCURSOR_SIZE=24\n";
    const after = try setEnvVar(a, before, "XKB_DEFAULT_LAYOUT", "de");
    defer a.free(after);
    try std.testing.expectEqualStrings("# keyboard\nXKB_DEFAULT_LAYOUT=de\nXCURSOR_SIZE=24\n", after);
}

test "environment: appends when missing and ignores commented examples" {
    const a = std.testing.allocator;
    const after = try setEnvVar(a, "# XKB_DEFAULT_LAYOUT=se\n", "XKB_DEFAULT_LAYOUT", "fr");
    defer a.free(after);
    try std.testing.expectEqualStrings("# XKB_DEFAULT_LAYOUT=se\nXKB_DEFAULT_LAYOUT=fr\n", after);

    const fresh = try setEnvVar(a, "", "XKB_DEFAULT_LAYOUT", "fr");
    defer a.free(fresh);
    try std.testing.expectEqualStrings("XKB_DEFAULT_LAYOUT=fr\n", fresh);
}

test "libinput: creates the section in an empty config" {
    const a = std.testing.allocator;
    const out = try setLibinput(a, "", "naturalScroll", "yes");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "<libinput>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<naturalScroll>yes</naturalScroll>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "</labwc_config>") != null);
}

test "libinput: updates one key and preserves everything else" {
    const a = std.testing.allocator;
    const before =
        \\<?xml version="1.0"?>
        \\<labwc_config>
        \\  <theme><name>Clearlooks</name></theme>
        \\  <!-- keep me -->
        \\  <libinput>
        \\    <device category="default">
        \\      <tap>no</tap>
        \\      <pointerSpeed>0.0</pointerSpeed>
        \\    </device>
        \\  </libinput>
        \\</labwc_config>
        \\
    ;
    const out = try setLibinput(a, before, "pointerSpeed", "0.5");
    defer a.free(out);
    const expected = std.mem.replaceOwned(u8, a, before, "<pointerSpeed>0.0</pointerSpeed>", "<pointerSpeed>0.5</pointerSpeed>") catch unreachable;
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, out);
}

test "libinput: adds a missing key to the default device" {
    const a = std.testing.allocator;
    const before =
        \\<labwc_config>
        \\  <libinput>
        \\    <device category="default">
        \\      <tap>yes</tap>
        \\    </device>
        \\  </libinput>
        \\</labwc_config>
        \\
    ;
    const out = try setLibinput(a, before, "naturalScroll", "yes");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "<tap>yes</tap>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<naturalScroll>yes</naturalScroll>") != null);
    // Still well-formed: one of each closing tag.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "</device>"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "</libinput>"));
}

test "libinput: a section without the default device gets one" {
    const a = std.testing.allocator;
    const before = "<labwc_config>\n  <libinput>\n    <device category=\"touchpad\">\n      <tap>yes</tap>\n    </device>\n  </libinput>\n</labwc_config>\n";
    const out = try setLibinput(a, before, "tap", "no");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "<device category=\"touchpad\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<device category=\"default\">") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "</device>"));
}

test "finding and changing a binding" {
    const a = std.testing.allocator;
    const xml =
        \\<labwc_config>
        \\  <keyboard>
        \\    <keybind key="C-A-t">
        \\      <action name="Execute" command="dkde-term"/>
        \\    </keybind>
        \\    <keybind key="C-A-Left">
        \\      <action name="GoToDesktop" to="left"/>
        \\    </keybind>
        \\  </keyboard>
        \\</labwc_config>
        \\
    ;
    const term = dkde_keybinds[1];
    try std.testing.expectEqualStrings("C-A-t", currentKey(xml, term).?);
    const left = dkde_keybinds[11];
    try std.testing.expectEqualStrings("C-A-Left", currentKey(xml, left).?);
    try std.testing.expect(currentKey(xml, dkde_keybinds[2]) == null);

    const changed = try setKey(a, xml, term, "W-Return");
    defer a.free(changed);
    try std.testing.expectEqualStrings("W-Return", currentKey(changed, term).?);
    try std.testing.expect(std.mem.indexOf(u8, changed, "C-A-t") == null);
    try std.testing.expectEqualStrings("C-A-Left", currentKey(changed, left).?); // others untouched

    // Not bound yet: the entry is added on the new key.
    const added = try setKey(a, xml, dkde_keybinds[2], "C-A-k");
    defer a.free(added);
    try std.testing.expectEqualStrings("C-A-k", currentKey(added, dkde_keybinds[2]).?);
}

test "a key that cannot go into an attribute is refused" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidKey, setKey(a, "<labwc_config></labwc_config>", dkde_keybinds[1], "a\"b"));
    try std.testing.expectError(error.InvalidKey, setKey(a, "<labwc_config></labwc_config>", dkde_keybinds[1], ""));
}

test "conflicts and merging respect the user's keys" {
    const a = std.testing.allocator;
    const xml = "<labwc_config><keyboard><keybind key=\"W-t\"><action name=\"Execute\" command=\"dkde-term\"/></keybind></keyboard></labwc_config>";
    try std.testing.expect(keyTakenByOther(xml, "W-t", dkde_keybinds[2]));
    try std.testing.expect(!keyTakenByOther(xml, "W-t", dkde_keybinds[1])); // its own binding
    try std.testing.expect(!keyTakenByOther(xml, "W-x", dkde_keybinds[1]));
    // dkde-setup must not add the terminal again on C-A-t.
    const merged = (try mergeKeybinds(a, xml, &.{dkde_keybinds[1]}));
    try std.testing.expect(merged == null);
}

test "keys read well" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Alt+T", describeKey(&buf, "C-A-t"));
    try std.testing.expectEqualStrings("Super", describeKey(&buf, "Super_L"));
    try std.testing.expectEqualStrings("Print", describeKey(&buf, "Print"));
    try std.testing.expectEqualStrings("Ctrl+Shift+Escape", describeKey(&buf, "C-S-Escape"));
    try std.testing.expectEqualStrings("Super+E", describeKey(&buf, "W-e"));
    try std.testing.expectEqualStrings("Volume Up", describeKey(&buf, "XF86AudioRaiseVolume"));
}

test "composing shortcuts from key presses" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("C-A-t", composeKey(&buf, .{ .ctrl = true, .alt = true }, "t").?);
    try std.testing.expectEqualStrings("C-S-Escape", composeKey(&buf, .{ .ctrl = true, .shift = true }, "Escape").?);
    try std.testing.expectEqualStrings("W-e", composeKey(&buf, .{ .super = true }, "e").?);
    try std.testing.expectEqualStrings("Print", composeKey(&buf, .{}, "Print").?);
    try std.testing.expectEqualStrings("F5", composeKey(&buf, .{}, "F5").?);
    try std.testing.expectEqualStrings("XF86AudioMute", composeKey(&buf, .{}, "XF86AudioMute").?);
    try std.testing.expect(composeKey(&buf, .{}, "t") == null); // typing
    try std.testing.expect(composeKey(&buf, .{ .shift = true }, "t") == null);
    try std.testing.expect(composeKey(&buf, .{ .ctrl = true }, "Control_L") == null);
    try std.testing.expect(composeKey(&buf, .{ .ctrl = true }, "Super_L") == null);
    try std.testing.expect(composeKey(&buf, .{}, "Fx") == null);
}

// ---- labwc's own shortcuts -----------------------------------------------------------------

/// A shortcut labwc provides itself, or one the user has added to rc.xml.
pub const Shortcut = struct { key: []const u8, what: []const u8 };

/// labwc has no command that prints its effective keybinds, so these are what
/// labwc-config(5) (0.9) documents, used when the man page cannot be read.
pub const builtin_fallback = [_]Shortcut{
    .{ .key = "A-Tab", .what = "next window" },
    .{ .key = "A-S-Tab", .what = "previous window" },
    .{ .key = "W-Return", .what = "lab-sensible-terminal" },
    .{ .key = "A-F4", .what = "close window" },
    .{ .key = "W-a", .what = "toggle maximize" },
    .{ .key = "W-<arrow>", .what = "resize window to fill half or quarter of the output" },
    .{ .key = "A-Space", .what = "show window menu" },
};

/// Keys labwc also binds, which the man page mentions only in prose.
pub const builtin_media = [_]Shortcut{
    .{ .key = "XF86AudioRaiseVolume", .what = "volume up (amixer)" },
    .{ .key = "XF86AudioLowerVolume", .what = "volume down (amixer)" },
    .{ .key = "XF86AudioMute", .what = "mute (amixer)" },
    .{ .key = "XF86MonBrightnessUp", .what = "brightness up (brightnessctl)" },
    .{ .key = "XF86MonBrightnessDown", .what = "brightness down (brightnessctl)" },
};

/// The man page with troff escapes removed, so its lines read as plain text.
pub fn stripTroff(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\\') {
            try out.append(allocator, text[i]);
            continue;
        }
        if (i + 1 >= text.len) break;
        switch (text[i + 1]) {
            '&' => i += 1,
            '-' => {
                try out.append(allocator, '-');
                i += 1;
            },
            'f' => i += 2, // \fB \fR \fI: the font letter follows
            else => i += 1,
        }
    }
    return out.toOwnedSlice(allocator);
}

/// The "KEY - description" lines after "keybinds listed below" in labwc-config(5).
/// The returned slices point into `text`.
pub fn parseManDefaults(allocator: std.mem.Allocator, text: []const u8) ![]Shortcut {
    var list: std.ArrayList(Shortcut) = .empty;
    errdefer list.deinit(allocator);
    const marker = "keybinds listed below";
    const start = std.mem.indexOf(u8, text, marker) orelse return list.toOwnedSlice(allocator);
    var lines = std.mem.splitScalar(u8, text[start..], '\n');
    _ = lines.next(); // the rest of the marker line
    var in_block = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, ".nf")) {
            in_block = true;
            continue;
        }
        if (std.mem.eql(u8, line, ".fi")) break;
        if (!in_block or line.len == 0 or line[0] == '.') continue;
        const sep = std.mem.indexOf(u8, line, " - ") orelse continue;
        try list.append(allocator, .{ .key = line[0..sep], .what = line[sep + 3 ..] });
    }
    return list.toOwnedSlice(allocator);
}

/// "W-<arrow>" stands for four keys; everything else is itself.
pub fn expandArrows(key: []const u8, out: *[4][]const u8) usize {
    if (std.mem.endsWith(u8, key, "<arrow>")) {
        out[0] = "Left";
        out[1] = "Right";
        out[2] = "Up";
        out[3] = "Down";
        return 4;
    }
    return 0;
}

/// Is `key` one of `defaults` (after expanding "<arrow>")? Returns what it does.
pub fn builtinFor(defaults: []const Shortcut, key: []const u8) ?[]const u8 {
    for (defaults) |d| {
        if (std.mem.eql(u8, d.key, key)) return d.what;
        var arrows: [4][]const u8 = undefined;
        const n = expandArrows(d.key, &arrows);
        if (n > 0) {
            const prefix = d.key[0 .. d.key.len - "<arrow>".len];
            for (arrows[0..n]) |a| {
                if (key.len == prefix.len + a.len and std.mem.startsWith(u8, key, prefix) and std.mem.eql(u8, key[prefix.len..], a)) return d.what;
            }
        }
    }
    return null;
}

/// Every `<keybind>` in rc.xml with a short summary of what it runs; borrows from `xml`.
pub fn listKeybinds(allocator: std.mem.Allocator, xml: []const u8) ![]Shortcut {
    var list: std.ArrayList(Shortcut) = .empty;
    errdefer list.deinit(allocator);
    var at: usize = 0;
    while (nextBind(xml, at)) |b| {
        at = b.end;
        const body = xml[b.tag.end..b.end];
        var what: []const u8 = "";
        if (std.mem.indexOf(u8, body, "command=\"")) |c| {
            const v = c + "command=\"".len;
            if (std.mem.indexOfScalarPos(u8, body, v, '"')) |e| what = body[v..e];
        } else if (std.mem.indexOf(u8, body, "<action name=\"")) |a| {
            const v = a + "<action name=\"".len;
            if (std.mem.indexOfScalarPos(u8, body, v, '"')) |e| what = body[v..e];
        }
        try list.append(allocator, .{ .key = xml[b.key[0]..b.key[1]], .what = what });
    }
    return list.toOwnedSlice(allocator);
}

test "the man page's default keybinds are read" {
    const a = std.testing.allocator;
    const page =
        \\Load the default keybinds listed below.  This is an addition.
        \\.nf
        \\.RS 4
        \\  A-Tab - next window
        \\  A-S-Tab - previous window
        \\  W-Return - lab-sensible-terminal
        \\  W-<arrow> - resize window to fill half or quarter of the output
        \\.fi
        \\.RE
        \\  Z-Z - after the block
        \\
    ;
    const found = try parseManDefaults(a, page);
    defer a.free(found);
    try std.testing.expectEqual(@as(usize, 4), found.len);
    try std.testing.expectEqualStrings("A-Tab", found[0].key);
    try std.testing.expectEqualStrings("lab-sensible-terminal", found[2].what);
    try std.testing.expectEqualStrings("resize window to fill half or quarter of the output", found[3].what);
    const none = try parseManDefaults(a, "nothing here");
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "troff escapes are removed" {
    const a = std.testing.allocator;
    const out = try stripTroff(a, "\\fBkey\\fR \\- text\\&.");
    defer a.free(out);
    try std.testing.expectEqualStrings("key - text.", out);
}

test "built-in keys, including the arrow family" {
    try std.testing.expectEqualStrings("close window", builtinFor(&builtin_fallback, "A-F4").?);
    try std.testing.expect(builtinFor(&builtin_fallback, "W-Left") != null);
    try std.testing.expect(builtinFor(&builtin_fallback, "W-Down") != null);
    try std.testing.expect(builtinFor(&builtin_fallback, "W-Leftx") == null);
    try std.testing.expect(builtinFor(&builtin_fallback, "C-A-t") == null);
}

test "the user's own keybinds are listed" {
    const a = std.testing.allocator;
    const xml = "<keyboard><default /><keybind key=\"W-e\"><action name=\"Execute\" command=\"dkde-files\"/></keybind><keybind key=\"A-F2\"><action name=\"Exit\"/></keybind></keyboard>";
    const found = try listKeybinds(a, xml);
    defer a.free(found);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("W-e", found[0].key);
    try std.testing.expectEqualStrings("dkde-files", found[0].what);
    try std.testing.expectEqualStrings("Exit", found[1].what);
}

test "taking over labwc's defaults" {
    const a = std.testing.allocator;
    const before =
        \\<labwc_config>
        \\  <keyboard>
        \\    <default />
        \\    <keybind key="W-e"><action name="Execute" command="my-files"/></keybind>
        \\  </keyboard>
        \\</labwc_config>
        \\
    ;
    try std.testing.expect(hasKeyboardDefault(before));
    const after = (try takeOverKeybinds(a, before, &dkde_keybinds)).?;
    defer a.free(after);
    try std.testing.expect(!hasKeyboardDefault(after));
    try std.testing.expect(std.mem.indexOf(u8, after, "my-files") != null); // the user's own stay
    try std.testing.expectEqualStrings("A-Tab", currentKey(after, dkde_keybinds[15]).?);
    try std.testing.expectEqualStrings("W-Left", currentKey(after, dkde_keybinds[19]).?);
    try std.testing.expect(std.mem.indexOf(u8, after, "<action name=\"Close\"/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "<action name=\"SnapToEdge\" direction=\"left\"/>") != null);
    // Doing it again changes nothing.
    try std.testing.expect((try takeOverKeybinds(a, after, &dkde_keybinds)) == null);
}

test "removing the default tag only inside keyboard" {
    const a = std.testing.allocator;
    const xml = "<labwc_config>\n<keyboard>\n  <default />\n</keyboard>\n<mouse>\n  <default />\n</mouse>\n</labwc_config>\n";
    const out = (try removeKeyboardDefault(a, xml)).?;
    defer a.free(out);
    try std.testing.expect(!hasKeyboardDefault(out));
    try std.testing.expect(std.mem.indexOf(u8, out, "<mouse>\n  <default />") != null); // mouse untouched
    try std.testing.expect((try removeKeyboardDefault(a, out)) == null);
}

test "commented-out elements are not the configuration" {
    const a = std.testing.allocator;
    const rc =
        \\<labwc_config>
        \\  <!-- <keyboard></keyboard> -->
        \\  <!--
        \\  <libinput><device category="default"><tap>no</tap></device></libinput>
        \\  <desktops><number>9</number></desktops>
        \\  -->
        \\  <keyboard>
        \\    <default />
        \\    <!-- <keybind key="A-Tab"><action name="NextWindow"/></keybind> -->
        \\  </keyboard>
        \\  <libinput />
        \\</labwc_config>
        \\
    ;
    const taken = (try takeOverKeybinds(a, rc, &dkde_keybinds)).?;
    defer a.free(taken);
    try std.testing.expect(!hasKeyboardDefault(taken));
    try std.testing.expect(hasKey(taken, "A-Tab"));
    // Written into the real <keyboard>, after the comment about the empty one.
    try std.testing.expect(std.mem.indexOf(u8, taken, "<!-- <keyboard></keyboard> -->") != null);
    const tapped = try setLibinput(a, taken, "tap", "yes");
    defer a.free(tapped);
    try std.testing.expect(index(tapped, "<tap>yes</tap>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tapped, "<tap>no</tap>") != null);
    const two = try setDesktops(a, tapped, 2);
    defer a.free(two);
    try std.testing.expect(index(two, "<number>2</number>") != null);
    try std.testing.expect(std.mem.indexOf(u8, two, "<number>9</number>") != null);
    const started = (try ensureAutostart(a, "# dkde-panel and dkde-idle are started elsewhere\n")).?;
    defer a.free(started);
    try std.testing.expect(startsIt(started, "dkde-panel") and startsIt(started, "dkde-idle"));
}

test "a self-closing keybind keeps to itself" {
    const a = std.testing.allocator;
    const terminal = dkde_keybinds[1];
    const rc = "<labwc_config><keyboard>\n<keybind key=\"W-Return\" />\n<keybind onRelease=\"no\" key=\"C-A-t\"><action name=\"Execute\" command=\"dkde-term\"/></keybind>\n</keyboard></labwc_config>\n";
    try std.testing.expectEqualStrings("C-A-t", currentKey(rc, terminal).?);
    try std.testing.expect(keyTakenByOther(rc, "W-Return", terminal));
    const moved = try setKey(a, rc, terminal, "W-t");
    defer a.free(moved);
    try std.testing.expect(hasKey(moved, "W-Return") and hasKey(moved, "W-t") and !hasKey(moved, "C-A-t"));
}
