// SPDX-License-Identifier: GPL-2.0-or-later
//! Snippets: a short word that Tab turns into a larger piece of text with places to fill in. A template uses
//! `$1`, `${2:default}` for the places (visited in number order by Tab), `$0` for where the cursor ends, `$$` for
//! a dollar sign, and `\n`/`\t` are real line and tab characters in the stored text. Plain functions.

const std = @import("std");

pub const Stop = struct {
    /// Byte offset in the expanded text and length of the default text there.
    at: u32,
    len: u32,
    /// 1.. in the order visited; 0 is the end.
    number: u32,
};

pub const Expanded = struct {
    text: []u8,
    /// Sorted in the order Tab visits them: 1, 2, 3 … then 0.
    stops: []Stop,

    pub fn deinit(self: Expanded, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.stops);
    }
};

/// Expands `template`. Indentation: every line after the first gets `indent` in front, so a snippet typed in an
/// indented block stays in it.
pub fn expand(gpa: std.mem.Allocator, template: []const u8, indent: []const u8) !Expanded {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    var stops: std.ArrayList(Stop) = .empty;
    errdefer stops.deinit(gpa);
    var i: usize = 0;
    while (i < template.len) {
        const c = template[i];
        if (c == '\n') {
            try text.append(gpa, '\n');
            try text.appendSlice(gpa, indent);
            i += 1;
            continue;
        }
        if (c != '$' or i + 1 >= template.len) {
            try text.append(gpa, c);
            i += 1;
            continue;
        }
        const n = template[i + 1];
        if (n == '$') {
            try text.append(gpa, '$');
            i += 2;
        } else if (std.ascii.isDigit(n)) {
            var j = i + 1;
            while (j < template.len and std.ascii.isDigit(template[j]) and j - i <= 3) j += 1;
            const number = std.fmt.parseInt(u32, template[i + 1 .. j], 10) catch 0;
            try stops.append(gpa, .{ .at = @intCast(text.items.len), .len = 0, .number = number });
            i = j;
        } else if (n == '{') {
            const close = std.mem.indexOfScalarPos(u8, template, i + 2, '}') orelse {
                try text.append(gpa, c);
                i += 1;
                continue;
            };
            const body = template[i + 2 .. close];
            const colon = std.mem.indexOfScalar(u8, body, ':');
            const number = std.fmt.parseInt(u32, body[0 .. colon orelse body.len], 10) catch {
                try text.append(gpa, c);
                i += 1;
                continue;
            };
            const def = if (colon) |k| body[k + 1 ..] else "";
            try stops.append(gpa, .{ .at = @intCast(text.items.len), .len = @intCast(def.len), .number = number });
            try text.appendSlice(gpa, def);
            i = close + 1;
        } else {
            try text.append(gpa, c);
            i += 1;
        }
    }
    // Tab order: 1, 2, 3 … and $0 last; if there is no $0 the end of the text is where the cursor finishes.
    std.mem.sort(Stop, stops.items, {}, struct {
        fn less(_: void, a: Stop, b: Stop) bool {
            const ka: u64 = if (a.number == 0) std.math.maxInt(u32) else a.number;
            const kb: u64 = if (b.number == 0) std.math.maxInt(u32) else b.number;
            if (ka != kb) return ka < kb;
            return a.at < b.at;
        }
    }.less);
    var has_end = false;
    for (stops.items) |s| if (s.number == 0) {
        has_end = true;
    };
    if (!has_end) try stops.append(gpa, .{ .at = @intCast(text.items.len), .len = 0, .number = 0 });
    return .{ .text = try text.toOwnedSlice(gpa), .stops = try stops.toOwnedSlice(gpa) };
}

pub const Snippet = struct { trigger: []const u8, body: []const u8 };

/// The snippets of a stored text: blocks that start with `[trigger]` on a line of their own, the body being the
/// lines up to the next block (trailing blank lines dropped). `\t` at a line's start is a tab. The slices point
/// into `text`.
pub fn parse(gpa: std.mem.Allocator, text: []const u8, max: usize) ![]Snippet {
    var out: std.ArrayList(Snippet) = .empty;
    errdefer out.deinit(gpa);
    var trigger: ?[]const u8 = null;
    var body_start: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = std.mem.trimEnd(u8, text[pos..nl], "\r");
        const is_head = line.len >= 3 and line[0] == '[' and line[line.len - 1] == ']' and std.mem.indexOfScalar(u8, line, ' ') == null;
        if (is_head) {
            if (trigger) |t| if (out.items.len < max) try out.append(gpa, .{ .trigger = t, .body = std.mem.trimEnd(u8, text[body_start..pos], "\r\n") });
            trigger = line[1 .. line.len - 1];
            body_start = @min(nl + 1, text.len);
        }
        pos = nl + 1;
    }
    if (trigger) |t| if (out.items.len < max) try out.append(gpa, .{ .trigger = t, .body = std.mem.trimEnd(u8, text[@min(body_start, text.len)..], "\r\n") });
    return out.toOwnedSlice(gpa);
}

/// The word before `cursor` in `line_before` (letters, digits, `_`, `-`): the trigger being typed.
pub fn triggerBefore(line_before: []const u8) []const u8 {
    var i = line_before.len;
    while (i > 0) {
        const c = line_before[i - 1];
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') i -= 1 else break;
    }
    return line_before[i..];
}

/// The leading whitespace of `line`.
pub fn indentOf(line: []const u8) []const u8 {
    var n: usize = 0;
    while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
    return line[0..n];
}

/// Built-in snippets that need no setup.
pub const builtin =
    \\[fn]
    \\fn ${1:name}(${2}) ${3:void} {
    \\    $0
    \\}
    \\[if]
    \\if (${1:condition}) {
    \\    $0
    \\}
    \\[for]
    \\for (${1:items}) |${2:item}| {
    \\    $0
    \\}
    \\[while]
    \\while (${1:condition}) {
    \\    $0
    \\}
    \\[test]
    \\test "${1:name}" {
    \\    $0
    \\}
    \\[main]
    \\int main(int argc, char **argv) {
    \\    $0
    \\    return 0;
    \\}
    \\[lorem]
    \\Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua.
    \\[todo]
    \\TODO(${1:name}): $0
    \\[shebang]
    \\#!/bin/sh
    \\set -eu
    \\$0
;

test "expanding a template" {
    const a = std.testing.allocator;
    const e = try expand(a, "fn ${1:name}($2) {\n\t$0\n}", "  ");
    defer e.deinit(a);
    try std.testing.expectEqualStrings("fn name() {\n  \t\n  }", e.text);
    try std.testing.expectEqual(@as(usize, 3), e.stops.len);
    try std.testing.expectEqual(@as(u32, 1), e.stops[0].number);
    try std.testing.expectEqual(@as(u32, 3), e.stops[0].at);
    try std.testing.expectEqual(@as(u32, 4), e.stops[0].len);
    try std.testing.expectEqual(@as(u32, 2), e.stops[1].number);
    try std.testing.expectEqual(@as(u32, 0), e.stops[2].number);
}

test "an end stop is added; dollars and odd syntax stay as text" {
    const a = std.testing.allocator;
    const e = try expand(a, "cost $$5 ${x} ${1:a", "");
    defer e.deinit(a);
    try std.testing.expectEqualStrings("cost $5 ${x} ${1:a", e.text);
    try std.testing.expectEqual(@as(usize, 1), e.stops.len);
    try std.testing.expectEqual(@as(u32, 0), e.stops[0].number);
    try std.testing.expectEqual(@as(u32, @intCast(e.text.len)), e.stops[0].at);
}

test "parsing stored snippets" {
    const a = std.testing.allocator;
    const s = try parse(a, "[a]\none\ntwo\n\n[b]\nthree", 10);
    defer a.free(s);
    try std.testing.expectEqual(@as(usize, 2), s.len);
    try std.testing.expectEqualStrings("a", s[0].trigger);
    try std.testing.expectEqualStrings("one\ntwo", s[0].body);
    try std.testing.expectEqualStrings("three", s[1].body);
    const b = try parse(a, builtin, 100);
    defer a.free(b);
    try std.testing.expect(b.len >= 8);
    const none = try parse(a, "no blocks here", 10);
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "the word being typed and the indent" {
    try std.testing.expectEqualStrings("fn", triggerBefore("    fn"));
    try std.testing.expectEqualStrings("", triggerBefore("x = "));
    try std.testing.expectEqualStrings("a-b_c", triggerBefore("(a-b_c"));
    try std.testing.expectEqualStrings("\t ", indentOf("\t x"));
}

test "fuzz: snippets never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [150]u8 = undefined;
            const n = smith.slice(&buf);
            const e = try expand(std.testing.allocator, buf[0..n], "  ");
            defer e.deinit(std.testing.allocator);
            for (e.stops) |s| try std.testing.expect(s.at + s.len <= e.text.len);
            const p = try parse(std.testing.allocator, buf[0..n], 20);
            std.testing.allocator.free(p);
        }
    }.run, .{ .corpus = &.{ "", "$", "${", "${1", "${1:}", "[x]\n[y]", "$99999999999" } });
}
