// SPDX-License-Identifier: GPL-2.0-or-later
//! How a text file is stored on disk: its encoding, whether it starts with a
//! byte-order mark, and its line endings. The editor works on UTF-8 with "\n"
//! line ends; `decode` turns a file into that and `encode` turns it back, so
//! a file that is opened and saved again keeps its format (as gedit and Kate
//! do) unless the user changes it.

const std = @import("std");
const glib = @import("glib2");

pub const Encoding = enum {
    utf8,
    utf16le,
    utf16be,
    /// Western European text from Windows; also takes most Latin-1 files.
    windows1252,
    /// ISO-8859-1: any byte is a character, the last resort.
    latin1,

    /// The name iconv knows it by.
    pub fn codeset(e: Encoding) [:0]const u8 {
        return switch (e) {
            .utf8 => "UTF-8",
            .utf16le => "UTF-16LE",
            .utf16be => "UTF-16BE",
            .windows1252 => "WINDOWS-1252",
            .latin1 => "ISO-8859-1",
        };
    }

    /// The name shown in the status bar.
    pub fn label(e: Encoding) [:0]const u8 {
        return switch (e) {
            .utf8 => "UTF-8",
            .utf16le => "UTF-16 LE",
            .utf16be => "UTF-16 BE",
            .windows1252 => "Windows-1252",
            .latin1 => "ISO-8859-1",
        };
    }
};

pub const Newline = enum {
    lf,
    crlf,
    cr,

    pub fn label(n: Newline) [:0]const u8 {
        return switch (n) {
            .lf => "Unix (LF)",
            .crlf => "Windows (CRLF)",
            .cr => "Classic Mac (CR)",
        };
    }

    fn bytes(n: Newline) []const u8 {
        return switch (n) {
            .lf => "\n",
            .crlf => "\r\n",
            .cr => "\r",
        };
    }
};

pub const Format = struct {
    encoding: Encoding = .utf8,
    bom: bool = false,
    newline: Newline = .lf,
};

pub const Decoded = struct {
    /// UTF-8 with "\n" line ends; owned by the caller.
    text: []u8,
    format: Format,
};

pub const Error = error{
    /// Not text: it holds zero bytes and is not UTF-16.
    Binary,
    /// The text has characters the file's encoding cannot store.
    Unrepresentable,
    OutOfMemory,
};

const bom_utf8 = "\xEF\xBB\xBF";
const bom_utf16le = "\xFF\xFE";
const bom_utf16be = "\xFE\xFF";

/// Reads a file's bytes as text, working out how it is stored.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    var format: Format = .{};
    var body = bytes;
    var utf8: []u8 = undefined;
    if (std.mem.startsWith(u8, bytes, bom_utf8)) {
        format.bom = true;
        body = bytes[bom_utf8.len..];
    } else if (std.mem.startsWith(u8, bytes, bom_utf16le)) {
        format = .{ .encoding = .utf16le, .bom = true };
        body = bytes[bom_utf16le.len..];
    } else if (std.mem.startsWith(u8, bytes, bom_utf16be)) {
        format = .{ .encoding = .utf16be, .bom = true };
        body = bytes[bom_utf16be.len..];
    }

    if (format.encoding == .utf8) {
        if (std.mem.indexOfScalar(u8, body, 0) != null) return error.Binary;
        if (std.unicode.utf8ValidateSlice(body)) {
            if (looksBinary(body, false)) return error.Binary;
            utf8 = try gpa.dupe(u8, body);
        } else {
            // Not UTF-8 and full of control characters: a program, a picture, an archive, not text.
            if (looksBinary(bytes, true)) return error.Binary;
            // Not UTF-8: a legacy single-byte file. Its first bytes are text too, even if they look like a
            // byte-order mark: saving writes them back as they were.
            format.bom = false;
            body = bytes;
            format.encoding = .windows1252;
            utf8 = convert(gpa, body, "UTF-8", Encoding.windows1252.codeset()) catch blk: {
                format.encoding = .latin1;
                break :blk convert(gpa, body, "UTF-8", Encoding.latin1.codeset()) catch return error.Binary;
            };
        }
    } else {
        utf8 = convert(gpa, body, "UTF-8", format.encoding.codeset()) catch return error.Binary;
        if (std.mem.indexOfScalar(u8, utf8, 0) != null) {
            gpa.free(utf8);
            return error.Binary;
        }
    }
    return finish(gpa, utf8, format);
}

/// Whether the start of `bytes` is made of control characters that text does not hold (the bytes 1 to 8,
/// 14 to 26 and 28 to 31: tab, line feed, vertical tab, form feed, carriage return and escape are text, so a
/// log with colour codes is). Zero bytes are checked by the callers. `strict` is for data that is not UTF-8,
/// where a single-byte encoding would accept anything.
fn looksBinary(bytes: []const u8, strict: bool) bool {
    const sample = bytes[0..@min(bytes.len, 8192)];
    var controls: usize = 0;
    for (sample) |c| {
        if ((c >= 1 and c <= 8) or (c >= 14 and c <= 26) or (c >= 28 and c <= 31)) controls += 1;
    }
    if (controls == 0) return false;
    // One stray control character is a quirk of the file; a few percent is not text.
    return controls * (if (strict) @as(usize, 200) else 50) > sample.len;
}

/// The last step of reading: the line endings, which become "\n" in the text.
fn finish(gpa: std.mem.Allocator, utf8_in: []u8, format_in: Format) Error!Decoded {
    const utf8 = utf8_in;
    var format = format_in;
    errdefer gpa.free(utf8);
    format.newline = firstNewline(utf8);
    // "\r\r\n" cannot survive the change to "\n" and back (the buffer would hold "\r\n", which saving writes as one
    // CR): such a file is kept byte for byte, its CRs showing in the text, rather than altered by a save.
    if (format.newline == .crlf and std.mem.indexOf(u8, utf8, "\r\r\n") != null) format.newline = .lf;
    const text = switch (format.newline) {
        .lf => utf8,
        .crlf => blk: {
            defer gpa.free(utf8);
            break :blk try std.mem.replaceOwned(u8, gpa, utf8, "\r\n", "\n");
        },
        .cr => blk: {
            std.mem.replaceScalar(u8, utf8, '\r', '\n');
            break :blk utf8;
        },
    };
    return .{ .text = text, .format = format };
}

/// Reads a file's bytes as text in the encoding the person chose, whatever they look like. Unlike `decode`
/// it does not fall back to another encoding: UTF-8 that is not UTF-8 is an error.
pub fn decodeAs(gpa: std.mem.Allocator, bytes: []const u8, enc: Encoding) Error!Decoded {
    var format: Format = .{ .encoding = enc };
    var body = bytes;
    const bom: []const u8 = switch (enc) {
        .utf8 => bom_utf8,
        .utf16le => bom_utf16le,
        .utf16be => bom_utf16be,
        else => "",
    };
    if (bom.len > 0 and std.mem.startsWith(u8, bytes, bom)) {
        format.bom = true;
        body = bytes[bom.len..];
    }
    if (enc == .utf8) {
        if (std.mem.indexOfScalar(u8, body, 0) != null) return error.Binary;
        if (!std.unicode.utf8ValidateSlice(body)) return error.Unrepresentable;
    }
    const utf8 = if (enc == .utf8)
        try gpa.dupe(u8, body)
    else
        convert(gpa, body, "UTF-8", enc.codeset()) catch return error.Unrepresentable;
    if (std.mem.indexOfScalar(u8, utf8, 0) != null) {
        gpa.free(utf8);
        return error.Binary;
    }
    return finish(gpa, utf8, format);
}

/// The bytes to write for `text` (UTF-8, "\n" line ends) in `format`.
pub fn encode(gpa: std.mem.Allocator, text: []const u8, format: Format) Error![]u8 {
    // A CR already before a line feed (pasted Windows text) is not doubled.
    const plain = if (format.newline == .crlf) try std.mem.replaceOwned(u8, gpa, text, "\r\n", "\n") else try gpa.dupe(u8, text);
    defer gpa.free(plain);
    const lines = if (format.newline == .lf)
        try gpa.dupe(u8, plain)
    else
        try std.mem.replaceOwned(u8, gpa, plain, "\n", format.newline.bytes());
    defer gpa.free(lines);

    const body = if (format.encoding == .utf8)
        try gpa.dupe(u8, lines)
    else
        convert(gpa, lines, format.encoding.codeset(), "UTF-8") catch return error.Unrepresentable;
    defer gpa.free(body);

    const bom: []const u8 = if (!format.bom) "" else switch (format.encoding) {
        .utf8 => bom_utf8,
        .utf16le => bom_utf16le,
        .utf16be => bom_utf16be,
        else => "",
    };
    return std.mem.concat(gpa, u8, &.{ bom, body });
}

/// The file's style, by its first line feed. CR alone is the style only of a
/// file with no line feed at all: one stray CR (a progress bar caught in a log)
/// must not turn every line end into CR when the file is saved.
fn firstNewline(text: []const u8) Newline {
    const i = std.mem.indexOfScalar(u8, text, '\n') orelse
        return if (std.mem.indexOfScalar(u8, text, '\r') != null) .cr else .lf;
    return if (i > 0 and text[i - 1] == '\r') .crlf else .lf;
}

fn convert(gpa: std.mem.Allocator, in: []const u8, to: [:0]const u8, from: [:0]const u8) ![]u8 {
    if (in.len == 0) return gpa.dupe(u8, "");
    var written: usize = 0;
    var err: ?*glib.Error = null;
    const out = glib.convert(in.ptr, @intCast(in.len), to, from, null, &written, &err) orelse {
        if (err) |e| e.free();
        return error.ConversionFailed;
    };
    defer glib.free(out);
    return gpa.dupe(u8, out[0..written]);
}

fn roundTrip(bytes: []const u8, want_text: []const u8, want: Format) !void {
    const gpa = std.testing.allocator;
    const d = try decode(gpa, bytes);
    defer gpa.free(d.text);
    try std.testing.expectEqualStrings(want_text, d.text);
    try std.testing.expectEqual(want, d.format);
    const back = try encode(gpa, d.text, d.format);
    defer gpa.free(back);
    try std.testing.expectEqualSlices(u8, bytes, back);
}

test "a doubled CR before a line feed is kept, not collapsed" {
    try roundTrip("a\r\r\nb\r\n", "a\r\r\nb\r\n", .{});
    try roundTrip("a\r\nb\r\r\nc", "a\r\nb\r\r\nc", .{});
}

test "files keep their format through opening and saving" {
    try roundTrip("", "", .{});
    try roundTrip("one\ntwo\n", "one\ntwo\n", .{});
    try roundTrip("one\r\ntwo\r\n", "one\ntwo\n", .{ .newline = .crlf });
    try roundTrip("one\rtwo", "one\ntwo", .{ .newline = .cr });
    try roundTrip("a\rb\nc\n", "a\rb\nc\n", .{});
    try roundTrip("\xEF\xBB\xBFcaf\xC3\xA9\n", "café\n", .{ .bom = true });
    try roundTrip("caf\xE9 \x80\r\n", "café €\n", .{ .encoding = .windows1252, .newline = .crlf });
    // 0x81 is not a Windows-1252 character: Latin-1 takes it.
    try roundTrip("a\x81b", "a\u{81}b", .{ .encoding = .latin1 });
    try roundTrip("\xFF\xFEh\x00i\x00\n\x00", "hi\n", .{ .encoding = .utf16le, .bom = true });
    try roundTrip("\xFE\xFF\x00h\x00i", "hi", .{ .encoding = .utf16be, .bom = true });
}

test "binary files are refused, and unstorable text is reported" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.Binary, decode(gpa, "PK\x03\x04\x00\x00ab"));
    try std.testing.expectError(error.Unrepresentable, encode(gpa, "\u{101}", .{ .encoding = .windows1252 }));
    // A CR alone in a Unix file stays as it is.
    const d = try decode(gpa, "a\nb\rc");
    defer gpa.free(d.text);
    try std.testing.expectEqualStrings("a\nb\rc", d.text);
}

/// What follows `home` in `path` when `path` is the home folder or inside it (at a folder boundary:
/// /home/alice is not inside /home/al); null otherwise.
pub fn underHome(path: []const u8, home: []const u8) ?[]const u8 {
    if (home.len <= 1 or !std.mem.startsWith(u8, path, home)) return null;
    const rest = path[home.len..];
    if (rest.len != 0 and rest[0] != '/') return null;
    return rest;
}

test "the home folder is matched at a folder boundary" {
    try std.testing.expectEqualStrings("/docs", underHome("/home/al/docs", "/home/al").?);
    try std.testing.expectEqualStrings("", underHome("/home/al", "/home/al").?);
    try std.testing.expect(underHome("/home/alice/x", "/home/al") == null);
    try std.testing.expect(underHome("/etc", "/") == null);
}

test "a byte-order mark in front of text that is not UTF-8 is kept" {
    const gpa = std.testing.allocator;
    const bytes = "\xEF\xBB\xBFcaf\xE9\n";
    const d = try decode(gpa, bytes);
    defer gpa.free(d.text);
    try std.testing.expect(!d.format.bom);
    const back = try encode(gpa, d.text, d.format);
    defer gpa.free(back);
    try std.testing.expectEqualSlices(u8, bytes, back);
}

test "saving CRLF text that already has CRLF does not double the CR" {
    const gpa = std.testing.allocator;
    const back = try encode(gpa, "a\r\nb\nc", .{ .newline = .crlf });
    defer gpa.free(back);
    try std.testing.expectEqualSlices(u8, "a\r\nb\r\nc", back);
}

test "a chosen encoding is used as chosen" {
    const gpa = std.testing.allocator;
    // Windows-1252 text is not UTF-8: asking for UTF-8 is refused, not guessed around.
    try std.testing.expectError(error.Unrepresentable, decodeAs(gpa, "caf\xE9", .utf8));
    const as1252 = try decodeAs(gpa, "caf\xE9\r\n", .windows1252);
    defer gpa.free(as1252.text);
    try std.testing.expectEqualStrings("caf\u{e9}\n", as1252.text);
    try std.testing.expectEqual(Newline.crlf, as1252.format.newline);
    // The same bytes as Latin-1 text and as UTF-16 differ.
    const utf16 = try decodeAs(gpa, "\xFF\xFEa\x00", .utf16le);
    defer gpa.free(utf16.text);
    try std.testing.expectEqualStrings("a", utf16.text);
    try std.testing.expect(utf16.format.bom);
    const ok = try decodeAs(gpa, "\xEF\xBB\xBFhi", .utf8);
    defer gpa.free(ok.text);
    try std.testing.expect(ok.format.bom);
    try std.testing.expectEqualStrings("hi", ok.text);
}

test "files full of control characters are not text, escape codes and quirks are" {
    const gpa = std.testing.allocator;
    // The start of an ELF program: control characters, no zero bytes in this piece.
    const elf = "\x7fELF\x02\x01\x01\x03\x01\x01\x01\x01\x02\x03\x04\x05\x06\x07\x08\x0e\x0f\x10\x11\x12\x13\x14\xfe\xff";
    try std.testing.expectError(error.Binary, decode(gpa, elf));
    // A log with colour codes (ESC) and a form feed is text.
    const log = try decode(gpa, "\x1b[31mred\x1b[0m\nnext\x0cpage\n");
    defer gpa.free(log.text);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log.text, "red"));
    // One stray control character in a long text does not make it binary.
    var long: [4000]u8 = undefined;
    @memset(&long, 'a');
    long[100] = 0x01;
    const quirk = try decode(gpa, &long);
    defer gpa.free(quirk.text);
    // Latin-1 text with accents is still text.
    const accents = try decode(gpa, "caf\xe9 cr\xe8me\n");
    defer gpa.free(accents.text);
    try std.testing.expectEqual(Encoding.windows1252, accents.format.encoding);
}

/// The start of `s`, at most `max` bytes, not ending inside a UTF-8 character.
pub fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

test "text is not cut inside a character" {
    try std.testing.expectEqualStrings("ab", cut("ab\u{20ac}c", 3));
    try std.testing.expectEqualStrings("ab", cut("ab\u{20ac}c", 4));
    try std.testing.expectEqualStrings("ab\u{20ac}", cut("ab\u{20ac}c", 5));
    try std.testing.expectEqualStrings("ab", cut("ab", 9));
}
