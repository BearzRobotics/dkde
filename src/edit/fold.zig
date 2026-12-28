// SPDX-License-Identifier: GPL-2.0-or-later
//! Code folding: which lines a fold hides. By indentation (a line is the head of the more-indented lines after it),
//! and for Markdown a heading is the head of everything up to the next heading of the same or higher level. Plain
//! functions over lines of text; the editor hides the lines with a text tag.

const std = @import("std");

pub const Range = struct {
    /// The line that stays visible.
    head: u32,
    /// The last line hidden (inclusive); always after `head`.
    last: u32,
};

fn indentOf(line: []const u8) ?usize {
    var n: usize = 0;
    for (line) |c| {
        if (c == ' ') n += 1 else if (c == '\t') n += 4 else if (c == '\r') {} else return n;
    }
    return null; // blank
}

fn headingLevel(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == '#') n += 1;
    if (n == 0 or n > 6 or n >= line.len or line[n] != ' ') return 0;
    return n;
}

/// The fold with head at `line` in `lines`, or null when there is nothing to hide.
pub fn rangeAt(lines: []const []const u8, line: u32, markdown: bool) ?Range {
    if (line >= lines.len) return null;
    const head = lines[line];
    if (markdown) {
        const level = headingLevel(head);
        if (level == 0) return null;
        var last: ?u32 = null;
        var i: usize = line + 1;
        var in_fence = false;
        while (i < lines.len) : (i += 1) {
            const t = std.mem.trimStart(u8, lines[i], " ");
            if (std.mem.startsWith(u8, t, "```")) in_fence = !in_fence;
            if (!in_fence) {
                const l = headingLevel(lines[i]);
                if (l != 0 and l <= level) break;
            }
            last = @intCast(i);
        }
        // Trailing blank lines stay visible.
        while (last) |l| {
            if (l > line and indentOf(lines[l]) == null) {
                last = if (l == line + 1) null else l - 1;
            } else break;
        }
        const l = last orelse return null;
        return if (l > line) .{ .head = line, .last = l } else null;
    }
    const base = indentOf(head) orelse return null;
    var last: ?u32 = null;
    var i: usize = line + 1;
    while (i < lines.len) : (i += 1) {
        const ind = indentOf(lines[i]) orelse continue; // blank lines belong to whichever block they sit in
        if (ind <= base) break;
        last = @intCast(i);
    }
    const l = last orelse return null;
    return .{ .head = line, .last = l };
}

/// Every line that can be folded, in order (at most `max`). Indentation is read in one pass with a stack (a file
/// indented one more step on every line would take quadratic time asking `rangeAt` for each line).
pub fn heads(gpa: std.mem.Allocator, lines: []const []const u8, markdown: bool, max: usize) ![]Range {
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(gpa);
    if (markdown) {
        for (0..lines.len) |i| {
            if (out.items.len >= max) break;
            if (rangeAt(lines, @intCast(i), markdown)) |r| try out.append(gpa, r);
        }
        return out.toOwnedSlice(gpa);
    }
    const Open = struct { head: u32, base: usize };
    var stack: std.ArrayList(Open) = .empty;
    defer stack.deinit(gpa);
    var prev: ?u32 = null; // the last line with text
    for (lines, 0..) |text, i| {
        const ind = indentOf(text) orelse continue;
        // Blocks that this line ends: they last until the line with text before it.
        while (stack.items.len > 0 and stack.items[stack.items.len - 1].base >= ind) {
            const open = stack.pop().?;
            const last = prev.?;
            if (last > open.head) try out.append(gpa, .{ .head = open.head, .last = last });
        }
        try stack.append(gpa, .{ .head = @intCast(i), .base = ind });
        prev = @intCast(i);
    }
    const end = prev orelse return out.toOwnedSlice(gpa);
    while (stack.pop()) |open| if (end > open.head) try out.append(gpa, .{ .head = open.head, .last = end });
    std.mem.sort(Range, out.items, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.head < b.head;
        }
    }.less);
    if (out.items.len > max) out.shrinkRetainingCapacity(max);
    return out.toOwnedSlice(gpa);
}

/// The head of the fold that contains `line` (the nearest enclosing, or `line` itself when it is a head).
pub fn enclosing(lines: []const []const u8, line: u32, markdown: bool) ?Range {
    if (rangeAt(lines, line, markdown)) |r| return r;
    if (!markdown) return enclosingByIndent(lines, line);
    var i: usize = line;
    while (i > 0) {
        i -= 1;
        if (rangeAt(lines, @intCast(i), markdown)) |r| {
            if (r.last >= line) return r;
        }
    }
    return null;
}

/// The nearest line above `line` whose block takes in `line`: one indented less than everything between them and
/// less than the next line with text at or after `line`. One walk up, one `rangeAt`.
fn enclosingByIndent(lines: []const []const u8, line: u32) ?Range {
    if (line >= lines.len) return null;
    var below = line;
    var least: usize = while (below < lines.len) : (below += 1) {
        if (indentOf(lines[below])) |n| break n;
    } else return null;
    var i: usize = line;
    while (i > 0) {
        i -= 1;
        const ind = indentOf(lines[i]) orelse continue;
        if (ind < least) return rangeAt(lines, @intCast(i), false);
        least = @min(least, ind);
    }
    return null;
}

fn split(a: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try out.append(a, l);
    return out.toOwnedSlice(a);
}

test "indentation folds" {
    const a = std.testing.allocator;
    const lines = try split(a, "fn a() {\n    x;\n\n    if (y) {\n        z;\n    }\n}\nnext\n");
    defer a.free(lines);
    const r = rangeAt(lines, 0, false).?;
    try std.testing.expectEqual(@as(u32, 0), r.head);
    try std.testing.expectEqual(@as(u32, 5), r.last);
    const inner = rangeAt(lines, 3, false).?;
    try std.testing.expectEqual(@as(u32, 4), inner.last);
    try std.testing.expect(rangeAt(lines, 1, false) == null);
    try std.testing.expect(rangeAt(lines, 7, false) == null);
    try std.testing.expect(rangeAt(lines, 99, false) == null);
    const e = enclosing(lines, 4, false).?;
    try std.testing.expectEqual(@as(u32, 3), e.head);
    const all = try heads(a, lines, false, 100);
    defer a.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
}

test "the one-pass heads equal asking each line, and a staircase is quick" {
    const a = std.testing.allocator;
    const samples = [_][]const u8{
        "fn a() {\n    x;\n\n    if (y) {\n        z;\n    }\n}\nnext\n",
        "a\n b\n  c\n d\n\n\te\n  f\ng\n",
        "\n\n  \nx\n",
        "a\n\tb\n    c\n",
    };
    for (samples) |text| {
        const lines = try split(a, text);
        defer a.free(lines);
        const fast = try heads(a, lines, false, 100);
        defer a.free(fast);
        var slow: std.ArrayList(Range) = .empty;
        defer slow.deinit(a);
        for (0..lines.len) |i| if (rangeAt(lines, @intCast(i), false)) |r| try slow.append(a, r);
        try std.testing.expectEqualSlices(Range, slow.items, fast);
        // And the enclosing block of every line is the one asked line by line.
        for (0..lines.len) |i| {
            var plain: ?Range = rangeAt(lines, @intCast(i), false);
            if (plain == null) {
                var j: usize = i;
                while (j > 0) {
                    j -= 1;
                    if (rangeAt(lines, @intCast(j), false)) |r| if (r.last >= i) {
                        plain = r;
                        break;
                    };
                }
            }
            try std.testing.expectEqual(plain, enclosing(lines, @intCast(i), false));
        }
    }
    // 3 000 lines, each indented one more than the last: each answer once, not each line against all the rest.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(a);
    for (0..3000) |i| {
        for (0..i) |_| try big.append(a, ' ');
        try big.appendSlice(a, "x\n");
    }
    const lines = try split(a, big.items);
    defer a.free(lines);
    const many = try heads(a, lines, false, 100_000);
    defer a.free(many);
    try std.testing.expectEqual(@as(usize, 2999), many.len);
}

test "markdown headings fold their section" {
    const a = std.testing.allocator;
    const lines = try split(a, "# One\ntext\n## Sub\nmore\n\n# Two\n```\n# not a heading\n```\n");
    defer a.free(lines);
    const one = rangeAt(lines, 0, true).?;
    try std.testing.expectEqual(@as(u32, 3), one.last);
    const sub = rangeAt(lines, 2, true).?;
    try std.testing.expectEqual(@as(u32, 3), sub.last);
    const two = rangeAt(lines, 5, true).?;
    try std.testing.expectEqual(@as(u32, 8), two.last);
    try std.testing.expect(rangeAt(lines, 1, true) == null);
}

test "fuzz: folding never crashes and stays in range" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [200]u8 = undefined;
            const n = smith.slice(&buf);
            const lines = try split(std.testing.allocator, buf[0..n]);
            defer std.testing.allocator.free(lines);
            for ([_]bool{ false, true }) |md| {
                const hs = try heads(std.testing.allocator, lines, md, 50);
                defer std.testing.allocator.free(hs);
                for (hs) |r| try std.testing.expect(r.last > r.head and r.last < lines.len);
            }
        }
    }.run, .{ .corpus = &.{ "", "a\n  b\n\n  c", "# a\n## b\n", "\t\n\t\t\n" } });
}
