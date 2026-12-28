// SPDX-License-Identifier: GPL-2.0-or-later
//! Turns an `md.Document` into plain text plus a list of styled ranges, which
//! `main.zig` applies to a GtkTextBuffer. Keeping this free of GTK makes it
//! testable: every range is in characters (code points), as GtkTextBuffer
//! counts them, not in bytes.
//!
//! One renderer serves every source: Markdown, man(7) and mdoc(7) pages all
//! arrive as an `md.Document` (dkman.render.parse).

const std = @import("std");
const md = @import("dkman").md;
const highlight = @import("highlight.zig");
const Allocator = std.mem.Allocator;

pub const Style = enum {
    h1,
    h2,
    h3,
    bold,
    italic,
    code,
    code_block,
    quote,
    link,
    strike,
    term,
    /// Everything that is not a heading: set in under the headings, as on a manual page.
    body,
    /// Colours inside a code block (see highlight.zig).
    syn_keyword,
    syn_string,
    syn_comment,
    syn_number,
    /// A table, laid out in columns (needs a fixed-width font).
    table,
};

pub const Error = Allocator.Error;

const rule = "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}";

pub const Span = struct { start: u32, end: u32, style: Style };

pub const Rendered = struct {
    text: []u8,
    spans: []Span,

    pub fn deinit(self: Rendered, gpa: Allocator) void {
        gpa.free(self.text);
        gpa.free(self.spans);
    }
};

/// The most text a page may render to (a page this long is not readable anyway): output many times the size of
/// the file (nested lists, a table padded to its widest cell) stops here as "not enough memory".
pub const max_text: usize = 32 << 20;

/// The most colour spans kept: past this a code block is left plain.
const max_colour_spans: usize = 50_000;

const Builder = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,
    /// Characters written so far.
    chars: u32 = 0,

    fn put(self: *Builder, s: []const u8) Allocator.Error!void {
        if (s.len > max_text - @min(self.text.items.len, max_text)) return error.OutOfMemory;
        try self.text.appendSlice(self.gpa, s);
        // Invalid UTF-8 cannot come from the parsers, but count bytes then
        // rather than fail: GTK would reject the text first.
        self.chars += @intCast(std.unicode.utf8CountCodepoints(s) catch s.len);
    }

    /// `n` spaces in one step (not a call a space: a wide table would take minutes).
    fn pad(self: *Builder, n: usize) Allocator.Error!void {
        if (n > max_text - @min(self.text.items.len, max_text)) return error.OutOfMemory;
        try self.text.appendNTimes(self.gpa, ' ', n);
        self.chars += @intCast(n);
    }

    fn span(self: *Builder, start: u32, style: Style) Allocator.Error!void {
        if (self.chars > start) try self.spans.append(self.gpa, .{ .start = start, .end = self.chars, .style = style });
    }

    /// Colours the code of a block that starts at character `start` and was written in the language `info` names (or a
    /// shell session, when it begins with a prompt). A language not known is left plain.
    fn colour(self: *Builder, start: u32, info: []const u8, code: []const u8) Allocator.Error!void {
        // Each span costs a tag call on the window's thread: a large block, or a page with many, stays plain.
        if (code.len > 64 << 10 or self.spans.items.len > max_colour_spans) return;
        const lang = if (info.len == 0 and std.mem.startsWith(u8, code, "$ ")) "sh" else info;
        const toks = try highlight.tokens(self.gpa, lang, code);
        defer self.gpa.free(toks);
        // Bytes to characters, walking forward once.
        var byte: usize = 0;
        var chars: u32 = start;
        for (toks) |t| {
            chars += @intCast(std.unicode.utf8CountCodepoints(code[byte..t.start]) catch t.start - byte);
            const from = chars;
            chars += @intCast(std.unicode.utf8CountCodepoints(code[t.start..t.end]) catch t.end - t.start);
            byte = t.end;
            try self.spans.append(self.gpa, .{ .start = from, .end = chars, .style = switch (t.kind) {
                .keyword => .syn_keyword,
                .string => .syn_string,
                .comment => .syn_comment,
                .number => .syn_number,
            } });
        }
    }

    /// Marks the text between the headings. Heading ranges are in order and do not overlap.
    fn indentBody(self: *Builder) Allocator.Error!void {
        var from: u32 = 0;
        const found = self.spans.items.len;
        for (0..found) |i| {
            const s = self.spans.items[i];
            switch (s.style) {
                .h1, .h2, .h3 => {},
                else => continue,
            }
            if (s.start > from) try self.spans.append(self.gpa, .{ .start = from, .end = s.start, .style = .body });
            from = s.end;
        }
        try self.span(from, .body);
    }

    /// Ends a block with a blank line, without stacking blank lines.
    fn blankLine(self: *Builder) Allocator.Error!void {
        const t = self.text.items;
        if (t.len == 0) return;
        if (!std.mem.endsWith(u8, t, "\n")) try self.put("\n");
        if (!std.mem.endsWith(u8, self.text.items, "\n\n")) try self.put("\n");
    }

    fn lineBreak(self: *Builder) Allocator.Error!void {
        if (self.text.items.len > 0 and !std.mem.endsWith(u8, self.text.items, "\n")) try self.put("\n");
    }
};

/// The document as text and styled ranges. The caller frees the result.
pub fn render(gpa: Allocator, doc: *const md.Document) Allocator.Error!Rendered {
    var b: Builder = .{ .gpa = gpa };
    errdefer b.text.deinit(gpa);
    errdefer b.spans.deinit(gpa);

    // Start offsets of the containers being walked, innermost last.
    var starts: std.ArrayList(u32) = .empty;
    defer starts.deinit(gpa);
    // The number the next item of each list being walked gets, innermost last: counted as the walk goes, so a
    // list of a million items is not a million-squared steps, and a list's depth is the length of this.
    var lists: std.ArrayList(u32) = .empty;
    defer lists.deinit(gpa);

    var walker = md.Walker.init(doc.root);
    while (walker.next()) |ev| {
        const node = ev.node;
        if (ev.entering) {
            switch (node.kind) {
                .heading, .emph, .strong, .strikethrough, .link, .block_quote, .deflist_term, .deflist_def => try starts.append(gpa, b.chars),
                .list => try lists.append(gpa, node.list.start),
                .item => {
                    try starts.append(gpa, b.chars);
                    try b.lineBreak();
                    const indent = lists.items.len -| 1;
                    try b.pad(indent * 4);
                    const list = node.parent.?;
                    if (node.task != .none) {
                        try b.put(if (node.task == .checked) "\u{2611} " else "\u{2610} ");
                    } else if (list.list.kind == .ordered) {
                        const n: u32 = if (lists.items.len > 0) lists.items[lists.items.len - 1] else list.list.start;
                        var buf: [16]u8 = undefined;
                        try b.put(std.fmt.bufPrint(&buf, "{d}. ", .{n}) catch "");
                    } else {
                        try b.put("\u{2022} ");
                    }
                    if (lists.items.len > 0) lists.items[lists.items.len - 1] +|= 1;
                },
                .text => try b.put(node.literal),
                .softbreak => try b.put(" "),
                .linebreak => try b.put("\n"),
                .code => {
                    const s = b.chars;
                    try b.put(node.literal);
                    try b.span(s, .code);
                },
                .code_block => {
                    try b.lineBreak();
                    const s = b.chars;
                    try b.put(node.literal);
                    try b.span(s, .code_block);
                    try b.colour(s, node.title, node.literal);
                    try b.blankLine();
                },
                .thematic_break => {
                    try b.lineBreak();
                    try b.put(rule);
                    try b.blankLine();
                },
                .table => {
                    // Laid out here as a whole, then its parts are skipped.
                    try renderTable(&b, node);
                    while (walker.next()) |e| if (e.node == node and !e.entering) break;
                },
                // Raw HTML and front matter are not shown.
                .html_block, .html_inline, .front_matter => {},
                else => {},
            }
        } else {
            switch (node.kind) {
                .heading => {
                    const s = starts.pop().?;
                    try b.span(s, switch (node.level) {
                        1 => .h1,
                        2 => .h2,
                        else => .h3,
                    });
                    try b.blankLine();
                },
                .emph => try b.span(starts.pop().?, .italic),
                .strong => try b.span(starts.pop().?, .bold),
                .strikethrough => try b.span(starts.pop().?, .strike),
                .link => try b.span(starts.pop().?, .link),
                .block_quote, .deflist_def => {
                    try b.span(starts.pop().?, .quote);
                },
                .deflist_term => {
                    try b.span(starts.pop().?, .term);
                    try b.lineBreak();
                },
                .item => {
                    _ = starts.pop();
                    try b.lineBreak();
                },
                .paragraph => {
                    // A paragraph in a tight list item ends with a single newline.
                    const tight = if (node.parent) |p| (p.kind == .item and p.parent.?.list.tight) else false;
                    if (tight) try b.lineBreak() else try b.blankLine();
                },
                .list => {
                    _ = lists.pop();
                    if (node.parent == null or node.parent.?.kind != .item) try b.blankLine();
                },
                else => {},
            }
        }
    }

    // Trailing blank lines are noise at the end of the page.
    while (b.text.items.len > 1 and std.mem.endsWith(u8, b.text.items, "\n\n")) {
        _ = b.text.pop();
        b.chars -= 1;
    }
    for (b.spans.items) |*s| s.end = @min(s.end, b.chars);
    try b.indentBody();

    const text = try b.text.toOwnedSlice(gpa);
    errdefer gpa.free(text);
    return .{ .text = text, .spans = try b.spans.toOwnedSlice(gpa) };
}

/// The text of a table cell, without its styling.
fn cellText(gpa: Allocator, cell: *const md.Node, out: *std.ArrayList(u8)) Allocator.Error!void {
    var child = cell.first_child;
    while (child) |c| : (child = c.next) {
        switch (c.kind) {
            .text, .code => try out.appendSlice(gpa, c.literal),
            .softbreak, .linebreak => try out.append(gpa, ' '),
            else => try cellText(gpa, c, out),
        }
    }
}

fn width(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// A table in aligned columns: cells padded to their column's width, the
/// header row bold with a rule under it.
fn renderTable(b: *Builder, table: *const md.Node) Allocator.Error!void {
    const gpa = b.gpa;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const Row = struct { cells: [][]const u8, header: bool };
    var rows: std.ArrayList(Row) = .empty;
    var aligns: std.ArrayList(@TypeOf(table.align_)) = .empty;
    var widths: std.ArrayList(usize) = .empty;
    var row_node = table.first_child;
    while (row_node) |r| : (row_node = r.next) {
        if (r.kind != .table_row) continue;
        var cells: std.ArrayList([]const u8) = .empty;
        var cell = r.first_child;
        var col: usize = 0;
        while (cell) |c| : (cell = c.next) {
            var text: std.ArrayList(u8) = .empty;
            try cellText(a, c, &text);
            const trimmed = std.mem.trim(u8, text.items, " ");
            try cells.append(a, trimmed);
            if (col >= widths.items.len) {
                try widths.append(a, 0);
                try aligns.append(a, c.align_);
            }
            widths.items[col] = @max(widths.items[col], width(trimmed));
            col += 1;
        }
        try rows.append(a, .{ .cells = cells.items, .header = r.header });
    }
    if (rows.items.len == 0) return;

    try b.lineBreak();
    const start = b.chars;
    for (rows.items) |row| {
        const row_start = b.chars;
        for (widths.items, 0..) |w, i| {
            if (i > 0) try b.put(" \u{2502} ");
            const cell = if (i < row.cells.len) row.cells[i] else "";
            const pad = w - @min(w, width(cell));
            const left = switch (aligns.items[i]) {
                .right => pad,
                .center => pad / 2,
                else => 0,
            };
            try b.pad(left);
            try b.put(cell);
            // No trailing spaces at the end of a line.
            if (i + 1 < widths.items.len) try b.pad(pad - left);
        }
        if (row.header) try b.span(row_start, .bold);
        try b.put("\n");
        if (row.header) {
            for (widths.items, 0..) |w, i| {
                if (i > 0) try b.put("\u{2500}\u{253C}\u{2500}");
                for (0..w) |_| try b.put("\u{2500}");
            }
            try b.put("\n");
        }
    }
    try b.span(start, .table);
    try b.blankLine();
}

fn parseForTest(gpa: Allocator, source: []const u8) !md.Document {
    return md.Document.parse(gpa, source, .{ .extensions = md.Extensions.all });
}

fn hasSpan(r: Rendered, style: Style, want: []const u8) bool {
    for (r.spans) |s| {
        if (s.style != style) continue;
        // ASCII test input: characters are bytes.
        if (std.mem.eql(u8, r.text[s.start..s.end], want)) return true;
    }
    return false;
}

test "headings, emphasis and code get ranges" {
    const t = std.testing;
    var doc = try parseForTest(t.allocator, "# Title\n\nSome *slanted* and **heavy** and `mono` text.\n");
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expectEqualStrings("Title\n\nSome slanted and heavy and mono text.\n", r.text);
    try t.expect(hasSpan(r, .h1, "Title"));
    try t.expect(hasSpan(r, .italic, "slanted"));
    try t.expect(hasSpan(r, .bold, "heavy"));
    try t.expect(hasSpan(r, .code, "mono"));
}

test "text is set in under the headings, which stay at the margin" {
    const t = std.testing;
    var doc = try parseForTest(t.allocator, "# One\n\nfirst\n\n## Two\n\nsecond\n");
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expect(hasSpan(r, .body, "\n\nfirst\n\n"));
    try t.expect(hasSpan(r, .body, "\n\nsecond\n"));
    for (r.spans) |s| {
        if (s.style != .body) continue;
        try t.expect(std.mem.indexOf(u8, r.text[s.start..s.end], "One") == null);
        try t.expect(std.mem.indexOf(u8, r.text[s.start..s.end], "Two") == null);
    }
}

test "lists are numbered and nested" {
    const t = std.testing;
    var doc = try parseForTest(t.allocator, "1. one\n2. two\n   - inner\n\n- dot\n");
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, r.text, "1. one\n") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "2. two\n") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "    \u{2022} inner\n") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "\u{2022} dot") != null);
}

test "ranges count characters, not bytes" {
    const t = std.testing;
    var doc = try parseForTest(t.allocator, "caf\u{e9} **bold**\n");
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    const bold = for (r.spans) |s| {
        if (s.style == .bold) break s;
    } else return error.TestUnexpectedResult;
    try t.expectEqual(@as(u32, 5), bold.start);
    try t.expectEqual(@as(u32, 9), bold.end);
}

test "man pages render through the same path" {
    const t = std.testing;
    var doc = try @import("dkman").render.parse(t.allocator, .man, ".TH A 1\n.SH NAME\na \\- a thing\n");
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, r.text, "a - a thing") != null);
}

test "empty and plain documents give empty text" {
    const t = std.testing;
    var doc = try @import("dkman").render.parse(t.allocator, .plain, "x");
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), r.text.len);
}

test "tables are laid out in columns" {
    const t = std.testing;
    var doc = try parseForTest(t.allocator, "| Key | Default |\n|---|---:|\n| width | 380 |\n| a | 5 |\n");
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, r.text, "Key   \u{2502} Default\n") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "width \u{2502}     380\n") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "a     \u{2502}       5") != null);
    // The header row is bold: 15 characters from the start.
    const bold = for (r.spans) |sp| {
        if (sp.style == .bold) break sp;
    } else return error.TestUnexpectedResult;
    try t.expectEqual(@as(u32, 0), bold.start);
    try t.expectEqual(@as(u32, 15), bold.end);
}

test "a long numbered list is numbered right, and starts where it says" {
    const t = std.testing;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(t.allocator);
    try src.appendSlice(t.allocator, "5. first\n");
    for (6..3001) |i| try src.print(t.allocator, "{d}. item\n", .{i});
    var doc = try parseForTest(t.allocator, src.items);
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, r.text, "5. first\n") != null);
    try t.expect(std.mem.indexOf(u8, r.text, "3000. item") != null);
    // A second list counts from its own start, not on from the first.
    var doc2 = try parseForTest(t.allocator, "1. a\n2. b\n\ntext\n\n1. c\n");
    defer doc2.deinit();
    const r2 = try render(t.allocator, &doc2);
    defer r2.deinit(t.allocator);
    try t.expect(std.mem.indexOf(u8, r2.text, "1. c") != null);
}

test "code blocks get colours by their language, counted in characters" {
    const t = std.testing;
    var doc = try parseForTest(t.allocator, "```zig\nconst x = 1; // caf\u{e9}\n```\n");
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expect(hasSpan(r, .syn_keyword, "const"));
    try t.expect(hasSpan(r, .syn_number, "1"));
    // "// caf\u{e9}" is seven characters but eight bytes: spans count characters.
    const comment = for (r.spans) |s| {
        if (s.style == .syn_comment) break s;
    } else return error.TestUnexpectedResult;
    try t.expectEqual(@as(u32, 7), comment.end - comment.start);
}

test "a block without a language is plain, a shell prompt makes it shell" {
    const t = std.testing;
    var plain = try parseForTest(t.allocator, "```\nif x then 1\n```\n");
    defer plain.deinit();
    const r1 = try render(t.allocator, &plain);
    defer r1.deinit(t.allocator);
    try t.expect(!hasSpan(r1, .syn_keyword, "if"));
    var shell = try parseForTest(t.allocator, "```\n$ echo hi # note\n```\n");
    defer shell.deinit();
    const r2 = try render(t.allocator, &shell);
    defer r2.deinit(t.allocator);
    try t.expect(hasSpan(r2, .syn_comment, "# note"));
}

test "output many times the file is stopped, not built" {
    const t = std.testing;
    // A table with one very wide cell and many short rows: every row would be padded to the widest.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(t.allocator);
    try src.appendSlice(t.allocator, "| a | b |\n|---|---|\n| ");
    try src.appendNTimes(t.allocator, 'x', 1 << 20);
    try src.appendSlice(t.allocator, " | y |\n");
    for (0..2000) |_| try src.appendSlice(t.allocator, "| z | w |\n");
    var doc = try parseForTest(t.allocator, src.items);
    defer doc.deinit();
    try t.expectError(error.OutOfMemory, render(t.allocator, &doc));
}

test "a block of code too large to colour is left plain" {
    const t = std.testing;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(t.allocator);
    try src.appendSlice(t.allocator, "```c\n");
    for (0..20_000) |_| try src.appendSlice(t.allocator, "if 1 \"s\" ");
    try src.appendSlice(t.allocator, "\n```\n");
    var doc = try parseForTest(t.allocator, src.items);
    defer doc.deinit();
    const r = try render(t.allocator, &doc);
    defer r.deinit(t.allocator);
    try t.expect(!hasSpan(r, .syn_keyword, "if"));
}
