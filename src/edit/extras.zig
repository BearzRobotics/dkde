// SPDX-License-Identifier: GPL-2.0-or-later
//! The editor's extra commands: select next occurrence, go to matching bracket, bookmarks, reopen a closed tab,
//! text transforms and inserting the date. They work on the current document through GTK's text iterators; the
//! logic they rest on (brackets, transforms) is in the plain modules beside this one and is tested there.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const brackets = @import("brackets.zig");
const textfile = @import("textfile.zig");
const transforms = @import("transforms.zig");
const Editor = @import("editor.zig").Editor;
const Doc = @import("doc.zig").Doc;

const tr = common.tr;

pub const bookmark_tag = "dkde-bookmark";

/// The character offset in `text` of the byte offset `byte`.
pub fn charOffset(text: []const u8, byte: usize) usize {
    var n: usize = 0;
    for (text[0..@min(byte, text.len)]) |c| {
        if (c & 0xC0 != 0x80) n += 1;
    }
    return n;
}

/// The byte offset of the character offset `chars` (the end of the text if it is past it).
pub fn byteOffset(text: []const u8, chars: usize) usize {
    var n: usize = 0;
    for (text, 0..) |c, i| {
        if (c & 0xC0 != 0x80) {
            if (n == chars) return i;
            n += 1;
        }
    }
    return text.len;
}

test "character and byte offsets" {
    const t = "aé€b";
    try std.testing.expectEqual(@as(usize, 3), charOffset(t, 6));
    try std.testing.expectEqual(@as(usize, 1), byteOffset(t, 1));
    try std.testing.expectEqual(@as(usize, 3), byteOffset(t, 2));
    try std.testing.expectEqual(@as(usize, 6), byteOffset(t, 3));
    try std.testing.expectEqual(@as(usize, t.len), byteOffset(t, 99));
    try std.testing.expectEqual(@as(usize, 0), charOffset("", 5));
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// The text to search for: the selection, else the word at the cursor (selected as a side effect).
fn needle(doc: *Doc, start: *gtk.TextIter, end: *gtk.TextIter) ?[*:0]u8 {
    const buffer = doc.buffer;
    if (buffer.getSelectionBounds(start, end) == 0) {
        buffer.getIterAtMark(start, buffer.getInsert());
        end.* = start.*;
        if (start.insideWord() == 0 and start.endsWord() == 0) return null;
        if (start.startsWord() == 0) _ = start.backwardWordStart();
        if (end.endsWord() == 0) _ = end.forwardWordEnd();
        buffer.selectRange(start, end);
    }
    const t = buffer.getText(start, end, 0);
    if (t[0] == 0) {
        glib.free(t);
        return null;
    }
    return t;
}

/// Ctrl+D: selects the next place the selected text (or the word at the cursor) occurs, wrapping around.
pub fn selectNext(self: *Editor) void {
    const doc = self.cur;
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    const first = doc.buffer.getSelectionBounds(&s, &e) == 0;
    const word = needle(doc, &s, &e) orelse return;
    defer glib.free(word);
    // A word just selected from the cursor is the first one: the next Ctrl+D moves on.
    if (first) return;
    var from = e;
    var ms: gtk.TextIter = undefined;
    var me: gtk.TextIter = undefined;
    if (from.forwardSearch(word, .{}, &ms, &me, null) == 0) {
        doc.buffer.getStartIter(&from);
        if (from.forwardSearch(word, .{}, &ms, &me, null) == 0) return;
        self.flash(tr("Search wrapped to the start."));
    }
    doc.buffer.selectRange(&ms, &me);
    _ = doc.focused.scrollToIter(&ms, 0.1, 0, 0, 0);
}

/// Ctrl+Shift+L: opens Find and Replace with the selected text or word in it, so that every occurrence is
/// marked and "Replace All" changes them together.
pub fn selectOccurrences(self: *Editor) void {
    const doc = self.cur;
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    const word = needle(doc, &s, &e) orelse return;
    defer glib.free(word);
    self.openFind(true);
    // The selected text is what is meant, not a pattern.
    self.regex_check.setActive(0);
    self.find_entry.as(gtk.Editable).setText(word);
}

/// Moves the cursor to the bracket that pairs with the one at (or before) it.
pub fn gotoBracket(self: *Editor) void {
    const doc = self.cur;
    const buffer = doc.buffer;
    var start: gtk.TextIter = undefined;
    var end: gtk.TextIter = undefined;
    buffer.getBounds(&start, &end);
    const all = buffer.getText(&start, &end, 1);
    defer glib.free(all);
    const text = std.mem.span(all);
    var cur: gtk.TextIter = undefined;
    buffer.getIterAtMark(&cur, buffer.getInsert());
    var before = start;
    _ = before.setOffset(0);
    const cursor_byte = byteOffset(text, @intCast(cur.getOffset()));
    const at = brackets.bracketNear(text, cursor_byte) orelse return self.flash(tr("No bracket here."));
    const partner = brackets.matching(text, at, 200_000) orelse return self.flash(tr("This bracket has no partner."));
    var it: gtk.TextIter = undefined;
    buffer.getIterAtOffset(&it, @intCast(charOffset(text, partner)));
    // After a closing bracket's partner, before an opening one's: the cursor sits beside it the same way.
    if (partner > at) _ = it.forwardChar();
    buffer.placeCursor(&it);
    _ = doc.focused.scrollToIter(&it, 0.1, 0, 0, 0);
}

// ---- reopen closed tab -------------------------------------------------------

const closed_kept = 20;

/// Notes a file tab that is being closed, for Reopen Closed Tab.
pub fn noteClosed(self: *Editor, doc: *Doc) void {
    const path = doc.path orelse return;
    for (self.closed.items, 0..) |p, i| if (std.mem.eql(u8, p, path)) {
        self.allocator.free(p);
        _ = self.closed.orderedRemove(i);
        break;
    };
    const copy = self.allocator.dupeSentinel(u8, path, 0) catch return;
    self.closed.append(self.allocator, copy) catch {
        self.allocator.free(copy);
        return;
    };
    while (self.closed.items.len > closed_kept) {
        self.allocator.free(self.closed.items[0]);
        _ = self.closed.orderedRemove(0);
    }
}

pub fn reopenClosed(self: *Editor) void {
    const path = self.closed.pop() orelse return self.flash(tr("No closed tab to reopen."));
    defer self.allocator.free(path);
    self.openPath(path);
}

// ---- bookmarks -----------------------------------------------------------------

fn lineBounds(buffer: *gtk.TextBuffer, line: c_int, s: *gtk.TextIter, e: *gtk.TextIter) void {
    _ = buffer.getIterAtLine(s, line);
    e.* = s.*;
    if (e.endsLine() == 0) _ = e.forwardToLineEnd();
}

fn markLine(buffer: *gtk.TextBuffer, mark: *gtk.TextMark) c_int {
    var it: gtk.TextIter = undefined;
    buffer.getIterAtMark(&it, mark);
    return it.getLine();
}

/// Ctrl+F2: puts a bookmark on the cursor's line, or takes it off.
pub fn toggleBookmark(self: *Editor) void {
    const doc = self.cur;
    const buffer = doc.buffer;
    var it: gtk.TextIter = undefined;
    buffer.getIterAtMark(&it, buffer.getInsert());
    const line = it.getLine();
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    lineBounds(buffer, line, &s, &e);
    for (doc.bookmarks.items, 0..) |m, i| if (markLine(buffer, m) == line) {
        buffer.removeTagByName(bookmark_tag, &s, &e);
        buffer.deleteMark(m);
        _ = doc.bookmarks.orderedRemove(i);
        return;
    };
    addBookmark(doc, line);
}

/// Marks `line`, when the text has that many and it is not marked yet.
pub fn addBookmark(doc: *Doc, line: c_int) void {
    const buffer = doc.buffer;
    if (line >= buffer.getLineCount()) return;
    for (doc.bookmarks.items) |m| if (markLine(buffer, m) == line) return;
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    lineBounds(buffer, line, &s, &e);
    const mark = buffer.createMark(null, &s, 1);
    doc.bookmarks.append(doc.editor.allocator, mark) catch return buffer.deleteMark(mark);
    buffer.applyTagByName(bookmark_tag, &s, &e);
}

/// The bookmarked lines; the caller frees them (empty when out of memory).
pub fn bookmarkLines(doc: *Doc, gpa: std.mem.Allocator) []c_int {
    const lines = gpa.alloc(c_int, doc.bookmarks.items.len) catch return &.{};
    for (doc.bookmarks.items, lines) |m, *l| l.* = markLine(doc.buffer, m);
    return lines;
}

/// F2 / Shift+F2: the next or previous bookmark, wrapping around.
pub fn stepBookmark(self: *Editor, forward: bool) void {
    const doc = self.cur;
    const buffer = doc.buffer;
    if (doc.bookmarks.items.len == 0) return self.flash(tr("No bookmarks. Ctrl+F2 adds one."));
    var cur: gtk.TextIter = undefined;
    buffer.getIterAtMark(&cur, buffer.getInsert());
    const here = cur.getLine();
    var best: ?c_int = null;
    var wrap: ?c_int = null;
    for (doc.bookmarks.items) |m| {
        const l = markLine(buffer, m);
        if (forward) {
            if (l > here and (best == null or l < best.?)) best = l;
            if (wrap == null or l < wrap.?) wrap = l;
        } else {
            if (l < here and (best == null or l > best.?)) best = l;
            if (wrap == null or l > wrap.?) wrap = l;
        }
    }
    const line = best orelse wrap.?;
    var it: gtk.TextIter = undefined;
    _ = buffer.getIterAtLine(&it, line);
    buffer.placeCursor(&it);
    _ = doc.focused.scrollToIter(&it, 0.1, 1, 0, 0.5);
}

pub fn clearBookmarks(self: *Editor) void {
    clearBookmarksIn(self.cur);
}

pub fn clearBookmarksIn(doc: *Doc) void {
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    doc.buffer.getBounds(&s, &e);
    doc.buffer.removeTagByName(bookmark_tag, &s, &e);
    for (doc.bookmarks.items) |m| doc.buffer.deleteMark(m);
    doc.bookmarks.clearRetainingCapacity();
}

// ---- transforms and insertions ---------------------------------------------------

/// Runs the transform named `name` on the selection (or the whole text when nothing is selected).
pub fn transform(self: *Editor, name: []const u8) void {
    const doc = self.cur;
    const which = for (std.enums.values(transforms.Transform)) |t| {
        if (std.mem.eql(u8, @tagName(t), name)) break t;
    } else return;
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    if (doc.buffer.getSelectionBounds(&s, &e) == 0) doc.buffer.getBounds(&s, &e);
    // Hidden (folded) text too: the whole range is replaced by the result.
    const raw = doc.buffer.getText(&s, &e, 1);
    defer glib.free(raw);
    const out = transforms.apply(self.allocator, which, std.mem.span(raw), @intCast(@min(self.opts.tab_width, 16))) catch |err| {
        return self.flash(if (err == error.OutOfMemory) tr("Out of memory.") else tr("That text cannot be changed that way."));
    };
    defer self.allocator.free(out);
    self.replaceRange(doc, &s, &e, out);
}

/// Inserts the date and time at the cursor, in ISO form (2026-12-23 14:05).
pub fn insertDateTime(self: *Editor, with_time: bool) void {
    const now = glib.DateTime.newNowLocal() orelse return;
    defer now.unref();
    var buf: [32]u8 = undefined;
    const f = if (with_time)
        std.fmt.bufPrintSentinel(&buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(now.getYear())), @as(u32, @intCast(now.getMonth())), @as(u32, @intCast(now.getDayOfMonth())), @as(u32, @intCast(now.getHour())), @as(u32, @intCast(now.getMinute())) }, 0) catch return
    else
        std.fmt.bufPrintSentinel(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(now.getYear())), @as(u32, @intCast(now.getMonth())), @as(u32, @intCast(now.getDayOfMonth())) }, 0) catch return;
    const doc = self.cur;
    _ = doc.buffer.deleteSelection(1, 1);
    doc.buffer.insertAtCursor(f, -1);
}

// ---- EditorConfig on save -------------------------------------------------------

/// Applies the document's EditorConfig rules for saving: the line ending, trailing whitespace and the final
/// newline. They change the text itself (one undoable step), so what is on screen is what is saved.
pub fn applySaveRules(self: *Editor, doc: *Doc) void {
    const ec = doc.ec;
    if (ec.end_of_line) |eol| {
        const nl: textfile.Newline = switch (eol) {
            .lf => .lf,
            .crlf => .crlf,
            .cr => .cr,
        };
        if (doc.format.newline != nl) {
            doc.format.newline = nl;
            self.syncStatus();
        }
    }
    const buffer = doc.buffer;
    if (ec.trim_trailing_whitespace == true) {
        buffer.beginUserAction();
        defer buffer.endUserAction();
        var line = buffer.getLineCount();
        while (line > 0) {
            line -= 1;
            var s: gtk.TextIter = undefined;
            var e: gtk.TextIter = undefined;
            lineBounds(buffer, line, &s, &e);
            var cut = e;
            while (cut.compare(&s) > 0) {
                var prev = cut;
                _ = prev.backwardChar();
                const c = prev.getChar();
                if (c != ' ' and c != '\t') break;
                cut = prev;
            }
            if (cut.compare(&e) < 0) buffer.delete(&cut, &e);
        }
    }
    if (ec.insert_final_newline) |want| {
        var end: gtk.TextIter = undefined;
        buffer.getEndIter(&end);
        const empty = end.isStart() != 0;
        var prev = end;
        const has = !empty and blk: {
            _ = prev.backwardChar();
            break :blk prev.getChar() == '\n';
        };
        if (want and !has and !empty) {
            buffer.insert(&end, "\n", 1);
        } else if (!want and has) {
            buffer.delete(&prev, &end);
        }
    }
}
