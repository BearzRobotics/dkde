// SPDX-License-Identifier: GPL-2.0-or-later
//! Line differences: between two texts (Compare), and the hunks `git diff` reports (the gutter). Plain functions.

const std = @import("std");

pub const Kind = enum { added, changed, removed };

/// A run of lines in the NEW text. A removal has `count = 0` and `line` is the line after which text vanished (the
/// line it sits above; `removed` hunks mark the gap).
pub const Hunk = struct { kind: Kind, line: u32, count: u32 };

/// The hunks of a `git diff -U0` output for one file: from each `@@ -a,b +c,d @@` header.
pub fn parseGitHunks(gpa: std.mem.Allocator, diff_text: []const u8, max: usize) ![]Hunk {
    var out: std.ArrayList(Hunk) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, diff_text, '\n');
    while (lines.next()) |l| {
        if (out.items.len >= max) break;
        if (!std.mem.startsWith(u8, l, "@@ -")) continue;
        const end = std.mem.indexOf(u8, l[3..], " @@") orelse continue;
        const body = l[3 .. 3 + end];
        const plus = std.mem.indexOf(u8, body, " +") orelse continue;
        const old = body[1..plus];
        const new = body[plus + 2 ..];
        const old_n = rangeCount(old) orelse continue;
        const new_start = rangeStart(new) orelse continue;
        const new_n = rangeCount(new) orelse continue;
        if (new_n == 0) {
            try out.append(gpa, .{ .kind = .removed, .line = new_start, .count = 0 });
        } else {
            try out.append(gpa, .{ .kind = if (old_n == 0) .added else .changed, .line = if (new_start > 0) new_start - 1 else 0, .count = new_n });
        }
    }
    return out.toOwnedSlice(gpa);
}

fn rangeStart(s: []const u8) ?u32 {
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse s.len;
    return std.fmt.parseInt(u32, s[0..comma], 10) catch null;
}

fn rangeCount(s: []const u8) ?u32 {
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return 1;
    return std.fmt.parseInt(u32, s[comma + 1 ..], 10) catch null;
}

pub const max_lines = 20_000;

pub const Op = enum { same, add, del };
pub const Line = struct { op: Op, text: []const u8 };

/// A line diff of `old` and `new` by longest common subsequence, as a sequence of same/add/del lines. Texts of more
/// than `max_lines` lines (either) give `error.TooLarge`: the table would not fit.
pub fn lineDiff(gpa: std.mem.Allocator, old: []const u8, new: []const u8) ![]Line {
    var a_lines: std.ArrayList([]const u8) = .empty;
    defer a_lines.deinit(gpa);
    var b_lines: std.ArrayList([]const u8) = .empty;
    defer b_lines.deinit(gpa);
    var ia = std.mem.splitScalar(u8, old, '\n');
    while (ia.next()) |l| try a_lines.append(gpa, l);
    var ib = std.mem.splitScalar(u8, new, '\n');
    while (ib.next()) |l| try b_lines.append(gpa, l);
    const n = a_lines.items.len;
    const m = b_lines.items.len;
    if (n > max_lines or m > max_lines) return error.TooLarge;
    // Trim the common start and end: most edits are small.
    var head: usize = 0;
    while (head < n and head < m and std.mem.eql(u8, a_lines.items[head], b_lines.items[head])) head += 1;
    var tail: usize = 0;
    while (tail < n - head and tail < m - head and std.mem.eql(u8, a_lines.items[n - 1 - tail], b_lines.items[m - 1 - tail])) tail += 1;
    const an = n - head - tail;
    const bn = m - head - tail;
    if (@as(u64, an) * @as(u64, bn) > 16_000_000) return error.TooLarge;
    const cols = bn + 1;
    const table = try gpa.alloc(u32, (an + 1) * cols);
    defer gpa.free(table);
    @memset(table, 0);
    var i: usize = an;
    while (i > 0) {
        i -= 1;
        var j: usize = bn;
        while (j > 0) {
            j -= 1;
            table[i * cols + j] = if (std.mem.eql(u8, a_lines.items[head + i], b_lines.items[head + j]))
                table[(i + 1) * cols + j + 1] + 1
            else
                @max(table[(i + 1) * cols + j], table[i * cols + j + 1]);
        }
    }
    var out: std.ArrayList(Line) = .empty;
    errdefer out.deinit(gpa);
    for (0..head) |k| try out.append(gpa, .{ .op = .same, .text = a_lines.items[k] });
    var x: usize = 0;
    var y: usize = 0;
    while (x < an and y < bn) {
        if (std.mem.eql(u8, a_lines.items[head + x], b_lines.items[head + y])) {
            try out.append(gpa, .{ .op = .same, .text = a_lines.items[head + x] });
            x += 1;
            y += 1;
        } else if (table[(x + 1) * cols + y] >= table[x * cols + y + 1]) {
            try out.append(gpa, .{ .op = .del, .text = a_lines.items[head + x] });
            x += 1;
        } else {
            try out.append(gpa, .{ .op = .add, .text = b_lines.items[head + y] });
            y += 1;
        }
    }
    while (x < an) : (x += 1) try out.append(gpa, .{ .op = .del, .text = a_lines.items[head + x] });
    while (y < bn) : (y += 1) try out.append(gpa, .{ .op = .add, .text = b_lines.items[head + y] });
    for (0..tail) |k| try out.append(gpa, .{ .op = .same, .text = a_lines.items[n - tail + k] });
    return out.toOwnedSlice(gpa);
}

/// A unified diff (3 lines of context) of old and new, headed by the two names; empty when they are equal.
pub fn unified(gpa: std.mem.Allocator, old_name: []const u8, new_name: []const u8, old: []const u8, new: []const u8) ![]u8 {
    const lines = try lineDiff(gpa, old, new);
    defer gpa.free(lines);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var any = false;
    for (lines) |l| if (l.op != .same) {
        any = true;
        break;
    };
    if (!any) return out.toOwnedSlice(gpa);
    try out.print(gpa, "--- {s}\n+++ {s}\n", .{ old_name, new_name });
    const context = 3;
    var i: usize = 0;
    var old_line: usize = 1;
    var new_line: usize = 1;
    // Positions of the first old and new line of each line index.
    var pos_old = try gpa.alloc(usize, lines.len + 1);
    defer gpa.free(pos_old);
    var pos_new = try gpa.alloc(usize, lines.len + 1);
    defer gpa.free(pos_new);
    for (lines, 0..) |l, k| {
        pos_old[k] = old_line;
        pos_new[k] = new_line;
        if (l.op != .add) old_line += 1;
        if (l.op != .del) new_line += 1;
    }
    pos_old[lines.len] = old_line;
    pos_new[lines.len] = new_line;
    while (i < lines.len) {
        if (lines[i].op == .same) {
            i += 1;
            continue;
        }
        const start = i -| context;
        var end = i;
        var last_change = i;
        while (end < lines.len and end <= last_change + context * 2 + 1) : (end += 1) {
            if (lines[end].op != .same) last_change = end;
        }
        end = @min(lines.len, last_change + context + 1);
        var old_n: usize = 0;
        var new_n: usize = 0;
        for (lines[start..end]) |l| {
            if (l.op != .add) old_n += 1;
            if (l.op != .del) new_n += 1;
        }
        try out.print(gpa, "@@ -{d},{d} +{d},{d} @@\n", .{ pos_old[start], old_n, pos_new[start], new_n });
        for (lines[start..end]) |l| {
            try out.append(gpa, switch (l.op) {
                .same => ' ',
                .add => '+',
                .del => '-',
            });
            try out.appendSlice(gpa, l.text);
            try out.append(gpa, '\n');
        }
        i = end;
    }
    return out.toOwnedSlice(gpa);
}

test "git hunks" {
    const a = std.testing.allocator;
    const t =
        \\diff --git a/x b/x
        \\--- a/x
        \\+++ b/x
        \\@@ -3,0 +4,2 @@ fn
        \\+a
        \\+b
        \\@@ -10 +11 @@
        \\-old
        \\+new
        \\@@ -20,3 +21,0 @@
        \\-gone
    ;
    const h = try parseGitHunks(a, t, 100);
    defer a.free(h);
    try std.testing.expectEqual(@as(usize, 3), h.len);
    try std.testing.expectEqual(Kind.added, h[0].kind);
    try std.testing.expectEqual(@as(u32, 3), h[0].line);
    try std.testing.expectEqual(@as(u32, 2), h[0].count);
    try std.testing.expectEqual(Kind.changed, h[1].kind);
    try std.testing.expectEqual(@as(u32, 10), h[1].line);
    try std.testing.expectEqual(Kind.removed, h[2].kind);
    try std.testing.expectEqual(@as(u32, 21), h[2].line);
    const none = try parseGitHunks(a, "@@ -x +y @@\n@@ -1 +\n@@", 10);
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "line diff finds the smallest edit" {
    const a = std.testing.allocator;
    const d = try lineDiff(a, "a\nb\nc\nd", "a\nc\nx\nd");
    defer a.free(d);
    const want = [_]struct { op: Op, text: []const u8 }{ .{ .op = .same, .text = "a" }, .{ .op = .del, .text = "b" }, .{ .op = .same, .text = "c" }, .{ .op = .add, .text = "x" }, .{ .op = .same, .text = "d" } };
    try std.testing.expectEqual(want.len, d.len);
    for (want, d) |w, g| {
        try std.testing.expectEqual(w.op, g.op);
        try std.testing.expectEqualStrings(w.text, g.text);
    }
    const same = try lineDiff(a, "x\ny", "x\ny");
    defer a.free(same);
    for (same) |l| try std.testing.expectEqual(Op.same, l.op);
}

test "unified diff" {
    const a = std.testing.allocator;
    const u = try unified(a, "a/f", "b/f", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10", "1\n2\n3\n4\nFIVE\n6\n7\n8\n9\n10");
    defer a.free(u);
    try std.testing.expectEqualStrings("--- a/f\n+++ b/f\n@@ -2,7 +2,7 @@\n 2\n 3\n 4\n-5\n+FIVE\n 6\n 7\n 8\n", u);
    const eq = try unified(a, "a", "b", "same", "same");
    defer a.free(eq);
    try std.testing.expectEqual(@as(usize, 0), eq.len);
}

test "fuzz: diffing any two texts reproduces the new one" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var x: [60]u8 = undefined;
            var y: [60]u8 = undefined;
            const nx = smith.slice(&x);
            const ny = smith.slice(&y);
            // Few distinct characters so that lines repeat.
            for (x[0..nx]) |*c| c.* = "ab\n"[c.* % 3];
            for (y[0..ny]) |*c| c.* = "ab\n"[c.* % 3];
            const d = try lineDiff(std.testing.allocator, x[0..nx], y[0..ny]);
            defer std.testing.allocator.free(d);
            var rebuilt: std.ArrayList(u8) = .empty;
            defer rebuilt.deinit(std.testing.allocator);
            var first = true;
            for (d) |l| {
                if (l.op == .del) continue;
                if (!first) try rebuilt.append(std.testing.allocator, '\n');
                first = false;
                try rebuilt.appendSlice(std.testing.allocator, l.text);
            }
            try std.testing.expectEqualStrings(y[0..ny], rebuilt.items);
        }
    }.run, .{ .corpus = &.{ "", "a\nb", "\n\n" } });
}
