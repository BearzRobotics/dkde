// SPDX-License-Identifier: GPL-2.0-or-later
//! Text transforms for the selection: Base64, URL percent-coding, string escapes, HTML entities, tabs and spaces,
//! line sets. Each takes text and gives new text (allocated); one that cannot apply (bad Base64) says so with an
//! error and the editor leaves the selection alone.

const std = @import("std");

pub const Error = error{ InvalidInput, OutOfMemory };

pub fn base64Encode(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    const out = try a.alloc(u8, std.base64.standard.Encoder.calcSize(text.len));
    return @constCast(std.base64.standard.Encoder.encode(out, text));
}

pub fn base64Decode(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    // Line breaks and spaces inside are common in pasted Base64.
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(a);
    for (text) |c| if (!std.ascii.isWhitespace(c)) try clean.append(a, c);
    const size = std.base64.standard.Decoder.calcSizeForSlice(clean.items) catch return error.InvalidInput;
    const out = try a.alloc(u8, size);
    errdefer a.free(out);
    std.base64.standard.Decoder.decode(out, clean.items) catch return error.InvalidInput;
    if (!std.unicode.utf8ValidateSlice(out)) return error.InvalidInput;
    return out;
}

/// The byte two hex digits stand for. `parseInt` alone would also take a sign ("+1") and let "%+1" through.
fn hexByte(two: []const u8) ?u8 {
    if (two.len != 2 or !std.ascii.isHex(two[0]) or !std.ascii.isHex(two[1])) return null;
    return std.fmt.parseInt(u8, two, 16) catch null;
}

fn unreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
}

pub fn urlEncode(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (text) |c| {
        if (unreserved(c)) try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.toOwnedSlice(a);
}

pub fn urlDecode(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%' and i + 2 < text.len + 0 and i + 2 <= text.len - 1) {
            const b = hexByte(text[i + 1 .. i + 3]) orelse return error.InvalidInput;
            try out.append(a, b);
            i += 2;
        } else if (text[i] == '+') {
            try out.append(a, ' ');
        } else try out.append(a, text[i]);
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) return error.InvalidInput;
    return out.toOwnedSlice(a);
}

/// Backslash escapes for a string literal: \n, \t, \r, \\, \" and control bytes as \xNN.
pub fn escape(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (text) |c| switch (c) {
        '\n' => try out.appendSlice(a, "\\n"),
        '\t' => try out.appendSlice(a, "\\t"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\\' => try out.appendSlice(a, "\\\\"),
        '"' => try out.appendSlice(a, "\\\""),
        0...8, 11, 12, 14...31, 127 => try out.print(a, "\\x{x:0>2}", .{c}),
        else => try out.append(a, c),
    };
    return out.toOwnedSlice(a);
}

pub fn unescape(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\\') {
            try out.append(a, text[i]);
            continue;
        }
        i += 1;
        if (i >= text.len) return error.InvalidInput;
        switch (text[i]) {
            'n' => try out.append(a, '\n'),
            't' => try out.append(a, '\t'),
            'r' => try out.append(a, '\r'),
            '\\' => try out.append(a, '\\'),
            '"' => try out.append(a, '"'),
            '\'' => try out.append(a, '\''),
            'x' => {
                if (i + 2 >= text.len + 0 and i + 2 > text.len - 1) return error.InvalidInput;
                const b = hexByte(text[i + 1 .. i + 3]) orelse return error.InvalidInput;
                try out.append(a, b);
                i += 2;
            },
            else => return error.InvalidInput,
        }
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) return error.InvalidInput;
    return out.toOwnedSlice(a);
}

pub fn htmlEscape(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#39;"),
        else => try out.append(a, c),
    };
    return out.toOwnedSlice(a);
}

pub fn htmlUnescape(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const named = [_]struct { e: []const u8, c: u8 }{ .{ .e = "&amp;", .c = '&' }, .{ .e = "&lt;", .c = '<' }, .{ .e = "&gt;", .c = '>' }, .{ .e = "&quot;", .c = '"' }, .{ .e = "&#39;", .c = '\'' }, .{ .e = "&apos;", .c = '\'' } };
    var i: usize = 0;
    outer: while (i < text.len) {
        if (text[i] == '&') {
            for (named) |n| if (std.mem.startsWith(u8, text[i..], n.e)) {
                try out.append(a, n.c);
                i += n.e.len;
                continue :outer;
            };
        }
        try out.append(a, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// Leading tabs to `width` spaces each (only in the indent, so a tab inside a line is left).
pub fn tabsToSpaces(a: std.mem.Allocator, text: []const u8, width: u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var at_line_start = true;
    for (text) |c| {
        if (c == '\n') {
            at_line_start = true;
            try out.append(a, c);
        } else if (c == '\t' and at_line_start) {
            try out.appendNTimes(a, ' ', width);
        } else {
            if (c != ' ') at_line_start = false;
            try out.append(a, c);
        }
    }
    return out.toOwnedSlice(a);
}

/// Each run of `width` leading spaces to a tab.
pub fn spacesToTabs(a: std.mem.Allocator, text: []const u8, width: u8) Error![]u8 {
    if (width == 0) return error.InvalidInput;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;
        var n: usize = 0;
        while (n < line.len and line[n] == ' ') n += 1;
        try out.appendNTimes(a, '\t', n / width);
        try out.appendNTimes(a, ' ', n % width);
        try out.appendSlice(a, line[n..]);
    }
    return out.toOwnedSlice(a);
}

pub fn trimTrailing(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;
        try out.appendSlice(a, std.mem.trimEnd(u8, line, " \t\r"));
        if (line.len > 0 and line[line.len - 1] == '\r') try out.append(a, '\r');
    }
    return out.toOwnedSlice(a);
}

pub fn reverseLines(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    std.mem.reverse([]const u8, lines.items);
    return std.mem.join(a, "\n", lines.items);
}

/// Keeps the first of each equal line (in order).
pub fn uniqueLines(a: std.mem.Allocator, text: []const u8) Error![]u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |l| {
        const key = std.mem.trimEnd(u8, l, "\r");
        const e = try seen.getOrPut(a, key);
        if (e.found_existing) continue;
        if (!first) try out.append(a, '\n');
        first = false;
        try out.appendSlice(a, l);
    }
    return out.toOwnedSlice(a);
}

pub const Transform = enum {
    base64_encode,
    base64_decode,
    url_encode,
    url_decode,
    escape,
    unescape,
    html_escape,
    html_unescape,
    tabs_to_spaces,
    spaces_to_tabs,
    trim_trailing,
    reverse_lines,
    unique_lines,

    pub fn label(self: Transform) [:0]const u8 {
        return switch (self) {
            .base64_encode => "Base64 Encode",
            .base64_decode => "Base64 Decode",
            .url_encode => "URL Encode",
            .url_decode => "URL Decode",
            .escape => "Escape String",
            .unescape => "Unescape String",
            .html_escape => "HTML Escape",
            .html_unescape => "HTML Unescape",
            .tabs_to_spaces => "Indent Tabs to Spaces",
            .spaces_to_tabs => "Indent Spaces to Tabs",
            .trim_trailing => "Trim Trailing Whitespace",
            .reverse_lines => "Reverse Lines",
            .unique_lines => "Remove Duplicate Lines",
        };
    }
};

pub fn apply(a: std.mem.Allocator, t: Transform, text: []const u8, tab_width: u8) Error![]u8 {
    return switch (t) {
        .base64_encode => base64Encode(a, text),
        .base64_decode => base64Decode(a, text),
        .url_encode => urlEncode(a, text),
        .url_decode => urlDecode(a, text),
        .escape => escape(a, text),
        .unescape => unescape(a, text),
        .html_escape => htmlEscape(a, text),
        .html_unescape => htmlUnescape(a, text),
        .tabs_to_spaces => tabsToSpaces(a, text, tab_width),
        .spaces_to_tabs => spacesToTabs(a, text, tab_width),
        .trim_trailing => trimTrailing(a, text),
        .reverse_lines => reverseLines(a, text),
        .unique_lines => uniqueLines(a, text),
    };
}

test "base64 round trips; bad input is refused" {
    const a = std.testing.allocator;
    const e = try base64Encode(a, "héllo wörld");
    defer a.free(e);
    const d = try base64Decode(a, e);
    defer a.free(d);
    try std.testing.expectEqualStrings("héllo wörld", d);
    const spaced = try base64Decode(a, "aGVs\n bG8=");
    defer a.free(spaced);
    try std.testing.expectEqualStrings("hello", spaced);
    try std.testing.expectError(error.InvalidInput, base64Decode(a, "!!!"));
    try std.testing.expectError(error.InvalidInput, base64Decode(a, "/w==")); // decodes to a byte that is not UTF-8
}

test "url coding" {
    const a = std.testing.allocator;
    const e = try urlEncode(a, "a b&c=d/é");
    defer a.free(e);
    try std.testing.expectEqualStrings("a%20b%26c%3Dd%2F%C3%A9", e);
    const d = try urlDecode(a, e);
    defer a.free(d);
    try std.testing.expectEqualStrings("a b&c=d/é", d);
    const plus = try urlDecode(a, "a+b");
    defer a.free(plus);
    try std.testing.expectEqualStrings("a b", plus);
    try std.testing.expectError(error.InvalidInput, urlDecode(a, "%zz"));
    try std.testing.expectError(error.InvalidInput, urlDecode(a, "%C3"));
    // A sign is not a hex digit.
    try std.testing.expectError(error.InvalidInput, urlDecode(a, "%+1"));
    try std.testing.expectError(error.InvalidInput, unescape(a, "\\x+1"));
}

test "escapes and entities" {
    const a = std.testing.allocator;
    const e = try escape(a, "a\"b\n\t\\\x01");
    defer a.free(e);
    try std.testing.expectEqualStrings("a\\\"b\\n\\t\\\\\\x01", e);
    const u = try unescape(a, e);
    defer a.free(u);
    try std.testing.expectEqualStrings("a\"b\n\t\\\x01", u);
    try std.testing.expectError(error.InvalidInput, unescape(a, "bad\\"));
    try std.testing.expectError(error.InvalidInput, unescape(a, "\\q"));
    try std.testing.expectError(error.InvalidInput, unescape(a, "\\x4"));
    const h = try htmlEscape(a, "<a href=\"x\">&'</a>");
    defer a.free(h);
    const hu = try htmlUnescape(a, h);
    defer a.free(hu);
    try std.testing.expectEqualStrings("<a href=\"x\">&'</a>", hu);
    const keep = try htmlUnescape(a, "&unknown; & &amp");
    defer a.free(keep);
    try std.testing.expectEqualStrings("&unknown; & &amp", keep);
}

test "tabs, spaces, trailing space and line sets" {
    const a = std.testing.allocator;
    const t = try tabsToSpaces(a, "\tx\ty\n\t\tz", 2);
    defer a.free(t);
    try std.testing.expectEqualStrings("  x\ty\n    z", t);
    const s = try spacesToTabs(a, "    x\n   y\n  z", 2);
    defer a.free(s);
    try std.testing.expectEqualStrings("\t\tx\n\t y\n\tz", s);
    try std.testing.expectError(error.InvalidInput, spacesToTabs(a, "x", 0));
    const tr = try trimTrailing(a, "a  \r\nb\t\nc");
    defer a.free(tr);
    try std.testing.expectEqualStrings("a\r\nb\nc", tr);
    const r = try reverseLines(a, "1\n2\n3");
    defer a.free(r);
    try std.testing.expectEqualStrings("3\n2\n1", r);
    const u = try uniqueLines(a, "a\nb\na\nc\nb");
    defer a.free(u);
    try std.testing.expectEqualStrings("a\nb\nc", u);
}

test "fuzz: no transform crashes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [200]u8 = undefined;
            const n = smith.slice(&buf);
            for (std.enums.values(Transform)) |t| {
                if (apply(std.testing.allocator, t, buf[0..n], 4)) |out| std.testing.allocator.free(out) else |_| {}
            }
        }
    }.run, .{ .corpus = &.{ "", "%", "%4", "\\x", "&", "====", "a\n\n\nb" } });
}
