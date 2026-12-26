// SPDX-License-Identifier: GPL-2.0-or-later
//! One terminal: a pty, libghostty-vt's parser and screen state, and a GTK
//! drawing area that renders it with Pango (SPEC.md 5.3).
//!
//! Output is drawn into an off-screen surface, one row at a time, and only
//! for rows libghostty-vt reports as changed. The widget just blits that
//! surface and overlays the cursor, so a keystroke repaints one row, not the
//! window.

const std = @import("std");
const cairo = @import("cairo1");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const pango = @import("pango1");
const pangocairo = @import("pangocairo1");
const vt = @import("ghostty-vt");
const common = @import("common");

const keymap = @import("termcore").keymap;
const glue = @import("termcore").glue;
const profile_mod = @import("profile.zig");
const look_mod = @import("look.zig");
const urls = @import("urls.zig");
const finder_mod = @import("finder.zig");
const safety = @import("safety.zig");
const images = @import("images.zig");
const background = @import("background.zig");
const copymode = @import("copymode.zig");
const imgproto = @import("imgproto.zig");
const status_mod = @import("status.zig");
const Pty = @import("pty.zig").Pty;

const log = std.log.scoped(.term);

extern fn tcgetpgrp(fd: c_int) c_int;

/// Splits a command line like a shell; null when it is empty or malformed.
fn splitCommand(allocator: std.mem.Allocator, text: []const u8) ?[][]u8 {
    const z = allocator.dupeSentinel(u8, text, 0) catch return null;
    defer allocator.free(z);
    var count: c_int = 0;
    var vector: [*:null]?[*:0]u8 = undefined;
    if (glib.shellParseArgv(z, &count, &vector, null) == 0) return null;
    defer glib.strfreev(@ptrCast(vector));
    if (count <= 0) return null;
    const list = allocator.alloc([]u8, @intCast(count)) catch return null;
    var made: usize = 0;
    for (0..@intCast(count)) |i| {
        list[i] = allocator.dupe(u8, std.mem.span(vector[i].?)) catch {
            freeArgv(allocator, list[0..made]);
            return null;
        };
        made += 1;
    }
    return list;
}

fn freeArgv(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |item| allocator.free(item);
    allocator.free(list);
}

fn ignoreEvent(_: *anyopaque, _: *TerminalView) void {}
var detached_marker: u8 = 0;
/// What a view that was shut down calls instead of its owner.
const detached: Callbacks = .{
    .data = &detached_marker,
    .title_changed = ignoreEvent,
    .exited = ignoreEvent,
    .focused = ignoreEvent,
};

pub const Callbacks = struct {
    data: *anyopaque,
    /// The tab title changed (OSC 0/2) or the child's name is now known.
    title_changed: *const fn (data: *anyopaque, view: *TerminalView) void,
    /// The child exited.
    exited: *const fn (data: *anyopaque, view: *TerminalView) void,
    /// The view took keyboard focus (which pane of a tab is active).
    focused: *const fn (data: *anyopaque, view: *TerminalView) void,
    /// The bell rang (the window marks a tab that is not showing).
    bell: ?*const fn (data: *anyopaque, view: *TerminalView) void = null,
    /// What the program says about itself (progress, status reports) changed.
    status_changed: ?*const fn (data: *anyopaque, view: *TerminalView) void = null,
    /// A right-click menu item the window carries out ("split-right", ...).
    /// Without it (a terminal embedded in another program) those items are
    /// not offered.
    menu: ?*const fn (data: *anyopaque, view: *TerminalView, action: []const u8) void = null,
};

/// The grid as the mouse encoder sees it. It counts in whole pixels, but a cell is often a fraction wide
/// (8.83 px): handing it 8 put a program's click or highlight columns to the right of the pointer, further
/// the further across. So the pointer is scaled into the whole-pixel cells instead, which are also the
/// sizes the program is told (`ptySize`).
const MouseGrid = struct {
    width: c_int,
    height: c_int,
    cell_w: f64,
    cell_h: f64,
    pad_x: f64,
    pad_y: f64,

    const Size = @FieldType(vt.input.MouseEncodeOptions, "size");

    fn size(g: MouseGrid) Size {
        const px: u32 = @intFromFloat(g.pad_x);
        const py: u32 = @intFromFloat(g.pad_y);
        return .{
            .screen = .{ .width = @intCast(@max(1, g.width)), .height = @intCast(@max(1, g.height)) },
            .cell = .{ .width = @intFromFloat(g.cell_w), .height = @intFromFloat(g.cell_h) },
            .padding = .{ .top = py, .bottom = py, .right = px, .left = px },
        };
    }

    fn x(g: MouseGrid, at: f64) f64 {
        return @floor(g.pad_x) + (at - g.pad_x) * @floor(g.cell_w) / g.cell_w;
    }

    fn y(g: MouseGrid, at: f64) f64 {
        return @floor(g.pad_y) + (at - g.pad_y) * @floor(g.cell_h) / g.cell_h;
    }
};

test "a program is told the cell under the pointer when cells are a fraction of a pixel wide" {
    const grid: MouseGrid = .{ .width = 900, .height = 600, .cell_w = 8.83, .cell_h = 18, .pad_x = 4, .pad_y = 4 };
    // Every column of a 101-column pane, near both edges of the cell and in its middle.
    for (0..101) |col| for ([_]f64{ 0.05, 0.5, 0.95 }) |part| {
        const at = grid.pad_x + (@as(f64, @floatFromInt(col)) + part) * grid.cell_w;
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try vt.input.encodeMouse(&w, .{ .action = .press, .button = .left, .mods = .{}, .pos = .{ .x = @floatCast(grid.x(at)), .y = @floatCast(grid.y(30)) } }, .{ .event = .normal, .format = .sgr, .size = grid.size(), .any_button_pressed = false, .last_cell = null });
        var want: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "\x1b[<0;{d};2M", .{col + 1}), w.buffered());
    };
}

/// The characters that end a word for double-click selection (libghostty-vt's own defaults: spaces, quotes,
/// brackets and the separators of a command line; a path or an address stays one word).
const word_boundaries = [_]u21{ 0, ' ', '\t', '\'', '"', 0x2502, '`', '|', ':', ';', ',', '(', ')', '[', ']', '{', '}', '<', '>', '$' };

test "a double click selects a word, a triple click the line" {
    const a = std.testing.allocator;
    var tm: vt.Terminal = try .init(std.testing.io, a, .{ .cols = 30, .rows = 3 });
    defer tm.deinit(a);
    var stream = tm.vtStream();
    defer stream.deinit();
    stream.nextSlice("see /usr/bin/zig now");
    var gesture: vt.SelectionGesture = .init;
    defer gesture.deinit(&tm);
    const pin = tm.screens.active.pages.pin(.{ .viewport = .{ .x = 6, .y = 0 } }).?;
    var press: vt.SelectionGesture.Press = .{
        .time = .{ .nanoseconds = 1_000_000_000 },
        .pin = pin,
        .xpos = 60,
        .ypos = 5,
        .max_distance = 8,
        .repeat_interval = click_repeat_ns,
        .word_boundary_codepoints = &word_boundaries,
    };
    // The first press clears the selection and starts a click sequence.
    try std.testing.expect((try gesture.press(&tm, press)) == null);
    press.time = .{ .nanoseconds = 1_100_000_000 };
    const word = (try gesture.press(&tm, press)).?;
    const word_text = try tm.screens.active.selectionString(a, .{ .sel = word });
    defer a.free(word_text);
    // A path is one word.
    try std.testing.expectEqualStrings("/usr/bin/zig", word_text);
    press.time = .{ .nanoseconds = 1_200_000_000 };
    const line = (try gesture.press(&tm, press)).?;
    const line_text = try tm.screens.active.selectionString(a, .{ .sel = line });
    defer a.free(line_text);
    try std.testing.expectEqualStrings("see /usr/bin/zig now", line_text);
    // Too late: a new single click.
    press.time = .{ .nanoseconds = 9_000_000_000 };
    try std.testing.expect((try gesture.press(&tm, press)) == null);
}

/// The longest wait between two presses that make a double or triple click.
const click_repeat_ns = 400 * std.time.ns_per_ms;

/// The bytes a program in the alternate screen gets for `lines` of wheel movement (negative: up), as arrow
/// keys, the way xterm's alternate-scroll mode (1007) does it: `less`, `man` and `vim` scroll with the wheel.
fn altScrollKeys(buf: []u8, application_cursor: bool, lines: isize) []const u8 {
    const key: []const u8 = if (lines < 0)
        (if (application_cursor) "\x1bOA" else "\x1b[A")
    else
        (if (application_cursor) "\x1bOB" else "\x1b[B");
    const n = @min(@abs(lines), buf.len / 3);
    for (0..n) |i| @memcpy(buf[i * 3 ..][0..3], key);
    return buf[0 .. n * 3];
}

test "the wheel in the alternate screen sends arrow keys" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[B\x1b[B\x1b[B", altScrollKeys(&buf, false, 3));
    try std.testing.expectEqualStrings("\x1bOA", altScrollKeys(&buf, true, -1));
    try std.testing.expectEqualStrings("", altScrollKeys(&buf, false, 0));
    // Never more than the buffer holds.
    try std.testing.expectEqual(@as(usize, 96), altScrollKeys(&buf, false, 1000).len);
}

/// The folder a new shell starts in: the one asked for (the pane being split, a restored session), else the
/// profile's (a leading `~` is the home folder), else the home folder. One that is not there is skipped, so a
/// missing folder does not stop the tab from opening. Null leaves the choice to the system.
fn startDirectory(buf: []u8, wanted: ?[]const u8, profile_dir: []const u8, home: ?[]const u8, exists: *const fn ([]const u8) bool) ?[]const u8 {
    if (wanted) |d| if (d.len > 0 and exists(d)) return d;
    if (profile_dir.len > 0) {
        const tilde = std.mem.eql(u8, profile_dir, "~") or std.mem.startsWith(u8, profile_dir, "~/");
        const chosen: ?[]const u8 = if (!tilde) profile_dir else if (home) |h| (std.fmt.bufPrint(buf, "{s}{s}", .{ h, profile_dir[1..] }) catch null) else null;
        if (chosen) |d| if (exists(d)) return d;
    }
    if (home) |h| if (h.len > 0 and exists(h)) return h;
    return null;
}

fn existsInList(path: []const u8) bool {
    for ([_][]const u8{ "/home/u", "/home/u/src", "/srv" }) |known| if (std.mem.eql(u8, path, known)) return true;
    return false;
}

test "a folder that is not there does not stop the shell" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/srv", startDirectory(&buf, "/srv", "/gone", "/home/u", existsInList).?);
    // The wanted folder is gone: the profile's.
    try std.testing.expectEqualStrings("/srv", startDirectory(&buf, "/nowhere", "/srv", "/home/u", existsInList).?);
    // Both gone: the home folder.
    try std.testing.expectEqualStrings("/home/u", startDirectory(&buf, "/nowhere", "/gone", "/home/u", existsInList).?);
    try std.testing.expectEqualStrings("/home/u/src", startDirectory(&buf, null, "~/src", "/home/u", existsInList).?);
    try std.testing.expectEqualStrings("/home/u", startDirectory(&buf, null, "~/missing", "/home/u", existsInList).?);
    try std.testing.expect(startDirectory(&buf, null, "", null, existsInList) == null);
}

/// What a click on the right-click menu does.
const MenuItem = enum { copy, copy_html, paste, open_link, copy_link, select_all, find, clear, reset, read_only, save_output, split_right, split_down, close_pane };

/// Which key was pressed, as the layout means it. The position on the board
/// only says so for an ordinary layout: with Caps Lock made into Escape, or
/// with a program that types (an on-screen keyboard, wtype) and numbers its
/// keys as it likes, a letter can arrive from where Tab or Escape sit.
fn keyFor(keycode: c_uint, keyval: c_uint) vt.input.Key {
    const named: ?vt.input.Key = switch (keyval) {
        gdk.KEY_Escape => .escape,
        gdk.KEY_Tab, gdk.KEY_ISO_Left_Tab => .tab,
        gdk.KEY_Return => .enter,
        gdk.KEY_BackSpace => .backspace,
        gdk.KEY_Delete => .delete,
        gdk.KEY_Insert => .insert,
        gdk.KEY_Home => .home,
        gdk.KEY_End => .end,
        gdk.KEY_Page_Up => .page_up,
        gdk.KEY_Page_Down => .page_down,
        gdk.KEY_Up => .arrow_up,
        gdk.KEY_Down => .arrow_down,
        gdk.KEY_Left => .arrow_left,
        gdk.KEY_Right => .arrow_right,
        gdk.KEY_F1 => .f1,
        gdk.KEY_F2 => .f2,
        gdk.KEY_F3 => .f3,
        gdk.KEY_F4 => .f4,
        gdk.KEY_F5 => .f5,
        gdk.KEY_F6 => .f6,
        gdk.KEY_F7 => .f7,
        gdk.KEY_F8 => .f8,
        gdk.KEY_F9 => .f9,
        gdk.KEY_F10 => .f10,
        gdk.KEY_F11 => .f11,
        gdk.KEY_F12 => .f12,
        else => null,
    };
    if (named) |k| return k;
    const physical = keymap.fromHardwareKeycode(keycode);
    const typed = gdk.keyvalToUnicode(gdk.keyvalToLower(keyval));
    if (typed <= 0x20 or typed == 0x7f) return physical;
    // A letter, digit or sign from a place that types one is left alone: the
    // place is what programs that care about it want for other alphabets.
    if (isWritingKey(physical) or std.mem.startsWith(u8, @tagName(physical), "numpad_") or physical == .space) return physical;
    return writingKey(typed);
}

fn isWritingKey(key: vt.input.Key) bool {
    return @backingInt(key) >= @backingInt(vt.input.Key.backquote) and @backingInt(key) <= @backingInt(vt.input.Key.slash);
}

fn writingKey(cp: u32) vt.input.Key {
    if (cp >= 'a' and cp <= 'z') return @fromBackingInt(@as(c_int, @backingInt(vt.input.Key.key_a)) + @as(c_int, @intCast(cp - 'a')));
    if (cp >= '0' and cp <= '9') return @fromBackingInt(@as(c_int, @backingInt(vt.input.Key.digit_0)) + @as(c_int, @intCast(cp - '0')));
    return .unidentified;
}

test "a key is what the layout says, wherever it sits" {
    // Keycodes 9, 23 and 36 are where Escape, Tab and Return sit.
    try std.testing.expectEqual(vt.input.Key.key_e, keyFor(23, gdk.KEY_e));
    try std.testing.expectEqual(vt.input.Key.key_a, keyFor(9, gdk.KEY_A));
    try std.testing.expectEqual(vt.input.Key.enter, keyFor(9, gdk.KEY_Return));
    // Caps Lock (66) remapped to Escape.
    try std.testing.expectEqual(vt.input.Key.escape, keyFor(66, gdk.KEY_Escape));
    try std.testing.expectEqual(vt.input.Key.digit_7, keyFor(36, gdk.KEY_7));
    // An ordinary key stays where it is, whatever it types (38 is "a" on a US board).
    try std.testing.expectEqual(vt.input.Key.key_a, keyFor(38, gdk.KEY_Cyrillic_ef));
}

/// The folder a shell reported, when it is one here: a shell reached over SSH
/// reports folders of its own computer, and a new tab cannot start in a folder
/// that is not there.
fn localDirectory(allocator: std.mem.Allocator, uri: [*:0]const u8, this_host: []const u8) ?[]u8 {
    var host: ?[*:0]u8 = null;
    // The binding does not say it, but GLib stores null when there is no host.
    const path = glib.filenameFromUri(uri, @ptrCast(&host), null) orelse return null;
    defer glib.free(path);
    defer if (host) |h| glib.free(h);
    if (host) |h| {
        const name = std.mem.span(h);
        if (name.len > 0 and !std.ascii.eqlIgnoreCase(name, "localhost") and !std.ascii.eqlIgnoreCase(name, this_host)) return null;
    }
    if (glib.fileTest(path, .{ .is_dir = true }) == 0) return null;
    return allocator.dupe(u8, std.mem.span(path)) catch null;
}

test "only a folder on this computer is taken from the shell" {
    const a = std.testing.allocator;
    for ([_][*:0]const u8{ "file:///tmp", "file://localhost/tmp", "file://MyHost/tmp" }) |uri| {
        const got = localDirectory(a, uri, "myhost") orelse return error.Refused;
        defer a.free(got);
        try std.testing.expectEqualStrings("/tmp", got);
    }
    for ([_][*:0]const u8{ "file://elsewhere/tmp", "file:///dkde/no/such/folder", "https://example.org/tmp", "nonsense" }) |uri| try std.testing.expect(localDirectory(a, uri, "myhost") == null);
}

/// Whether a link may open without being shown first: an ordinary web or mail
/// address.
fn ordinaryScheme(uri: []const u8) bool {
    for ([_][]const u8{ "http://", "https://", "mailto:" }) |s| if (std.ascii.startsWithIgnoreCase(uri, s)) return true;
    return false;
}

test "which links open at once" {
    try std.testing.expect(ordinaryScheme("HTTPS://example.org"));
    for ([_][]const u8{ "file:///etc/passwd", "ssh://host", "x-handler:run", "javascript:1" }) |u| try std.testing.expect(!ordinaryScheme(u));
}

/// The start of a text about to be pasted, fit to be shown: control
/// characters as dots, cut between characters.
fn preview(buf: []u8, text: []const u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return "(not readable text)";
    var n: usize = 0;
    var it = (std.unicode.Utf8View.initUnchecked(text)).iterator();
    while (it.nextCodepointSlice()) |ch| {
        if (n + ch.len + 3 > buf.len) {
            @memcpy(buf[n..][0..3], "\u{2026}");
            return buf[0 .. n + 3];
        }
        const control = ch.len == 1 and (ch[0] < 0x20 or ch[0] == 0x7f) and ch[0] != '\n';
        if (control or (ch.len == 2 and ch[0] == 0xc2 and ch[1] <= 0x9f)) {
            buf[n] = '.';
            n += 1;
            continue;
        }
        @memcpy(buf[n..][0..ch.len], ch);
        n += ch.len;
    }
    return buf[0..n];
}

test "what a paste is about to bring, shown safely" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a.b\nc", preview(&buf, "a\x1bb\nc"));
    try std.testing.expectEqualStrings("0123456789abc\u{2026}", preview(&buf, "0123456789abcdefghij"));
}

/// The most a program may put on the clipboard.
const clipboard_limit = 100 * 1000;

/// May a program's OSC 52 write be applied? The profile allows it, the pane is being looked at, the text is
/// of a sane size.
fn clipboardWriteAllowed(osc52: bool, seen: bool, len: usize) bool {
    return osc52 and seen and len <= clipboard_limit;
}

test "OSC 52 clipboard writes need the profile, the focus and a sane size" {
    try std.testing.expect(clipboardWriteAllowed(true, true, 10));
    try std.testing.expect(clipboardWriteAllowed(true, true, clipboard_limit));
    try std.testing.expect(!clipboardWriteAllowed(true, true, clipboard_limit + 1));
    try std.testing.expect(!clipboardWriteAllowed(false, true, 10));
    try std.testing.expect(!clipboardWriteAllowed(true, false, 10));
}

/// Adds a scroll delta and returns the whole notches now due (negative: up), keeping the remainder.
fn wheelSteps(accum: *f64, dy: f64) isize {
    accum.* += dy;
    const whole: isize = @intFromFloat(@trunc(@max(-1000, @min(1000, accum.*))));
    accum.* -= @floatFromInt(whole);
    return whole;
}

test "wheelSteps sends one click per whole notch" {
    var acc: f64 = 0;
    try std.testing.expectEqual(@as(isize, 1), wheelSteps(&acc, 1));
    try std.testing.expectEqual(@as(isize, 0), wheelSteps(&acc, 0.3));
    try std.testing.expectEqual(@as(isize, 0), wheelSteps(&acc, 0.3));
    try std.testing.expectEqual(@as(isize, 0), wheelSteps(&acc, 0.3));
    try std.testing.expectEqual(@as(isize, 1), wheelSteps(&acc, 0.3));
    acc = 0;
    try std.testing.expectEqual(@as(isize, -2), wheelSteps(&acc, -2));
    try std.testing.expectEqual(@as(isize, 0), wheelSteps(&acc, 0));
}

/// Where the stretch of cells starting at `start` (within `end`) that share one style and selection state ends.
fn rtlSegmentEnd(raws: anytype, selected: ?[2]vt.size.CellCountInt, start: usize, end: usize) usize {
    const inSel = struct {
        fn at(sel: ?[2]vt.size.CellCountInt, x: usize) bool {
            const range = sel orelse return false;
            return x >= range[0] and x <= range[1];
        }
    }.at;
    var b = start + 1;
    while (b < end and raws[b].style_id == raws[start].style_id and inSel(selected, b) == inSel(selected, start)) b += 1;
    return b;
}

test "a right-to-left run is split where style or selection changes" {
    const Cell = struct { style_id: u16 };
    const raws = [_]Cell{ .{ .style_id = 0 }, .{ .style_id = 0 }, .{ .style_id = 5 }, .{ .style_id = 5 }, .{ .style_id = 0 } };
    try std.testing.expectEqual(@as(usize, 2), rtlSegmentEnd(&raws, null, 0, 5));
    try std.testing.expectEqual(@as(usize, 4), rtlSegmentEnd(&raws, null, 2, 5));
    try std.testing.expectEqual(@as(usize, 5), rtlSegmentEnd(&raws, null, 4, 5));
    // Selecting only the first cell ends the first stretch after it.
    try std.testing.expectEqual(@as(usize, 1), rtlSegmentEnd(&raws, .{ 0, 0 }, 0, 5));
}

/// Should a clipboard change be announced? Yes when the last notice is old, and also at once when the text is not
/// the one the last notice was about: a program that overwrites the clipboard twice in a row (the second time
/// with something worse) must not hide behind the first notice. The same text again is not news.
fn clipboardNoticeDue(last_us: i64, last_hash: u64, now_us: i64, hash: u64) bool {
    return hash != last_hash or noteDue(last_us, now_us, 10);
}

test "a second, different clipboard overwrite is announced at once" {
    const s = std.time.us_per_s;
    try std.testing.expect(clipboardNoticeDue(-3600 * s, 0, 0, 7));
    try std.testing.expect(!clipboardNoticeDue(100 * s, 7, 103 * s, 7));
    try std.testing.expect(clipboardNoticeDue(100 * s, 7, 103 * s, 8));
    try std.testing.expect(clipboardNoticeDue(100 * s, 7, 111 * s, 7));
}

/// What all the terminals of a process may keep of pictures (Kitty graphics), shared between them (decision D4:
/// before, every pane could hold 128 MB for each of its two screens).
const picture_budget: usize = 256 * 1000 * 1000;
const picture_share_least: usize = 8 * 1000 * 1000;
const picture_share_most: usize = 128 * 1000 * 1000;

/// One screen's share when `views` terminals show pictures (each has a normal and an alternate screen).
fn pictureShare(views: usize) usize {
    return std.math.clamp(picture_budget / (@max(views, 1) * 2), picture_share_least, picture_share_most);
}

test "pictures share the process's budget" {
    try std.testing.expectEqual(@as(usize, 128 * 1000 * 1000), pictureShare(0));
    try std.testing.expectEqual(@as(usize, 128 * 1000 * 1000), pictureShare(1));
    try std.testing.expectEqual(@as(usize, 32 * 1000 * 1000), pictureShare(4));
    // Many panes: each keeps something, so the total can pass the budget a little rather than switch pictures off.
    try std.testing.expectEqual(@as(usize, 8 * 1000 * 1000), pictureShare(100));
}

/// The terminals of this process that show pictures.
var picture_views: std.ArrayList(*TerminalView) = .empty;

fn rebalancePictures() void {
    const share = pictureShare(picture_views.items.len);
    for (picture_views.items) |v| v.term.setKittyGraphicsSizeLimit(v.allocator, share);
}

/// How far a curly underline is from its middle line at `x` pixels along, one wave per cell: up to a pixel.
fn curlyOffset(x: f64, cell_w: f64) f64 {
    return 1.0 * @sin(x / @max(cell_w, 4) * 2.0 * std.math.pi);
}

test "a curly underline stays within a pixel of its line, one wave to the cell" {
    try std.testing.expectApproxEqAbs(@as(f64, 0), curlyOffset(0, 8), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1), curlyOffset(2, 8), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -1), curlyOffset(6, 8), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), curlyOffset(8, 8), 1e-9);
}

/// Milliseconds before the matches are looked for again after new output: a long scrollback is read
/// less often, so that searching never takes more than about a tenth of the time.
fn rescanDelay(last_ms: u32) c_uint {
    return std.math.clamp(last_ms *| 10, 400, 10_000);
}

test "a slow search is repeated less often" {
    try std.testing.expectEqual(@as(c_uint, 400), rescanDelay(3));
    try std.testing.expectEqual(@as(c_uint, 2000), rescanDelay(200));
    try std.testing.expectEqual(@as(c_uint, 10_000), rescanDelay(std.math.maxInt(u32)));
}

/// Is a notice due, `interval_s` seconds after the last at `last_us` (microseconds, as glib's monotonic clock)?
fn noteDue(last_us: i64, now_us: i64, interval_s: i64) bool {
    return now_us - last_us > interval_s * std.time.us_per_s;
}

test "notices are spaced out" {
    const s = std.time.us_per_s;
    try std.testing.expect(noteDue(-3600 * s, 0, 5));
    try std.testing.expect(!noteDue(100 * s, 102 * s, 5));
    try std.testing.expect(noteDue(100 * s, 106 * s, 5));
}

/// Does releasing `button` copy the highlighted text? Only the end of a selection made with the left button.
fn copiesOnRelease(button: c_uint, was_selecting: bool) bool {
    return button == 1 and was_selecting;
}

test "only a left-button selection is copied on release" {
    try std.testing.expect(copiesOnRelease(1, true));
    try std.testing.expect(!copiesOnRelease(1, false));
    try std.testing.expect(!copiesOnRelease(2, false));
    try std.testing.expect(!copiesOnRelease(3, true));
}

pub const TerminalView = struct {
    allocator: std.mem.Allocator,
    callbacks: Callbacks,
    profile: profile_mod.Profile,
    colors: profile_mod.Scheme,

    /// Drawing area plus scroll bar; this is what goes into the window.
    box: *gtk.Box,
    area: *gtk.DrawingArea,
    scrollbar: *gtk.Scrollbar,
    adjustment: *gtk.Adjustment,
    syncing_scrollbar: bool = false,
    pty: *Pty,
    child_watch: c_uint = 0,
    /// The name of the user's shell as /proc shows it, when the pane runs it: idle, it is not a
    /// running program, whatever it is called.
    shell_name: [15]u8 = undefined,
    shell_name_len: usize = 0,
    /// The raw wait status of the child once it has ended.
    exit_status: c_int = 0,

    tiny_io: vt.TinyIo = .init,
    term: vt.Terminal,
    stream: vt.TerminalStream,
    /// Progress and status reports from the program (shown on the tab).
    status: status_mod.Status = .{},
    /// In front of `stream`: lifts sixel and iTerm2 pictures out of the output.
    pictures: imgproto.Filter,
    render: vt.RenderState = .empty,
    /// Synchronized output (mode 2026): hold off drawing while true.
    hold: bool = false,

    cols: u16 = 80,
    rows: u16 = 24,
    /// Set for a pane in dkconsole mode, with the screen scale it was made
    /// for and the cursor as it is drawn into the surface now.
    look: ?look_mod.Look = null,
    look_scale: u32 = 1,
    painted_cursor: ?look_mod.Cursor = null,
    look_place: look_mod.Place = .{ .cols = 80, .rows = 24, .x = 0, .y = 0 },
    /// The place in the history the pane was last drawn at.
    look_history: look_mod.History = .{ .total = 0, .offset = 0, .len = 0 },
    look_timer: c_uint = 0,
    /// The look's own scroll bar is being dragged.
    bar_dragging: bool = false,
    /// Keys the look took, whose release is not the program's either.
    look_keys: std.StaticBitSet(768) = .empty,
    cell_w: f64 = 8,
    cell_h: f64 = 16,
    ascent: f64 = 12,
    fonts: [4]*pango.FontDescription,
    layout: *pango.Layout,

    surface: ?*cairo.Surface = null,
    /// The picture behind the text, when the profile names one.
    backdrop: background.Backdrop = .{},
    /// The keyboard's copy mode (a cursor the keys move, and a selection made with them).
    copy: copymode.CopyMode = .{},
    surface_w: c_int = 0,
    surface_h: c_int = 0,
    needs_full_repaint: bool = true,
    refresh_source: c_uint = 0,
    /// Wakes the view when the next frame of an animated picture is due.
    animation_source: c_uint = 0,
    read_source: c_uint = 0,
    cursor_visible: bool = true,
    blink_source: c_uint = 0,
    /// The last full repaint drew text that blinks (SGR 5), so the blink timer must redraw it.
    saw_blink: bool = false,
    focused: bool = false,
    /// Shut down: nothing may be scheduled any more.
    dead: bool = false,

    // Search within the scrollback: every match, highlighted.
    finder: finder_mod.Finder = .{},
    search_needle: ?[]u8 = null,
    search_opts: finder_mod.Options = .{},
    /// Output arrived while a search is open: find again shortly.
    search_stale: bool = false,
    /// How long the last re-read of the scrollback took.
    search_ms: u32 = 0,
    search_source: c_uint = 0,
    /// The screen row at the top of the view, for the highlights.
    view_top: u32 = 0,

    /// Font size factor (Ctrl+Plus / Ctrl+Minus).
    zoom: f64 = 1.0,
    /// The address under the mouse: underlined, opened with Ctrl+click.
    hover: ?struct { row: u16, x0: u16, x1: u16 } = null,
    hover_link: ?[:0]u8 = null,
    /// The terminal window has these keys in its [shortcuts] table (rebindable, removable with ""): the view
    /// then leaves them alone. A terminal panel in another program has no such table and keeps its own.
    keys_in_window: bool = false,
    /// The cell `updateHover` last looked at; cleared when the text under it may have changed.
    hover_cell: ?struct { col: u16, row: u16 } = null,
    /// Keys, pastes and drops are refused (View > Read-Only).
    read_only: bool = false,
    /// The visual bell: the view flashes briefly.
    bell_flash: bool = false,
    bell_source: c_uint = 0,
    /// Konsole's monitors: tell when a pane gets busy or goes quiet.
    monitor_activity: bool = false,
    monitor_silence: bool = false,
    silence_source: c_uint = 0,
    silence_told: bool = false,
    last_activity_note: i64 = 0,
    /// Pictures programs placed (Kitty graphics), ready to draw.
    image_cache: images.Cache = .{},
    /// Text waiting for the paste warning to be answered.
    pending_paste: ?[]u8 = null,
    /// Warn before pasting text that runs commands on its own.
    paste_warning: bool = true,
    /// The menu's item ids and labels, for the right-click menu.
    menu_link: ?[:0]u8 = null,
    /// The cell the menu was opened on.
    menu_cell: [2]u16 = .{ 0, 0 },

    // Selection and links.
    selecting: bool = false,
    /// Presses, drags and releases of the left button as a selection (single, double and triple clicks,
    /// by cell, word or line).
    gesture: vt.SelectionGesture = .init,
    /// Scrolls while a selection is dragged above or below the view.
    autoscroll_source: c_uint = 0,
    last_clipboard_note: i64 = -3600 * std.time.us_per_s,
    /// A hash of the text the last clipboard notice was about.
    last_clipboard_hash: u64 = 0,
    last_read_note: i64 = -3600 * std.time.us_per_s,
    /// The clipboard's text (standard, primary) kept for programs that read it: the library wants an
    /// answer at once and GTK only reads a clipboard later. Used only with `osc52-read`.
    clip_cache: [2]?[]u8 = .{ null, null },
    /// The input method (typing Chinese, Japanese, Korean and the like): it turns
    /// key presses into text, and shows what is being composed (`preedit`) at the cursor.
    im: ?*gtk.IMMulticontext = null,
    preedit: ?[:0]u8 = null,
    clip_handlers: [2]c_ulong = .{ 0, 0 },
    clip_objs: [2]?*gdk.Clipboard = .{ null, null },
    last_desktop_note: i64 = -3600 * std.time.us_per_s,
    /// The command now running (OSC 133 C): when it began and its text.
    cmd_started: i64 = 0,
    cmd_text: [120]u8 = undefined,
    cmd_len: usize = 0,
    /// A "command finished" notice waiting a moment, in case the shell sends its own (OSC 777).
    finish_source: c_uint = 0,
    finish_took: i64 = 0,
    finish_exit: ?i32 = null,
    /// A link waiting for the person to say it may open.
    pending_link: ?[:0]u8 = null,
    scroll_accum: f64 = 0,
    /// Wheel movement not yet sent to a program that tracks the mouse, in notches.
    wheel_accum: f64 = 0,
    /// Where the pointer last was over the terminal, for wheel events (which carry no position).
    pointer_x: f64 = 0,
    pointer_y: f64 = 0,

    pub fn create(
        allocator: std.mem.Allocator,
        profile: profile_mod.Profile,
        command: ?[]const []const u8,
        directory: ?[]const u8,
        scrollback_lines: usize,
        callbacks: Callbacks,
    ) !*TerminalView {
        // The view owns `profile` from here on, also when it cannot be made.
        errdefer {
            var owned = profile;
            owned.deinit(allocator);
        }
        const self = try allocator.create(TerminalView);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .callbacks = callbacks,
            .profile = profile,
            .colors = profile.colors,
            .paste_warning = profile.paste_warning,
            .box = gtk.Box.new(.horizontal, 0),
            .area = gtk.DrawingArea.new(),
            .adjustment = gtk.Adjustment.new(0, 0, 1, 1, 10, 1),
            .scrollbar = undefined,
            .pty = undefined,
            .term = undefined,
            .stream = undefined,
            .pictures = undefined,
            .fonts = undefined,
            .layout = undefined,
        };

        images.installPngDecoder();
        self.openLook();
        errdefer if (self.look) |l| l.deinit();
        self.term = try vt.Terminal.init(self.tiny_io.io(), allocator, .{
            // Room for the pictures programs show (the library's default is 10 MB).
            // Zero turns the protocol off (profile `images = false`).
            .kitty_image_storage_limit = if (profile.images) 128 * 1000 * 1000 else 0,
            .cols = self.cols,
            .rows = self.rows,
            .max_scrollback_lines = if (self.look) |l| l.scrollback_lines else scrollback_lines,
            // The scheme's 16 colours too, not only its background and text.
            .colors = try glue.terminalColors(allocator, self.colors),
            .default_cursor_style = if (self.look) |l| switch (l.cursor_shape) {
                .block => .block,
                .bar => .bar,
                .underline => .underline,
            } else switch (profile.cursor) {
                .block => .block,
                .bar => .bar,
                .underline => .underline,
            },
        });
        errdefer self.term.deinit(allocator);
        self.stream = self.term.vtStream();
        self.stream.handler.effects = effects;
        self.pictures = .{ .gpa = allocator, .sink_ctx = self, .sink = feedStream, .decode = images.decodeInline, .enabled = profile.images };
        self.pictures.metrics = self.pictureMetrics();
        errdefer self.stream.deinit();
        errdefer self.pictures.deinit();

        // The child starts before any widget exists: when it cannot start (no such program, no such folder),
        // nothing of GTK has to be taken apart again. Its size in pixels is set by the first resize.
        // Start the child.
        var default_command: [1][]const u8 = undefined;
        // A profile's command may carry arguments ("ssh host", "wsl -d Ubuntu"),
        // split the way a shell would.
        var parsed: ?[][]u8 = null;
        defer if (parsed) |list| freeArgv(allocator, list);
        const argv: []const []const u8 = if (command) |c| c else blk: {
            if (profile.command.len > 0) {
                parsed = splitCommand(allocator, profile.command);
                if (parsed) |list| break :blk @as([]const []const u8, @ptrCast(list));
                default_command[0] = profile.command;
                break :blk &default_command;
            }
            const shell = glib.getenv("SHELL");
            default_command[0] = if (shell) |s| std.mem.span(s) else "/bin/sh";
            break :blk &default_command;
        };
        if (command == null and profile.command.len == 0) {
            const base = std.fs.path.basename(argv[0]);
            self.shell_name_len = @min(base.len, self.shell_name.len);
            @memcpy(self.shell_name[0..self.shell_name_len], base[0..self.shell_name_len]);
        }
        // The user's own shell, taught to mark its prompts and report long
        // commands (bash: an rc file that reads ~/.bashrc first; zsh: a
        // ZDOTDIR whose .zshrc reads the user's).
        var integrated: [3][]const u8 = undefined;
        var integration_env: ?[]u8 = null;
        defer if (integration_env) |e| allocator.free(e);
        var integration_file: ?[:0]u8 = null;
        defer if (integration_file) |f| allocator.free(f);
        const final_argv: []const []const u8 = blk: {
            if (command != null or profile.command.len > 0 or !profile.shell_integration) break :blk argv;
            const base = std.fs.path.basename(argv[0]);
            if (std.mem.eql(u8, base, "bash")) {
                integration_file = common.paths.systemDataFile(allocator, "term-shell/bash.sh") catch null;
                const f = integration_file orelse break :blk argv;
                integrated = .{ argv[0], "--rcfile", f };
                break :blk &integrated;
            }
            if (std.mem.eql(u8, base, "zsh")) {
                integration_file = common.paths.systemDataFile(allocator, "term-shell/zsh/.zshrc") catch null;
                const f = integration_file orelse break :blk argv;
                const old = if (glib.getenv("ZDOTDIR")) |z| std.mem.span(z) else "";
                integration_env = std.fmt.allocPrint(allocator, "ZDOTDIR={s}\x00DKDE_USER_ZDOTDIR={s}", .{ std.fs.path.dirname(f) orelse "", old }) catch break :blk argv;
            }
            break :blk argv;
        };
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const home: ?[]const u8 = if (glib.getenv("HOME")) |h| std.mem.span(h) else null;
        const cwd = startDirectory(&dir_buf, directory, profile.directory, home, common.fsio.exists);
        if (cwd == null or (directory != null and !std.mem.eql(u8, directory.?, cwd.?)))
            log.warn("the folder for the new shell is not there; it starts in {s}", .{cwd orelse "the program's own folder"});
        var env_list: std.ArrayList([]const u8) = .empty;
        defer env_list.deinit(allocator);
        if (integration_env) |e| {
            var parts = std.mem.splitScalar(u8, e, 0);
            while (parts.next()) |part| env_list.append(allocator, part) catch {};
        }
        var env_parts = std.mem.splitScalar(u8, profile.environment, ';');
        while (env_parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " ");
            if (trimmed.len > 0) env_list.append(allocator, trimmed) catch {};
        }
        self.pty = try Pty.spawn(allocator, .{ .argv = final_argv, .cwd = cwd, .env = env_list.items, .size = self.ptySize() });
        errdefer self.pty.deinit();

        self.setupFonts();
        self.measureCells();
        // Until the first resize the terminal has no pixel size, and a picture
        // from a program that starts printing at once would be sized wrongly.
        self.stream.handler.resize(.{
            .cols = self.cols,
            .rows = self.rows,
            .cell_size_px = .{ .width = @intFromFloat(self.cell_w), .height = @intFromFloat(self.cell_h) },
        }) catch |err| log.warn("initial size not set: {s}", .{@errorName(err)});

        const area_widget = self.area.as(gtk.Widget);
        area_widget.setFocusable(1);
        area_widget.setCanFocus(1);
        area_widget.setHexpand(1);
        area_widget.setVexpand(1);
        area_widget.addCssClass("dkde-terminal");
        self.scrollbar = gtk.Scrollbar.new(.vertical, self.adjustment);
        _ = gtk.Adjustment.signals.value_changed.connect(self.adjustment, *TerminalView, &onScrollbarMoved, self, .{});
        self.box.append(area_widget);
        self.box.append(self.scrollbar.as(gtk.Widget));
        self.area.setDrawFunc(onDraw, self, null);
        _ = gtk.DrawingArea.signals.resize.connect(self.area, *TerminalView, &onResize, self, .{});
        if (self.look != null) _ = gobject.Object.signals.notify.connect(self.area, *TerminalView, &onScaleFactor, self, .{ .detail = "scale-factor" });
        self.installControllers();
        _ = gtk.Widget.signals.destroy.connect(self.area, *TerminalView, &onWidgetDestroy, self, .{});

        const channel = glib.IOChannel.unixNew(self.pty.master);
        defer channel.unref();
        _ = channel.setEncoding(null, null);
        self.read_source = glib.ioAddWatch(channel, .{ .in = true, .hup = true, .err = true }, onPtyReadable, self);
        self.child_watch = glib.childWatchAdd(self.pty.pid, onChildExit, self);
        // Last, when nothing can fail any more: a timer left behind by a failed
        // spawn would run on freed memory (R3-TRM-002).
        if (self.look != null) self.look_timer = glib.timeoutAdd(500, onLookTick, self);
        self.watchClipboards();
        if (profile.images) {
            // Nothing after this can fail, so a listed view is always taken off the list again.
            if (picture_views.append(std.heap.c_allocator, self)) |_| rebalancePictures() else |_| {}
        }
        return self;
    }

    /// Stops everything that could call back into the view. The memory stays
    /// until GTK destroys the widget, because controllers can still fire
    /// (a focus-leave while the widget is torn down, for instance).
    pub fn shutdown(self: *TerminalView) void {
        self.dead = true;
        // The window, tab or panel that made the view may be freed before the widgets are: nothing it
        // gave as a callback may be called from here on.
        self.callbacks = detached;
        self.stopLookCommands();
        if (self.search_source != 0) _ = glib.Source.remove(self.search_source);
        if (self.bell_source != 0) _ = glib.Source.remove(self.bell_source);
        if (self.silence_source != 0) _ = glib.Source.remove(self.silence_source);
        self.search_source = 0;
        self.bell_source = 0;
        self.silence_source = 0;
        if (self.read_source != 0) _ = glib.Source.remove(self.read_source);
        if (self.child_watch != 0) {
            _ = glib.Source.remove(self.child_watch);
            // The shell still has to be collected when it ends, or it stays on
            // as a zombie.
            _ = glib.childWatchAdd(self.pty.pid, onAbandonedChild, null);
        }
        self.stopAutoscroll();
        if (self.refresh_source != 0) _ = glib.Source.remove(self.refresh_source);
        if (self.animation_source != 0) _ = glib.Source.remove(self.animation_source);
        self.animation_source = 0;
        self.cancelFinishNotice();
        if (self.blink_source != 0) _ = glib.Source.remove(self.blink_source);
        if (self.look_timer != 0) _ = glib.Source.remove(self.look_timer);
        self.look_timer = 0;
        self.read_source = 0;
        self.child_watch = 0;
        self.refresh_source = 0;
        self.blink_source = 0;
    }

    /// Ends what keys of dkconsole mode started: the pane is closing.
    pub fn stopLookCommands(self: *TerminalView) void {
        if (self.look) |l| l.vtable.stop(l.context);
    }

    fn onWidgetDestroy(_: *gtk.DrawingArea, self: *TerminalView) callconv(.c) void {
        self.shutdown();
        if (self.im) |im| {
            im.as(gtk.IMContext).setClientWidget(null);
            im.as(gobject.Object).unref();
            self.im = null;
        }
        if (self.preedit) |t| self.allocator.free(t);
        self.preedit = null;
        self.searchClose();
        self.finder.deinit(self.allocator);
        for (picture_views.items, 0..) |v, i| if (v == self) {
            _ = picture_views.swapRemove(i);
            break;
        };
        rebalancePictures();
        self.image_cache.deinit(self.allocator);
        self.backdrop.deinit(self.allocator);
        self.copy.end(&self.term);
        self.pictures.deinit();
        for (self.clip_objs, 0..) |c, i| if (c) |clip| if (self.clip_handlers[i] != 0) gobject.signalHandlerDisconnect(clip.as(gobject.Object), self.clip_handlers[i]);
        for (self.clip_cache) |t| if (t) |bytes| self.allocator.free(bytes);
        if (self.search_needle) |n| self.allocator.free(n);
        if (self.hover_link) |l| self.allocator.free(l);
        if (self.menu_link) |l| self.allocator.free(l);
        if (self.pending_link) |l| self.allocator.free(l);
        if (self.pending_paste) |p| {
            std.crypto.secureZero(u8, p);
            self.allocator.free(p);
        }
        self.pty.deinit();
        self.gesture.deinit(&self.term);
        self.stream.deinit();
        self.render.deinit(self.allocator);
        self.term.deinit(self.allocator);
        if (self.surface) |s| s.destroy();
        if (self.look) |l| l.deinit();
        for (self.fonts) |f| f.free();
        self.layout.as(gobject.Object).unref();
        self.profile.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// The program running in the foreground, other than the shell itself:
    /// closing the pane would end it. Its name is put in `buf`.
    pub fn runningProgram(self: *TerminalView, buf: []u8) ?[]const u8 {
        if (self.child_watch == 0) return null; // already ended
        const fg = tcgetpgrp(self.pty.master);
        const shell_pid: c_int = self.pty.pid;
        var name_buf: [64]u8 = undefined;
        if (fg > 0 and fg != shell_pid) return processName(fg, buf);
        // The pane's own program, when it is not a shell (a profile can run
        // htop or ssh directly).
        const own = processName(shell_pid, &name_buf) orelse return null;
        if (std.mem.eql(u8, own, self.shell_name[0..self.shell_name_len])) return null;
        const shells = [_][]const u8{ "dksh", "bash", "zsh", "fish", "sh", "dash", "ksh", "mksh", "tcsh", "csh", "nu", "elvish", "xonsh" };
        for (shells) |sh| if (std.mem.eql(u8, own, sh)) return null;
        const n = @min(own.len, buf.len);
        @memcpy(buf[0..n], own[0..n]);
        return buf[0..n];
    }

    fn processName(pid: c_int, buf: []u8) ?[]const u8 {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/comm", .{pid}) catch return null;
        // /proc files say they are empty: read what is there.
        var zbuf: [64]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return null;
        const f = std.c.fopen(z.ptr, "r") orelse return null;
        defer _ = std.c.fclose(f);
        var text: [64]u8 = undefined;
        const got = std.c.fread(&text, 1, text.len, f);
        const name = std.mem.trimEnd(u8, text[0..got], "\n");
        const n = @min(name.len, buf.len);
        @memcpy(buf[0..n], name[0..n]);
        return buf[0..n];
    }

    pub fn widget(self: *TerminalView) *gtk.Widget {
        return self.box.as(gtk.Widget);
    }

    pub fn title(self: *const TerminalView) ?[]const u8 {
        return self.term.getTitle();
    }

    /// Current directory of the shell, from OSC 7, as a path.
    pub fn workingDirectory(self: *const TerminalView, allocator: std.mem.Allocator) ?[]u8 {
        const uri = self.term.getPwd() orelse return null;
        return localDirectory(allocator, uri, std.mem.span(glib.getHostName()));
    }

    // ---- terminal effects -------------------------------------------------

    const effects: vt.TerminalStream.Handler.Effects = blk: {
        var e = vt.TerminalStream.Handler.Effects.readonly;
        e.write_pty = onWritePty;
        e.bell = onBell;
        e.title_changed = onTitleChanged;
        e.clipboard_write = onClipboardWrite;
        e.render_hold = onRenderHold;
        e.device_attributes = onDeviceAttributes;
        e.size = onSizeReport;
        e.xtversion = onXtversion;
        e.desktop_notification = onDesktopNotification;
        e.color_scheme = onColorScheme;
        e.progress_report = onProgressReport;
        e.program_status = onProgramStatus;
        e.reset = onReset;
        e.semantic_prompt = onSemanticPrompt;
        e.clipboard_read = onClipboardRead;
        e.resize_window = onResizeWindow;
        break :blk e;
    };

    fn fromHandler(handler: *vt.TerminalStream.Handler) *TerminalView {
        const stream: *vt.TerminalStream = @fieldParentPtr("handler", handler);
        // The view's alignment is that of its widest field (the selection gesture holds a 16-byte
        // timestamp); `stream` is only 8-aligned, but the view it lives in was allocated with the larger one.
        return @alignCast(@fieldParentPtr("stream", stream));
    }

    fn onWritePty(handler: *vt.TerminalStream.Handler, data: []const u8) void {
        fromHandler(handler).pty.send(data);
    }

    fn onBell(handler: *vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        if (gdk.Display.getDefault()) |display| display.beep();
        // A visible bell too, and the tab is marked when it is not showing.
        self.bell_flash = true;
        if (self.bell_source != 0) _ = glib.Source.remove(self.bell_source);
        self.bell_source = glib.timeoutAdd(150, onBellOver, self);
        self.area.as(gtk.Widget).queueDraw();
        if (self.callbacks.bell) |f| f(self.callbacks.data, self);
    }

    fn onBellOver(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        self.bell_source = 0;
        self.bell_flash = false;
        self.area.as(gtk.Widget).queueDraw();
        return 0;
    }

    /// True when the user is looking at this pane: its window is the active
    /// one and the pane has the keyboard.
    fn seen(self: *TerminalView) bool {
        const root = self.area.as(gtk.Widget).getRoot() orelse return false;
        const window: *gtk.Window = @ptrCast(@alignCast(root));
        return self.focused and window.isActive() != 0;
    }

    /// A program asked for a desktop notification (OSC 9 or OSC 777), for
    /// example the shell integration when a long command ends.
    fn onDesktopNotification(handler: *vt.TerminalStream.Handler, n: vt.TerminalStream.Action.ShowDesktopNotification) void {
        const self = fromHandler(handler);
        // The shell has told us itself; ours would say the same.
        self.cancelFinishNotice();
        if (self.seen()) return;
        var tbuf: [200]u8 = undefined;
        var bbuf: [700]u8 = undefined;
        // The title is "Terminal" and the pane's name; what the program called its notice is body text, so a
        // program in the pane cannot pass its notice off as another application's (R3-TRM-007: cut between
        // characters, or the check below drops the whole notice).
        const pane = self.title() orelse "Terminal";
        const t = safety.notificationTitle(&tbuf, pane);
        if (t.len == 0) return;
        const b = safety.notificationBody(&bbuf, n.title, n.body);
        if (!std.unicode.utf8ValidateSlice(t) or !std.unicode.utf8ValidateSlice(b)) return;
        // One at a time: a program (or a file shown with cat) can send thousands of these.
        const now = glib.getMonotonicTime();
        if (!noteDue(self.last_desktop_note, now, 5)) return;
        self.last_desktop_note = now;
        common.notify.send(t, b, "utilities-terminal");
    }

    fn cancelFinishNotice(self: *TerminalView) void {
        if (self.finish_source != 0) _ = glib.Source.remove(self.finish_source);
        self.finish_source = 0;
    }

    /// Shell integration (OSC 133): a command that ran long ends while the pane is not being
    /// looked at. Our bash and zsh scripts also send their own notice (OSC 777, with the
    /// command's name), so this waits a moment and gives way to it.
    fn onSemanticPrompt(handler: *vt.TerminalStream.Handler, e: vt.TerminalStream.Handler.SemanticPrompt) void {
        const self = fromHandler(handler);
        switch (e.kind) {
            .output_start => {
                self.cmd_started = glib.getMonotonicTime();
                self.cmd_len = @min(e.command.len, self.cmd_text.len);
                @memcpy(self.cmd_text[0..self.cmd_len], e.command[0..self.cmd_len]);
            },
            .command_end => {
                if (self.cmd_started == 0) return;
                const took = @divTrunc(glib.getMonotonicTime() - self.cmd_started, std.time.us_per_s);
                self.cmd_started = 0;
                const limit = self.profile.notify_after;
                if (limit == 0 or took < limit or self.seen()) return;
                self.cancelFinishNotice();
                self.finish_took = took;
                self.finish_exit = e.exit_code;
                self.finish_source = glib.timeoutAdd(400, onFinishNotice, self);
            },
            else => {},
        }
    }

    fn onFinishNotice(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        self.finish_source = 0;
        if (self.seen()) return 0;
        const now = glib.getMonotonicTime();
        if (!noteDue(self.last_desktop_note, now, 5)) return 0;
        self.last_desktop_note = now;
        var tbuf: [200]u8 = undefined;
        var bbuf: [300]u8 = undefined;
        const t = safety.notificationTitle(&tbuf, self.title() orelse "Terminal");
        if (t.len == 0 or !std.unicode.utf8ValidateSlice(t)) return 0;
        const text = status_mod.finishedText(&bbuf, self.cmd_text[0..self.cmd_len], self.finish_took, self.finish_exit);
        bbuf[text.len] = 0;
        common.notify.send(t, @ptrCast(bbuf[0..text.len :0]), "utilities-terminal");
        return 0;
    }

    /// Output arrived: Konsole-style activity and silence monitoring.
    fn noteActivity(self: *TerminalView) void {
        if (self.monitor_activity and !self.seen()) {
            const now = @divTrunc(glib.getMonotonicTime(), std.time.us_per_s);
            if (now - self.last_activity_note >= 10) {
                self.last_activity_note = now;
                self.notifyAbout("Activity in \u{201c}{s}\u{201d}");
            }
        }
        if (self.monitor_silence) {
            if (self.silence_source != 0) _ = glib.Source.remove(self.silence_source);
            self.silence_told = false;
            self.silence_source = glib.timeoutAddSeconds(10, onSilence, self);
        }
    }

    fn onSilence(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        self.silence_source = 0;
        if (!self.silence_told and self.monitor_silence) {
            self.silence_told = true;
            self.notifyAbout("Silence in \u{201c}{s}\u{201d}");
        }
        return 0;
    }

    fn notifyAbout(self: *TerminalView, comptime fmt: []const u8) void {
        var buf: [256]u8 = undefined;
        const name: []const u8 = self.title() orelse "Terminal";
        const t = std.fmt.bufPrintSentinel(&buf, fmt, .{safety.cutUtf8(name, 200)}, 0) catch return;
        common.notify.send(t, "", "utilities-terminal");
    }

    pub fn setMonitors(self: *TerminalView, activity: bool, silence: bool) void {
        self.monitor_activity = activity;
        self.monitor_silence = silence;
        if (!silence and self.silence_source != 0) {
            _ = glib.Source.remove(self.silence_source);
            self.silence_source = 0;
        }
        if (silence) self.noteActivity();
    }

    fn onTitleChanged(handler: *vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        self.callbacks.title_changed(self.callbacks.data, self);
        // dkconsole mode's status bar names it too.
        if (self.look != null) {
            self.needs_full_repaint = true;
            self.scheduleRefresh();
        }
    }

    fn clipIndex(self: *TerminalView, c: *gdk.Clipboard) usize {
        return if (c == self.area.as(gtk.Widget).getPrimaryClipboard()) 1 else 0;
    }

    fn onClipboardChanged(c: *gdk.Clipboard, self: *TerminalView) callconv(.c) void {
        // Who owns each selection now, so a paste of stale text can be traced to the change that did or did not happen.
        std.log.info("{s} changed: now held by {s}", .{
            if (self.clipIndex(c) == 1) "primary selection" else "clipboard",
            if (c.isLocal() != 0) "this terminal" else "another program",
        });
        if (self.profile.osc52_read) self.refreshClipCache(c);
    }

    fn refreshClipCache(self: *TerminalView, c: *gdk.Clipboard) void {
        // The owner answers when it likes, and the pane may be gone by then.
        _ = self.area.as(gobject.Object).ref();
        c.readTextAsync(null, onClipCacheText, self);
    }

    fn onClipCacheText(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        const c: *gdk.Clipboard = @ptrCast(@alignCast(source.?));
        const area = self.area;
        defer area.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        const text = c.readTextFinish(result, &err);
        if (err) |e| e.free();
        if (self.dead) {
            if (text) |t| glib.free(t);
            return;
        }
        const i = self.clipIndex(c);
        if (self.clip_cache[i]) |old| self.allocator.free(old);
        self.clip_cache[i] = null;
        if (text) |t| {
            defer glib.free(t);
            const span = std.mem.span(t);
            // A huge clipboard is not served to a program's read.
            if (span.len <= max_clipboard_read) self.clip_cache[i] = self.allocator.dupe(u8, span) catch null;
        }
    }

    const max_clipboard_read = 512 * 1024;

    /// A program asked to read the clipboard (OSC 52 with "?", or Kitty's OSC 5522). Allowed only when the
    /// profile says so and this pane is in view; each read says so on the screen.
    fn onClipboardRead(handler: *vt.TerminalStream.Handler, read: vt.clipboard.Read) void {
        const self = fromHandler(handler);
        const now = glib.getMonotonicTime();
        if (!self.profile.osc52_read) {
            if (noteDue(self.last_read_note, now, 30) and self.seen()) {
                self.last_read_note = now;
                common.notify.send(common.tr("Clipboard read refused"), common.tr("A program in the terminal asked to read the clipboard. To allow it, set osc52-read = true in the profile (term.toml)."), "utilities-terminal");
            }
            return read.reply(.denied);
        }
        if (!self.seen()) return read.reply(.denied);
        const i: usize = if (read.location == .primary) 1 else 0;
        const wants_text = read.mimes.len == 0 or for (read.mimes) |m| {
            if (vt.clipboard.isTextMime(m)) break true;
        } else false;
        const text = self.clip_cache[i] orelse "";
        if (noteDue(self.last_read_note, now, 10)) {
            self.last_read_note = now;
            common.notify.send(common.tr("Clipboard read"), common.tr("A program in the terminal read the clipboard."), "utilities-terminal");
        }
        const content = [1]vt.clipboard.Content{.{ .mime = "text/plain", .data = text }};
        const available = [1][]const u8{"text/plain"};
        read.reply(.{ .success = .{
            .contents = if (wants_text and read.mimes.len > 0) &content else &.{},
            .available = if (read.list) &available else &.{},
        } });
    }

    /// CSI 8 ; rows ; columns t: a program asks for a window of that many cells. Ignored unless the
    /// profile allows it, and kept to a sensible size.
    fn onResizeWindow(handler: *vt.TerminalStream.Handler, request: vt.TerminalStream.Handler.ResizeWindow) void {
        const self = fromHandler(handler);
        if (!self.profile.resize_requests) return;
        switch (request) {
            .grid => |g| {
                const cols: u32 = if (g.columns == 0) self.cols else std.math.clamp(g.columns, 20, 400);
                const rows: u32 = if (g.rows == 0) self.rows else std.math.clamp(g.rows, 5, 200);
                const root = self.area.as(gtk.Widget).getRoot() orelse return;
                const window: *gtk.Window = @ptrCast(@alignCast(root));
                const w = window.as(gtk.Widget);
                const area = self.area.as(gtk.Widget);
                // The window around the text area (title bar, menu, tabs, scroll bar) stays as it is.
                const extra_w = w.getWidth() - area.getWidth();
                const extra_h = w.getHeight() - area.getHeight();
                // The room beside the cells: the padding, and in dkconsole mode the status bar.
                var margin_w = 2 * self.pad();
                var margin_h = 2 * self.pad();
                if (self.look != null) {
                    margin_w = @max(0, @as(f64, @floatFromInt(area.getWidth())) - @as(f64, @floatFromInt(self.cols)) * self.cell_w);
                    margin_h = @max(0, @as(f64, @floatFromInt(area.getHeight())) - @as(f64, @floatFromInt(self.rows)) * self.cell_h);
                }
                const new_w: f64 = @as(f64, @floatFromInt(cols)) * self.cell_w + margin_w + @as(f64, @floatFromInt(extra_w));
                const new_h: f64 = @as(f64, @floatFromInt(rows)) * self.cell_h + margin_h + @as(f64, @floatFromInt(extra_h));
                window.setDefaultSize(@intFromFloat(@min(new_w, 8000)), @intFromFloat(@min(new_h, 6000)));
            },
        }
    }

    fn onClipboardWrite(handler: *vt.TerminalStream.Handler, write: vt.clipboard.Write) void {
        const self = fromHandler(handler);
        // OSC 52 is allowed per profile (SPEC.md 5.3).
        // Only the terminal being looked at may change the clipboard: text
        // from a tab in the background would arrive unseen.
        if (!self.profile.osc52 or !self.seen()) {
            std.log.info("a program's request to set the clipboard was refused: {s}", .{if (!self.profile.osc52) "osc52 is off in the profile" else "its terminal is not being looked at"});
            return;
        }
        const content = for (write.contents) |c| {
            if (std.mem.eql(u8, c.mime, "text/plain")) break c;
        } else return;
        if (!clipboardWriteAllowed(self.profile.osc52, self.seen(), content.data.len)) return;
        const text = self.allocator.dupeSentinel(u8, content.data, 0) catch return;
        defer self.allocator.free(text);
        // Say so, though not for every one of a stream of copies.
        const now = glib.getMonotonicTime();
        const hash = std.hash.Wyhash.hash(0, text);
        if (self.profile.osc52_notice and clipboardNoticeDue(self.last_clipboard_note, self.last_clipboard_hash, now, hash)) {
            self.last_clipboard_note = now;
            self.last_clipboard_hash = hash;
            common.notify.send(common.tr("Clipboard changed"), common.tr("A program in the terminal put text on the clipboard. Check it before pasting somewhere else."), "utilities-terminal");
        }
        const clipboard = if (write.location == .primary)
            self.area.as(gtk.Widget).getPrimaryClipboard()
        else
            self.area.as(gtk.Widget).getClipboard();
        std.log.info("a program set the {s}: {d} bytes", .{ if (write.location == .primary) "primary selection" else "clipboard", content.data.len });
        clipboard.setText(text);
    }

    fn onRenderHold(handler: *vt.TerminalStream.Handler, hold: bool) void {
        const self = fromHandler(handler);
        self.hold = hold;
        if (!hold) self.scheduleRefresh();
    }

    fn onDeviceAttributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
        // Sixel is among them: imgproto.zig draws it.
        return .{ .primary = .{ .features = &.{ .ansi_color, .sixel } } };
    }

    fn feedStream(ctx: *anyopaque, bytes: []const u8) void {
        const self: *TerminalView = @ptrCast(@alignCast(ctx));
        self.stream.nextSlice(bytes);
    }

    fn pictureMetrics(self: *const TerminalView) imgproto.Metrics {
        return .{ .cols = self.cols, .rows = self.rows, .cell_w = self.cell_w, .cell_h = self.cell_h, .extra_formats = self.profile.images_extra_formats };
    }

    fn onSizeReport(handler: *vt.TerminalStream.Handler) ?vt.size_report.Size {
        const self = fromHandler(handler);
        return .{
            .rows = self.rows,
            .columns = self.cols,
            .cell_width = @intFromFloat(self.cell_w),
            .cell_height = @intFromFloat(self.cell_h),
        };
    }

    /// CSI ? 996 n: tells programs (neovim, helix) whether the theme is light or dark.
    fn onColorScheme(handler: *vt.TerminalStream.Handler) ?vt.device_status.ColorScheme {
        const self = fromHandler(handler);
        const bg = self.colors.background;
        const r: u32 = (bg >> 16) & 0xff;
        const g: u32 = (bg >> 8) & 0xff;
        const b: u32 = bg & 0xff;
        // Perceived brightness, 0 to 255000.
        return if (r * 299 + g * 587 + b * 114 > 128_000) .light else .dark;
    }

    fn statusChanged(self: *TerminalView) void {
        if (self.callbacks.status_changed) |f| f(self.callbacks.data, self);
    }

    fn onProgressReport(handler: *vt.TerminalStream.Handler, r: vt.osc.Command.ProgressReport) void {
        const self = fromHandler(handler);
        const state = std.meta.stringToEnum(status_mod.ProgressState, @tagName(r.state)) orelse return;
        self.status.setProgress(state, r.progress);
        self.statusChanged();
    }

    fn onProgramStatus(handler: *vt.TerminalStream.Handler, r: vt.osc.Command.ProgramStatus.Report) void {
        const self = fromHandler(handler);
        const state = std.meta.stringToEnum(status_mod.AgentState, @tagName(r.state)) orelse return;
        const kind: ?status_mod.Kind = if (r.readOption(.kind)) |k| std.meta.stringToEnum(status_mod.Kind, @tagName(k)) else null;
        _ = self.status.report(r.readOption(.id) orelse "", state, kind, r.readOption(.progress));
        self.statusChanged();
    }

    fn onReset(handler: *vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        self.status.reset();
        self.statusChanged();
    }

    fn onXtversion(_: *vt.TerminalStream.Handler) []const u8 {
        return "dkde-term " ++ @import("cli").version;
    }

    fn rgb(value: u24) vt.color.RGB {
        return .{ .r = @truncate(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value) };
    }

    // ---- fonts and metrics --------------------------------------------------

    fn setupFonts(self: *TerminalView) void {
        const base = self.allocator.dupeSentinel(u8, self.profile.font, 0) catch "Monospace 11";
        defer if (base.ptr != "Monospace 11".ptr) self.allocator.free(base);
        for (&self.fonts, 0..) |*slot, i| {
            const desc = pango.FontDescription.fromString(base);
            const size = desc.getSize();
            const pts: f64 = if (size > 0) @as(f64, @floatFromInt(size)) / pango.SCALE else 11;
            desc.setSize(@intFromFloat(@max(4, pts * self.zoom) * pango.SCALE));
            if (i & 1 != 0) desc.setWeight(.bold);
            if (i & 2 != 0) desc.setStyle(.italic);
            slot.* = desc;
        }
        self.layout = self.area.as(gtk.Widget).createPangoLayout(null);
    }

    /// For a profile in dkconsole mode: its renderer, at the screen's scale
    /// and the pane's zoom, and its colours.
    fn openLook(self: *TerminalView) void {
        if (self.profile.mode != .dkconsole) return;
        const open = look_mod.open orelse return;
        const scale: u32 = @intCast(@max(1, self.area.as(gtk.Widget).getScaleFactor()));
        const opened = open(self.allocator, scale, self.zoom) orelse return;
        self.look = opened;
        self.look_scale = scale;
        self.colors = opened.colors;
    }

    /// Fonts and cell size again, after the zoom or the screen's scale changed.
    fn rebuildCells(self: *TerminalView) void {
        if (self.look) |*l| {
            // In place: the help, copy mode and running commands stay.
            self.look_scale = @intCast(@max(1, self.area.as(gtk.Widget).getScaleFactor()));
            l.vtable.rezoom(l, self.look_scale, self.zoom);
        }
        self.measureCells();
        const w = self.area.as(gtk.Widget);
        self.resizeTo(w.getWidth(), w.getHeight(), true);
    }

    fn onScaleFactor(_: *gtk.DrawingArea, _: *gobject.ParamSpec, self: *TerminalView) callconv(.c) void {
        if (@as(u32, @intCast(@max(1, self.area.as(gtk.Widget).getScaleFactor()))) != self.look_scale) self.rebuildCells();
    }

    fn measureCells(self: *TerminalView) void {
        if (self.look) |l| {
            const scale: f64 = @floatFromInt(self.look_scale);
            self.cell_w = @as(f64, @floatFromInt(l.cell_w)) / scale;
            self.cell_h = @as(f64, @floatFromInt(l.cell_h)) / scale;
            return;
        }
        const context = self.layout.getContext();
        const metrics = context.getMetrics(self.fonts[0], null);
        defer metrics.unref();
        const scale: f64 = pango.SCALE;
        self.cell_w = @max(1, @as(f64, @floatFromInt(metrics.getApproximateCharWidth())) / scale);
        const ascent: f64 = @as(f64, @floatFromInt(metrics.getAscent())) / scale;
        const descent: f64 = @as(f64, @floatFromInt(metrics.getDescent())) / scale;
        self.cell_h = @ceil(ascent + descent);
        self.ascent = ascent;
    }

    pub fn cellWidth(self: *const TerminalView) f64 {
        return self.cell_w;
    }

    pub fn cellHeight(self: *const TerminalView) f64 {
        return self.cell_h;
    }

    fn pad(self: *const TerminalView) f64 {
        return @floatFromInt(self.profile.padding);
    }

    /// The top-left corner of the grid of cells.
    fn padX(self: *const TerminalView) f64 {
        if (self.look != null) return @as(f64, @floatFromInt(self.look_place.x)) / @as(f64, @floatFromInt(self.look_scale));
        return self.pad();
    }

    fn padY(self: *const TerminalView) f64 {
        if (self.look != null) return @as(f64, @floatFromInt(self.look_place.y)) / @as(f64, @floatFromInt(self.look_scale));
        return self.pad();
    }

    fn ptySize(self: *const TerminalView) Pty.Size {
        return .{ .cols = self.cols, .rows = self.rows, .cell_w = @intFromFloat(self.cell_w), .cell_h = @intFromFloat(self.cell_h) };
    }

    fn onResize(_: *gtk.DrawingArea, width: c_int, height: c_int, self: *TerminalView) callconv(.c) void {
        self.resizeTo(width, height, false);
    }

    /// Changes the font size by `factor` of the profile's (1 is normal).
    pub fn setZoom(self: *TerminalView, factor: f64) void {
        self.zoom = std.math.clamp(factor, 0.3, 4.0);
        for (self.fonts) |f| f.free();
        self.layout.as(gobject.Object).unref();
        self.setupFonts();
        self.rebuildCells();
    }

    fn resizeTo(self: *TerminalView, width: c_int, height: c_int, force: bool) void {
        if (width <= 0 or height <= 0) return;
        var cols: u16 = @intFromFloat(@max(2, @floor((@as(f64, @floatFromInt(width)) - 2 * self.pad()) / self.cell_w)));
        var rows: u16 = @intFromFloat(@max(1, @floor((@as(f64, @floatFromInt(height)) - 2 * self.pad()) / self.cell_h)));
        // dkconsole mode centres its grid, so any change of size redraws it.
        var same = true;
        if (self.look) |l| {
            const scale: c_int = @intCast(self.look_scale);
            self.look_place = l.vtable.place(l.context, @intCast(width * scale), @intCast(height * scale));
            cols = self.look_place.cols;
            rows = self.look_place.rows;
            same = width == self.surface_w and height == self.surface_h;
        }
        if (!force and same and cols == self.cols and rows == self.rows and self.surface != null) return;
        if (cols != self.cols or rows != self.rows) if (self.look) |l| l.vtable.cancel(l.context, &self.term);
        self.cols = cols;
        self.rows = rows;

        self.stream.handler.resize(.{
            .cols = cols,
            .rows = rows,
            .cell_size_px = .{ .width = @intFromFloat(self.cell_w), .height = @intFromFloat(self.cell_h) },
        }) catch |err| log.warn("resize failed: {s}", .{@errorName(err)});
        self.pty.resize(self.ptySize());

        // The cells mean something else now.
        self.endCopyMode();
        if (self.surface) |s| s.destroy();
        self.surface_w = width;
        self.surface_h = height;
        if (self.look != null) {
            const scale: c_int = @intCast(self.look_scale);
            self.surface = cairo.Surface.imageCreate(.rgb24, width * scale, height * scale);
            self.surface.?.setDeviceScale(@floatFromInt(scale), @floatFromInt(scale));
            self.painted_cursor = null;
        } else self.surface = cairo.Surface.imageCreate(.argb32, width, height);
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    // ---- reading output -----------------------------------------------------

    fn onPtyReadable(_: *glib.IOChannel, _: glib.IOCondition, data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        var buf: [16384]u8 = undefined;
        // Bounded, so a flood of output cannot starve the UI.
        var rounds: usize = 0;
        while (rounds < 16) : (rounds += 1) {
            switch (self.pty.readSome(&buf)) {
                .data => |n| {
                    self.hover_cell = null;
                    self.pictures.metrics = self.pictureMetrics();
                    self.pictures.feed(buf[0..n]);
                    if (rounds == 0) self.noteActivity();
                    if (self.search_needle != null) self.markSearchStale();
                },
                .would_block => break,
                .closed => {
                    self.read_source = 0;
                    return 0;
                },
            }
        }
        self.scheduleRefresh();
        return 1;
    }

    fn onAbandonedChild(pid: glib.Pid, _: c_int, _: ?*anyopaque) callconv(.c) void {
        glib.spawnClosePid(pid);
    }

    fn onChildExit(_: glib.Pid, status: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        self.child_watch = 0;
        self.exit_status = status;
        self.callbacks.exited(self.callbacks.data, self);
    }

    // ---- drawing --------------------------------------------------------------

    /// Moves animated Kitty pictures to the frame due now and wakes the view for the next one.
    fn tickAnimations(self: *TerminalView) void {
        const now_ms: u64 = @intCast(@divTrunc(glib.getMonotonicTime(), 1000));
        const delay = self.term.screens.active.kitty_images.animationTick(self.tiny_io.io(), now_ms) orelse return;
        if (self.animation_source != 0) return;
        self.animation_source = glib.timeoutAdd(@intCast(std.math.clamp(delay, 10, 1000)), onAnimationDue, self);
    }

    fn onAnimationDue(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        self.animation_source = 0;
        self.scheduleRefresh();
        return 0;
    }

    /// Coalesces bursts of output into one repaint a few milliseconds later.
    fn scheduleRefresh(self: *TerminalView) void {
        if (self.dead or self.refresh_source != 0) return;
        self.refresh_source = glib.timeoutAdd(8, onRefreshTick, self);
    }

    fn onRefreshTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        self.refresh_source = 0;
        if (!self.hold) self.refresh();
        return 0;
    }

    /// Writes a line of our own into the terminal (not sent to the program),
    /// for example the exit notice of a tab that stays open.
    pub fn printNotice(self: *TerminalView, text: []const u8) void {
        self.stream.nextSlice("\r\n\x1b[2m");
        self.stream.nextSlice(text);
        self.stream.nextSlice("\x1b[0m\r\n");
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    /// Applies a changed colour scheme to a terminal that is already open (Settings changed it). A
    /// profile in dkconsole mode gets its colours from that renderer and is left as it is.
    pub fn setColors(self: *TerminalView, scheme: profile_mod.Scheme) void {
        if (self.look != null) return;
        if (std.meta.eql(self.colors, scheme)) return;
        self.colors = scheme;
        self.profile.colors = scheme;
        self.term.colors.background = .init(glue.rgb(scheme.background));
        self.term.colors.foreground = .init(glue.rgb(scheme.foreground));
        self.term.colors.palette.changeDefault(self.allocator, glue.palette(scheme)) catch |err| log.warn("cannot change the palette: {s}", .{@errorName(err)});
        // The renderer takes the palette again only when told it changed.
        self.term.flags.dirty.palette = true;
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    /// The profile's background picture, fitted to the pane (null: none, or not readable).
    fn backgroundPicture(self: *TerminalView) ?*cairo.Surface {
        if (self.look != null) return null;
        return self.backdrop.get(self.allocator, self.profile.background_image, self.profile.background_fit, self.surface_w, self.surface_h);
    }

    /// Paints the background picture over `rect` of what is drawn now (the default background is under it).
    fn paintBackgroundPicture(self: *TerminalView, cr: *cairo.Context, picture: *cairo.Surface, x: f64, y: f64, w: f64, h: f64) void {
        cr.save();
        cr.rectangle(x, y, w, h);
        cr.clip();
        cr.setSourceSurface(picture, 0, 0);
        cr.paintWithAlpha(@as(f64, self.profile.background_image_opacity) * @as(f64, self.profile.opacity));
        cr.restore();
    }

    /// Applies a changed background picture (the path, how it is fitted, how strongly it shows) and repaints.
    pub fn setBackgroundPicture(self: *TerminalView, path: []const u8, fit: background.Fit, strength: f32) void {
        if (std.mem.eql(u8, self.profile.background_image, path) and self.profile.background_fit == fit and self.profile.background_image_opacity == strength) return;
        if (!std.mem.eql(u8, self.profile.background_image, path)) {
            const kept = self.allocator.dupe(u8, path) catch return;
            self.allocator.free(self.profile.background_image);
            self.profile.background_image = kept;
        }
        self.profile.background_fit = fit;
        self.profile.background_image_opacity = strength;
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    /// Applies a changed background opacity and repaints everything.
    pub fn setOpacity(self: *TerminalView, opacity: f32) void {
        if (self.profile.opacity == opacity) return;
        self.profile.opacity = opacity;
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    fn refresh(self: *TerminalView) void {
        const surface = self.surface orelse return;
        // Before the update, so the placements it reports carry the new frame.
        self.tickAnimations();
        self.render.update(self.allocator, &self.term) catch return;
        self.image_cache.collect(self.allocator, &self.render);

        const cr = cairo.Context.create(surface);
        defer cr.destroy();

        // Which screen row the view starts at, for the search highlights.
        const screen = self.term.screens.active;
        self.view_top = if (screen.pages.pointFromPin(.screen, screen.pages.getTopLeft(.viewport))) |pt| pt.screen.y else 0;
        const row_data = self.render.row_data.slice();
        const dirty = row_data.items(.dirty);
        const cells = row_data.items(.cells);
        const selection = row_data.items(.selection);
        var full = self.needs_full_repaint or self.render.dirty != .false;
        if (self.look != null) {
            // The look's scroll bar goes when the view returns to the bottom.
            const history = self.lookHistory();
            if (!std.meta.eql(history, self.look_history)) full = true;
            self.look_history = history;
            self.refreshLook(surface, full, dirty);
        } else if (full) {
            // The margins around the cell grid carry the background too.
            const bg = self.render.colors.background;
            cr.setOperator(.source);
            cr.setSourceRgba(
                @as(f64, @floatFromInt(bg.r)) / 255.0,
                @as(f64, @floatFromInt(bg.g)) / 255.0,
                @as(f64, @floatFromInt(bg.b)) / 255.0,
                self.profile.opacity,
            );
            cr.paint();
            cr.setOperator(.over);
            if (self.backgroundPicture()) |picture| {
                self.paintBackgroundPicture(cr, picture, 0, 0, @floatFromInt(self.surface_w), @floatFromInt(self.surface_h));
            }
        }
        if (full) self.saw_blink = false;
        if (self.look == null) for (0..self.render.rows) |y| {
            if (!full and !dirty[y]) continue;
            self.paintRow(cr, y, cells[y], selection[y]);
        };
        self.needs_full_repaint = false;
        self.render.clean();
        self.syncScrollbar();
        self.area.as(gtk.Widget).queueDraw();
    }

    /// The pixels of the pane's surface, for the look to draw into.
    fn lookPixels(surface: *cairo.Surface, width: c_int, height: c_int) ?look_mod.Pixels {
        const data = surface.imageGetData() orelse return null;
        const pitch: u32 = @intCast(surface.imageGetStride());
        return .{ .bytes = @alignCast(data[0 .. @as(usize, pitch) * @as(usize, @intCast(height))]), .pitch = pitch, .width = @intCast(width), .height = @intCast(height) };
    }

    fn deviceSize(self: *const TerminalView) struct { w: c_int, h: c_int } {
        const scale: c_int = @intCast(self.look_scale);
        return .{ .w = self.surface_w * scale, .h = self.surface_h * scale };
    }

    /// One row of a pane in dkconsole mode; the surface is flushed.
    fn drawLookRow(self: *TerminalView, surface: *cairo.Surface, y: usize, cursor: ?look_mod.Cursor) void {
        const l = self.look.?;
        const size = self.deviceSize();
        const out = lookPixels(surface, size.w, size.h) orelse return;
        l.vtable.drawRow(l.context, out, &self.render, y, cursor);
    }

    fn lookHistory(self: *const TerminalView) look_mod.History {
        const sb = self.term.screens.active.pages.scrollbar();
        return .{ .total = sb.total, .offset = sb.offset, .len = sb.len };
    }

    /// The status bar, clock, scroll bar and boxes, over the rows.
    fn decorateLook(self: *TerminalView, surface: *cairo.Surface) void {
        const l = self.look.?;
        const size = self.deviceSize();
        surface.flush();
        if (lookPixels(surface, size.w, size.h)) |out| l.vtable.decorate(l.context, out, &self.render, self.lookHistory(), self.title() orelse "");
        surface.markDirty();
    }

    fn refreshLook(self: *TerminalView, surface: *cairo.Surface, full: bool, dirty: []const bool) void {
        const size = self.deviceSize();
        surface.flush();
        const l = self.look.?;
        if (lookPixels(surface, size.w, size.h)) |out| l.vtable.prepare(l.context, out, &self.render, full);
        if (full) self.painted_cursor = null;
        for (0..self.render.rows) |y| {
            if (!full and !dirty[y]) continue;
            self.drawLookRow(surface, y, null);
            if (self.painted_cursor) |c| if (c.y == y) {
                self.painted_cursor = null;
            };
        }
        surface.markDirty();
        if (self.finder.matches.items.len > 0) self.tintMatches(surface, full, dirty);
        self.decorateLook(surface);
    }

    /// Search matches, tinted over text the look has drawn.
    fn tintMatches(self: *TerminalView, surface: *cairo.Surface, full: bool, dirty: []const bool) void {
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        cr.setSourceRgba(@as(f64, @floatFromInt(search_bg.r)) / 255.0, @as(f64, @floatFromInt(search_bg.g)) / 255.0, @as(f64, @floatFromInt(search_bg.b)) / 255.0, 0.4);
        const selection = self.render.row_data.slice().items(.selection);
        for (0..self.render.rows) |y| {
            if (!full and !dirty[y]) continue;
            for (0..self.cols) |x| {
                if (isSelected(selection[y], x) or !self.finder.covers(self.view_top + @as(u32, @intCast(y)), @intCast(x))) continue;
                cr.rectangle(self.padX() + @as(f64, @floatFromInt(x)) * self.cell_w, self.padY() + @as(f64, @floatFromInt(y)) * self.cell_h, self.cell_w, self.cell_h);
            }
        }
        cr.fill();
    }

    /// The look draws the cursor as part of its row, so the rows it left and
    /// came to are drawn again when it moves or blinks.
    fn syncLookCursor(self: *TerminalView, surface: *cairo.Surface) void {
        const l = self.look.?;
        const state = self.render.cursor;
        var wanted: ?look_mod.Cursor = null;
        if (state.visible and !(state.blinking and !self.cursor_visible and self.focused)) {
            if (state.viewport) |pos| wanted = .{
                .x = pos.x,
                .y = pos.y,
                .shape = if (!self.focused) .hollow else switch (state.visual_style) {
                    .block => .block,
                    .block_hollow => .hollow,
                    .bar => .bar,
                    .underline => .underline,
                },
                .color = self.render.colors.cursor orelse l.cursor_color orelse self.render.colors.foreground,
            };
        }
        // The keyboard's copy mode has its own cursor, which does not blink.
        if (l.vtable.copyCursor(l.context, &self.render)) |c| wanted = c;
        if (std.meta.eql(wanted, self.painted_cursor)) return;
        surface.flush();
        const rows = self.render.rows;
        if (self.painted_cursor) |old| if (old.y < rows) self.drawLookRow(surface, old.y, null);
        if (wanted) |c| if (c.y < rows) self.drawLookRow(surface, c.y, c);
        surface.markDirty();
        self.decorateLook(surface);
        self.painted_cursor = wanted;
        // Rows drawn again lose their tint.
        if (self.finder.matches.items.len > 0) {
            self.needs_full_repaint = true;
            self.scheduleRefresh();
        }
    }

    /// Mirrors the scrollback position into the scroll bar.
    fn syncScrollbar(self: *TerminalView) void {
        self.hover_cell = null;
        const sb = self.term.screens.active.pages.scrollbar();
        self.syncing_scrollbar = true;
        defer self.syncing_scrollbar = false;
        self.adjustment.configure(
            @floatFromInt(sb.offset),
            0,
            @floatFromInt(@max(sb.total, 1)),
            1,
            @floatFromInt(@max(sb.len, 1)),
            @floatFromInt(@max(sb.len, 1)),
        );
        // dkconsole mode draws its own.
        self.scrollbar.as(gtk.Widget).setVisible(@intFromBool(self.look == null and sb.total > sb.len));
    }

    fn onScrollbarMoved(adj: *gtk.Adjustment, self: *TerminalView) callconv(.c) void {
        if (self.syncing_scrollbar) return;
        const row: usize = @intFromFloat(@max(0, adj.getValue()));
        self.term.screens.active.scroll(.{ .row = row });
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    fn colorOf(self: *const TerminalView, c: vt.Style.Color, default: vt.color.RGB) vt.color.RGB {
        return switch (c) {
            .none => default,
            .palette => |index| self.render.colors.palette[index],
            .rgb => |value| value,
        };
    }

    fn setSource(cr: *cairo.Context, c: vt.color.RGB) void {
        cr.setSourceRgb(@as(f64, @floatFromInt(c.r)) / 255.0, @as(f64, @floatFromInt(c.g)) / 255.0, @as(f64, @floatFromInt(c.b)) / 255.0);
    }

    fn paintRow(self: *TerminalView, cr: *cairo.Context, y: usize, cells: anytype, selected: ?[2]vt.size.CellCountInt) void {
        const default_bg = self.render.colors.background;
        const default_fg = self.render.colors.foreground;
        const top = self.padY() + @as(f64, @floatFromInt(y)) * self.cell_h;

        // Row background; the default colour carries the profile's opacity.
        cr.setOperator(.source);
        cr.setSourceRgba(
            @as(f64, @floatFromInt(default_bg.r)) / 255.0,
            @as(f64, @floatFromInt(default_bg.g)) / 255.0,
            @as(f64, @floatFromInt(default_bg.b)) / 255.0,
            self.profile.opacity,
        );
        cr.rectangle(0, top, @floatFromInt(self.surface_w), self.cell_h);
        cr.fill();
        cr.setOperator(.over);
        if (self.backgroundPicture()) |picture| {
            self.paintBackgroundPicture(cr, picture, 0, top, @floatFromInt(self.surface_w), self.cell_h);
        }

        const raws = cells.items(.raw);
        const styles = cells.items(.style);
        const graphemes = cells.items(.grapheme);
        const n = @min(raws.len, self.cols);

        // Pass 1: backgrounds.
        const searching = self.finder.matches.items.len > 0;
        for (0..n) |x| {
            var bg = self.cellColors(raws[x], styles[x], default_fg, default_bg, isSelected(selected, x));
            if (searching and !isSelected(selected, x) and self.finder.covers(self.view_top + @as(u32, @intCast(y)), @intCast(x))) bg.bg = search_bg;
            if (std.meta.eql(bg.bg, default_bg)) continue;
            setSource(cr, bg.bg);
            const width: f64 = if (raws[x].wide == .wide) 2 else 1;
            // Whole pixels, so neighbouring cells meet without a seam.
            const x0 = @round(self.padX() + @as(f64, @floatFromInt(x)) * self.cell_w);
            const x1 = @round(self.padX() + (@as(f64, @floatFromInt(x)) + width) * self.cell_w);
            cr.rectangle(x0, top, x1 - x0, self.cell_h);
            cr.fill();
        }

        // Pass 2: glyphs and decorations. Right-to-left runs (Arabic,
        // Hebrew, ...) are laid out by Pango as a whole, so their letters
        // read right to left and join as they should.
        var rtl_runs: [16][2]usize = undefined;
        const n_runs = rtlRuns(raws[0..n], &rtl_runs);
        var run_i: usize = 0;
        var buf: [32]u8 = undefined;
        for (0..n) |x| {
            const raw = raws[x];
            if (run_i < n_runs and x >= rtl_runs[run_i][0]) {
                if (x == rtl_runs[run_i][0]) {
                    // One Pango layout per stretch of cells that look alike: colours, weight, selection.
                    var a = rtl_runs[run_i][0];
                    while (a < rtl_runs[run_i][1]) {
                        const b = rtlSegmentEnd(raws, selected, a, rtl_runs[run_i][1]);
                        self.paintRtlRun(cr, raws, styles, graphemes, .{ a, b }, top, default_fg, default_bg, selected);
                        a = b;
                    }
                }
                if (x + 1 >= rtl_runs[run_i][1]) run_i += 1;
                continue;
            }
            if (raw.wide == .spacer_tail or raw.wide == .spacer_head) continue;
            const style = if (raw.style_id != 0) styles[x] else vt.Style{};
            var colors = self.cellColors(raw, styles[x], default_fg, default_bg, isSelected(selected, x));
            if (searching and !isSelected(selected, x) and self.finder.covers(self.view_top + @as(u32, @intCast(y)), @intCast(x))) colors = .{ .fg = .{ .r = 0, .g = 0, .b = 0 }, .bg = search_bg };
            const left = self.padX() + @as(f64, @floatFromInt(x)) * self.cell_w;

            if (style.flags.invisible) continue;
            if (style.flags.blink) {
                self.saw_blink = true;
                // Off half of the blink: the cell shows only its background. Not when animations are off
                // (Reduce motion), nor in a pane that is not focused (its timer is not running).
                if (!self.cursor_visible and self.focused and animationsOn()) continue;
            }
            const text = cellText(&buf, raw, graphemes[x]) orelse continue;
            if (text.len == 0 or (text.len == 1 and text[0] == ' ')) {
                self.decorations(cr, style, colors.fg, left, top, 1);
                continue;
            }
            var fg = colors.fg;
            if (style.flags.faint) fg = dimmed(fg, colors.bg);
            setSource(cr, fg);
            const font_index: usize = @as(usize, @intFromBool(style.flags.bold)) | (@as(usize, @intFromBool(style.flags.italic)) << 1);
            self.layout.setFontDescription(self.fonts[font_index]);
            self.layout.setText(@ptrCast(text.ptr), @intCast(text.len));
            cr.moveTo(left, top);
            pangocairo.showLayout(cr, self.layout);
            self.decorations(cr, style, colors.fg, left, top, if (raw.wide == .wide) 2 else 1);
        }
    }

    fn isRtl(cp: u21) bool {
        return (cp >= 0x0590 and cp <= 0x08FF) or (cp >= 0xFB1D and cp <= 0xFDFF) or (cp >= 0xFE70 and cp <= 0xFEFF) or
            (cp >= 0x10800 and cp <= 0x10FFF) or (cp >= 0x1E800 and cp <= 0x1EFFF);
    }

    fn cellCp(raw: vt.Cell) u21 {
        return switch (raw.content_tag) {
            .codepoint, .codepoint_grapheme => raw.content.codepoint.data,
            else => 0,
        };
    }

    /// The runs of right-to-left text in a row, as [start, end) cells: from
    /// a right-to-left letter to the last one that follows with only
    /// spaces, digits or punctuation between.
    fn rtlRuns(raws: []const vt.Cell, out: [][2]usize) usize {
        var n: usize = 0;
        var x: usize = 0;
        while (x < raws.len and n < out.len) {
            if (!isRtl(cellCp(raws[x]))) {
                x += 1;
                continue;
            }
            const start = x;
            var last = x;
            var y = x + 1;
            while (y < raws.len) : (y += 1) {
                const cp = cellCp(raws[y]);
                if (isRtl(cp)) {
                    last = y;
                    continue;
                }
                const neutral = cp == 0 or cp == ' ' or (cp < 0x80 and !std.ascii.isAlphabetic(@intCast(cp)));
                if (!neutral and raws[y].wide != .spacer_tail) break;
            }
            out[n] = .{ start, last + 1 };
            n += 1;
            x = last + 1;
        }
        return n;
    }

    fn paintRtlRun(self: *TerminalView, cr: *cairo.Context, raws: anytype, styles: anytype, graphemes: anytype, run: [2]usize, top: f64, default_fg: vt.color.RGB, default_bg: vt.color.RGB, selected: ?[2]vt.size.CellCountInt) void {
        var text: [1024]u8 = undefined;
        var len: usize = 0;
        var buf: [32]u8 = undefined;
        for (run[0]..run[1]) |x| {
            if (raws[x].wide == .spacer_tail or raws[x].wide == .spacer_head) continue;
            const t = cellText(&buf, raws[x], graphemes[x]) orelse continue;
            const piece: []const u8 = if (t.len == 0) " " else t;
            if (len + piece.len > text.len) break;
            @memcpy(text[len..][0..piece.len], piece);
            len += piece.len;
        }
        const style = if (raws[run[0]].style_id != 0) styles[run[0]] else vt.Style{};
        if (style.flags.invisible) return;
        const colors = self.cellColors(raws[run[0]], styles[run[0]], default_fg, default_bg, isSelected(selected, run[0]));
        var fg = colors.fg;
        if (style.flags.faint) fg = dimmed(fg, colors.bg);
        setSource(cr, fg);
        const font_index: usize = @as(usize, @intFromBool(style.flags.bold)) | (@as(usize, @intFromBool(style.flags.italic)) << 1);
        self.layout.setFontDescription(self.fonts[font_index]);
        const width = @as(f64, @floatFromInt(run[1] - run[0])) * self.cell_w;
        self.layout.setWidth(@intFromFloat(width * pango.SCALE));
        self.layout.setAlignment(.right);
        self.layout.setText(@ptrCast(&text), @intCast(len));
        cr.moveTo(self.padX() + @as(f64, @floatFromInt(run[0])) * self.cell_w, top);
        pangocairo.showLayout(cr, self.layout);
        // Back to one cell at a time.
        self.layout.setWidth(-1);
        self.layout.setAlignment(.left);
    }

    fn decorations(self: *TerminalView, cr: *cairo.Context, style: vt.Style, fg: vt.color.RGB, left: f64, top: f64, cells: f64) void {
        if (style.flags.underline == .none and !style.flags.strikethrough and !style.flags.overline) return;
        const width = cells * self.cell_w;
        if (style.flags.underline != .none) {
            // SGR 58 gives the line a colour of its own.
            setSource(cr, style.underlineColor(&self.render.colors.palette) orelse fg);
            const y = top + self.cell_h - 1.5;
            switch (style.flags.underline) {
                .none => {},
                .single => {
                    cr.rectangle(left, y, width, 1);
                    cr.fill();
                },
                .double => {
                    cr.rectangle(left, y - 2, width, 1);
                    cr.rectangle(left, y, width, 1);
                    cr.fill();
                },
                .dotted => {
                    var x: f64 = 0;
                    while (x < width) : (x += 2) cr.rectangle(left + x, y, 1, 1);
                    cr.fill();
                },
                .dashed => {
                    var x: f64 = 0;
                    while (x < width) : (x += 6) cr.rectangle(left + x, y, @min(4, width - x), 1);
                    cr.fill();
                },
                .curly => {
                    // A wave a cell wide or so, one pixel thick, kept inside the cell.
                    cr.setLineWidth(1);
                    var x: f64 = 0;
                    cr.moveTo(left, y + 0.5);
                    while (x <= width) : (x += 1) cr.lineTo(left + x, y + 0.5 + curlyOffset(x, self.cell_w));
                    cr.stroke();
                },
            }
        }
        setSource(cr, fg);
        if (style.flags.strikethrough) {
            cr.rectangle(left, top + self.cell_h / 2, width, 1);
            cr.fill();
        }
        if (style.flags.overline) {
            cr.rectangle(left, top, width, 1);
            cr.fill();
        }
    }

    /// Are the toolkit's animations on (Settings > Accessibility > Reduce motion turns them off)?
    fn animationsOn() bool {
        const settings = gtk.Settings.getDefault() orelse return true;
        var on: c_int = 1;
        settings.as(gobject.Object).get("gtk-enable-animations", &on, @as(?*anyopaque, null));
        return on != 0;
    }

    /// The colour behind search matches (the current one is selected).
    const search_bg: vt.color.RGB = .{ .r = 0xF6, .g = 0xD3, .b = 0x2D };

    fn isSelected(selected: ?[2]vt.size.CellCountInt, x: usize) bool {
        const range = selected orelse return false;
        return x >= range[0] and x <= range[1];
    }

    /// Faint text: two thirds of the colour over the background, as xterm shows it (the colour
    /// itself at half strength was too dark against it).
    fn dimmed(fg: vt.color.RGB, bg: vt.color.RGB) vt.color.RGB {
        return .{
            .r = @intCast((@as(u32, fg.r) * 2 + bg.r) / 3),
            .g = @intCast((@as(u32, fg.g) * 2 + bg.g) / 3),
            .b = @intCast((@as(u32, fg.b) * 2 + bg.b) / 3),
        };
    }

    /// Bold text in the default colour turns bright white, as on the Linux console, when the scheme is
    /// that console's (its default colour is its white, ANSI 7). Other schemes keep it as it is, as xterm does.
    fn boldDefaultIsBright(self: *const TerminalView) bool {
        if (self.look != null) return false;
        return std.ascii.eqlIgnoreCase(self.profile.scheme_name, "linux");
    }

    const CellColors = struct { fg: vt.color.RGB, bg: vt.color.RGB };

    fn cellColors(self: *const TerminalView, raw: vt.Cell, style: vt.Style, default_fg: vt.color.RGB, default_bg: vt.color.RGB, selected: bool) CellColors {
        var fg = default_fg;
        var bg = default_bg;
        switch (raw.content_tag) {
            .bg_color_palette => bg = self.render.colors.palette[raw.content.color_palette.data],
            .bg_color_rgb => bg = .{ .r = raw.content.color_rgb.r, .g = raw.content.color_rgb.g, .b = raw.content.color_rgb.b },
            else => {},
        }
        if (raw.style_id != 0) {
            fg = self.colorOf(style.fg_color, default_fg);
            const styled_bg = self.colorOf(style.bg_color, bg);
            bg = styled_bg;
            if (style.flags.bold and style.fg_color == .palette and style.fg_color.palette < 8) {
                fg = self.render.colors.palette[style.fg_color.palette + 8];
            } else if (style.flags.bold and style.fg_color == .none and self.boldDefaultIsBright()) {
                // The Linux console's bold is "high intensity", which brightens the default grey too.
                fg = self.render.colors.palette[15];
            }
            if (style.flags.inverse) std.mem.swap(vt.color.RGB, &fg, &bg);
        }
        if (selected) std.mem.swap(vt.color.RGB, &fg, &bg);
        return .{ .fg = fg, .bg = bg };
    }

    /// UTF-8 text of a cell, or null if it has none.
    fn cellText(buf: []u8, raw: vt.Cell, grapheme: []const u21) ?[]const u8 {
        // U+10EEEE marks a cell of a Kitty picture shown by Unicode placeholders (the picture is drawn over it).
        if ((raw.content_tag == .codepoint or raw.content_tag == .codepoint_grapheme) and raw.content.codepoint.data == 0x10EEEE) return buf[0..0];
        switch (raw.content_tag) {
            .codepoint => {
                const cp = raw.content.codepoint.data;
                if (cp == 0) return buf[0..0];
                const n = std.unicode.utf8Encode(cp, buf) catch return null;
                return buf[0..n];
            },
            .codepoint_grapheme => {
                // usize: utf8Encode's own type holds at most 7, and `len + 4` overflowed it after a 4-byte letter (an emoji).
                var len: usize = std.unicode.utf8Encode(raw.content.codepoint.data, buf) catch return null;
                for (grapheme) |cp| {
                    if (len + 4 > buf.len) break;
                    len += std.unicode.utf8Encode(cp, buf[len..]) catch break;
                }
                return buf[0..len];
            },
            else => return buf[0..0],
        }
    }

    fn onDraw(_: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        if (self.surface) |surface| {
            if (self.look != null and self.render.rows > 0) self.syncLookCursor(surface);
            cr.setSourceSurface(surface, 0, 0);
            cr.paint();
        }
        // Also with none left to show, so that deleted pictures' surfaces are freed.
        if (!self.image_cache.empty() or self.image_cache.map.count() > 0) self.image_cache.draw(self.allocator, cr, &self.term, self.padX(), self.padY(), self.cell_w, self.cell_h);
        if (self.look == null) self.drawCursor(cr);
        if (self.copy.active) self.drawCopyCursor(cr);
        self.updateImCursor();
        self.drawPreedit(cr);
        self.drawOverlays(cr);
    }

    /// The address under the mouse, the bell's flash and the read-only badge.
    fn drawOverlays(self: *TerminalView, cr: *cairo.Context) void {
        if (self.hover) |h| {
            setSource(cr, self.render.colors.foreground);
            const left = self.padX() + @as(f64, @floatFromInt(h.x0)) * self.cell_w;
            const width = @as(f64, @floatFromInt(h.x1 - h.x0 + 1)) * self.cell_w;
            cr.rectangle(left, self.padY() + @as(f64, @floatFromInt(h.row + 1)) * self.cell_h - 1.5, width, 1);
            cr.fill();
        }
        if (self.bell_flash) {
            const fg = self.render.colors.foreground;
            cr.setSourceRgba(@as(f64, @floatFromInt(fg.r)) / 255.0, @as(f64, @floatFromInt(fg.g)) / 255.0, @as(f64, @floatFromInt(fg.b)) / 255.0, 0.18);
            cr.paint();
        }
        if (self.read_only) {
            const text = common.tr("Read-only");
            self.layout.setFontDescription(self.fonts[0]);
            self.layout.setText(text, -1);
            var w: c_int = 0;
            var h: c_int = 0;
            self.layout.getPixelSize(&w, &h);
            const x = @as(f64, @floatFromInt(self.surface_w - w)) - 14;
            cr.setSourceRgba(0.8, 0.2, 0.1, 0.85);
            cr.rectangle(x - 6, 4, @as(f64, @floatFromInt(w)) + 12, @as(f64, @floatFromInt(h)) + 4);
            cr.fill();
            cr.setSourceRgb(1, 1, 1);
            cr.moveTo(x, 6);
            pangocairo.showLayout(cr, self.layout);
        }
    }

    fn drawCursor(self: *TerminalView, cr: *cairo.Context) void {
        const cursor = self.render.cursor;
        if (!cursor.visible) return;
        const pos = cursor.viewport orelse return;
        if (cursor.blinking and !self.cursor_visible and self.focused) return;

        const left = self.padX() + @as(f64, @floatFromInt(pos.x)) * self.cell_w;
        const top = self.padY() + @as(f64, @floatFromInt(pos.y)) * self.cell_h;
        const fg = self.render.colors.cursor orelse self.render.colors.foreground;
        setSource(cr, fg);
        if (!self.focused) {
            cr.setLineWidth(1);
            cr.rectangle(left + 0.5, top + 0.5, self.cell_w - 1, self.cell_h - 1);
            cr.stroke();
            return;
        }
        switch (cursor.visual_style) {
            .block, .block_hollow => {
                const row_data = self.render.row_data.slice();
                const cells = row_data.items(.cells)[pos.y];
                const raw = cells.items(.raw)[pos.x];
                // A wide character is covered whole, and is drawn in the font its own style picks.
                const wide = raw.wide == .wide;
                cr.rectangle(left, top, if (wide) 2 * self.cell_w else self.cell_w, self.cell_h);
                cr.fill();
                // Redraw the glyph in the background colour so it stays readable.
                var buf: [32]u8 = undefined;
                if (cellText(&buf, raw, cells.items(.grapheme)[pos.x])) |text| {
                    if (text.len > 0 and text[0] != ' ') {
                        const style = if (raw.style_id != 0) cells.items(.style)[pos.x] else vt.Style{};
                        setSource(cr, self.render.colors.background);
                        const font_index: usize = @as(usize, @intFromBool(style.flags.bold)) | (@as(usize, @intFromBool(style.flags.italic)) << 1);
                        self.layout.setFontDescription(self.fonts[font_index]);
                        self.layout.setText(@ptrCast(text.ptr), @intCast(text.len));
                        cr.moveTo(left, top);
                        pangocairo.showLayout(cr, self.layout);
                    }
                }
            },
            .bar => {
                cr.rectangle(left, top, 2, self.cell_h);
                cr.fill();
            },
            .underline => {
                cr.rectangle(left, top + self.cell_h - 2, self.cell_w, 2);
                cr.fill();
            },
        }
    }

    // ---- input ---------------------------------------------------------------

    /// Always watched, for the log; the text is cached only for programs that may read it (OSC 52). The
    /// clipboards outlive the view, so this is for after the last step of starting that can fail.
    fn watchClipboards(self: *TerminalView) void {
        const widget_ = self.area.as(gtk.Widget);
        const clips = [2]*gdk.Clipboard{ widget_.getClipboard(), widget_.getPrimaryClipboard() };
        for (clips, 0..) |c, i| {
            self.clip_objs[i] = c;
            self.clip_handlers[i] = gdk.Clipboard.signals.changed.connect(c, *TerminalView, &onClipboardChanged, self, .{});
            if (self.profile.osc52_read) self.refreshClipCache(c);
        }
    }

    fn installControllers(self: *TerminalView) void {
        const widget_ = self.area.as(gtk.Widget);

        // Before the input method: in copy mode and over the key help, letters
        // are not text to be typed.
        if (self.look != null) {
            const first = gtk.EventControllerKey.new();
            first.as(gtk.EventController).setPropagationPhase(.capture);
            _ = gtk.EventControllerKey.signals.key_pressed.connect(first, *TerminalView, &onLookKey, self, .{});
            _ = gtk.EventControllerKey.signals.key_released.connect(first, *TerminalView, &onLookKeyReleased, self, .{});
            widget_.addController(first.as(gtk.EventController));
        }

        // Copy mode takes the keys before the input method: its letters are not text to be typed.
        if (self.look == null) {
            const first = gtk.EventControllerKey.new();
            first.as(gtk.EventController).setPropagationPhase(.capture);
            _ = gtk.EventControllerKey.signals.key_pressed.connect(first, *TerminalView, &onCopyKey, self, .{});
            widget_.addController(first.as(gtk.EventController));
        }

        const keys = gtk.EventControllerKey.new();
        // Keys go through the input method first; what it does not take comes to onKeyPressed.
        const im = gtk.IMMulticontext.new();
        self.im = im;
        const imc = im.as(gtk.IMContext);
        imc.setClientWidget(widget_);
        _ = gtk.IMContext.signals.commit.connect(imc, *TerminalView, &onImCommit, self, .{});
        _ = gtk.IMContext.signals.preedit_changed.connect(imc, *TerminalView, &onImPreedit, self, .{});
        keys.setImContext(imc);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *TerminalView, &onKeyPressed, self, .{});
        _ = gtk.EventControllerKey.signals.key_released.connect(keys, *TerminalView, &onKeyReleased, self, .{});
        widget_.addController(keys.as(gtk.EventController));

        const focus = gtk.EventControllerFocus.new();
        _ = gtk.EventControllerFocus.signals.enter.connect(focus, *TerminalView, &onFocusEnter, self, .{});
        _ = gtk.EventControllerFocus.signals.leave.connect(focus, *TerminalView, &onFocusLeave, self, .{});
        widget_.addController(focus.as(gtk.EventController));

        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(0);
        _ = gtk.GestureClick.signals.pressed.connect(click, *TerminalView, &onPressed, self, .{});
        _ = gtk.GestureClick.signals.released.connect(click, *TerminalView, &onReleased, self, .{});
        widget_.addController(click.as(gtk.EventController));

        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.motion.connect(motion, *TerminalView, &onMotion, self, .{});
        widget_.addController(motion.as(gtk.EventController));

        // Files dropped on the terminal are typed as quoted paths; text as a paste.
        const drop = gtk.DropTarget.new(gobject.ext.types.invalid, .{ .copy = true });
        var types = [_]gobject.Type{ gdk.FileList.getGObjectType(), gobject.ext.types.string };
        drop.setGtypes(&types, types.len);
        _ = gtk.DropTarget.signals.drop.connect(drop, *TerminalView, &onDrop, self, .{});
        // A program that registered for drops (Kitty's OSC 72) is told about the drag as it moves.
        _ = gtk.DropTarget.signals.enter.connect(drop, *TerminalView, &onDragMove, self, .{});
        _ = gtk.DropTarget.signals.motion.connect(drop, *TerminalView, &onDragMove, self, .{});
        _ = gtk.DropTarget.signals.leave.connect(drop, *TerminalView, &onDragLeave, self, .{});
        widget_.addController(drop.as(gtk.EventController));

        const scroll = gtk.EventControllerScroll.new(.{ .vertical = true });
        _ = gtk.EventControllerScroll.signals.scroll.connect(scroll, *TerminalView, &onScroll, self, .{});
        widget_.addController(scroll.as(gtk.EventController));
    }

    /// Text the input method finished composing: typed into the program.
    fn onImCommit(_: *gtk.IMContext, text: [*:0]u8, self: *TerminalView) callconv(.c) void {
        if (self.read_only) return;
        self.scrollToBottom();
        self.pty.send(std.mem.span(text));
    }

    fn onImPreedit(ctx: *gtk.IMContext, self: *TerminalView) callconv(.c) void {
        if (self.preedit) |old| self.allocator.free(old);
        self.preedit = null;
        var str: [*:0]u8 = undefined;
        var attrs: *pango.AttrList = undefined;
        var cursor_pos: c_int = 0;
        ctx.getPreeditString(&str, &attrs, &cursor_pos);
        defer glib.free(str);
        attrs.unref();
        const text = std.mem.span(str);
        if (text.len > 0) self.preedit = self.allocator.dupeSentinel(u8, text, 0) catch null;
        self.area.as(gtk.Widget).queueDraw();
    }

    /// Tells the input method where the cursor is, so its candidate window opens next to it.
    fn updateImCursor(self: *TerminalView) void {
        const im = self.im orelse return;
        const pos = self.render.cursor.viewport orelse return;
        const rect: gdk.Rectangle = .{
            .f_x = @intFromFloat(self.padX() + @as(f64, @floatFromInt(pos.x)) * self.cell_w),
            .f_y = @intFromFloat(self.padY() + @as(f64, @floatFromInt(pos.y)) * self.cell_h),
            .f_width = @intFromFloat(self.cell_w),
            .f_height = @intFromFloat(self.cell_h),
        };
        im.as(gtk.IMContext).setCursorLocation(&rect);
    }

    /// What is being composed, underlined at the cursor over the text there.
    fn drawPreedit(self: *TerminalView, cr: *cairo.Context) void {
        const text = self.preedit orelse return;
        const pos = self.render.cursor.viewport orelse return;
        const left = self.padX() + @as(f64, @floatFromInt(pos.x)) * self.cell_w;
        const top = self.padY() + @as(f64, @floatFromInt(pos.y)) * self.cell_h;
        self.layout.setFontDescription(self.fonts[0]);
        self.layout.setText(text.ptr, @intCast(text.len));
        var w: c_int = 0;
        var h: c_int = 0;
        self.layout.getPixelSize(&w, &h);
        setSource(cr, self.render.colors.background);
        cr.rectangle(left, top, @floatFromInt(w), self.cell_h);
        cr.fill();
        setSource(cr, self.render.colors.foreground);
        cr.moveTo(left, top);
        pangocairo.showLayout(cr, self.layout);
        cr.rectangle(left, top + self.cell_h - 1.5, @floatFromInt(w), 1.5);
        cr.fill();
    }

    fn onFocusEnter(_: *gtk.EventControllerFocus, self: *TerminalView) callconv(.c) void {
        self.focused = true;
        if (self.im) |im| im.as(gtk.IMContext).focusIn();
        if (self.status.seen()) self.statusChanged();
        self.callbacks.focused(self.callbacks.data, self);
        self.cursor_visible = true;
        if (self.blink_source == 0) self.blink_source = glib.timeoutAdd(600, onBlink, self);
        if (self.term.modes.get(.focus_event)) self.sendFocus(.gained);
        self.area.as(gtk.Widget).queueDraw();
    }

    fn onFocusLeave(_: *gtk.EventControllerFocus, self: *TerminalView) callconv(.c) void {
        self.focused = false;
        if (self.im) |im| im.as(gtk.IMContext).focusOut();
        if (self.term.modes.get(.focus_event)) self.sendFocus(.lost);
        self.area.as(gtk.Widget).queueDraw();
    }

    fn sendFocus(self: *TerminalView, event: vt.input.FocusEvent) void {
        var buf: [vt.input.max_focus_encode_size]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        vt.input.encodeFocus(&w, event) catch return;
        self.pty.send(w.buffered());
    }

    fn onBlink(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        if (!self.focused) {
            self.blink_source = 0;
            return 0;
        }
        self.cursor_visible = !self.cursor_visible;
        if (self.render.cursor.blinking) self.area.as(gtk.Widget).queueDraw();
        // Blinking text is redrawn whole, whichever rows changed (it is rare, so this is cheap).
        if (self.saw_blink) {
            self.needs_full_repaint = true;
            self.scheduleRefresh();
        }
        return 1;
    }

    fn modsOf(state: gdk.ModifierType) vt.input.KeyMods {
        return .{
            .shift = state.shift_mask,
            .ctrl = state.control_mask,
            .alt = state.alt_mask,
            .super = state.super_mask,
            .caps_lock = state.lock_mask,
        };
    }

    fn onKeyPressed(_: *gtk.EventControllerKey, keyval: c_uint, keycode: c_uint, state: gdk.ModifierType, self: *TerminalView) callconv(.c) c_int {
        if (self.handleShortcut(keyval, state)) return 1;
        // Read-only: the keys go nowhere (modifiers alone are let through).
        if (self.read_only) return @intFromBool(gdk.keyvalToUnicode(keyval) != 0 or keyval == gdk.KEY_Return or keyval == gdk.KEY_BackSpace or keyval == gdk.KEY_Tab);
        self.scrollToBottom();
        return @intFromBool(self.sendKey(.press, keyval, keycode, state));
    }

    /// Copy mode: every key is its own while it lasts (modifiers alone, and keys with Ctrl or Alt, are let through).
    fn onCopyKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, self: *TerminalView) callconv(.c) c_int {
        if (!self.copy.active) return 0;
        if (keyval >= 0xffe1 and keyval <= 0xffee) return 0; // Shift, Control, Alt, Meta, Super, Caps Lock...
        if (state.control_mask or state.alt_mask) return 0;
        const k = copymode.keyOf(keyval) orelse return 1;
        switch (self.copy.key(&self.term, k)) {
            .stay => {},
            .copy => {
                self.copySelection();
                self.endCopyMode();
            },
            .leave => self.endCopyMode(),
        }
        self.needs_full_repaint = true;
        self.scheduleRefresh();
        self.area.as(gtk.Widget).queueDraw();
        return 1;
    }

    /// Starts copy mode at the program's cursor (when it is in view), else at the bottom left.
    pub fn startCopyMode(self: *TerminalView) void {
        if (self.look != null or self.copy.active) return;
        self.copy.start(&self.term, if (self.render.cursor.viewport) |pos| .{ .x = pos.x, .y = pos.y } else null);
        self.needs_full_repaint = true;
        self.scheduleRefresh();
        self.area.as(gtk.Widget).queueDraw();
    }

    pub fn endCopyMode(self: *TerminalView) void {
        if (!self.copy.active) return;
        self.copy.end(&self.term);
        self.needs_full_repaint = true;
        self.scheduleRefresh();
        self.area.as(gtk.Widget).queueDraw();
    }

    fn drawCopyCursor(self: *TerminalView, cr: *cairo.Context) void {
        const color = self.render.colors.palette[11];
        cr.setSourceRgba(@as(f64, @floatFromInt(color.r)) / 255.0, @as(f64, @floatFromInt(color.g)) / 255.0, @as(f64, @floatFromInt(color.b)) / 255.0, 0.7);
        cr.rectangle(self.padX() + @as(f64, @floatFromInt(self.copy.x)) * self.cell_w, self.padY() + @as(f64, @floatFromInt(self.copy.y)) * self.cell_h, self.cell_w, self.cell_h);
        cr.fill();
    }

    /// The keys of dkconsole mode: its commands, help, copy mode and bindings.
    fn onLookKey(_: *gtk.EventControllerKey, keyval: c_uint, keycode: c_uint, state: gdk.ModifierType, self: *TerminalView) callconv(.c) c_int {
        const l = self.look orelse return 0;
        // GTK counts keys from 8 above the kernel's codes.
        if (keycode < 8 or keycode - 8 >= self.look_keys.capacity()) return 0;
        const code: u16 = @intCast(keycode - 8);
        const action = l.vtable.key(l.context, &self.term, &self.render, .{
            .code = code,
            .unshifted = @intCast(gdk.keyvalToUnicode(gdk.keyvalToLower(keyval))),
            .ctrl = state.control_mask,
            .shift = state.shift_mask,
            .alt = state.alt_mask,
            .super = state.super_mask,
        });
        switch (action) {
            .pass => return 0,
            .done => {},
            .copy => self.copySelection(),
            .copy_and_leave => {
                self.copySelection();
                l.vtable.endCopy(l.context, &self.term);
            },
            .paste => self.pasteClipboard(false, "the paste key"),
            .scroll => |to| {
                const page: isize = @as(isize, self.rows) - 1;
                self.term.scrollViewport(switch (to) {
                    .up => .{ .delta = -page },
                    .down => .{ .delta = page },
                    .top => .top,
                    .bottom => .bottom,
                });
            },
            .type_line => |text| {
                self.scrollToBottom();
                self.typeText(text);
                self.typeText("\r");
            },
        }
        self.look_keys.set(code);
        self.needs_full_repaint = true;
        self.scheduleRefresh();
        return 1;
    }

    fn onLookKeyReleased(_: *gtk.EventControllerKey, _: c_uint, keycode: c_uint, _: gdk.ModifierType, self: *TerminalView) callconv(.c) void {
        if (keycode >= 8 and keycode - 8 < self.look_keys.capacity()) self.look_keys.unset(keycode - 8);
    }

    fn onLookTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        const l = self.look orelse return 1;
        if (l.vtable.tick(l.context)) {
            self.needs_full_repaint = true;
            self.scheduleRefresh();
        }
        return 1;
    }

    /// Scrolls to where a pointer on the look's scroll bar asks. False off it.
    fn dragLookScrollbar(self: *TerminalView, x: f64, y: f64, held: bool) bool {
        const l = self.look orelse return false;
        const scale: f64 = @floatFromInt(self.look_scale);
        const row = l.vtable.scrollbarLine(l.context, &self.render, @intFromFloat(std.math.clamp(x * scale, -1e6, 1e6)), @intFromFloat(std.math.clamp(y * scale, -1e6, 1e6)), self.lookHistory(), held) orelse return false;
        self.term.screens.active.scroll(.{ .row = row });
        self.needs_full_repaint = true;
        self.scheduleRefresh();
        return true;
    }

    fn onKeyReleased(_: *gtk.EventControllerKey, keyval: c_uint, keycode: c_uint, state: gdk.ModifierType, self: *TerminalView) callconv(.c) void {
        if (self.read_only) return;
        if (keycode >= 8 and keycode - 8 < self.look_keys.capacity() and self.look_keys.isSet(keycode - 8)) return;
        _ = self.sendKey(.release, keyval, keycode, state);
    }

    fn sendKey(self: *TerminalView, action: vt.input.KeyAction, keyval: c_uint, keycode: c_uint, state: gdk.ModifierType) bool {
        var text_buf: [8]u8 = undefined;
        var text: []const u8 = "";
        const cp = gdk.keyvalToUnicode(keyval);
        if (cp >= 0x20 and cp != 0x7f) {
            const n = std.unicode.utf8Encode(@intCast(cp), &text_buf) catch 0;
            text = text_buf[0..n];
        }
        const mods = modsOf(state);
        var event: vt.input.KeyEvent = .{
            .action = action,
            .key = keyFor(keycode, keyval),
            .mods = mods,
            .utf8 = if (action == .release) "" else text,
            .unshifted_codepoint = @intCast(gdk.keyvalToUnicode(gdk.keyvalToLower(keyval))),
        };
        if (text.len > 0 and mods.shift) event.consumed_mods = .{ .shift = true };

        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const opts = vt.input.KeyEncodeOptions.fromTerminal(&self.term);
        vt.input.encodeKey(&w, event, opts) catch return false;
        const out = w.buffered();
        if (out.len == 0) return false;
        self.pty.send(out);
        return true;
    }

    /// Terminal-level shortcuts (SPEC.md 6.3). Plain Ctrl+letters belong to
    /// the program running in the terminal, so these use Ctrl+Shift.
    fn handleShortcut(self: *TerminalView, keyval: c_uint, state: gdk.ModifierType) bool {
        if (self.keys_in_window) return false;
        const ctrl_shift = state.control_mask and state.shift_mask and !state.alt_mask;
        if (ctrl_shift) {
            switch (gdk.keyvalToLower(keyval)) {
                gdk.KEY_c => {
                    self.copySelection();
                    return true;
                },
                gdk.KEY_v => {
                    self.pasteClipboard(false, "Ctrl+Shift+V");
                    return true;
                },
                gdk.KEY_space => {
                    self.startCopyMode();
                    return true;
                },
                // Jump between shell prompts (needs shell integration).
                gdk.KEY_Up, gdk.KEY_Down => {
                    self.jumpPrompt(if (keyval == gdk.KEY_Up) -1 else 1);
                    return true;
                },
                else => {},
            }
        }
        if (state.shift_mask and !state.control_mask and !state.alt_mask) {
            switch (keyval) {
                gdk.KEY_Page_Up => {
                    self.scrollPage(-1);
                    return true;
                },
                gdk.KEY_Page_Down => {
                    self.scrollPage(1);
                    return true;
                },
                gdk.KEY_Insert => {
                    self.pasteClipboard(true, "Shift+Insert");
                    return true;
                },
                else => {},
            }
        }
        return false;
    }

    /// To the previous (-1) or next (1) shell prompt; needs shell integration.
    pub fn jumpPrompt(self: *TerminalView, delta: isize) void {
        self.term.scrollViewport(.{ .delta_prompt = delta });
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    /// A page up (-1) or down (1), keeping a line of overlap.
    pub fn scrollPage(self: *TerminalView, direction: isize) void {
        self.term.scrollViewport(.{ .delta = direction * (@as(isize, self.rows) - 1) });
        self.scheduleRefresh();
    }

    fn scrollToBottom(self: *TerminalView) void {
        self.term.scrollViewport(.bottom);
    }

    // ---- clipboard -------------------------------------------------------------

    pub fn copySelection(self: *TerminalView) void {
        const screen = self.term.screens.active;
        const selection = screen.selection orelse return;
        const text = screen.selectionString(self.allocator, .{ .sel = selection }) catch return;
        defer self.allocator.free(text);
        self.area.as(gtk.Widget).getClipboard().setText(text);
    }

    pub fn pasteClipboard(self: *TerminalView, primary: bool, by: []const u8) void {
        std.log.info("paste from the {s} asked for by {s}", .{ if (primary) "primary selection" else "clipboard", by });
        const clipboard = if (primary) self.area.as(gtk.Widget).getPrimaryClipboard() else self.area.as(gtk.Widget).getClipboard();
        // The clipboard's owner decides when it answers, and the pane may be gone
        // by then (its program exits). The reference keeps the view in memory.
        _ = self.area.as(gobject.Object).ref();
        clipboard.readTextAsync(null, onPasteText, self);
    }

    fn onPasteText(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        const clipboard: *gdk.Clipboard = @ptrCast(@alignCast(source.?));
        // Last, after everything below: this may free the view.
        const area = self.area;
        defer area.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        const which: []const u8 = if (self.clipIndex(clipboard) == 1) "primary selection" else "clipboard";
        const text = clipboard.readTextFinish(result, &err) orelse {
            // Nothing is pasted, so the user sees nothing: the log is the only place that says why.
            if (err) |e| {
                std.log.warn("paste from the {s} failed: {s}", .{ which, std.mem.span(e.f_message orelse "no reason given") });
                e.free();
            } else std.log.warn("paste from the {s}: it holds no text", .{which});
            return;
        };
        defer {
            std.crypto.secureZero(u8, std.mem.span(text));
            glib.free(text);
        }
        if (self.dead) return;
        // Where a paste came from, for telling the clipboard from the highlighted text.
        std.log.info("paste from the {s}: {d} bytes", .{ which, std.mem.span(text).len });
        self.paste(std.mem.span(text));
    }

    /// Types `bytes` into the program as if the user had (no paste markers).
    pub fn typeText(self: *TerminalView, bytes: []const u8) void {
        if (self.read_only) return;
        self.pty.send(bytes);
    }

    /// Pastes `text`, asking first when it would run commands by itself
    /// (several lines without bracketed paste, sudo, or control characters).
    pub fn paste(self: *TerminalView, text: []const u8) void {
        if (self.read_only) return;
        const bracketed = self.term.modes.get(.bracketed_paste);
        if (self.paste_warning) if (safety.risk(text, bracketed)) |why| {
            // One question at a time: a second text must not take the place
            // of the one the answer is about.
            if (self.pending_paste != null) return;
            self.pending_paste = self.allocator.dupe(u8, text) catch return;
            var shown_buf: [240]u8 = undefined;
            var buf: [600]u8 = undefined;
            const detail = std.fmt.bufPrintSentinel(&buf, "{s} Paste it anyway?\n\n{s}", .{ why, preview(&shown_buf, text) }, 0) catch "";
            _ = self.area.as(gobject.Object).ref();
            common.dialogs.choose(self.rootWindow(), common.tr("This paste may run commands"), detail, &.{ common.tr("Cancel"), common.tr("Paste") }, 0, TerminalView, onPasteAnswer, self);
            return;
        };
        self.pasteNow(text);
    }

    fn onPasteAnswer(self: *TerminalView, choice: c_int) void {
        // Held since the question was put; releasing it may free the view.
        const area = self.area;
        defer area.as(gobject.Object).unref();
        const text = self.pending_paste orelse return;
        self.pending_paste = null;
        defer {
            std.crypto.secureZero(u8, text);
            self.allocator.free(text);
        }
        if (self.dead) return;
        if (choice == 1) self.pasteNow(text);
        self.grabFocus();
    }

    fn rootWindow(self: *TerminalView) ?*gtk.Window {
        const root = self.area.as(gtk.Widget).getRoot() orelse return null;
        return @ptrCast(@alignCast(root));
    }

    fn pasteNow(self: *TerminalView, text: []const u8) void {
        const full = self.allocator.dupe(u8, text) catch return;
        // A password pasted from a manager must not stay in freed memory.
        defer {
            std.crypto.secureZero(u8, full);
            self.allocator.free(full);
        }
        // Windows line ends (a web page, a document) become plain ones: each line end is one Enter, not two.
        var kept: usize = 0;
        var i: usize = 0;
        while (i < full.len) : (i += 1) {
            if (full[i] == '\r' and i + 1 < full.len and full[i + 1] == '\n') continue;
            full[kept] = full[i];
            kept += 1;
        }
        const copy = full[0..kept];
        const opts = vt.input.PasteOptions.fromTerminal(&self.term);
        const parts = vt.input.encodePaste(copy, opts);
        var total: usize = 0;
        for (parts) |part| total += part.len;
        // All or nothing: a paste cut in the middle would still end with its closing marker.
        if (!self.pty.canQueue(total)) {
            common.notify.send(common.tr("Paste too large"), common.tr("The text is larger than the terminal can pass on at once, so nothing was pasted."), "utilities-terminal");
            return;
        }
        for (parts) |part| if (part.len > 0) self.pty.send(part);
        self.scrollToBottom();
    }

    // ---- mouse -----------------------------------------------------------------

    fn cellAt(self: *const TerminalView, x: f64, y: f64) struct { col: u16, row: u16 } {
        const col = @max(0, @min(@as(f64, @floatFromInt(self.cols - 1)), @floor((x - self.padX()) / self.cell_w)));
        const row = @max(0, @min(@as(f64, @floatFromInt(self.rows - 1)), @floor((y - self.padY()) / self.cell_h)));
        return .{ .col = @intFromFloat(col), .row = @intFromFloat(row) };
    }

    fn mouseTracking(self: *const TerminalView) bool {
        return self.term.flags.mouse_event != .none;
    }

    fn sendMouse(self: *TerminalView, action: vt.input.MouseAction, button: ?vt.input.MouseButton, x: f64, y: f64, state: gdk.ModifierType) void {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const grid: MouseGrid = .{ .width = self.surface_w, .height = self.surface_h, .cell_w = self.cell_w, .cell_h = self.cell_h, .pad_x = self.padX(), .pad_y = self.padY() };
        const size = grid.size();
        var opts = vt.input.MouseEncodeOptions.fromTerminal(&self.term, size);
        opts.any_button_pressed = self.selecting;
        vt.input.encodeMouse(&w, .{
            .action = action,
            .button = button,
            .mods = modsOf(state),
            .pos = .{ .x = @floatCast(grid.x(x)), .y = @floatCast(grid.y(y)) },
        }, opts) catch return;
        self.pty.send(w.buffered());
    }

    fn onPressed(gesture: *gtk.GestureClick, n_press: c_int, x: f64, y: f64, self: *TerminalView) callconv(.c) void {
        _ = self.area.as(gtk.Widget).grabFocus();
        self.endCopyMode();
        const button = gesture.as(gtk.GestureSingle).getCurrentButton();
        const state = gesture.as(gtk.EventController).getCurrentEventState();

        if (button == 1 and self.dragLookScrollbar(x, y, false)) {
            self.bar_dragging = true;
            return;
        }
        // Ctrl+click opens a link: one a program marked (OSC 8), or an
        // address in the text.
        if (button == 1 and state.control_mask) {
            if (self.linkAt(x, y)) |uri| {
                defer self.allocator.free(uri);
                const cell = self.cellAt(x, y);
                self.followLink(uri, cell.col, cell.row);
                return;
            }
        }
        // The right-click menu, unless the program wants the right button.
        if (button == 3 and (!self.mouseTracking() or state.shift_mask)) {
            self.showMenu(x, y);
            return;
        }
        // Shift forces selection even when the program tracks the mouse.
        if (self.mouseTracking() and !state.shift_mask) {
            if (self.read_only) return;
            self.gesture.reset(&self.term);
            self.selecting = true;
            // The program may paste by itself on these, from wherever it likes: the log must show the click went to it.
            if (button == 2 or button == 3) std.log.info("{s} click passed to the program in the terminal", .{if (button == 2) "middle" else "right"});
            self.sendMouse(.press, mouseButton(button), x, y, state);
            return;
        }
        if (button == 2) {
            self.pasteClipboard(true, "a middle click");
            return;
        }
        if (button != 1) return;

        const cell = self.cellAt(x, y);
        const screen = self.term.screens.active;
        const pin = screen.pages.pin(.{ .viewport = .{ .x = cell.col, .y = cell.row } }) orelse return;
        // For a selection that starts in the wrong place: where the pointer was, and which cell that is. Never
        // the text: a click is how a password gets copied, and logs get attached to bug reports.
        if (n_press == 1) {
            std.log.info("click at {d:.1},{d:.1}: column {d}, row {d} (cell {d:.2} x {d:.1} px, padding {d:.1} px, {d} columns, widget {d} px wide)", .{
                x, y, cell.col, cell.row, self.cell_w, self.cell_h, self.padX(), self.cols, self.area.as(gtk.Widget).getWidth(),
            });
        }
        self.selecting = true;
        // The gesture counts the presses itself (a double click is a word, a triple click a line) and
        // returns nothing for a single one: that clears the old selection.
        const picked = self.gesture.press(&self.term, .{
            .time = .{ .nanoseconds = @as(i96, glib.getMonotonicTime()) * std.time.ns_per_us },
            .pin = pin,
            .xpos = x,
            .ypos = y,
            .max_distance = self.cell_w,
            .repeat_interval = click_repeat_ns,
            .word_boundary_codepoints = &word_boundaries,
        }) catch null;
        if (picked) |sel| screen.select(sel) catch {} else screen.clearSelection();
        self.scheduleRefresh();
    }

    fn dragGeometry(self: *const TerminalView) vt.SelectionGesture.Drag.Geometry {
        return .{
            .columns = self.cols,
            .cell_width = @intFromFloat(@max(1, self.cell_w)),
            .padding_left = @intFromFloat(@max(0, self.padX())),
            .screen_height = @intCast(@max(1, self.surface_h)),
        };
    }

    /// Keeps the autoscroll timer running while a drag is above or below the view, and only then.
    fn updateAutoscroll(self: *TerminalView) void {
        if (self.gesture.left_drag_autoscroll == .none) return self.stopAutoscroll();
        if (self.autoscroll_source == 0) self.autoscroll_source = glib.timeoutAdd(20, onAutoscroll, self);
    }

    fn stopAutoscroll(self: *TerminalView) void {
        if (self.autoscroll_source != 0) _ = glib.Source.remove(self.autoscroll_source);
        self.autoscroll_source = 0;
    }

    fn onAutoscroll(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        if (self.dead or !self.selecting or self.gesture.left_drag_autoscroll == .none) {
            self.autoscroll_source = 0;
            return 0;
        }
        const cell = self.cellAt(self.pointer_x, self.pointer_y);
        if (self.gesture.autoscrollTick(&self.term, .{
            .viewport = .{ .x = cell.col, .y = cell.row },
            .xpos = self.pointer_x,
            .ypos = self.pointer_y,
            .rectangle = false,
            .word_boundary_codepoints = &word_boundaries,
            .geometry = self.dragGeometry(),
        })) |sel| self.term.screens.active.select(sel) catch {};
        self.scheduleRefresh();
        return 1;
    }

    fn onReleased(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *TerminalView) callconv(.c) void {
        const button = gesture.as(gtk.GestureSingle).getCurrentButton();
        const state = gesture.as(gtk.EventController).getCurrentEventState();
        if (self.bar_dragging) {
            self.bar_dragging = false;
            return;
        }
        const was_tracking = self.selecting and self.mouseTracking() and !state.shift_mask;
        const was_selecting = self.selecting;
        self.selecting = false;
        self.stopAutoscroll();
        if (was_selecting and !was_tracking and button == 1) {
            const cell = self.cellAt(x, y);
            const at = self.term.screens.active.pages.pin(.{ .viewport = .{ .x = cell.col, .y = cell.row } });
            self.gesture.release(&self.term, .{ .pin = at });
        }
        if (was_tracking) {
            self.sendMouse(.release, mouseButton(button), x, y, state);
            return;
        }
        // Selecting text copies it to the primary selection, like other terminals. Only the left button that
        // began a selection does: a middle-click paste must not put the old highlight over what was copied.
        if (!copiesOnRelease(button, was_selecting)) return;
        const screen = self.term.screens.active;
        if (screen.selection) |selection| {
            const text = screen.selectionString(self.allocator, .{ .sel = selection }) catch return;
            defer self.allocator.free(text);
            std.log.info("selected {d} bytes at release (pointer {d:.1},{d:.1})", .{ text.len, x, y });
            // A click that selected nothing must not take the selections over with empty text.
            if (text.len == 0) return;
            self.area.as(gtk.Widget).getPrimaryClipboard().setText(text);
            // Like Windows Terminal's "copy on select": also the regular clipboard.
            if (self.profile.copy_on_select) self.area.as(gtk.Widget).getClipboard().setText(text);
        }
    }

    fn onMotion(ctrl: *gtk.EventControllerMotion, x: f64, y: f64, self: *TerminalView) callconv(.c) void {
        const state = ctrl.as(gtk.EventController).getCurrentEventState();
        self.pointer_x = x;
        self.pointer_y = y;
        if (self.bar_dragging) {
            // A release lost to another window must not leave the bar held.
            if (state.button1_mask) _ = self.dragLookScrollbar(x, y, true) else self.bar_dragging = false;
            return;
        }
        if (!self.selecting) self.updateHover(x, y);
        if (self.mouseTracking() and !state.shift_mask) {
            if (self.term.flags.mouse_event == .any or (self.term.flags.mouse_event == .button and self.selecting))
                self.sendMouse(.motion, heldButton(state), x, y, state);
            return;
        }
        if (!self.selecting) return;
        const cell = self.cellAt(x, y);
        const screen = self.term.screens.active;
        const pin = screen.pages.pin(.{ .viewport = .{ .x = cell.col, .y = cell.row } }) orelse return;
        if (self.gesture.drag(&self.term, .{
            .pin = pin,
            .xpos = x,
            .ypos = y,
            .rectangle = state.alt_mask,
            .word_boundary_codepoints = &word_boundaries,
            .geometry = self.dragGeometry(),
        })) |sel| screen.select(sel) catch return;
        self.updateAutoscroll();
        self.scheduleRefresh();
    }

    fn onScroll(ctrl: *gtk.EventControllerScroll, _: f64, dy: f64, self: *TerminalView) callconv(.c) c_int {
        const state = ctrl.as(gtk.EventController).getCurrentEventState();
        if (self.mouseTracking() and !state.shift_mask) {
            // One wheel click per whole notch, where the pointer is (a touchpad sends many small deltas).
            const steps = wheelSteps(&self.wheel_accum, dy);
            var n: usize = @min(@abs(steps), 10);
            while (n > 0) : (n -= 1) self.sendMouse(.press, if (steps < 0) .four else .five, self.pointer_x, self.pointer_y, state);
            return 1;
        }
        self.scroll_accum += dy * 3;
        // A full-screen program that does not track the mouse (less, man, vim) gets arrow keys.
        if (self.term.screens.active_key == .alternate and self.term.modes.get(.mouse_alternate_scroll)) {
            const keys: isize = @intFromFloat(@trunc(std.math.clamp(self.scroll_accum, -30, 30)));
            self.scroll_accum -= @floatFromInt(keys);
            var buf: [96]u8 = undefined;
            if (keys != 0 and !self.read_only) self.pty.send(altScrollKeys(&buf, self.term.modes.get(.cursor_keys), keys));
            return 1;
        }
        const lines: isize = @intFromFloat(self.scroll_accum);
        if (lines != 0) {
            self.scroll_accum -= @floatFromInt(lines);
            self.term.scrollViewport(.{ .delta = lines });
            self.scheduleRefresh();
        }
        return 1;
    }

    /// The button a motion report names: without one, a program sees a drag as a bare hover.
    fn heldButton(state: gdk.ModifierType) ?vt.input.MouseButton {
        if (state.button1_mask) return .left;
        if (state.button2_mask) return .middle;
        if (state.button3_mask) return .right;
        return null;
    }

    fn mouseButton(button: c_uint) ?vt.input.MouseButton {
        return switch (button) {
            1 => .left,
            2 => .middle,
            3 => .right,
            else => null,
        };
    }

    /// The link under a point: an OSC 8 hyperlink, or an address in the
    /// text. Owned by the caller.
    fn linkAt(self: *TerminalView, x: f64, y: f64) ?[:0]u8 {
        const cell = self.cellAt(x, y);
        if (self.osc8At(cell.col, cell.row)) |uri| return uri;
        const found = self.urlAt(cell.col, cell.row) orelse return null;
        return found.uri;
    }

    fn osc8At(self: *TerminalView, col: u16, row: u16) ?[:0]u8 {
        const screen = self.term.screens.active;
        const pin = screen.pages.pin(.{ .viewport = .{ .x = col, .y = row } }) orelse return null;
        const page = pin.node.page();
        const raw = pin.rowAndCell().cell;
        const link_id = page.lookupHyperlink(raw) orelse return null;
        const entry = page.hyperlink_set.get(page.memory, link_id);
        return self.allocator.dupeSentinel(u8, entry.uri.slice(page.memory), 0) catch null;
    }

    const UrlHit = struct { uri: [:0]u8, x0: u16, x1: u16 };

    /// A plain address in the text of view row `row` covering column `col`.
    fn urlAt(self: *TerminalView, col: u16, row: u16) ?UrlHit {
        const screen = self.term.screens.active;
        var line: [1024]u8 = undefined;
        var cols: [1024]u16 = undefined;
        var len: usize = 0;
        var x: u16 = 0;
        var at: ?usize = null;
        // The row is found once; its cells are then reached by column.
        var pin = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = row } }) orelse return null;
        while (x < self.cols) : (x += 1) {
            pin.x = x;
            const c = pin.rowAndCell().cell;
            if (c.wide == .spacer_tail) continue;
            const cp: u21 = if (c.content_tag == .codepoint or c.content_tag == .codepoint_grapheme) c.content.codepoint.data else 0;
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(if (cp == 0) ' ' else cp, &enc) catch 1;
            if (len + n > line.len) break;
            if (x == col) at = len;
            @memcpy(line[len..][0..n], enc[0..n]);
            for (0..n) |i| cols[len + i] = x;
            len += n;
        }
        const byte = at orelse return null;
        const span = urls.at(line[0..len], byte) orelse return null;
        var buf: [1100]u8 = undefined;
        const text = urls.openable(&buf, line[span.start..span.end]);
        return .{
            .uri = self.allocator.dupeSentinel(u8, text, 0) catch return null,
            .x0 = cols[span.start],
            .x1 = cols[span.end - 1],
        };
    }

    /// Underlines the address under the mouse and shows a hand pointer.
    fn updateHover(self: *TerminalView, x: f64, y: f64) void {
        const cell = self.cellAt(x, y);
        // The same cell and the same text as last time: the answer is the same.
        if (self.hover_cell) |h| if (h.col == cell.col and h.row == cell.row) return;
        self.hover_cell = .{ .col = cell.col, .row = cell.row };
        var next: @TypeOf(self.hover) = null;
        if (self.osc8At(cell.col, cell.row)) |uri| {
            defer self.allocator.free(uri);
            // Where it really goes, which its text need not say.
            if (std.unicode.utf8ValidateSlice(uri)) self.area.as(gtk.Widget).setTooltipText(uri);
            next = .{ .row = cell.row, .x0 = cell.col, .x1 = cell.col };
        } else if (self.urlAt(cell.col, cell.row)) |hit| {
            self.allocator.free(hit.uri);
            // Not the target of a link the pointer has just left.
            self.area.as(gtk.Widget).setTooltipText(null);
            next = .{ .row = cell.row, .x0 = hit.x0, .x1 = hit.x1 };
        }
        if (std.meta.eql(next, self.hover)) return;
        if (next == null) self.area.as(gtk.Widget).setTooltipText(null);
        self.hover = next;
        self.area.as(gtk.Widget).setCursorFromName(if (next != null) "pointer" else "text");
        self.area.as(gtk.Widget).queueDraw();
    }

    /// A web or mail address that reads as what it opens goes at once.
    /// Anything else is shown first: a program can write one address on the
    /// screen and link it to another, or to a file or some program's own kind
    /// of address.
    fn followLink(self: *TerminalView, uri: [:0]const u8, col: u16, row: u16) void {
        if (ordinaryScheme(uri)) {
            if (self.urlAt(col, row)) |hit| {
                defer self.allocator.free(hit.uri);
                // An address that runs to the last column may go on in the next row (the screen wraps it, and
                // only one row is read): it is not taken for the whole address without asking.
                if (std.mem.eql(u8, hit.uri, uri) and hit.x1 + 1 < self.cols) return self.openUri(uri);
            }
        }
        if (self.pending_link != null) return;
        self.pending_link = self.allocator.dupeSentinel(u8, uri, 0) catch return;
        var buf: [700]u8 = undefined;
        var shown_end = @min(uri.len, 600);
        while (shown_end > 0 and shown_end < uri.len and uri[shown_end] & 0xc0 == 0x80) shown_end -= 1;
        const shown = uri[0..shown_end];
        const detail = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ if (std.unicode.utf8ValidateSlice(shown)) shown else "(an address that is not text)", if (shown.len < uri.len) "\u{2026}" else "" }, 0) catch "";
        _ = self.area.as(gobject.Object).ref();
        common.dialogs.choose(self.rootWindow(), common.tr("Open this link?"), detail, &.{ common.tr("Cancel"), common.tr("Open") }, 0, TerminalView, onLinkAnswer, self);
    }

    fn onLinkAnswer(self: *TerminalView, choice: c_int) void {
        // Held since the question was put; releasing it may free the view.
        const area = self.area;
        defer area.as(gobject.Object).unref();
        const uri = self.pending_link orelse return;
        self.pending_link = null;
        defer self.allocator.free(uri);
        if (self.dead) return;
        if (choice == 1) self.openUri(uri);
        self.grabFocus();
    }

    fn openUri(self: *TerminalView, uri: [:0]const u8) void {
        var err: ?*glib.Error = null;
        const hush = common.appinfo.Hush.begin();
        const started = gio.AppInfo.launchDefaultForUri(uri, null, &err);
        hush.end();
        if (started == 0) {
            const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
            common.dialogs.showError(self.rootWindow(), common.tr("Cannot open this link"), std.mem.span(message));
            if (err) |e| e.free();
        }
    }

    // ---- the right-click menu ----------------------------------------------------

    fn showMenu(self: *TerminalView, x: f64, y: f64) void {
        if (self.menu_link) |l| self.allocator.free(l);
        self.menu_link = self.linkAt(x, y);
        const cell = self.cellAt(x, y);
        self.menu_cell = .{ cell.col, cell.row };
        const has_sel = self.term.screens.active.selection != null;
        const tr = common.tr;
        var items: [16]common.contextmenu.Item = undefined;
        var n: usize = 0;
        const add = struct {
            fn f(list: []common.contextmenu.Item, count: *usize, label: [:0]const u8, item: MenuItem, enabled: bool) void {
                list[count.*] = .{ .label = label, .id = @backingInt(item), .enabled = enabled };
                count.* += 1;
            }
        }.f;
        if (self.menu_link != null) {
            add(&items, &n, tr("Open Link"), .open_link, true);
            add(&items, &n, tr("Copy Link Address"), .copy_link, true);
        }
        add(&items, &n, tr("Copy"), .copy, has_sel);
        add(&items, &n, tr("Copy as HTML"), .copy_html, has_sel);
        add(&items, &n, tr("Paste"), .paste, !self.read_only);
        add(&items, &n, tr("Select All"), .select_all, true);
        const windowed = self.callbacks.menu != null;
        if (windowed) add(&items, &n, tr("Find\u{2026}"), .find, true);
        if (windowed) add(&items, &n, tr("Split Left/Right"), .split_right, true);
        if (windowed) add(&items, &n, tr("Split Top/Bottom"), .split_down, true);
        add(&items, &n, if (self.read_only) tr("Allow Typing") else tr("Read-Only"), .read_only, true);
        if (windowed) add(&items, &n, tr("Save Output As\u{2026}"), .save_output, true);
        add(&items, &n, tr("Clear Scrollback"), .clear, true);
        add(&items, &n, tr("Reset"), .reset, true);
        if (windowed) add(&items, &n, tr("Close Pane"), .close_pane, true);
        common.contextmenu.show(self.area.as(gtk.Widget), x, y, items[0..n], TerminalView, onMenuChosen, self);
    }

    fn onMenuChosen(self: *TerminalView, id: usize) void {
        const item: MenuItem = @fromBackingInt(@intCast(id));
        switch (item) {
            .copy => self.copySelection(),
            .copy_html => self.copySelectionHtml(),
            .paste => self.pasteClipboard(false, "the right-click menu"),
            .open_link => if (self.menu_link) |l| self.followLink(l, self.menu_cell[0], self.menu_cell[1]),
            .copy_link => if (self.menu_link) |l| self.area.as(gtk.Widget).getClipboard().setText(l),
            .select_all => self.selectAll(),
            .clear => self.clearScrollback(),
            .reset => self.reset(),
            .read_only => self.setReadOnly(!self.read_only),
            .find => self.forward("find"),
            .save_output => self.forward("save-output"),
            .split_right => self.forward("split-right"),
            .split_down => self.forward("split-down"),
            .close_pane => self.forward("close-pane"),
        }
    }

    fn forward(self: *TerminalView, action: []const u8) void {
        if (self.callbacks.menu) |f| f(self.callbacks.data, self, action);
    }

    pub fn setReadOnly(self: *TerminalView, on: bool) void {
        self.read_only = on;
        self.area.as(gtk.Widget).queueDraw();
    }

    pub fn selectAll(self: *TerminalView) void {
        const screen = self.term.screens.active;
        const sel = screen.selectAll() orelse return;
        screen.select(sel) catch return;
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    /// Forgets the lines above the screen.
    pub fn clearScrollback(self: *TerminalView) void {
        self.term.eraseDisplay(.scrollback, false);
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    /// Puts the terminal back as it started (colours, modes, the screen),
    /// for when a program left it in a strange state.
    pub fn reset(self: *TerminalView) void {
        self.term.fullReset();
        self.gesture.reset(&self.term);
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    // ---- saving and copying with colours ---------------------------------------

    /// The whole scrollback and screen as plain text or as an HTML page.
    pub fn outputText(self: *TerminalView, html: bool) ![]u8 {
        const screen = self.term.screens.active;
        const tl = screen.pages.getTopLeft(.screen);
        const br = screen.pages.getBottomRight(.screen) orelse return self.allocator.dupe(u8, "");
        return self.formatRange(vt.Selection.init(tl, br, false), html, true);
    }

    fn formatRange(self: *TerminalView, sel: vt.Selection, html: bool, page: bool) ![]u8 {
        const screen = self.term.screens.active;
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        const palette = self.render.colors.palette;
        var f: vt.formatter.ScreenFormatter = .init(screen, .{
            .emit = if (html) .html else .plain,
            .unwrap = true,
            .trim = true,
            .background = self.render.colors.background,
            .foreground = self.render.colors.foreground,
            .palette = &palette,
        });
        f.content = .{ .selection = sel };
        if (html) f.extra = .styles;
        const w = &out.writer;
        if (html and page) try w.writeAll("<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>Terminal output</title></head><body>\n");
        try f.format(w);
        if (html and page) try w.writeAll("\n</body></html>\n");
        return out.toOwnedSlice();
    }

    /// Copies the selection with its colours (as HTML, with plain text too).
    pub fn copySelectionHtml(self: *TerminalView) void {
        const screen = self.term.screens.active;
        const sel = screen.selection orelse return;
        const html = self.formatRange(sel, true, false) catch return;
        defer self.allocator.free(html);
        const text = screen.selectionString(self.allocator, .{ .sel = sel }) catch return;
        defer self.allocator.free(text);
        const html_bytes = glib.Bytes.new(html.ptr, html.len);
        defer html_bytes.unref();
        const text_bytes = glib.Bytes.new(text.ptr, text.len);
        defer text_bytes.unref();
        var providers = [_]*gdk.ContentProvider{
            gdk.ContentProvider.newForBytes("text/html", html_bytes),
            gdk.ContentProvider.newForBytes("text/plain;charset=utf-8", text_bytes),
        };
        const both = gdk.ContentProvider.newUnion(&providers, providers.len);
        defer both.as(gobject.Object).unref();
        _ = self.area.as(gtk.Widget).getClipboard().setContent(both);
    }

    // ---- drops -----------------------------------------------------------------

    /// What a drag over the terminal can be dropped as, for a program that registered for drops.
    fn dragMimes(drop: *gtk.DropTarget, buf: *[2][]const u8) [][]const u8 {
        var n: usize = 0;
        if (drop.getFormats()) |formats| {
            if (formats.containGtype(gdk.FileList.getGObjectType()) != 0) {
                buf[n] = "text/uri-list";
                n += 1;
            }
            if (formats.containGtype(gobject.ext.types.string) != 0) {
                buf[n] = "text/plain";
                n += 1;
            }
        }
        return buf[0..n];
    }

    fn dragEvent(self: *const TerminalView, x: f64, y: f64) vt.kitty.dnd.MoveEvent {
        const px = x - self.padX();
        const py = y - self.padY();
        return .{
            .cell_x = @intFromFloat(std.math.clamp(@floor(px / self.cell_w), 0, @as(f64, @floatFromInt(self.cols -| 1)))),
            .cell_y = @intFromFloat(std.math.clamp(@floor(py / self.cell_h), 0, @as(f64, @floatFromInt(self.rows -| 1)))),
            .pixel_x = @intFromFloat(std.math.clamp(px, -1e6, 1e6)),
            .pixel_y = @intFromFloat(std.math.clamp(py, -1e6, 1e6)),
            // Copy only: a move would make the source delete what was dragged.
            .operations = .{ .copy = true },
        };
    }

    fn onDragMove(drop: *gtk.DropTarget, x: f64, y: f64, self: *TerminalView) callconv(.c) gdk.DragAction {
        const state = self.term.kitty_dnd orelse return .{ .copy = true };
        if (self.read_only) return .{};
        var mimes: [2][]const u8 = undefined;
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        state.dragMove(self.allocator, &w, self.dragEvent(x, y), dragMimes(drop, &mimes)) catch return .{ .copy = true };
        if (w.buffered().len > 0) self.pty.send(w.buffered());
        // Until the program answers, show a copy; if it declined, no drop.
        return if ((state.clientAccepted() orelse .copy) == .none) .{} else .{ .copy = true };
    }

    fn onDragLeave(_: *gtk.DropTarget, self: *TerminalView) callconv(.c) void {
        const state = self.term.kitty_dnd orelse return;
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        state.dragLeave(self.allocator, &w) catch return;
        if (w.buffered().len > 0) self.pty.send(w.buffered());
    }

    /// A drop on a program that registered for them: it gets the data, not a paste.
    fn dropToProgram(self: *TerminalView, state: *vt.kitty.dnd.State, value: *gobject.Value, x: f64, y: f64) bool {
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(self.allocator);
        var item: vt.kitty.dnd.Item = undefined;
        if (value.f_g_type == gdk.FileList.getGObjectType()) {
            const list: *gdk.FileList = @ptrCast(@alignCast(value.getBoxed() orelse return false));
            var node: ?*glib.SList = list.getFiles();
            const head = node;
            defer if (head) |h| h.free();
            while (node) |n| : (node = n.f_next) {
                const f: *gio.File = @ptrCast(@alignCast(n.f_data orelse continue));
                const uri = f.getUri();
                defer glib.free(uri);
                data.appendSlice(self.allocator, std.mem.span(uri)) catch return false;
                data.appendSlice(self.allocator, "\r\n") catch return false;
            }
            item = .{ .mime = "text/uri-list", .data = data.items };
        } else {
            const text = value.getString() orelse return false;
            item = .{ .mime = "text/plain", .data = std.mem.span(text) };
        }
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        state.dragDrop(self.allocator, &w, self.dragEvent(x, y), &.{item}) catch return false;
        if (w.buffered().len > 0) self.pty.send(w.buffered());
        self.grabFocus();
        return true;
    }

    fn onDrop(_: *gtk.DropTarget, value: *gobject.Value, x: f64, y: f64, self: *TerminalView) callconv(.c) c_int {
        if (self.read_only) return 0;
        if (self.term.kitty_dnd) |state| return @intFromBool(self.dropToProgram(state, value, x, y));
        if (value.f_g_type == gdk.FileList.getGObjectType()) {
            const list: *gdk.FileList = @ptrCast(@alignCast(value.getBoxed() orelse return 0));
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            var node: ?*glib.SList = list.getFiles();
            const head = node;
            defer if (head) |h| h.free();
            while (node) |n| : (node = n.f_next) {
                const f: *gio.File = @ptrCast(@alignCast(n.f_data orelse continue));
                const path = f.getPath() orelse continue;
                defer glib.free(path);
                safety.shellQuote(self.allocator, &out, std.mem.span(path)) catch return 0;
                out.append(self.allocator, ' ') catch return 0;
            }
            if (out.items.len == 0) return 0;
            // Through the warning: a name may hold control characters, which
            // the line editor obeys whatever the quoting (R3-TRM-003).
            self.paste(out.items);
            self.grabFocus();
            return 1;
        }
        const text = value.getString() orelse return 0;
        self.paste(std.mem.span(text));
        self.grabFocus();
        return 1;
    }

    // ---- search ----------------------------------------------------------------

    /// Finds every match of `needle`; an empty needle ends the search.
    pub fn searchSet(self: *TerminalView, needle: []const u8, opts: finder_mod.Options) void {
        if (needle.len == 0) return self.searchClose();
        const same = if (self.search_needle) |n| std.mem.eql(u8, n, needle) and std.meta.eql(opts, self.search_opts) else false;
        if (!same) {
            if (self.search_needle) |n| self.allocator.free(n);
            self.search_needle = self.allocator.dupe(u8, needle) catch null;
            self.search_opts = opts;
            self.finder.current = null;
        }
        self.finder.run(self.allocator, self.term.screens.active, needle, opts) catch {};
        if (!same) _ = self.searchStep(true) else {
            self.needs_full_repaint = true;
            self.scheduleRefresh();
        }
    }

    /// Moves to the next (older) or previous (newer) match. Returns whether
    /// there was one.
    pub fn searchStep(self: *TerminalView, older: bool) bool {
        const m = self.finder.step(older) orelse {
            self.needs_full_repaint = true;
            self.scheduleRefresh();
            return false;
        };
        const screen = self.term.screens.active;
        const start = screen.pages.pin(.{ .screen = .{ .x = m.start_x, .y = m.start_y } }) orelse return false;
        const end = screen.pages.pin(.{ .screen = .{ .x = m.end_x, .y = m.end_y } }) orelse return false;
        screen.select(vt.Selection.init(start, end, false)) catch return false;
        // Keep the match a few lines below the top of the view.
        screen.scroll(.{ .pin = start });
        self.term.scrollViewport(.{ .delta = -@as(isize, @min(self.rows / 3, 5)) });
        self.needs_full_repaint = true;
        self.scheduleRefresh();
        return true;
    }

    /// "3 of 12", the matches and which one is selected (0 when none).
    pub fn searchCount(self: *const TerminalView) struct { current: usize, total: usize, error_text: ?[]const u8, truncated: bool } {
        return .{
            .truncated = self.finder.truncated,
            .current = if (self.finder.current) |c| self.finder.matches.items.len - c else 0,
            .total = self.finder.matches.items.len,
            .error_text = self.finder.errorText(),
        };
    }

    fn markSearchStale(self: *TerminalView) void {
        if (!self.dead and self.search_source == 0) self.search_source = glib.timeoutAdd(rescanDelay(self.search_ms), onSearchStale, self);
    }

    fn onSearchStale(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TerminalView = @ptrCast(@alignCast(data.?));
        self.search_source = 0;
        if (self.search_needle) |n| {
            const began = glib.getMonotonicTime();
            self.finder.run(self.allocator, self.term.screens.active, n, self.search_opts) catch {};
            self.search_ms = std.math.cast(u32, @divTrunc(glib.getMonotonicTime() - began, 1000)) orelse 0;
            self.needs_full_repaint = true;
            self.scheduleRefresh();
        }
        return 0;
    }

    pub fn searchClose(self: *TerminalView) void {
        if (self.search_needle) |n| self.allocator.free(n);
        self.search_needle = null;
        if (self.finder.matches.items.len > 0 or self.finder.current != null) {
            self.finder.clear();
            self.term.screens.active.clearSelection();
        }
        self.needs_full_repaint = true;
        self.scheduleRefresh();
    }

    pub fn grabFocus(self: *TerminalView) void {
        _ = self.area.as(gtk.Widget).grabFocus();
    }
};
