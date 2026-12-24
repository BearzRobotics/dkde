// SPDX-License-Identifier: GPL-2.0-or-later
//! The command palette, Go to Symbol and Compare: the commands that put a picker or a diff on screen. The logic
//! they use is in fuzzy.zig, outline.zig and diff.zig.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const diff = @import("diff.zig");
const outline = @import("outline.zig");
const quickpick = @import("quickpick.zig");
const source = @import("source.zig");
const textfile = @import("textfile.zig");
const extras = @import("extras.zig");
const Editor = @import("editor.zig").Editor;
const Doc = @import("doc.zig").Doc;

const tr = common.tr;

pub const PaletteEntry = struct {
    /// "Edit: Duplicate Line  (Ctrl+Shift+D)", owned.
    label: []u8,
    action: [:0]const u8,
};

fn stripMnemonic(gpa: std.mem.Allocator, label: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (label) |c| if (c != '_') try out.append(gpa, c);
    // "…" after a command means it asks for more; keep it.
    return out.toOwnedSlice(gpa);
}

/// A readable form of an accelerator such as "<Control><Shift>d" → "Ctrl+Shift+D".
pub fn accelLabel(buf: []u8, accel: []const u8) []const u8 {
    var n: usize = 0;
    var rest = accel;
    while (rest.len > 0 and rest[0] == '<') {
        const close = std.mem.indexOfScalar(u8, rest, '>') orelse break;
        const mod = rest[1..close];
        const word: []const u8 = if (std.mem.eql(u8, mod, "Control")) "Ctrl+" else if (std.mem.eql(u8, mod, "Shift")) "Shift+" else if (std.mem.eql(u8, mod, "Alt")) "Alt+" else if (std.mem.eql(u8, mod, "Super")) "Super+" else "";
        if (n + word.len <= buf.len) {
            @memcpy(buf[n .. n + word.len], word);
            n += word.len;
        }
        rest = rest[close + 1 ..];
    }
    const key = if (std.mem.eql(u8, rest, "slash")) "/" else if (std.mem.eql(u8, rest, "backslash")) "\\" else if (std.mem.eql(u8, rest, "grave")) "`" else if (std.mem.eql(u8, rest, "bracketleft")) "[" else if (std.mem.eql(u8, rest, "bracketright")) "]" else if (std.mem.eql(u8, rest, "plus")) "+" else if (std.mem.eql(u8, rest, "minus")) "-" else if (std.mem.eql(u8, rest, "semicolon")) ";" else rest;
    const take = @min(key.len, buf.len - n);
    @memcpy(buf[n .. n + take], key[0..take]);
    n += take;
    if (n >= 1 and key.len == 1 and std.ascii.isLower(buf[n - 1])) buf[n - 1] = std.ascii.toUpper(buf[n - 1]);
    return buf[0..n];
}

test "accelerators read like keys" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Shift+D", accelLabel(&b, "<Control><Shift>d"));
    try std.testing.expectEqualStrings("F2", accelLabel(&b, "F2"));
    try std.testing.expectEqualStrings("Ctrl+/", accelLabel(&b, "<Control>slash"));
    try std.testing.expectEqualStrings("Alt+Up", accelLabel(&b, "<Alt>Up"));
}

/// Fills the palette from the menus: every item, named by its menu.
pub fn addPalette(self: *Editor, menu_label: []const u8, item_label: []const u8, action: [:0]const u8, accel: ?[]const u8) void {
    const gpa = self.allocator;
    const m = stripMnemonic(gpa, menu_label) catch return;
    defer gpa.free(m);
    const l = stripMnemonic(gpa, item_label) catch return;
    defer gpa.free(l);
    var kb: [64]u8 = undefined;
    const label = if (accel) |a|
        std.fmt.allocPrint(gpa, "{s}: {s}    ({s})", .{ m, l, accelLabel(&kb, a) }) catch return
    else
        std.fmt.allocPrint(gpa, "{s}: {s}", .{ m, l }) catch return;
    self.palette.append(gpa, .{ .label = label, .action = action }) catch gpa.free(label);
}

pub fn freePalette(self: *Editor) void {
    for (self.palette.items) |p| self.allocator.free(p.label);
    self.palette.deinit(self.allocator);
}

pub fn openPalette(self: *Editor) void {
    const gpa = self.allocator;
    const labels = gpa.alloc([]const u8, self.palette.items.len) catch return;
    defer gpa.free(labels);
    for (self.palette.items, 0..) |p, i| labels[i] = p.label;
    quickpick.show(gpa, self.window.as(gtk.Window), tr("Run a command"), labels, self, onPalettePick);
}

fn onPalettePick(ctx: ?*anyopaque, index: usize) void {
    const self: *Editor = @ptrCast(@alignCast(ctx.?));
    if (index >= self.palette.items.len) return;
    const name = self.palette.items[index].action;
    // The same path as the menu: a check item flips and then runs.
    self.window.as(gio.ActionGroup).activateAction(name, null);
}

// ---- Go to Symbol ----------------------------------------------------------------

const Symbols = struct {
    editor: *Editor,
    doc: *Doc,
    list: []outline.Symbol,
    text: []u8,
};

var pending_symbols: ?*Symbols = null;

pub fn openSymbols(self: *Editor) void {
    const gpa = self.allocator;
    const doc = self.cur;
    const text = doc.text(gpa) catch return;
    const lang_id: []const u8 = if (source.language(doc.buffer)) |l| source.languageId(l) else "";
    const lang = outline.languageFor(doc.name(), lang_id);
    const list = outline.symbols(gpa, text, lang, 5000) catch {
        gpa.free(text);
        return;
    };
    if (list.len == 0) {
        gpa.free(text);
        gpa.free(list);
        return self.flash(tr("No symbols found in this file."));
    }
    if (pending_symbols) |old| freeSymbols(old);
    const s = gpa.create(Symbols) catch return;
    s.* = .{ .editor = self, .doc = doc, .list = list, .text = text };
    pending_symbols = s;
    const labels = gpa.alloc([]u8, list.len) catch return;
    var made: usize = 0;
    defer {
        for (labels[0..made]) |l| gpa.free(l);
        gpa.free(labels);
    }
    for (list, 0..) |sym, i| {
        const pad = @as(usize, sym.depth) * 2;
        const kind: []const u8 = switch (sym.kind) {
            .function => "ƒ ",
            .type => "◇ ",
            .heading => "§ ",
            .section => "▤ ",
            .constant => "= ",
        };
        const spaces = "                                        ";
        labels[i] = std.fmt.allocPrint(gpa, "{s}{s}{s}   :{d}", .{ spaces[0..@min(pad, spaces.len)], kind, sym.name, sym.line + 1 }) catch return;
        made += 1;
    }
    const views = gpa.alloc([]const u8, list.len) catch return;
    defer gpa.free(views);
    for (labels, 0..) |l, i| views[i] = l;
    quickpick.show(gpa, self.window.as(gtk.Window), tr("Go to symbol"), views, s, onSymbolPick);
}

fn freeSymbols(s: *Symbols) void {
    const gpa = s.editor.allocator;
    gpa.free(s.list);
    gpa.free(s.text);
    gpa.destroy(s);
    if (pending_symbols == s) pending_symbols = null;
}

fn onSymbolPick(ctx: ?*anyopaque, index: usize) void {
    const s: *Symbols = @ptrCast(@alignCast(ctx.?));
    defer freeSymbols(s);
    if (index >= s.list.len) return;
    const self = s.editor;
    // The tab may have been closed while the picker was open.
    if (std.mem.indexOfScalar(*Doc, self.docs.items, s.doc) == null) return;
    const line = s.list[index].line;
    var it: gtk.TextIter = undefined;
    _ = s.doc.buffer.getIterAtLine(&it, @intCast(line));
    s.doc.buffer.placeCursor(&it);
    _ = s.doc.focused.scrollToIter(&it, 0.1, 1, 0, 0.2);
    self.focusTextSoon();
}

// ---- Compare ---------------------------------------------------------------------

fn showDiff(self: *Editor, title: []const u8, text: []const u8) void {
    _ = title;
    const d = self.addDoc() catch return;
    d.setText(text);
    if (source.languageById("diff")) |l| source.setLanguage(d.buffer, l);
}

fn compareTexts(self: *Editor, old_name: []const u8, new_name: []const u8, old: []const u8, new: []const u8) void {
    const gpa = self.allocator;
    const u = diff.unified(gpa, old_name, new_name, old, new) catch |e| {
        return self.flash(if (e == error.TooLarge) tr("These texts are too large to compare here.") else tr("Out of memory."));
    };
    defer gpa.free(u);
    if (u.len == 0) return self.flash(tr("No differences."));
    showDiff(self, new_name, u);
}

/// What is on screen against what is on disk.
pub fn compareSaved(self: *Editor) void {
    const gpa = self.allocator;
    const doc = self.cur;
    const path = doc.path orelse return self.flash(tr("This tab has no file to compare with."));
    const bytes = (common.fsio.readFile(gpa, path, 64 * 1024 * 1024) catch null) orelse return self.flash(tr("The file cannot be read."));
    defer gpa.free(bytes);
    const decoded = textfile.decode(gpa, bytes) catch return self.flash(tr("The file cannot be read."));
    defer gpa.free(decoded.text);
    const now = doc.text(gpa) catch return;
    defer gpa.free(now);
    var a: [4200]u8 = undefined;
    var b: [4200]u8 = undefined;
    compareTexts(self, std.fmt.bufPrint(&a, "{s} (on disk)", .{doc.name()}) catch "disk", std.fmt.bufPrint(&b, "{s} (in this tab)", .{doc.name()}) catch "tab", decoded.text, now);
}

var compare_with: std.ArrayList(*Doc) = .empty;

/// This tab against another one, chosen from a list.
pub fn compareTab(self: *Editor) void {
    const gpa = self.allocator;
    compare_with.clearRetainingCapacity();
    var labels: std.ArrayList([]const u8) = .empty;
    defer labels.deinit(gpa);
    for (self.docs.items) |d| {
        if (d == self.cur) continue;
        compare_with.append(gpa, d) catch return;
        labels.append(gpa, d.name()) catch return;
    }
    if (labels.items.len == 0) return self.flash(tr("Open a second tab to compare with."));
    quickpick.show(gpa, self.window.as(gtk.Window), tr("Compare this tab with"), labels.items, self, onComparePick);
}

fn onComparePick(ctx: ?*anyopaque, index: usize) void {
    const self: *Editor = @ptrCast(@alignCast(ctx.?));
    if (index >= compare_with.items.len) return;
    const other = compare_with.items[index];
    if (std.mem.indexOfScalar(*Doc, self.docs.items, other) == null) return;
    const gpa = self.allocator;
    const mine = self.cur;
    const a = other.text(gpa) catch return;
    defer gpa.free(a);
    const b = mine.text(gpa) catch return;
    defer gpa.free(b);
    compareTexts(self, other.name(), mine.name(), a, b);
}
