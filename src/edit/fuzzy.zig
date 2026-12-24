// SPDX-License-Identifier: GPL-2.0-or-later
//! Fuzzy matching for the command palette and Go to Symbol: the characters of the query must appear in the text in
//! order (case ignored); a better score for matches that are consecutive, at word starts or near the front.

const std = @import("std");

/// The score of `query` in `text`; null when it is not a subsequence. Higher is better. An empty query matches
/// everything with score 0.
pub fn score(query: []const u8, text: []const u8) ?i32 {
    if (query.len == 0) return 0;
    var total: i32 = 0;
    var ti: usize = 0;
    var prev: ?usize = null;
    for (query) |qc| {
        const q = std.ascii.toLower(qc);
        if (q == ' ') continue;
        var found: ?usize = null;
        while (ti < text.len) : (ti += 1) {
            if (std.ascii.toLower(text[ti]) == q) {
                found = ti;
                break;
            }
        }
        const at = found orelse return null;
        var s: i32 = 10;
        if (prev) |p| if (at == p + 1) {
            s += 15; // consecutive
        };
        if (at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) s += 12; // start of a word
        if (text[at] == qc) s += 2; // same case
        s -= @intCast(@min(at, 20)); // the nearer the front the better
        total += s;
        prev = at;
        ti += 1;
    }
    // Shorter texts first among equals.
    return total * 4 - @as(i32, @intCast(@min(text.len, 200) / 8));
}

pub const Ranked = struct { index: usize, score: i32 };

/// The indices of `items` that match, best first (at most `max`).
pub fn rank(gpa: std.mem.Allocator, query: []const u8, items: []const []const u8, max: usize) ![]Ranked {
    var out: std.ArrayList(Ranked) = .empty;
    errdefer out.deinit(gpa);
    for (items, 0..) |t, i| {
        if (score(query, t)) |s| try out.append(gpa, .{ .index = i, .score = s });
    }
    std.mem.sort(Ranked, out.items, {}, struct {
        fn less(_: void, a: Ranked, b: Ranked) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.index < b.index;
        }
    }.less);
    if (out.items.len > max) out.shrinkRetainingCapacity(max);
    return out.toOwnedSlice(gpa);
}

test "subsequences match, others do not" {
    try std.testing.expect(score("fb", "FooBar") != null);
    try std.testing.expect(score("bf", "FooBar") == null);
    try std.testing.expect(score("", "x") != null);
    try std.testing.expect(score("x", "") == null);
    try std.testing.expect(score("a b", "a_b") != null);
}

test "better matches rank first" {
    const a = std.testing.allocator;
    const items = [_][]const u8{ "Select All", "Save As…", "Save All", "Go to Line" };
    const r = try rank(a, "sa", &items, 10);
    defer a.free(r);
    try std.testing.expect(r.len == 3);
    // "Save As" and "Save All" start with Sa (consecutive); "Select All" matches with a gap.
    try std.testing.expect(r[0].index != 0);
    try std.testing.expectEqual(@as(usize, 0), r[2].index);
    const capped = try rank(a, "", &items, 2);
    defer a.free(capped);
    try std.testing.expectEqual(@as(usize, 2), capped.len);
}

test "fuzz: scoring never crashes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [100]u8 = undefined;
            const n = smith.slice(&buf);
            _ = score(buf[0 .. n / 3], buf[n / 3 ..]);
        }
    }.run, .{});
}
