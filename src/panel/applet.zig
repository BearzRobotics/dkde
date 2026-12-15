// SPDX-License-Identifier: GPL-2.0-or-later
//! Applets: small programs of the user's own that the panel runs and shows on the bar. This file is
//! the part with no GTK in it (so it is tested): what a line of output means, and how a stream of
//! output is cut into lines. The panel's side is applets.zig.
//!
//! A program prints lines of TEXT, TAB, TOOLTIP, TAB, ICON; only the text is needed. The tooltip may
//! write \n for a new line. The icon is a theme icon name or the full path of a picture.

const std = @import("std");

/// The longest line read; a longer one is dropped whole.
pub const max_line = 4096;
pub const max_tooltip = 600;
/// At most this many applets are run.
pub const most = 12;

pub const Update = struct {
    text: []const u8 = "",
    tooltip: []const u8 = "",
    icon: []const u8 = "",
};

/// Cuts a line into its parts. Nothing is copied.
pub fn parseLine(line: []const u8) Update {
    const trimmed = std.mem.trimEnd(u8, line, "\r");
    var it = std.mem.splitScalar(u8, trimmed, '\t');
    return .{
        .text = it.next() orelse "",
        .tooltip = it.next() orelse "",
        .icon = it.next() orelse "",
    };
}

/// Text for the bar: control characters become spaces, it is cut to `max_chars` characters with an
/// ellipsis, and ends are trimmed. Null when it is not valid UTF-8. `buf` is at least max_line + 3 bytes.
pub fn cleanText(buf: []u8, text: []const u8, max_chars: usize) ?[]const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    var n: usize = 0;
    var chars: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
        if (chars == max_chars) {
            // More is left: an ellipsis ends it.
            const dots = "…";
            if (n + dots.len > buf.len) break;
            @memcpy(buf[n..][0..dots.len], dots);
            n += dots.len;
            break;
        }
        if (n + len > buf.len) break;
        if (len == 1 and (text[i] < 0x20 or text[i] == 0x7f)) {
            buf[n] = ' ';
            n += 1;
        } else {
            @memcpy(buf[n..][0..len], text[i..][0..len]);
            n += len;
        }
        chars += 1;
        i += len;
    }
    return std.mem.trim(u8, buf[0..n], " ");
}

/// A tooltip: \n is a new line, other control characters are dropped, and it is cut at `max_tooltip`.
pub fn cleanTooltip(buf: []u8, text: []const u8) ?[]const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < @min(buf.len, max_tooltip)) : (i += 1) {
        const ch = text[i];
        if (ch == '\\' and i + 1 < text.len and text[i + 1] == 'n') {
            buf[n] = '\n';
            n += 1;
            i += 1;
        } else if (ch < 0x20 or ch == 0x7f) {
            continue;
        } else {
            buf[n] = ch;
            n += 1;
        }
    }
    // A cut may have split a character.
    while (n > 0 and !std.unicode.utf8ValidateSlice(buf[0..n])) n -= 1;
    return buf[0..n];
}

/// An icon is a theme icon name, or the full path of a picture.
pub fn validIcon(icon: []const u8) bool {
    if (icon.len == 0 or icon.len > 1024) return false;
    if (icon[0] == '/') return std.mem.indexOfScalar(u8, icon, 0) == null;
    for (icon) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    return true;
}

/// The name of an `[applet.NAME]` table.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    return true;
}

pub fn validInterval(seconds: i64) bool {
    return seconds >= 1 and seconds <= 86400;
}

/// How long to wait before a program that stopped is started again, in seconds: it doubles up to
/// two minutes, and starts again at five when the program had run for a while.
pub fn nextBackoff(previous: u32, ran_seconds: u32) u32 {
    if (ran_seconds >= 30 or previous == 0) return 5;
    return @min(previous * 2, 120);
}

/// Cuts a stream of bytes into lines. A line of more than `max_line` bytes is dropped whole.
pub const LineSplitter = struct {
    buf: [max_line]u8 = undefined,
    len: usize = 0,
    dropping: bool = false,

    /// The next complete line in `data`, which moves past it; null when `data` holds no more complete line
    /// (what is left over is kept for the next bytes). The slice is good until the next call.
    pub fn next(self: *LineSplitter, data: *[]const u8) ?[]const u8 {
        while (data.len > 0) {
            const b = data.*[0];
            data.* = data.*[1..];
            if (b == '\n') {
                const n = self.len;
                const keep = !self.dropping;
                self.len = 0;
                self.dropping = false;
                if (keep) return std.mem.trimEnd(u8, self.buf[0..n], "\r");
                continue;
            }
            if (self.dropping) continue;
            if (self.len == self.buf.len) {
                self.dropping = true;
                self.len = 0;
                continue;
            }
            self.buf[self.len] = b;
            self.len += 1;
        }
        return null;
    }
};

test "a line is text, tooltip and icon" {
    const u = parseLine("22°C\tSunny\\nwind 5 km/h\tweather-clear\r");
    try std.testing.expectEqualStrings("22°C", u.text);
    try std.testing.expectEqualStrings("Sunny\\nwind 5 km/h", u.tooltip);
    try std.testing.expectEqualStrings("weather-clear", u.icon);
    const only = parseLine("hello");
    try std.testing.expectEqualStrings("hello", only.text);
    try std.testing.expectEqualStrings("", only.icon);
    try std.testing.expectEqualStrings("", parseLine("").text);
}

test "text is made safe for the bar" {
    var buf: [max_line + 8]u8 = undefined;
    try std.testing.expectEqualStrings("a b", cleanText(&buf, "a\x1bb", 10).?);
    try std.testing.expectEqualStrings("héllo", cleanText(&buf, "  héllo ", 10).?);
    try std.testing.expectEqualStrings("abc…", cleanText(&buf, "abcdef", 3).?);
    try std.testing.expectEqualStrings("日本…", cleanText(&buf, "日本語", 2).?);
    try std.testing.expectEqualStrings("abc", cleanText(&buf, "abc", 3).?);
    try std.testing.expect(cleanText(&buf, "a\xffb", 10) == null);
    try std.testing.expectEqualStrings("", cleanText(&buf, "", 5).?);
}

test "a tooltip gets its new lines and loses its controls" {
    var buf: [max_tooltip + 8]u8 = undefined;
    try std.testing.expectEqualStrings("one\ntwo", cleanTooltip(&buf, "one\\ntwo").?);
    try std.testing.expectEqualStrings("ab", cleanTooltip(&buf, "a\x07b").?);
    var long: [2000]u8 = undefined;
    @memset(&long, 'x');
    try std.testing.expect(cleanTooltip(&buf, &long).?.len <= max_tooltip);
    // A cut in the middle of a character leaves only whole ones.
    var wide: [2000]u8 = undefined;
    for (0..wide.len / 3) |i| @memcpy(wide[i * 3 ..][0..3], "日");
    try std.testing.expect(std.unicode.utf8ValidateSlice(cleanTooltip(&buf, wide[0 .. wide.len - wide.len % 3]).?));
}

test "icons and names" {
    try std.testing.expect(validIcon("weather-clear-symbolic") and validIcon("/usr/share/icons/a b.png"));
    try std.testing.expect(!validIcon("") and !validIcon("a/b") and !validIcon("a b"));
    try std.testing.expect(validName("weather_1") and !validName("") and !validName("a.b") and !validName("a b"));
    try std.testing.expect(validInterval(1) and validInterval(86400) and !validInterval(0) and !validInterval(86401));
}

test "backoff doubles and starts over after a long run" {
    try std.testing.expectEqual(@as(u32, 5), nextBackoff(0, 0));
    try std.testing.expectEqual(@as(u32, 10), nextBackoff(5, 1));
    try std.testing.expectEqual(@as(u32, 120), nextBackoff(100, 1));
    try std.testing.expectEqual(@as(u32, 5), nextBackoff(120, 60));
}

test "output is cut into lines, whatever the pieces" {
    var s: LineSplitter = .{};
    var got: [4][32]u8 = undefined;
    var lens: [4]usize = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "ab", "c\nde", "f\r\n\ng", "\n" }) |piece| {
        var data: []const u8 = piece;
        while (s.next(&data)) |line| {
            @memcpy(got[n][0..line.len], line);
            lens[n] = line.len;
            n += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("abc", got[0][0..lens[0]]);
    try std.testing.expectEqualStrings("def", got[1][0..lens[1]]);
    try std.testing.expectEqualStrings("", got[2][0..lens[2]]);
    try std.testing.expectEqualStrings("g", got[3][0..lens[3]]);
}

test "a line that is too long is dropped and the next one is read" {
    var s: LineSplitter = .{};
    var big: [max_line + 50]u8 = undefined;
    @memset(&big, 'x');
    var data: []const u8 = &big;
    try std.testing.expect(s.next(&data) == null);
    data = "\nok\n";
    try std.testing.expectEqualStrings("ok", s.next(&data).?);
    // Exactly the longest is kept.
    var exact: [max_line + 1]u8 = undefined;
    @memset(&exact, 'y');
    exact[max_line] = '\n';
    data = &exact;
    try std.testing.expectEqual(@as(usize, max_line), s.next(&data).?.len);
}
