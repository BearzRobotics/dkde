// SPDX-License-Identifier: GPL-2.0-or-later
//! What a re-saved picture would lose. The viewer writes 8-bit pixels through
//! gdk-pixbuf, which leaves behind most of what a file says about itself.
//! Between two PNGs or two JPEGs it can be carried over (colour profile, XMP,
//! captions, comments); what cannot be is reported, so the viewer can ask
//! before it writes over the original. No GTK here.

const std = @import("std");

const png_magic = "\x89PNG\r\n\x1a\n";

fn isPng(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, png_magic);
}

fn isJpeg(bytes: []const u8) bool {
    return bytes.len > 3 and bytes[0] == 0xFF and bytes[1] == 0xD8;
}

const Chunk = struct { kind: [4]u8, whole: []const u8, data: []const u8 };

const Chunks = struct {
    bytes: []const u8,
    at: usize = png_magic.len,

    fn next(self: *Chunks) ?Chunk {
        if (self.at + 12 > self.bytes.len) return null;
        const len = std.mem.readInt(u32, self.bytes[self.at..][0..4], .big);
        if (len > self.bytes.len - self.at - 12) return null;
        const chunk: Chunk = .{
            .kind = self.bytes[self.at + 4 ..][0..4].*,
            .whole = self.bytes[self.at .. self.at + 12 + len],
            .data = self.bytes[self.at + 8 .. self.at + 8 + len],
        };
        self.at += 12 + len;
        return chunk;
    }
};

const Segment = struct { marker: u8, whole: []const u8, data: []const u8 };

/// The segments before the picture itself.
const Segments = struct {
    bytes: []const u8,
    at: usize = 2,

    fn next(self: *Segments) ?Segment {
        if (self.at + 4 > self.bytes.len or self.bytes[self.at] != 0xFF) return null;
        const marker = self.bytes[self.at + 1];
        if (marker == 0xDA or marker == 0xD9) return null;
        const len = std.mem.readInt(u16, self.bytes[self.at + 2 ..][0..2], .big);
        if (len < 2 or self.at + 2 + len > self.bytes.len) return null;
        const segment: Segment = .{ .marker = marker, .whole = self.bytes[self.at .. self.at + 2 + len], .data = self.bytes[self.at + 4 .. self.at + 2 + len] };
        self.at += 2 + len;
        return segment;
    }
};

/// The number of colour components a JPEG's frame has, or 0.
fn jpegComponents(bytes: []const u8) u8 {
    var it: Segments = .{ .bytes = bytes };
    while (it.next()) |s| {
        const frame = s.marker >= 0xC0 and s.marker <= 0xCF and s.marker != 0xC4 and s.marker != 0xC8 and s.marker != 0xCC;
        if (frame and s.data.len >= 6) return s.data[5];
    }
    return 0;
}

const Held = enum { profile, xmp, iptc, comment };

fn jpegHeld(s: Segment) ?Held {
    return switch (s.marker) {
        0xE1 => if (std.mem.startsWith(u8, s.data, "http://ns.adobe.com/x")) .xmp else null,
        0xE2 => if (std.mem.startsWith(u8, s.data, "ICC_PROFILE\x00")) .profile else null,
        0xED => .iptc,
        0xFE => .comment,
        else => null,
    };
}

/// The JPEG `fresh` with what `original` says about itself put in, or null when
/// there is nothing to add. (The camera's EXIF is `exif.carryOver`'s.)
pub fn carryJpeg(gpa: std.mem.Allocator, original: []const u8, fresh: []const u8) !?[]u8 {
    if (!isJpeg(original) or !isJpeg(fresh)) return null;
    // A profile describes the colours it was made for: a grey one does not fit
    // the colour picture that is written.
    const colour = jpegComponents(original) == 3;
    var added: std.ArrayList(u8) = .empty;
    defer added.deinit(gpa);
    var it: Segments = .{ .bytes = original };
    while (it.next()) |s| {
        const held = jpegHeld(s) orelse continue;
        if (held == .profile and !colour) continue;
        try added.appendSlice(gpa, s.whole);
    }
    if (added.items.len == 0) return null;
    // After the start marker and the JFIF and EXIF segments.
    var at: usize = 2;
    var own: Segments = .{ .bytes = fresh };
    while (own.next()) |s| {
        if (s.marker != 0xE0 and !(s.marker == 0xE1 and std.mem.startsWith(u8, s.data, "Exif\x00"))) break;
        at = own.at;
    }
    return try std.mem.concat(gpa, u8, &.{ fresh[0..at], added.items, fresh[at..] });
}

const carried_chunks = [_]*const [4]u8{ "iCCP", "sRGB", "gAMA", "cHRM", "pHYs", "tEXt", "zTXt", "iTXt", "tIME" };

/// The PNG `fresh` with what `original` says about itself put in after its
/// header, or null when there is nothing to add.
pub fn carryPng(gpa: std.mem.Allocator, original: []const u8, fresh: []const u8) !?[]u8 {
    if (!isPng(original) or !isPng(fresh)) return null;
    var header: Chunks = .{ .bytes = original };
    const ihdr = header.next() orelse return null;
    if (ihdr.data.len < 13) return null;
    const colour = ihdr.data[9] == 2 or ihdr.data[9] == 3 or ihdr.data[9] == 6;
    var own: Chunks = .{ .bytes = fresh };
    const first = own.next() orelse return null;
    const after_header = png_magic.len + first.whole.len;
    var added: std.ArrayList(u8) = .empty;
    defer added.deinit(gpa);
    var it: Chunks = .{ .bytes = original };
    next: while (it.next()) |chunk| {
        for (carried_chunks) |kind| {
            if (std.mem.eql(u8, &chunk.kind, kind)) break;
        } else continue;
        if (std.mem.eql(u8, &chunk.kind, "iCCP") and !colour) continue;
        // One the writer made itself stands (text may come any number of times).
        if (chunk.kind[1] != 'E' and !std.mem.eql(u8, chunk.kind[1..], "TXt")) {
            var made: Chunks = .{ .bytes = fresh };
            while (made.next()) |m| if (std.mem.eql(u8, &m.kind, &chunk.kind)) continue :next;
        }
        try added.appendSlice(gpa, chunk.whole);
    }
    if (added.items.len == 0) return null;
    return try std.mem.concat(gpa, u8, &.{ fresh[0..after_header], added.items, fresh[after_header..] });
}

/// What writing `original` again as `kind` ("png", "jpeg", ...) would lose, in
/// words; the result is a part of `buf`, empty when nothing is.
pub fn losses(buf: []u8, original: []const u8, kind: []const u8) []const u8 {
    var deep = false;
    var described = false;
    if (isPng(original)) {
        var it: Chunks = .{ .bytes = original };
        while (it.next()) |chunk| {
            if (std.mem.eql(u8, &chunk.kind, "IHDR") and chunk.data.len >= 13) deep = chunk.data[8] == 16;
            for ([_]*const [4]u8{ "iCCP", "tEXt", "zTXt", "iTXt", "eXIf" }) |k| {
                if (std.mem.eql(u8, &chunk.kind, k)) described = true;
            }
        }
        if (std.mem.eql(u8, kind, "png")) described = false;
    } else if (isJpeg(original)) {
        var it: Segments = .{ .bytes = original };
        while (it.next()) |s| if (jpegHeld(s) != null or (s.marker == 0xE1 and std.mem.startsWith(u8, s.data, "Exif\x00"))) {
            described = true;
        };
        // Between JPEGs it all goes along.
        if (std.mem.eql(u8, kind, "jpeg")) described = false;
    } else if (std.mem.startsWith(u8, original, "II*\x00") or std.mem.startsWith(u8, original, "MM\x00*")) {
        // Whatever a TIFF holds besides the pixels, and its depth, is not looked into.
        described = true;
    } else if (original.len > 16 and std.mem.startsWith(u8, original, "RIFF") and std.mem.eql(u8, original[8..12], "WEBP")) {
        described = std.mem.indexOf(u8, original, "ICCP") != null or std.mem.indexOf(u8, original, "EXIF") != null or std.mem.indexOf(u8, original, "XMP ") != null;
    }
    var out: std.Io.Writer = .fixed(buf);
    if (deep) out.writeAll("its 16-bit colour (it is written with 8 bits)") catch {};
    if (described) {
        if (deep) out.writeAll(", and ") catch {};
        out.writeAll("information stored in the file, such as its colour profile or captions") catch {};
    }
    return out.buffered();
}

fn testPng(a: std.mem.Allocator, depth: u8, colour_type: u8, extra: []const struct { *const [4]u8, []const u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, png_magic);
    const put = struct {
        fn chunk(al: std.mem.Allocator, list: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
            var word: [4]u8 = undefined;
            std.mem.writeInt(u32, &word, @intCast(data.len), .big);
            try list.appendSlice(al, &word);
            try list.appendSlice(al, kind);
            try list.appendSlice(al, data);
            try list.appendSlice(al, "crc!");
        }
    };
    try put.chunk(a, &out, "IHDR", &.{ 0, 0, 0, 1, 0, 0, 0, 1, depth, colour_type, 0, 0, 0 });
    for (extra) |e| try put.chunk(a, &out, e[0], e[1]);
    try put.chunk(a, &out, "IDAT", "pixels");
    try put.chunk(a, &out, "IEND", "");
    return out.items;
}

test "a PNG keeps its profile and captions, and its depth cannot be kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = try testPng(a, 16, 2, &.{ .{ "iCCP", "profile" }, .{ "tEXt", "Author\x00me" }, .{ "pHYs", "123456789" }, .{ "zzZz", "private" } });
    const fresh = try testPng(a, 8, 6, &.{.{ "pHYs", "000000000" }});
    const out = (try carryPng(a, original, fresh)).?;
    for ([_][]const u8{ "iCCPprofile", "tEXtAuthor", "pHYs000000000" }) |want| try std.testing.expect(std.mem.indexOf(u8, out, want) != null);
    // The writer's own pHYs stands, unknown chunks stay behind, and the header comes first.
    try std.testing.expect(std.mem.indexOf(u8, out, "123456789") == null and std.mem.indexOf(u8, out, "private") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "IHDR").? < std.mem.indexOf(u8, out, "iCCP").?);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("its 16-bit colour (it is written with 8 bits)", losses(&buf, original, "png"));
    try std.testing.expect(std.mem.indexOf(u8, losses(&buf, original, "jpeg"), "colour profile") != null);
    // A grey picture's profile does not fit the colour one written.
    const grey = try testPng(a, 8, 0, &.{.{ "iCCP", "greyprofile" }});
    try std.testing.expect(try carryPng(a, grey, fresh) == null);
    try std.testing.expectEqualStrings("", losses(&buf, try testPng(a, 8, 2, &.{}), "jpeg"));
}

test "a JPEG keeps its profile, XMP and comment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const make = struct {
        fn jpeg(al: std.mem.Allocator, components: u8, extra: []const struct { u8, []const u8 }) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(al, "\xff\xd8");
            for (extra) |e| {
                try out.appendSlice(al, &.{ 0xFF, e[0], 0, @intCast(e[1].len + 2) });
                try out.appendSlice(al, e[1]);
            }
            try out.appendSlice(al, &.{ 0xFF, 0xC0, 0, 8, 8, 0, 1, 0, 1, components, 0xFF, 0xDA, 0, 2, 0xFF, 0xD9 });
            return out.items;
        }
    };
    const original = try make.jpeg(a, 3, &.{ .{ 0xE2, "ICC_PROFILE\x00abc" }, .{ 0xE1, "http://ns.adobe.com/xap/1.0/\x00<x/>" }, .{ 0xFE, "a comment" } });
    const fresh = try make.jpeg(a, 3, &.{.{ 0xE0, "JFIF\x00" }});
    const out = (try carryJpeg(a, original, fresh)).?;
    for ([_][]const u8{ "ICC_PROFILE", "<x/>", "a comment" }) |want| try std.testing.expect(std.mem.indexOf(u8, out, want) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "JFIF").? < std.mem.indexOf(u8, out, "ICC_PROFILE").?);
    const grey = try make.jpeg(a, 1, &.{.{ 0xE2, "ICC_PROFILE\x00grey" }});
    try std.testing.expect(try carryJpeg(a, grey, fresh) == null);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", losses(&buf, original, "jpeg"));
    try std.testing.expect(losses(&buf, original, "png").len > 0);
    // Cut short anywhere, nothing is read past the end.
    for (0..original.len) |n| {
        _ = try carryJpeg(a, original[0..n], fresh);
        _ = losses(&buf, original[0..n], "png");
    }
}
