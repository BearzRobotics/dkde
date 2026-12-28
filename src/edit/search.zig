// SPDX-License-Identifier: GPL-2.0-or-later
//! Find and replace in a text buffer: plain text or a regular expression,
//! with or without matching case and whole words. Every match is found at
//! once, highlighted with a tag and counted ("3 of 12"), as in gedit and
//! GNOME Text Editor. Plain text is searched as an escaped regular
//! expression, so all modes share one path (GLib's PCRE2).

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

pub const Options = struct {
    case_sensitive: bool = false,
    whole_word: bool = false,
    regex: bool = false,
};

/// Beyond this many matches the rest are not highlighted or counted.
pub const max_matches = 100_000;

/// A match, as character offsets in the buffer.
pub const Match = struct { start: u32, end: u32 };

pub const tag_name = "dkde-search-match";

/// Builds the pattern for `needle`; null when it is empty. An invalid
/// regular expression gives `error.BadPattern` (and its message in `why`).
pub fn compile(needle: []const u8, opts: Options, why: *[200]u8, why_len: *usize) error{ BadPattern, OutOfMemory }!?*glib.Regex {
    why_len.* = 0;
    if (needle.len == 0) return null;
    const gpa = std.heap.c_allocator;
    const needle_z = try gpa.dupeSentinel(u8, needle, 0);
    defer gpa.free(needle_z);
    const escaped: [*:0]u8 = if (opts.regex) needle_z.ptr else glib.Regex.escapeString(needle_z.ptr, @intCast(needle.len));
    defer if (!opts.regex) glib.free(escaped);
    const pattern = if (opts.whole_word and opts.regex)
        try std.fmt.allocPrintSentinel(gpa, "\\b(?:{s})\\b", .{std.mem.span(escaped)}, 0)
    else if (opts.whole_word)
        // Plain text: a word edge is asked for only where the text itself ends in a word character, so
        // "foo(" and "std::" can be found as whole words.
        try std.fmt.allocPrintSentinel(gpa, "{s}(?:{s}){s}", .{
            if (edgeIsWord(needle, true)) "(?<!\\w)" else "",
            std.mem.span(escaped),
            if (edgeIsWord(needle, false)) "(?!\\w)" else "",
        }, 0)
    else
        try gpa.dupeSentinel(u8, std.mem.span(escaped), 0);
    defer gpa.free(pattern);
    var err: ?*glib.Error = null;
    const re = glib.Regex.new(pattern, .{ .caseless = !opts.case_sensitive, .multiline = true, .optimize = true }, .{}, &err) orelse {
        if (err) |e| {
            const msg = std.mem.span(e.f_message orelse "invalid");
            const n = @min(msg.len, why.len);
            @memcpy(why[0..n], msg[0..n]);
            why_len.* = n;
            e.free();
        }
        return error.BadPattern;
    };
    return re;
}

/// Whether the first (`front`) or last character of `text` is one that makes up words.
fn edgeIsWord(text: []const u8, front: bool) bool {
    if (text.len == 0) return false;
    var start: usize = if (front) 0 else text.len - 1;
    if (!front) {
        while (start > 0 and text[start] & 0xC0 == 0x80) start -= 1;
    }
    const len = std.unicode.utf8ByteSequenceLength(text[start]) catch return false;
    if (start + len > text.len) return false;
    const c = std.unicode.utf8Decode(text[start .. start + len]) catch return false;
    return c == '_' or glib.unicharIsalnum(c) != 0;
}

/// The whole text of `buffer` (caller frees with glib.free).
fn bufferText(buffer: *gtk.TextBuffer) [*:0]u8 {
    var start: gtk.TextIter = undefined;
    var end: gtk.TextIter = undefined;
    buffer.getBounds(&start, &end);
    return buffer.getText(&start, &end, 1);
}

/// Turns byte offsets into character offsets, walking forward only.
const CharCounter = struct {
    text: []const u8,
    byte: usize = 0,
    chars: u32 = 0,

    fn at(self: *CharCounter, byte: usize) u32 {
        while (self.byte < byte and self.byte < self.text.len) {
            const len = std.unicode.utf8ByteSequenceLength(self.text[self.byte]) catch 1;
            self.byte += len;
            self.chars += 1;
        }
        return self.chars;
    }
};

/// Every match of `re` in `buffer`, in order (at most `limit`).
pub fn findAll(gpa: std.mem.Allocator, buffer: *gtk.TextBuffer, re: *glib.Regex, out: *std.ArrayList(Match), limit: usize) !void {
    out.clearRetainingCapacity();
    const raw = bufferText(buffer);
    defer glib.free(raw);
    const text = std.mem.span(raw);
    var counter: CharCounter = .{ .text = text };
    var info: *glib.MatchInfo = undefined;
    var err: ?*glib.Error = null;
    _ = re.matchFull(@ptrCast(text.ptr), @intCast(text.len), 0, .{}, &info, &err);
    defer info.free();
    // A pattern that exceeds PCRE2's backtracking or match limits is an error, not "no matches".
    if (err) |e| {
        e.free();
        return error.PatternTooComplex;
    }
    while (info.matches() != 0) {
        var s: c_int = 0;
        var e: c_int = 0;
        if (info.fetchPos(0, &s, &e) == 0) break;
        // An empty match (as from "^") is not listed: there is nothing to select. Replace All still replaces it.
        if (e > s) {
            const cs = counter.at(@intCast(s));
            const ce = counter.at(@intCast(e));
            try out.append(gpa, .{ .start = cs, .end = ce });
            if (out.items.len >= limit) break;
        }
        if (info.next(&err) == 0) {
            if (err) |next_err| {
                next_err.free();
                return error.PatternTooComplex;
            }
            break;
        }
    }
}

/// The most matches that get the highlight tag.
pub const max_highlighted = 5000;

/// Puts the highlight tag on `matches` (and takes it off everything else).
pub fn highlight(buffer: *gtk.TextBuffer, matches: []const Match) void {
    const table = buffer.getTagTable();
    const tag = table.lookup(tag_name) orelse return;
    var start: gtk.TextIter = undefined;
    var end: gtk.TextIter = undefined;
    buffer.getBounds(&start, &end);
    buffer.removeTag(tag, &start, &end);
    // Tagging costs three buffer calls a match on the GTK thread: past this many the rest stay unmarked (the
    // count and the stepping still cover them all).
    for (matches[0..@min(matches.len, max_highlighted)]) |m| {
        buffer.getIterAtOffset(&start, @intCast(m.start));
        buffer.getIterAtOffset(&end, @intCast(m.end));
        buffer.applyTag(tag, &start, &end);
    }
}

/// The match to go to from character `offset`: the first at or after it
/// (going forward) or the last before it (going back), wrapping around.
pub fn pick(matches: []const Match, offset: u32, forward: bool) ?usize {
    if (matches.len == 0) return null;
    if (forward) {
        for (matches, 0..) |m, i| if (m.start >= offset) return i;
        return 0;
    }
    var i = matches.len;
    while (i > 0) {
        i -= 1;
        if (matches[i].end <= offset) return i;
    }
    return matches.len - 1;
}

/// Why `replacement` cannot be used (a regular expression's "\\" escapes must be valid), or null when it can.
pub fn replacementProblem(replacement: []const u8, opts: Options, why: *[200]u8) ?[]const u8 {
    if (!opts.regex) return null;
    var buf: [1024]u8 = undefined;
    if (replacement.len >= buf.len) return null;
    @memcpy(buf[0..replacement.len], replacement);
    buf[replacement.len] = 0;
    var err: ?*glib.Error = null;
    if (glib.Regex.checkReplacement(@ptrCast(&buf), null, &err) != 0) return null;
    defer if (err) |e| e.free();
    const msg = std.mem.span(if (err) |e| e.f_message orelse "invalid" else "invalid");
    const n = @min(msg.len, why.len);
    @memcpy(why[0..n], msg[0..n]);
    return why[0..n];
}

/// The replacement for the match `info` is at, with "\1"-style references
/// filled in for a regular expression.
fn expanded(gpa: std.mem.Allocator, info: *glib.MatchInfo, replacement: [:0]const u8, opts: Options) ![]u8 {
    if (!opts.regex) return gpa.dupe(u8, replacement);
    const text = info.expandReferences(replacement, null) orelse return error.BadReplacement;
    defer glib.free(text);
    return gpa.dupe(u8, std.mem.span(text));
}

/// The text that replaces the match `m` of `re` in `buffer`. The match is made
/// again where it stands, in the whole text: a pattern may look at what is
/// around it.
pub fn replacementAt(gpa: std.mem.Allocator, buffer: *gtk.TextBuffer, re: *glib.Regex, m: Match, replacement: []const u8, opts: Options) ![]u8 {
    if (!opts.regex) return gpa.dupe(u8, replacement);
    const repl_z = try gpa.dupeSentinel(u8, replacement, 0);
    defer gpa.free(repl_z);
    const raw = bufferText(buffer);
    defer glib.free(raw);
    const text = std.mem.span(raw);
    var start: usize = 0;
    var chars: u32 = 0;
    while (start < text.len and chars < m.start) : (chars += 1) start += std.unicode.utf8ByteSequenceLength(text[start]) catch 1;
    var info: *glib.MatchInfo = undefined;
    _ = re.matchFull(@ptrCast(text.ptr), @intCast(text.len), @intCast(start), .{ .anchored = true }, &info, null);
    defer info.free();
    if (info.matches() == 0) return gpa.dupe(u8, replacement);
    return expanded(gpa, info, repl_z, opts);
}

const Change = struct { at: Match, text: []u8 };

/// `text` with every match of `re` replaced (the same rules as Replace All in a buffer), and how many there were.
/// The text is the caller's to free. For files that are not open.
pub fn replaceText(gpa: std.mem.Allocator, re: *glib.Regex, text: []const u8, replacement: []const u8, opts: Options) !struct { text: []u8, count: usize } {
    const repl_z = try gpa.dupeSentinel(u8, replacement, 0);
    defer gpa.free(repl_z);
    const z = try gpa.dupeSentinel(u8, text, 0);
    defer gpa.free(z);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var count: usize = 0;
    var last: usize = 0;
    var info: *glib.MatchInfo = undefined;
    var match_err: ?*glib.Error = null;
    _ = re.matchFull(@ptrCast(z.ptr), @intCast(z.len), 0, .{}, &info, &match_err);
    defer info.free();
    // A pattern that gives up (the match limit) must not look like "no more matches": that would replace only a part.
    if (match_err) |e| {
        e.free();
        return error.MatchFailed;
    }
    while (info.matches() != 0) {
        var s: c_int = 0;
        var e: c_int = 0;
        if (info.fetchPos(0, &s, &e) == 0) break;
        const new = try expanded(gpa, info, repl_z, opts);
        defer gpa.free(new);
        try out.appendSlice(gpa, text[last..@intCast(s)]);
        try out.appendSlice(gpa, new);
        last = @intCast(e);
        count += 1;
        if (info.next(&match_err) == 0) {
            if (match_err) |err| {
                err.free();
                return error.MatchFailed;
            }
            break;
        }
    }
    try out.appendSlice(gpa, text[last..]);
    return .{ .text = try out.toOwnedSlice(gpa), .count = count };
}

/// Replaces every match in one undoable step; returns how many.
pub fn replaceAll(gpa: std.mem.Allocator, buffer: *gtk.TextBuffer, re: *glib.Regex, replacement: []const u8, opts: Options) !usize {
    const repl_z = try gpa.dupeSentinel(u8, replacement, 0);
    defer gpa.free(repl_z);
    var changes: std.ArrayList(Change) = .empty;
    defer {
        for (changes.items) |c| gpa.free(c.text);
        changes.deinit(gpa);
    }
    // All of them (the cap is for highlighting, and a file half replaced is
    // worse than a slow replacement), and every one worked out before the text
    // changes under it.
    {
        const raw = bufferText(buffer);
        defer glib.free(raw);
        const text = std.mem.span(raw);
        var counter: CharCounter = .{ .text = text };
        var info: *glib.MatchInfo = undefined;
        var match_err: ?*glib.Error = null;
        _ = re.matchFull(@ptrCast(text.ptr), @intCast(text.len), 0, .{}, &info, &match_err);
        defer info.free();
        if (match_err) |e| {
            e.free();
            return error.MatchFailed;
        }
        while (info.matches() != 0) {
            var s: c_int = 0;
            var e: c_int = 0;
            if (info.fetchPos(0, &s, &e) == 0) break;
            // An empty match ("^", "$", "\\b") is replaced too: the text goes in at that place.
            {
                const at: Match = .{ .start = counter.at(@intCast(s)), .end = counter.at(@intCast(e)) };
                const new = try expanded(gpa, info, repl_z, opts);
                changes.append(gpa, .{ .at = at, .text = new }) catch |err| {
                    gpa.free(new);
                    return err;
                };
            }
            if (info.next(&match_err) == 0) {
                if (match_err) |err| {
                    err.free();
                    return error.MatchFailed;
                }
                break;
            }
        }
    }
    if (changes.items.len == 0) return 0;
    buffer.beginUserAction();
    defer buffer.endUserAction();
    // From the end, so earlier offsets stay right.
    var i = changes.items.len;
    while (i > 0) {
        i -= 1;
        const c = changes.items[i];
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buffer.getIterAtOffset(&start, @intCast(c.at.start));
        buffer.getIterAtOffset(&end, @intCast(c.at.end));
        buffer.delete(&start, &end);
        buffer.insert(&start, @ptrCast(c.text.ptr), @intCast(c.text.len));
    }
    return changes.items.len;
}

test "patterns follow the options" {
    var why: [200]u8 = undefined;
    var why_len: usize = 0;
    try std.testing.expect((try compile("", .{}, &why, &why_len)) == null);
    try std.testing.expectError(error.BadPattern, compile("(", .{ .regex = true }, &why, &why_len));
    try std.testing.expect(why_len > 0);
    // "(" is literal text when it is not a regular expression.
    const re = (try compile("(", .{}, &why, &why_len)).?;
    re.unref();
}

test "matches are picked forward and back, wrapping" {
    const ms = [_]Match{ .{ .start = 2, .end = 4 }, .{ .start = 10, .end = 12 } };
    try std.testing.expectEqual(@as(?usize, 0), pick(&ms, 0, true));
    try std.testing.expectEqual(@as(?usize, 1), pick(&ms, 5, true));
    try std.testing.expectEqual(@as(?usize, 0), pick(&ms, 13, true));
    try std.testing.expectEqual(@as(?usize, 1), pick(&ms, 13, false));
    try std.testing.expectEqual(@as(?usize, 1), pick(&ms, 2, false));
    try std.testing.expectEqual(@as(?usize, null), pick(&.{}, 0, true));
}

test "a replacement sees what is around its match" {
    const a = std.testing.allocator;
    var why: [200]u8 = undefined;
    var why_len: usize = 0;
    const buffer = gtk.TextBuffer.new(null);
    defer buffer.as(gobject.Object).unref();
    const text = "été price=12 EUR, count=7 pieces";
    buffer.setText(text, @intCast(text.len));
    // The digits count only where "price=" comes before them and " EUR" after.
    const opts: Options = .{ .regex = true };
    const re = (try compile("(?<=price=)(\\d+)(?= EUR)", opts, &why, &why_len)).?;
    defer re.unref();
    var matches: std.ArrayList(Match) = .empty;
    defer matches.deinit(a);
    try findAll(a, buffer, re, &matches, 10);
    try std.testing.expectEqual(@as(usize, 1), matches.items.len);
    const one = try replacementAt(a, buffer, re, matches.items[0], "<\\1>", opts);
    defer a.free(one);
    try std.testing.expectEqualStrings("<12>", one);
    try std.testing.expectEqual(@as(usize, 1), try replaceAll(a, buffer, re, "<\\1>", opts));
    const after = bufferText(buffer);
    defer glib.free(after);
    try std.testing.expectEqualStrings("été price=<12> EUR, count=7 pieces", std.mem.span(after));
}

fn replaced(text: [:0]const u8, pattern: []const u8, replacement: []const u8, opts: Options) ![]u8 {
    const a = std.testing.allocator;
    var why: [200]u8 = undefined;
    var why_len: usize = 0;
    const buffer = gtk.TextBuffer.new(null);
    defer buffer.as(gobject.Object).unref();
    buffer.setText(text.ptr, @intCast(text.len));
    const re = (try compile(pattern, opts, &why, &why_len)).?;
    defer re.unref();
    _ = try replaceAll(a, buffer, re, replacement, opts);
    const after = bufferText(buffer);
    defer glib.free(after);
    return a.dupe(u8, std.mem.span(after));
}

test "an empty match is replaced, so ^ and $ can add to every line" {
    const a = std.testing.allocator;
    const one = try replaced("one\ntwo\n\nthree", "^", "> ", .{ .regex = true });
    defer a.free(one);
    try std.testing.expectEqualStrings("> one\n> two\n> \n> three", one);
    const two = try replaced("été\nb", "$", ";", .{ .regex = true });
    defer a.free(two);
    try std.testing.expectEqualStrings("été;\nb;", two);
    // Mixed with real matches and multibyte text.
    const three = try replaced("é-é", "x*", "|", .{ .regex = true });
    defer a.free(three);
    try std.testing.expectEqualStrings("|é|-|é|", three);
}

test "a replacement with a bad escape is refused, not inserted as it stands" {
    var why: [200]u8 = undefined;
    const regex: Options = .{ .regex = true };
    try std.testing.expect(replacementProblem("C:\\dir", regex, &why) != null);
    try std.testing.expect(replacementProblem("tail\\", regex, &why) != null);
    try std.testing.expect(replacementProblem("<\\1>", regex, &why) == null);
    try std.testing.expect(replacementProblem("C:\\dir", .{}, &why) == null);
    const a = std.testing.allocator;
    const buffer = gtk.TextBuffer.new(null);
    defer buffer.as(gobject.Object).unref();
    buffer.setText("abc", 3);
    var w: usize = 0;
    const re = (try compile("b", regex, &why, &w)).?;
    defer re.unref();
    try std.testing.expectError(error.BadReplacement, replaceAll(a, buffer, re, "\\q", regex));
    const after = bufferText(buffer);
    defer glib.free(after);
    try std.testing.expectEqualStrings("abc", std.mem.span(after));
}

test "whole words work for text that ends in a symbol" {
    const a = std.testing.allocator;
    const r1 = try replaced("foo(x) afoo(y) foo(", "foo(", "F(", .{ .whole_word = true });
    defer a.free(r1);
    try std.testing.expectEqualStrings("F(x) afoo(y) F(", r1);
    const r2 = try replaced("cat concat cat_ cat", "cat", "X", .{ .whole_word = true });
    defer a.free(r2);
    try std.testing.expectEqualStrings("X concat cat_ X", r2);
    const r3 = try replaced("été étés", "été", "Z", .{ .whole_word = true });
    defer a.free(r3);
    try std.testing.expectEqualStrings("Z étés", r3);
}

test "replacing in plain text" {
    const a = std.testing.allocator;
    var why: [200]u8 = undefined;
    var why_len: usize = 0;
    const opts: Options = .{ .regex = true };
    const re = (try compile("(\\w+)@(\\w+)", opts, &why, &why_len)).?;
    defer re.unref();
    const r = try replaceText(a, re, "a@b and été@c.\n", "\\2 at \\1", opts);
    defer a.free(r.text);
    try std.testing.expectEqual(@as(usize, 2), r.count);
    try std.testing.expectEqualStrings("b at a and c at été.\n", r.text);
    const none = try replaceText(a, re, "nothing", "x", opts);
    defer a.free(none.text);
    try std.testing.expectEqual(@as(usize, 0), none.count);
    try std.testing.expectEqualStrings("nothing", none.text);
}
