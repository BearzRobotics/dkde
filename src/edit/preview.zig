// SPDX-License-Identifier: GPL-2.0-or-later
//! Two read-only views drawn from the text: the Markdown preview beside a tab, and the "sticky" line at the top of
//! the text that names the function, type or section the first visible line is in. Their logic is in markdown.zig
//! and outline.zig.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const pango = @import("pango1");
const common = @import("common");

const markdown = @import("markdown.zig");
const outline = @import("outline.zig");
const source = @import("source.zig");
const Editor = @import("editor.zig").Editor;
const Doc = @import("doc.zig").Doc;

const tr = common.tr;

// ---- Markdown preview ------------------------------------------------------------

pub const Preview = struct {
    scroller: *gtk.ScrolledWindow,
    view: *gtk.TextView,
    timer: c_uint = 0,
};

fn tagFor(buffer: *gtk.TextBuffer, name: [:0]const u8, comptime props: anytype) void {
    const tag = gtk.TextTag.new(name);
    inline for (props) |p| {
        switch (@typeInfo(@TypeOf(p[1]))) {
            .float, .comptime_float => tag.as(gobject.Object).set(p[0], @as(f64, p[1]), @as(?*anyopaque, null)),
            .int, .comptime_int => tag.as(gobject.Object).set(p[0], @as(c_int, p[1]), @as(?*anyopaque, null)),
            else => tag.as(gobject.Object).set(p[0], @as([*:0]const u8, p[1]), @as(?*anyopaque, null)),
        }
    }
    _ = buffer.getTagTable().add(tag);
    tag.as(gobject.Object).unref();
}

fn styleTag(s: markdown.Style) ?[:0]const u8 {
    return switch (s) {
        .normal => null,
        .h1 => "md-h1",
        .h2 => "md-h2",
        .h3 => "md-h3",
        .h4 => "md-h4",
        .bold => "md-bold",
        .italic => "md-italic",
        .code => "md-code",
        .code_block => "md-codeblock",
        .link => "md-link",
        .quote => "md-quote",
        .rule => "md-rule",
        .bullet => null,
    };
}

pub fn show(self: *Editor, doc: *Doc, on: bool) void {
    if (!on) {
        if (doc.preview) |p| {
            if (p.timer != 0) _ = glib.Source.remove(p.timer);
            doc.views_box.remove(p.scroller.as(gtk.Widget));
            self.allocator.destroy(p);
            doc.preview = null;
        }
        return;
    }
    if (doc.preview != null) return;
    const p = self.allocator.create(Preview) catch return;
    const view = gtk.TextView.new();
    view.setEditable(0);
    view.setCursorVisible(0);
    view.setWrapMode(.word_char);
    view.setLeftMargin(16);
    view.setRightMargin(16);
    view.setTopMargin(10);
    const buffer = view.getBuffer();
    tagFor(buffer, "md-h1", .{ .{ "scale", 1.8 }, .{ "weight", 700 } });
    tagFor(buffer, "md-h2", .{ .{ "scale", 1.5 }, .{ "weight", 700 } });
    tagFor(buffer, "md-h3", .{ .{ "scale", 1.25 }, .{ "weight", 700 } });
    tagFor(buffer, "md-h4", .{ .{ "scale", 1.1 }, .{ "weight", 700 } });
    tagFor(buffer, "md-bold", .{.{ "weight", 700 }});
    tagFor(buffer, "md-italic", .{.{ "style", @as(c_int, @intFromEnum(pango.Style.italic)) }});
    tagFor(buffer, "md-code", .{ .{ "family", "monospace" }, .{ "background", "rgba(128,128,128,0.25)" } });
    tagFor(buffer, "md-codeblock", .{ .{ "family", "monospace" }, .{ "paragraph-background", "rgba(128,128,128,0.2)" }, .{ "left-margin", 28 } });
    tagFor(buffer, "md-link", .{ .{ "underline", @as(c_int, @intFromEnum(pango.Underline.single)) }, .{ "foreground", "#3584e4" } });
    tagFor(buffer, "md-quote", .{ .{ "style", @as(c_int, @intFromEnum(pango.Style.italic)) }, .{ "foreground", "#8a8a8a" } });
    tagFor(buffer, "md-rule", .{.{ "foreground", "#8a8a8a" }});
    const scroller = gtk.ScrolledWindow.new();
    scroller.setChild(view.as(gtk.Widget));
    scroller.as(gtk.Widget).setHexpand(1);
    scroller.as(gtk.Widget).setVexpand(1);
    scroller.as(gtk.Widget).addCssClass("dkde-md-preview");
    p.* = .{ .scroller = scroller, .view = view };
    doc.preview = p;
    doc.views_box.append(scroller.as(gtk.Widget));
    render(self, doc);
}

fn render(self: *Editor, doc: *Doc) void {
    const p = doc.preview orelse return;
    const gpa = self.allocator;
    const text = doc.text(gpa) catch return;
    defer gpa.free(text);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const limit = 2 * 1024 * 1024;
    const runs = markdown.render(arena_state.allocator(), @import("textfile.zig").cut(text, limit)) catch return;
    const buffer = p.view.getBuffer();
    // Keep the reader's place.
    const adj = p.scroller.getVadjustment();
    const pos = adj.getValue();
    buffer.setText("", 0);
    for (runs) |r| {
        var end: gtk.TextIter = undefined;
        buffer.getEndIter(&end);
        const start_off = end.getOffset();
        buffer.insert(&end, @ptrCast(r.text.ptr), @intCast(r.text.len));
        if (styleTag(r.style)) |name| {
            var a: gtk.TextIter = undefined;
            var b: gtk.TextIter = undefined;
            buffer.getIterAtOffset(&a, start_off);
            buffer.getEndIter(&b);
            buffer.applyTagByName(name, &a, &b);
        }
    }
    // Said, not left out in silence: a long file is shown only in part.
    if (text.len > limit or runs.len >= markdown.max_runs) {
        var end: gtk.TextIter = undefined;
        buffer.getEndIter(&end);
        const from = end.getOffset();
        const note = tr("\n[The preview shows only the first part of this file.]\n");
        buffer.insert(&end, note.ptr, @intCast(note.len));
        var a: gtk.TextIter = undefined;
        buffer.getIterAtOffset(&a, from);
        buffer.getEndIter(&end);
        buffer.applyTagByName("md-quote", &a, &end);
    }
    adj.setValue(pos);
}

fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
    const doc: *Doc = @ptrCast(@alignCast(data.?));
    if (doc.preview) |p| p.timer = 0;
    render(doc.editor, doc);
    return 0;
}

/// The text changed: draw again soon (once for a burst of typing).
pub fn changed(doc: *Doc) void {
    const p = doc.preview orelse return;
    if (p.timer != 0) return;
    p.timer = glib.timeoutAdd(350, onTimer, doc);
}

pub fn dispose(doc: *Doc) void {
    if (doc.preview) |p| {
        if (p.timer != 0) _ = glib.Source.remove(p.timer);
        doc.editor.allocator.destroy(p);
        doc.preview = null;
    }
    if (doc.sticky_timer != 0) _ = glib.Source.remove(doc.sticky_timer);
    if (doc.symbols_text) |t| doc.editor.allocator.free(t);
    doc.editor.allocator.free(doc.symbols);
}

// ---- Sticky header ---------------------------------------------------------------

const sticky_max_bytes = 1024 * 1024;

fn rebuildSymbols(doc: *Doc) void {
    const gpa = doc.editor.allocator;
    if (doc.symbols_text) |t| gpa.free(t);
    gpa.free(doc.symbols);
    doc.symbols = &.{};
    doc.symbols_text = null;
    doc.symbols_stale = false;
    if (doc.buffer.getCharCount() > sticky_max_bytes) return;
    const text = doc.text(gpa) catch return;
    const lang_id: []const u8 = if (source.language(doc.buffer)) |l| source.languageId(l) else "";
    const lang = outline.languageFor(doc.name(), lang_id);
    if (lang == .other) {
        gpa.free(text);
        return;
    }
    doc.symbols = outline.symbols(gpa, text, lang, 5000) catch {
        gpa.free(text);
        return;
    };
    doc.symbols_text = text;
}

/// Updates the sticky line for the first visible line.
pub fn updateSticky(doc: *Doc) void {
    const self = doc.editor;
    if (!self.sticky) return doc.sticky_label.as(gtk.Widget).setVisible(0);
    if (doc.symbols_stale or doc.symbols_text == null) rebuildSymbols(doc);
    var rect: @import("gdk4").Rectangle = undefined;
    doc.view.getVisibleRect(&rect);
    var it: gtk.TextIter = undefined;
    // Just below the strip itself, so the line it stands for is the one under it.
    _ = doc.view.getIterAtLocation(&it, @max(rect.f_x, 0), @max(rect.f_y, 0));
    const top_line: u32 = @intCast(it.getLine());
    if (top_line == 0 or doc.symbols.len == 0) return doc.sticky_label.as(gtk.Widget).setVisible(0);
    // The indent of that line, in the same steps as a symbol's depth.
    var indent: u8 = 255;
    {
        var ls = it;
        _ = ls.setLineOffset(0);
        var n: u32 = 0;
        var probe = ls;
        while (probe.endsLine() == 0 and (probe.getChar() == ' ' or probe.getChar() == '\t')) : (_ = probe.forwardChar()) n += if (probe.getChar() == '\t') 4 else 1;
        if (probe.endsLine() == 0) indent = @intCast(@min(n / 4, 200));
    }
    const inner = outline.enclosing(doc.symbols, top_line, indent) orelse return doc.sticky_label.as(gtk.Widget).setVisible(0);
    // Not the head itself when it is the top line.
    if (inner.line == top_line) return doc.sticky_label.as(gtk.Widget).setVisible(0);
    // The chain of parents, outermost first (at most three).
    var chain: [3][]const u8 = undefined;
    var n: usize = 0;
    var depth = inner.depth;
    chain[0] = inner.name;
    n = 1;
    var i = doc.symbols.len;
    while (i > 0 and n < 3 and depth > 0) {
        i -= 1;
        const s = doc.symbols[i];
        if (s.line >= inner.line) continue;
        if (s.depth < depth) {
            chain[n] = s.name;
            n += 1;
            depth = s.depth;
        }
    }
    var buf: [400]u8 = undefined;
    var len: usize = 0;
    var k = n;
    while (k > 0) {
        k -= 1;
        const sep = if (len > 0) " › " else "";
        const w = std.fmt.bufPrint(buf[len..], "{s}{s}", .{ sep, chain[k] }) catch break;
        len += w.len;
    }
    buf[@min(len, buf.len - 1)] = 0;
    doc.sticky_label.setText(@ptrCast(&buf));
    doc.sticky_label.as(gtk.Widget).setVisible(1);
}

fn onStickyTimer(data: ?*anyopaque) callconv(.c) c_int {
    const doc: *Doc = @ptrCast(@alignCast(data.?));
    doc.sticky_timer = 0;
    updateSticky(doc);
    return 0;
}

/// The text changed or scrolled: look again shortly.
pub fn stickySoon(doc: *Doc, text_changed: bool) void {
    if (text_changed) doc.symbols_stale = true;
    if (!doc.editor.sticky or doc.sticky_timer != 0) return;
    const delay: c_uint = if (doc.symbols_stale) 300 else 60;
    doc.sticky_timer = glib.timeoutAdd(delay, onStickyTimer, doc);
}
