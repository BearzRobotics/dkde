// SPDX-License-Identifier: GPL-2.0-or-later
//! Snippets at the keyboard: Tab after a trigger word expands it, Tab again moves to the next place to fill in.
//! Built-in snippets work in files with a language set; the person's own (in ~/.config/dkde/edit-snippets.txt,
//! blocks headed `[trigger]`) work everywhere. The text handling is in snippets.zig.

const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const common = @import("common");

const snippets = @import("snippets.zig");
const extras = @import("extras.zig");
const source = @import("source.zig");
const Editor = @import("editor.zig").Editor;
const Doc = @import("doc.zig").Doc;

pub const Session = struct {
    /// The places still to visit, in order: a start and an end mark each.
    marks: std.ArrayList([2]*gtk.TextMark) = .empty,
    next: usize = 0,
};

fn userSnippets(gpa: std.mem.Allocator) ?[]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.mem.span(glib.getUserConfigDir());
    const path = std.fmt.bufPrint(&buf, "{s}/dkde/edit-snippets.txt", .{dir}) catch return null;
    return (common.fsio.readFile(gpa, path, 1024 * 1024) catch null);
}

fn find(list: []const snippets.Snippet, trigger: []const u8) ?[]const u8 {
    for (list) |s| if (std.mem.eql(u8, s.trigger, trigger)) return s.body;
    return null;
}

pub fn endSession(doc: *Doc) void {
    if (doc.snippet) |*s| {
        for (s.marks.items) |pair| {
            doc.buffer.deleteMark(pair[0]);
            doc.buffer.deleteMark(pair[1]);
        }
        s.marks.deinit(doc.editor.allocator);
        doc.snippet = null;
    }
}

fn goTo(doc: *Doc, pair: [2]*gtk.TextMark) void {
    var a: gtk.TextIter = undefined;
    var b: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&a, pair[0]);
    doc.buffer.getIterAtMark(&b, pair[1]);
    doc.buffer.selectRange(&b, &a);
    _ = doc.focused.scrollToIter(&a, 0.1, 0, 0, 0);
}

/// Tab was pressed. Returns whether a snippet took it.
pub fn onTab(doc: *Doc) bool {
    const self = doc.editor;
    // Moving on in a snippet being filled in.
    if (doc.snippet) |*s| {
        if (s.next < s.marks.items.len) {
            const pair = s.marks.items[s.next];
            s.next += 1;
            goTo(doc, pair);
            if (s.next >= s.marks.items.len) endSession(doc);
            return true;
        }
        endSession(doc);
    }
    const buffer = doc.buffer;
    var sel_a: gtk.TextIter = undefined;
    var sel_b: gtk.TextIter = undefined;
    if (buffer.getSelectionBounds(&sel_a, &sel_b) != 0) return false;
    var cur: gtk.TextIter = undefined;
    buffer.getIterAtMark(&cur, buffer.getInsert());
    var ls = cur;
    _ = ls.setLineOffset(0);
    const before_c = buffer.getText(&ls, &cur, 0);
    defer glib.free(before_c);
    const before = std.mem.span(before_c);
    const trigger = snippets.triggerBefore(before);
    if (trigger.len == 0 or trigger.len > 40) return false;

    const gpa = self.allocator;
    var body: ?[]const u8 = null;
    const user_text = userSnippets(gpa);
    defer if (user_text) |t| gpa.free(t);
    const user = if (user_text) |t| (snippets.parse(gpa, t, 500) catch &.{}) else &[_]snippets.Snippet{};
    defer if (user_text != null) gpa.free(user);
    body = find(user, trigger);
    var built: ?[]snippets.Snippet = null;
    defer if (built) |b| gpa.free(b);
    if (body == null and source.language(buffer) != null) {
        built = snippets.parse(gpa, snippets.builtin, 100) catch null;
        if (built) |b| body = find(b, trigger);
    }
    const template = body orelse return false;

    const e = snippets.expand(gpa, template, snippets.indentOf(before)) catch return false;
    defer e.deinit(gpa);
    // Spaces for the tabs the person's own snippets may hold.
    buffer.beginUserAction();
    var start = cur;
    _ = start.backwardChars(@intCast(extras.charOffset(trigger, trigger.len)));
    const at = start.getOffset();
    buffer.delete(&start, &cur);
    buffer.insert(&start, @ptrCast(e.text.ptr), @intCast(e.text.len));
    buffer.endUserAction();

    // The places, as marks that follow the text.
    var session: Session = .{};
    for (e.stops) |stop| {
        const from = at + @as(c_int, @intCast(extras.charOffset(e.text, stop.at)));
        const to = at + @as(c_int, @intCast(extras.charOffset(e.text, stop.at + stop.len)));
        var a: gtk.TextIter = undefined;
        var b: gtk.TextIter = undefined;
        buffer.getIterAtOffset(&a, from);
        buffer.getIterAtOffset(&b, to);
        const m1 = buffer.createMark(null, &a, 1);
        const m2 = buffer.createMark(null, &b, 0);
        session.marks.append(gpa, .{ m1, m2 }) catch break;
    }
    if (session.marks.items.len == 0) return true;
    doc.snippet = session;
    const s = &doc.snippet.?;
    const first = s.marks.items[0];
    s.next = 1;
    goTo(doc, first);
    if (s.next >= s.marks.items.len) endSession(doc);
    return true;
}
