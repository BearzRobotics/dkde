// SPDX-License-Identifier: GPL-2.0-or-later
//! Brackets: finding the partner of a bracket, and the rules for closing one as it is typed. Plain functions over
//! UTF-8 bytes (a bracket is ASCII, so a byte offset is enough), no window.

const std = @import("std");

pub fn closerOf(open: u8) ?u8 {
    return switch (open) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        else => null,
    };
}

pub fn openerOf(close: u8) ?u8 {
    return switch (close) {
        ')' => '(',
        ']' => '[',
        '}' => '{',
        else => null,
    };
}

/// The offset of the bracket that pairs with the one at `at`, or null (not a bracket, or no partner). Brackets of
/// the other kinds are ignored; quotes and comments are not understood, so one inside a string can mislead, as in
/// most editors' plain mode. Looks at most `limit` bytes away.
pub fn matching(text: []const u8, at: usize, limit: usize) ?usize {
    if (at >= text.len) return null;
    const c = text[at];
    if (closerOf(c)) |want| {
        var depth: usize = 0;
        var i = at + 1;
        const end = @min(text.len, at + 1 + limit);
        while (i < end) : (i += 1) {
            if (text[i] == c) depth += 1 else if (text[i] == want) {
                if (depth == 0) return i;
                depth -= 1;
            }
        }
        return null;
    }
    if (openerOf(c)) |want| {
        var depth: usize = 0;
        var i = at;
        const start = at -| limit;
        while (i > start) {
            i -= 1;
            if (text[i] == c) depth += 1 else if (text[i] == want) {
                if (depth == 0) return i;
                depth -= 1;
            }
        }
        return null;
    }
    return null;
}

/// The bracket to jump from: the one at the cursor, else the one just before it.
pub fn bracketNear(text: []const u8, cursor: usize) ?usize {
    if (cursor < text.len and (closerOf(text[cursor]) != null or openerOf(text[cursor]) != null)) return cursor;
    if (cursor > 0 and cursor <= text.len and (closerOf(text[cursor - 1]) != null or openerOf(text[cursor - 1]) != null)) return cursor - 1;
    return null;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

pub const Typed = enum {
    /// Let the character be inserted as usual.
    plain,
    /// Insert the character and its closing partner, the cursor between.
    pair,
    /// The character is the closer already after the cursor: move over it.
    skip,
};

/// What to do when `c` is typed with `before` the text before the cursor and `after` the text after it, in a
/// line. A quote after a letter is an apostrophe, not an opening quote. Nothing is paired in front of a word.
pub fn typed(c: u8, before: []const u8, after: []const u8) Typed {
    const next: ?u8 = if (after.len > 0) after[0] else null;
    const prev: ?u8 = if (before.len > 0) before[before.len - 1] else null;
    if (openerOf(c) != null or c == '"' or c == '\'' or c == '`') {
        // Typing the closer (or the same quote) in front of it just moves on.
        if (next != null and next.? == c and (c == '"' or c == '\'' or c == '`' or openerOf(c) != null)) return .skip;
    }
    if (closerOf(c) != null) {
        if (next != null and next.? == closerOf(c).?) return .pair;
        return if (next == null or !isWord(next.?)) .pair else .plain;
    }
    if (c == '"' or c == '\'' or c == '`') {
        if (prev != null and isWord(prev.?)) return .plain;
        if (next != null and isWord(next.?)) return .plain;
        return .pair;
    }
    return .plain;
}

test "matching finds partners in both directions and respects nesting" {
    const t = "f(a[1], (b)) { x }";
    try std.testing.expectEqual(@as(?usize, 11), matching(t, 1, 100));
    try std.testing.expectEqual(@as(?usize, 1), matching(t, 11, 100));
    try std.testing.expectEqual(@as(?usize, 17), matching(t, 13, 100));
    try std.testing.expectEqual(@as(?usize, 13), matching(t, 17, 100));
    try std.testing.expectEqual(@as(?usize, null), matching("(a", 0, 100));
    try std.testing.expectEqual(@as(?usize, null), matching("a)", 1, 100));
    try std.testing.expectEqual(@as(?usize, null), matching("abc", 1, 100));
    try std.testing.expectEqual(@as(?usize, null), matching("", 0, 100));
    // The distance limit.
    try std.testing.expectEqual(@as(?usize, null), matching("(     )", 0, 3));
    try std.testing.expectEqual(@as(?usize, null), matching("(     )", 6, 3));
}

test "the bracket near the cursor" {
    try std.testing.expectEqual(@as(?usize, 0), bracketNear("(a)", 0));
    try std.testing.expectEqual(@as(?usize, 2), bracketNear("(a)", 3));
    try std.testing.expectEqual(@as(?usize, null), bracketNear("abc", 1));
    try std.testing.expectEqual(@as(?usize, null), bracketNear("", 0));
}

test "closing brackets and quotes as they are typed" {
    try std.testing.expectEqual(Typed.pair, typed('(', "foo", ""));
    try std.testing.expectEqual(Typed.pair, typed('(', "foo", " bar"));
    try std.testing.expectEqual(Typed.plain, typed('(', "foo", "bar"));
    try std.testing.expectEqual(Typed.skip, typed(')', "foo(x", ")"));
    try std.testing.expectEqual(Typed.plain, typed('a', "", ""));
    try std.testing.expectEqual(Typed.pair, typed('"', "x = ", ""));
    try std.testing.expectEqual(Typed.plain, typed('\'', "don", "t"));
    try std.testing.expectEqual(Typed.plain, typed('\'', "don", ""));
    try std.testing.expectEqual(Typed.skip, typed('"', "x = \"abc", "\""));
}

test "fuzz: brackets never read outside the text" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [120]u8 = undefined;
            const n = smith.slice(&buf);
            const at = smith.valueRangeAtMost(u8, 0, 130);
            _ = matching(buf[0..n], at, 50);
            _ = bracketNear(buf[0..n], at);
            const split = if (n == 0) 0 else at % (n + 1);
            _ = typed(if (n > 0) buf[0] else 'a', buf[0..split], buf[split..n]);
        }
    }.run, .{ .corpus = &.{ "", "((((", "))))", "(a]", "\"'`" } });
}
