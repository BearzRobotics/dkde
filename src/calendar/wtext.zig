// SPDX-License-Identifier: GPL-2.0-or-later
//! UTF-8 and Windows' UTF-16, into buffers of a given size. The standard
//! library's conversions expect room for all of it; titles, places and notes
//! come from files and from imports, and may be any length. Here what does not
//! fit is left off, between characters, and bytes that are neither become U+FFFD.

const std = @import("std");

const replacement: u21 = 0xFFFD;

/// `text` into `buf`, ended with a zero; `buf` must hold at least that.
pub fn toWide(buf: []u16, text: []const u8) []u16 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        var c: u21 = replacement;
        var used: usize = 1;
        if (std.unicode.utf8ByteSequenceLength(text[i])) |len| {
            if (i + len <= text.len) if (std.unicode.utf8Decode(text[i..][0..len])) |decoded| {
                c = decoded;
                used = len;
            } else |_| {};
        } else |_| {}
        const units: usize = if (c >= 0x10000) 2 else 1;
        if (n + units + 1 > buf.len) break;
        if (units == 2) {
            const v = c - 0x10000;
            buf[n] = @intCast(0xD800 + (v >> 10));
            buf[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
        } else buf[n] = @intCast(c);
        n += units;
        i += used;
    }
    buf[n] = 0;
    return buf[0..n];
}

/// `text` into `out`.
pub fn fromWide(out: []u8, text: []const u16) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        var c: u21 = text[i];
        var used: usize = 1;
        if (c >= 0xD800 and c <= 0xDFFF) {
            if (c < 0xDC00 and i + 1 < text.len and text[i + 1] >= 0xDC00 and text[i + 1] <= 0xDFFF) {
                c = 0x10000 + ((c - 0xD800) << 10) + (text[i + 1] - 0xDC00);
                used = 2;
            } else c = replacement;
        }
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(c, &bytes) catch break;
        if (n + len > out.len) break;
        @memcpy(out[n..][0..len], bytes[0..len]);
        n += len;
        i += used;
    }
    return out[0..n];
}

test "conversions stop at the end of the buffer, between characters" {
    var w: [8]u16 = @splat(0xAAAA);
    // Seven units and the zero; an astral character that would be split is left off.
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c', 'd', 'e', 'f' }, toWide(&w, "abcdef\u{1F600}x"));
    try std.testing.expectEqual(@as(u16, 0), w[6]);
    const long: [5000]u8 = @splat('y');
    try std.testing.expectEqual(@as(usize, 7), toWide(&w, &long).len);
    var one: [1]u16 = undefined;
    try std.testing.expectEqual(@as(usize, 0), toWide(&one, "abc").len);
    // Bytes that are not UTF-8 are replaced, not refused.
    try std.testing.expectEqualSlices(u16, &.{ 'c', 0xFFFD, '!' }, toWide(&w, "c\xe9!"));

    var out: [5]u8 = undefined;
    try std.testing.expectEqualStrings("ab\u{20AC}", fromWide(&out, &.{ 'a', 'b', 0x20AC, 'z' }));
    try std.testing.expectEqualStrings("abcd", fromWide(&out, &.{ 'a', 'b', 'c', 'd', 0x20AC }));
    // Half of a pair alone.
    try std.testing.expectEqualStrings("\u{FFFD}a", fromWide(&out, &.{ 0xD800, 'a' }));
    try std.testing.expectEqualStrings("\u{1F600}", fromWide(&out, &.{ 0xD83D, 0xDE00 }));
}
