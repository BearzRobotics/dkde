// SPDX-License-Identifier: GPL-2.0-or-later
//! Pastes that could do something the user did not mean, as Konsole warns
//! about, and quoting paths for the shell.

const std = @import("std");

/// Why pasting `text` is risky, or null when it is not. Several lines run
/// one after another unless the program asked for bracketed paste (then the
/// shell waits for Enter); "sudo" asks for a password the paste may answer;
/// control characters can do anything, bracketed paste or not.
pub fn risk(text: []const u8, bracketed: bool) ?[]const u8 {
    for (text) |c| {
        if (c < 0x20 and c != '\n' and c != '\r' and c != '\t') return "The text holds control characters, which can act like keys.";
        if (c == 0x7f) return "The text holds control characters, which can act like keys.";
    }
    // The second set of control codes, which UTF-8 writes as two bytes.
    var i: usize = 0;
    while (i + 1 < text.len) : (i += 1) {
        if (text[i] == 0xc2 and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) return "The text holds control characters, which can act like keys.";
    }
    if (bracketed) return null;
    const body = std.mem.trimEnd(u8, text, "\r\n");
    if (std.mem.indexOfAny(u8, body, "\r\n") != null) return "The text has several lines, and each runs as a command at once.";
    if (std.mem.indexOfAny(u8, text, "\r\n") != null) return if (hasSudo(text))
        "The text runs a command with sudo as soon as it is pasted."
    else
        "The text ends with a line break, so it runs as soon as it is pasted.";
    return null;
}

fn hasSudo(text: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n;&|");
    while (it.next()) |word| if (std.mem.eql(u8, word, "sudo")) return true;
    return false;
}

/// `text` quoted for a POSIX shell: 'a b' stays one word, quotes included.
pub fn shellQuote(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const plain = for (text) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/._-+,:@%=", c) != null)) break false;
    } else true;
    if (plain and text.len > 0) return out.appendSlice(gpa, text);
    try out.append(gpa, '\'');
    for (text) |c| {
        if (c == '\'') try out.appendSlice(gpa, "'\\''") else try out.append(gpa, c);
    }
    try out.append(gpa, '\'');
}

test "risky pastes" {
    try std.testing.expect(risk("ls -la", false) == null);
    // One line and its line break runs at once: the classic paste attack.
    try std.testing.expect(risk("ls -la\n", false) != null);
    try std.testing.expect(risk("ls -la\n", true) == null);
    try std.testing.expect(risk("a\u{9b}b", true) != null);
    try std.testing.expect(risk("café", false) == null);
    try std.testing.expect(risk("make\nmake install\n", false) != null);
    try std.testing.expect(risk("make\nmake install\n", true) == null);
    try std.testing.expect(risk("sudo rm -rf /tmp/x\n", false) != null);
    try std.testing.expect(risk("echo pseudo", false) == null);
    try std.testing.expect(risk("a\x1b[201~b", true) != null);
}

test "paths are quoted for the shell" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try shellQuote(gpa, &out, "/home/u/plain.txt");
    try out.append(gpa, ' ');
    try shellQuote(gpa, &out, "/home/u/it's a file");
    try std.testing.expectEqualStrings("/home/u/plain.txt '/home/u/it'\\''s a file'", out.items);
}

test "every way a paste can run or act is noticed" {
    const risky = [_][]const u8{
        // A bare carriage return is Enter to a terminal.
        "ls\r",       "ls\r\n",       "a\rb",              "true;sudo x\n",
        "a && sudo b\n", "x|sudo tee y\n", "\tsudo ls\n",      "one\ntwo",
    };
    for (risky) |text| {
        errdefer std.debug.print("{any}\n", .{text});
        try std.testing.expect(risk(text, false) != null);
    }
    // Control characters act whatever the program asked for.
    for ([_][]const u8{ "a\x7fb", "a\x03", "a\x04", "\x1b[31m", "a\x00b" }) |text| try std.testing.expect(risk(text, true) != null);
    // A tab is ordinary.
    try std.testing.expect(risk("a\tb", false) == null);
    try std.testing.expect(std.mem.indexOf(u8, risk("true;sudo x\n", false).?, "sudo") != null);
}

test "what is quoted comes back from the shell as it was" {
    const gpa = std.testing.allocator;
    const specials = ";&|<>()$`\\\"' \t\n*?[]#~!{}^";
    var texts: std.ArrayList([]const u8) = .empty;
    defer texts.deinit(gpa);
    // Each on its own, with nothing else that would force the quotes.
    for (0..specials.len) |i| try texts.append(gpa, specials[i .. i + 1]);
    try texts.appendSlice(gpa, &.{ "", "a;rm -rf x", "$(id)", "it's", "--help", "~root", "a\nb", "café" });
    for (texts.items) |text| {
        errdefer std.debug.print("{any}\n", .{text});
        var command: std.ArrayList(u8) = .empty;
        defer command.deinit(gpa);
        try command.appendSlice(gpa, "printf %s ");
        try shellQuote(gpa, &command, text);
        const result = try std.process.run(gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", command.items } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqualStrings(text, result.stdout);
    }
}

/// At most `max` bytes of `s`, cut at a character boundary (a title is UTF-8, and GTK warns about a cut one).
pub fn cutUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

test "a title is cut between characters" {
    var buf: [300]u8 = undefined;
    for (0..100) |i| @memcpy(buf[i * 3 ..][0..3], "\u{20ac}");
    const cut = cutUtf8(buf[0..300], 250);
    try std.testing.expectEqual(@as(usize, 249), cut.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    try std.testing.expectEqualStrings("abc", cutUtf8("abc", 250));
    try std.testing.expectEqualStrings("ab", cutUtf8("ab\u{e9}", 3));
}

/// The title of a desktop notification that terminal output asked for. It always starts with "Terminal", then
/// the pane's name: both the pane's name and the notice's own title are set by the program in the pane, so
/// neither may be the whole title (a program could call itself "Software Update"). What the program said is
/// the body's first line (`notificationBody`).
pub fn notificationTitle(buf: []u8, pane: []const u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "Terminal \u{2013} \u{201c}{s}\u{201d}", .{cutUtf8(pane, 160)}, 0) catch buf[0..0 :0];
}

/// The body: what the program gave as its title (if anything), then its text.
pub fn notificationBody(buf: []u8, sender: []const u8, text: []const u8) [:0]const u8 {
    const t = cutUtf8(sender, 100);
    const rest: usize = if (t.len > 0) 480 else 590;
    if (t.len == 0) return std.fmt.bufPrintSentinel(buf, "{s}", .{cutUtf8(text, rest)}, 0) catch buf[0..0 :0];
    return std.fmt.bufPrintSentinel(buf, "{s}\n{s}", .{ t, cutUtf8(text, rest) }, 0) catch buf[0..0 :0];
}

test "a notification names the pane it came from" {
    var b: [300]u8 = undefined;
    try std.testing.expectEqualStrings("Terminal \u{2013} \u{201c}ssh host\u{201d}", notificationTitle(&b, "ssh host"));
    // A program naming itself "Software Update" is still shown as the terminal's, and what it said is body text.
    try std.testing.expectEqualStrings("Terminal \u{2013} \u{201c}Software Update\u{201d}", notificationTitle(&b, "Software Update"));
    var body: [700]u8 = undefined;
    try std.testing.expectEqualStrings("Done\nall built", notificationBody(&body, "Done", "all built"));
    try std.testing.expectEqualStrings("all built", notificationBody(&body, "", "all built"));
    // Long names are cut between characters and still fit.
    var long: [400]u8 = undefined;
    @memset(&long, 0xe2);
    for (0..133) |i| @memcpy(long[i * 3 ..][0..3], "\u{20ac}");
    const t = notificationTitle(&b, long[0..399]);
    try std.testing.expect(t.len > 0 and std.unicode.utf8ValidateSlice(t));
    const lb = notificationBody(&body, long[0..399], long[0..399]);
    try std.testing.expect(lb.len > 0 and std.unicode.utf8ValidateSlice(lb));
}

test "a dropped file name with control characters is warned about despite its quotes" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try shellQuote(std.testing.allocator, &out, "/tmp/\x01echo INJ #\n");
    try std.testing.expect(risk(out.items, false) != null);
    try std.testing.expect(risk(out.items, true) != null);
}
