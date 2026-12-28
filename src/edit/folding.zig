// SPDX-License-Identifier: GPL-2.0-or-later
//! Folding in the editor: hides the lines of a block (see fold.zig for which) with an invisible text tag and draws
//! a small "⋯" box where they went. GtkSourceView has no folding of its own. A fold is two marks around the hidden
//! text, so it follows edits; the cursor moving into hidden text opens it.

const std = @import("std");
const cairo = @import("cairo1");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const fold = @import("fold.zig");
const outline = @import("outline.zig");
const source = @import("source.zig");
const Editor = @import("editor.zig").Editor;
const Doc = @import("doc.zig").Doc;

const tr = common.tr;

pub const tag_name = "dkde-fold";

pub const Fold = struct {
    /// The start of the first hidden line and the start of the line after the last one (whole lines are hidden).
    start: *gtk.TextMark,
    end: *gtk.TextMark,
};

pub fn createTag(buffer: *gtk.TextBuffer) void {
    const tag = gtk.TextTag.new(tag_name);
    tag.as(gobject.Object).set("invisible", @as(c_int, 1), @as(?*anyopaque, null));
    _ = buffer.getTagTable().add(tag);
    tag.as(gobject.Object).unref();
}

fn isMarkdown(doc: *Doc) bool {
    const id: []const u8 = if (source.language(doc.buffer)) |l| source.languageId(l) else "";
    return outline.languageFor(doc.name(), id) == .markdown;
}

fn linesOf(doc: *Doc, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try out.append(doc.editor.allocator, l);
}

fn lineEnd(buffer: *gtk.TextBuffer, line: c_int, it: *gtk.TextIter) void {
    _ = buffer.getIterAtLine(it, line);
    if (it.endsLine() == 0) _ = it.forwardToLineEnd();
}

/// The head line of a fold: the line before the first hidden one.
fn headLine(doc: *Doc, f: Fold) c_int {
    var it: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&it, f.start);
    return headOf(it.getLine());
}

/// The head line for the line where the hidden text starts: never negative (a start mark that collapsed to the
/// top of the buffer, as when the head text was deleted).
fn headOf(start_line: c_int) c_int {
    return @max(0, start_line - 1);
}

test "a fold's head line is never negative" {
    try std.testing.expectEqual(@as(c_int, 4), headOf(5));
    try std.testing.expectEqual(@as(c_int, 0), headOf(0));
}

fn isFolded(doc: *Doc, head_line: c_int) bool {
    for (doc.folds.items) |f| if (headLine(doc, f) == head_line) return true;
    return false;
}

/// Folds the block whose head is `head` (a line number), when there is one and it is not folded.
fn foldLine(doc: *Doc, lines: []const []const u8, head: u32, md: bool) bool {
    if (isFolded(doc, @intCast(head))) return false;
    const r = fold.rangeAt(lines, head, md) orelse return false;
    return foldRange(doc, r);
}

/// Hides the lines of `r`.
fn foldRange(doc: *Doc, r: fold.Range) bool {
    const gpa = doc.editor.allocator;
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    _ = doc.buffer.getIterAtLine(&s, @intCast(r.head + 1));
    if (doc.buffer.getIterAtLine(&e, @intCast(r.last + 1)) == 0) doc.buffer.getEndIter(&e);
    if (s.compare(&e) >= 0) return false;
    doc.buffer.applyTagByName(tag_name, &s, &e);
    const m1 = doc.buffer.createMark(null, &s, 1);
    const m2 = doc.buffer.createMark(null, &e, 0);
    doc.folds.append(gpa, .{ .start = m1, .end = m2 }) catch {
        doc.buffer.deleteMark(m1);
        doc.buffer.deleteMark(m2);
        doc.buffer.removeTagByName(tag_name, &s, &e);
        return false;
    };
    return true;
}

fn unfoldAt(doc: *Doc, index: usize) void {
    const f = doc.folds.orderedRemove(index);
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&s, f.start);
    doc.buffer.getIterAtMark(&e, f.end);
    doc.buffer.removeTagByName(tag_name, &s, &e);
    doc.buffer.deleteMark(f.start);
    doc.buffer.deleteMark(f.end);
    doc.cursor_area.as(gtk.Widget).queueDraw();
}

fn cursorLine(doc: *Doc) u32 {
    var it: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&it, doc.buffer.getInsert());
    return @intCast(it.getLine());
}

/// Folds the block the cursor is in (the innermost one).
pub fn foldHere(self: *Editor) void {
    const doc = self.cur;
    const gpa = self.allocator;
    const text = doc.text(gpa) catch return;
    defer gpa.free(text);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    linesOf(doc, text, &lines) catch return;
    const md = isMarkdown(doc);
    var line = cursorLine(doc);
    // The innermost block not yet folded that holds the cursor.
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        const r = fold.enclosing(lines.items, line, md) orelse return self.flash(tr("Nothing to fold here."));
        if (foldLine(doc, lines.items, r.head, md)) {
            // The cursor was inside: put it on the head.
            var it: gtk.TextIter = undefined;
            lineEnd(doc.buffer, @intCast(r.head), &it);
            doc.buffer.placeCursor(&it);
            return;
        }
        if (r.head == 0) return;
        line = r.head - 1;
    }
}

pub fn unfoldHere(self: *Editor) void {
    const doc = self.cur;
    const line: c_int = @intCast(cursorLine(doc));
    for (doc.folds.items, 0..) |f, i| {
        if (headLine(doc, f) == line) return unfoldAt(doc, i);
    }
    self.flash(tr("This line is not folded."));
}

pub fn foldAll(self: *Editor) void {
    const doc = self.cur;
    const gpa = self.allocator;
    const text = doc.text(gpa) catch return;
    defer gpa.free(text);
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    linesOf(doc, text, &lines) catch return;
    const md = isMarkdown(doc);
    const heads = fold.heads(gpa, lines.items, md, 5000) catch return;
    defer gpa.free(heads);
    // Outer folds first: an inner one inside a folded block is not needed, and would hide nothing new.
    // What is folded already, asked once (asking per block is quadratic on a big file).
    var folded: std.AutoHashMap(c_int, void) = .init(gpa);
    defer folded.deinit();
    for (doc.folds.items) |f| folded.put(headLine(doc, f), {}) catch return;
    var last_end: i64 = -1;
    for (heads) |r| {
        if (@as(i64, r.head) <= last_end) continue;
        if (folded.contains(@intCast(r.head))) continue;
        if (foldRange(doc, r)) last_end = r.last;
    }
    cursorOutOfFolds(doc);
    doc.cursor_area.as(gtk.Widget).queueDraw();
}

pub fn unfoldAll(self: *Editor) void {
    clearFolds(self.cur);
}

pub fn clearFolds(doc: *Doc) void {
    while (doc.folds.items.len > 0) unfoldAt(doc, doc.folds.items.len - 1);
}

/// A cursor left in hidden text goes to the end of the fold's head line, so that typing is seen.
fn cursorOutOfFolds(doc: *Doc) void {
    var cur: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&cur, doc.buffer.getInsert());
    for (doc.folds.items) |f| {
        var s: gtk.TextIter = undefined;
        var e: gtk.TextIter = undefined;
        doc.buffer.getIterAtMark(&s, f.start);
        doc.buffer.getIterAtMark(&e, f.end);
        if (cur.compare(&s) >= 0 and (cur.compare(&e) < 0 or cur.isEnd() != 0)) {
            _ = s.backwardChar();
            return doc.buffer.placeCursor(&s);
        }
    }
}

/// The cursor moved: a fold that holds it opens.
pub fn revealCursor(doc: *Doc) void {
    if (doc.folds.items.len == 0) return;
    var cur: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&cur, doc.buffer.getInsert());
    var i: usize = 0;
    while (i < doc.folds.items.len) {
        const f = doc.folds.items[i];
        var s: gtk.TextIter = undefined;
        var e: gtk.TextIter = undefined;
        doc.buffer.getIterAtMark(&s, f.start);
        doc.buffer.getIterAtMark(&e, f.end);
        if (cur.compare(&s) >= 0 and cur.compare(&e) < 0) {
            unfoldAt(doc, i);
        } else i += 1;
    }
}

fn markerRect(doc: *Doc, f: Fold, out: *gdk.Rectangle) bool {
    var s: gtk.TextIter = undefined;
    lineEnd(doc.buffer, headLine(doc, f), &s);
    var r: gdk.Rectangle = undefined;
    doc.view.getIterLocation(&s, &r);
    var wx: c_int = 0;
    var wy: c_int = 0;
    doc.view.bufferToWindowCoords(.widget, r.f_x, r.f_y, &wx, &wy);
    out.* = .{ .f_x = wx + 6, .f_y = wy + 1, .f_width = 26, .f_height = @max(r.f_height - 2, 8) };
    return true;
}

/// Draws a "⋯" box after each folded line.
pub fn draw(doc: *Doc, cr: *cairo.Context) void {
    if (doc.folds.items.len == 0) return;
    const fg = common.style.accentOf(doc.view.as(gtk.Widget));
    var vis: gdk.Rectangle = undefined;
    doc.view.getVisibleRect(&vis);
    for (doc.folds.items) |f| {
        var r: gdk.Rectangle = undefined;
        _ = markerRect(doc, f, &r);
        if (r.f_y < -40 or r.f_y > vis.f_height + 40) continue;
        cr.setSourceRgba(fg.f_red, fg.f_green, fg.f_blue, 0.16);
        cr.rectangle(@floatFromInt(r.f_x), @floatFromInt(r.f_y), @floatFromInt(r.f_width), @floatFromInt(r.f_height));
        cr.fill();
        cr.setSourceRgba(fg.f_red, fg.f_green, fg.f_blue, 0.75);
        cr.setFontSize(@floatFromInt(@max(r.f_height - 4, 8)));
        cr.moveTo(@floatFromInt(r.f_x + 6), @floatFromInt(r.f_y + r.f_height - 4));
        cr.showText("…");
    }
}

/// A click at (x, y) in the view's window coordinates on a marker opens that fold. Returns whether it did.
pub fn clickAt(doc: *Doc, x: f64, y: f64) bool {
    for (doc.folds.items, 0..) |f, i| {
        var r: gdk.Rectangle = undefined;
        _ = markerRect(doc, f, &r);
        if (x >= @as(f64, @floatFromInt(r.f_x)) and x <= @as(f64, @floatFromInt(r.f_x + r.f_width)) and y >= @as(f64, @floatFromInt(r.f_y)) and y <= @as(f64, @floatFromInt(r.f_y + r.f_height))) {
            unfoldAt(doc, i);
            return true;
        }
    }
    return false;
}
