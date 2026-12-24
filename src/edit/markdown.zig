// SPDX-License-Identifier: GPL-2.0-or-later
//! A small Markdown reader for the preview pane: headings, paragraphs, bullet and numbered lists, block quotes,
//! fenced code, rules, and inside a line `code`, **bold**, *italic* and [links](url). Not all of CommonMark (no
//! tables, nested lists or HTML): it turns text into styled runs for a text view. Plain functions.

const std = @import("std");

pub const Style = enum { normal, h1, h2, h3, h4, bold, italic, code, code_block, link, quote, rule, bullet };

/// A piece of text with one style; `text` points into the source or into the arena given to `render`.
pub const Run = struct { text: []const u8, style: Style = .normal };

pub const max_runs = 50_000;

/// The runs for `source`, with line breaks between blocks inside the runs' text. Everything allocated is in `arena`.
pub fn render(arena: std.mem.Allocator, source: []const u8) ![]Run {
    var out: std.ArrayList(Run) = .empty;
    var in_fence = false;
    var para_open = false;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw| {
        if (out.items.len >= max_runs) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const t = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) {
            in_fence = !in_fence;
            para_open = false;
            continue;
        }
        if (in_fence) {
            try out.append(arena, .{ .text = try std.fmt.allocPrint(arena, "{s}\n", .{line}), .style = .code_block });
            continue;
        }
        if (t.len == 0) {
            if (para_open) try out.append(arena, .{ .text = "\n\n" });
            para_open = false;
            continue;
        }
        // Heading.
        var hashes: usize = 0;
        while (hashes < t.len and t[hashes] == '#') hashes += 1;
        if (hashes >= 1 and hashes <= 6 and hashes < t.len and t[hashes] == ' ') {
            const style: Style = switch (hashes) {
                1 => .h1,
                2 => .h2,
                3 => .h3,
                else => .h4,
            };
            try out.append(arena, .{ .text = try std.fmt.allocPrint(arena, "{s}\n", .{std.mem.trim(u8, t[hashes + 1 ..], " #")}), .style = style });
            para_open = false;
            continue;
        }
        // Rule.
        if (isRule(t)) {
            try out.append(arena, .{ .text = "────────────────────────────────\n", .style = .rule });
            para_open = false;
            continue;
        }
        // Quote.
        if (t[0] == '>') {
            const body = std.mem.trimStart(u8, t[1..], " ");
            try out.append(arena, .{ .text = "▎ ", .style = .quote });
            try inline_runs(arena, &out, body, .quote);
            try out.append(arena, .{ .text = "\n", .style = .quote });
            para_open = false;
            continue;
        }
        // Lists.
        if ((t[0] == '-' or t[0] == '*' or t[0] == '+') and t.len > 1 and t[1] == ' ') {
            const depth = (line.len - t.len) / 2;
            try out.append(arena, .{ .text = try indentText(arena, depth, "• "), .style = .bullet });
            try inline_runs(arena, &out, std.mem.trimStart(u8, t[2..], " "), .normal);
            try out.append(arena, .{ .text = "\n" });
            para_open = false;
            continue;
        }
        var digits: usize = 0;
        while (digits < t.len and std.ascii.isDigit(t[digits])) digits += 1;
        if (digits > 0 and digits < 6 and digits + 1 < t.len and t[digits] == '.' and t[digits + 1] == ' ') {
            const depth = (line.len - t.len) / 2;
            const marker = try std.fmt.allocPrint(arena, "{s}{s}. ", .{ try indentText(arena, depth, ""), t[0..digits] });
            try out.append(arena, .{ .text = marker, .style = .bullet });
            try inline_runs(arena, &out, std.mem.trimStart(u8, t[digits + 2 ..], " "), .normal);
            try out.append(arena, .{ .text = "\n" });
            para_open = false;
            continue;
        }
        // A paragraph line; lines of one paragraph join with a space.
        if (para_open) try out.append(arena, .{ .text = " " });
        try inline_runs(arena, &out, t, .normal);
        para_open = true;
    }
    if (para_open) try out.append(arena, .{ .text = "\n" });
    return out.toOwnedSlice(arena);
}

fn indentText(arena: std.mem.Allocator, depth: usize, tail: []const u8) ![]const u8 {
    const n = @min(depth, 8) * 2;
    const buf = try arena.alloc(u8, n + tail.len);
    @memset(buf[0..n], ' ');
    @memcpy(buf[n..], tail);
    return buf;
}

fn isRule(t: []const u8) bool {
    if (t.len < 3) return false;
    const c = t[0];
    if (c != '-' and c != '*' and c != '_') return false;
    for (t) |x| if (x != c and x != ' ') return false;
    return true;
}

/// Splits one line into runs for `code`, **bold**, *italic*, __bold__, _italic_ and [text](url); `base` is the
/// style around them.
fn inline_runs(arena: std.mem.Allocator, out: *std.ArrayList(Run), text: []const u8, base: Style) !void {
    var i: usize = 0;
    var start: usize = 0;
    while (i < text.len) {
        const c = text[i];
        var consumed: usize = 0;
        var style: Style = base;
        var inner: []const u8 = "";
        if (c == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |e| {
                style = .code;
                inner = text[i + 1 .. e];
                consumed = e + 1 - i;
            }
        } else if ((c == '*' or c == '_') and i + 1 < text.len and text[i + 1] == c) {
            const pat = text[i .. i + 2];
            if (std.mem.indexOfPos(u8, text, i + 2, pat)) |e| if (e > i + 2) {
                style = .bold;
                inner = text[i + 2 .. e];
                consumed = e + 2 - i;
            };
        } else if (c == '*' or (c == '_' and (i == 0 or !std.ascii.isAlphanumeric(text[i - 1])))) {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, c)) |e| if (e > i + 1 and text[i + 1] != ' ') {
                style = .italic;
                inner = text[i + 1 .. e];
                consumed = e + 1 - i;
            };
        } else if (c == '[') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, ']')) |close| {
                if (close + 1 < text.len and text[close + 1] == '(') {
                    if (std.mem.indexOfScalarPos(u8, text, close + 2, ')')) |e| {
                        style = .link;
                        inner = text[i + 1 .. close];
                        consumed = e + 1 - i;
                    }
                }
            }
        }
        if (consumed == 0) {
            i += 1;
            continue;
        }
        if (i > start) try out.append(arena, .{ .text = text[start..i], .style = base });
        if (out.items.len >= max_runs) return;
        try out.append(arena, .{ .text = inner, .style = style });
        i += consumed;
        start = i;
    }
    if (start < text.len) try out.append(arena, .{ .text = text[start..], .style = base });
}

fn plain(arena: std.mem.Allocator, runs: []const Run) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (runs) |r| try out.appendSlice(arena, r.text);
    return out.items;
}

test "headings, paragraphs and inline styles" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const runs = try render(a, "# Title\nSome *italic* and **bold** and `code`\ncontinued [site](http://x.y).\n\n- one\n- two\n1. first\n> quote\n---\n");
    try std.testing.expectEqual(Style.h1, runs[0].style);
    try std.testing.expectEqualStrings("Title\n", runs[0].text);
    const all = try plain(a, runs);
    try std.testing.expectEqualStrings("Title\nSome italic and bold and code continued site.\n\n• one\n• two\n1. first\n▎ quote\n────────────────────────────────\n", all);
    var saw_bold = false;
    var saw_link = false;
    for (runs) |r| {
        if (r.style == .bold) saw_bold = std.mem.eql(u8, r.text, "bold");
        if (r.style == .link) saw_link = std.mem.eql(u8, r.text, "site");
    }
    try std.testing.expect(saw_bold and saw_link);
}

test "code fences keep their text and ignore markup" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const runs = try render(a, "```zig\n# not a heading *x*\n```\nafter");
    try std.testing.expectEqual(Style.code_block, runs[0].style);
    try std.testing.expectEqualStrings("# not a heading *x*\n", runs[0].text);
    try std.testing.expectEqualStrings("after", runs[1].text);
}

test "unclosed markers stay as text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const runs = try render(a, "a *b and `c and [d](e and snake_case_name");
    const all = try plain(a, runs);
    try std.testing.expectEqualStrings("a *b and `c and [d](e and snake_case_name\n", all);
}

test "fuzz: rendering never crashes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [200]u8 = undefined;
            const n = smith.slice(&buf);
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            _ = try render(arena_state.allocator(), buf[0..n]);
        }
    }.run, .{ .corpus = &.{ "", "**", "[", "[](", "```", "> >", "1.", "- ", "___", "*\n*" } });
}
