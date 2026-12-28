// SPDX-License-Identifier: GPL-2.0-or-later
//! EditorConfig (https://editorconfig.org): the `.editorconfig` files of a project say how its files are indented
//! and ended. Reads the files from a file's folder up to a file with `root = true`, and answers for one file path.
//! The reading and the pattern matching are plain functions over text, so they are tested without files.

const std = @import("std");

pub const IndentStyle = enum { tab, space };
pub const EndOfLine = enum { lf, crlf, cr };

/// What the rules say about one file; null is "not said".
pub const Settings = struct {
    indent_style: ?IndentStyle = null,
    indent_size: ?u8 = null,
    /// "tab" for indent_size means the tab width.
    indent_size_is_tab: bool = false,
    tab_width: ?u8 = null,
    end_of_line: ?EndOfLine = null,
    trim_trailing_whitespace: ?bool = null,
    insert_final_newline: ?bool = null,

    /// The width of one indent step: indent_size, else the tab width, null if neither is said.
    pub fn indentWidth(self: Settings) ?u8 {
        if (self.indent_size) |n| return n;
        if (self.indent_size_is_tab) return self.tab_width;
        return null;
    }
};

/// Whether the EditorConfig pattern `pat` matches `path` (a path relative to the folder of the .editorconfig, with
/// '/'). A pattern without '/' matches the name in any folder. Supports `*`, `**`, `?`, `[abc]`, `[!abc]`,
/// `{a,b}` and `{1..3}`.
pub fn globMatches(pat: []const u8, path: []const u8) bool {
    // A pattern with many stars backtracks without end on a long name: it gives up and does not match.
    var budget: u32 = max_steps;
    if (std.mem.indexOfScalar(u8, pat, '/') == null) {
        const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
        return matchHere(pat, name, 0, &budget);
    }
    const p = if (pat[0] == '/') pat[1..] else pat;
    return matchHere(p, path, 0, &budget);
}

const max_depth = 8;
const max_steps = 100_000;

fn matchHere(pat: []const u8, text: []const u8, depth: usize, budget: *u32) bool {
    if (depth > max_depth or budget.* == 0) return false;
    budget.* -= 1;
    var pi: usize = 0;
    var ti: usize = 0;
    while (pi < pat.len) {
        const c = pat[pi];
        switch (c) {
            '*' => {
                const double = pi + 1 < pat.len and pat[pi + 1] == '*';
                const rest = pat[pi + (if (double) @as(usize, 2) else 1) ..];
                var k = ti;
                while (true) {
                    if (matchHere(rest, text[k..], depth + 1, budget)) return true;
                    if (k >= text.len) return false;
                    if (!double and text[k] == '/') return false;
                    k += 1;
                }
            },
            '?' => {
                if (ti >= text.len or text[ti] == '/') return false;
                ti += 1;
                pi += 1;
            },
            '[' => {
                const close = std.mem.indexOfScalarPos(u8, pat, pi + 1, ']') orelse {
                    if (ti >= text.len or text[ti] != '[') return false;
                    ti += 1;
                    pi += 1;
                    continue;
                };
                if (ti >= text.len or text[ti] == '/') return false;
                var set = pat[pi + 1 .. close];
                var negate = false;
                if (set.len > 0 and (set[0] == '!' or set[0] == '^')) {
                    negate = true;
                    set = set[1..];
                }
                var found = false;
                var i: usize = 0;
                while (i < set.len) : (i += 1) {
                    if (i + 2 < set.len and set[i + 1] == '-') {
                        if (text[ti] >= set[i] and text[ti] <= set[i + 2]) found = true;
                        i += 2;
                    } else if (set[i] == text[ti]) found = true;
                }
                if (found == negate) return false;
                ti += 1;
                pi = close + 1;
            },
            '{' => {
                const close = matchingBrace(pat, pi) orelse {
                    if (ti >= text.len or text[ti] != '{') return false;
                    ti += 1;
                    pi += 1;
                    continue;
                };
                const body = pat[pi + 1 .. close];
                const after = pat[close + 1 ..];
                // A numeric range {1..3}.
                if (std.mem.indexOf(u8, body, "..")) |dots| {
                    const lo = std.fmt.parseInt(i64, body[0..dots], 10) catch null;
                    const hi = std.fmt.parseInt(i64, body[dots + 2 ..], 10) catch null;
                    if (lo != null and hi != null) {
                        var n = lo.?;
                        while (n <= hi.? and n -| lo.? <= 1000) : (n += 1) {
                            var nb: [24]u8 = undefined;
                            const s = std.fmt.bufPrint(&nb, "{d}", .{n}) catch continue;
                            if (std.mem.startsWith(u8, text[ti..], s) and matchHere(after, text[ti + s.len ..], depth + 1, budget)) return true;
                            if (n == hi.?) break;
                        }
                        return false;
                    }
                }
                var alt_start: usize = 0;
                var level: usize = 0;
                var i: usize = 0;
                while (i <= body.len) : (i += 1) {
                    const at_end = i == body.len;
                    if (!at_end) {
                        if (body[i] == '{') level += 1;
                        if (body[i] == '}' and level > 0) level -= 1;
                    }
                    if (at_end or (body[i] == ',' and level == 0)) {
                        var joined: [512]u8 = undefined;
                        const alt = body[alt_start..i];
                        if (alt.len + after.len <= joined.len) {
                            @memcpy(joined[0..alt.len], alt);
                            @memcpy(joined[alt.len .. alt.len + after.len], after);
                            if (matchHere(joined[0 .. alt.len + after.len], text[ti..], depth + 1, budget)) return true;
                        }
                        alt_start = i + 1;
                    }
                }
                return false;
            },
            '\\' => {
                if (pi + 1 >= pat.len) return false;
                if (ti >= text.len or text[ti] != pat[pi + 1]) return false;
                ti += 1;
                pi += 2;
            },
            else => {
                if (ti >= text.len or text[ti] != c) return false;
                ti += 1;
                pi += 1;
            },
        }
    }
    return ti == text.len;
}

fn matchingBrace(pat: []const u8, open: usize) ?usize {
    var level: usize = 0;
    var i = open;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '{') level += 1;
        if (pat[i] == '}') {
            level -= 1;
            if (level == 0) return i;
        }
    }
    return null;
}

fn lower(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    for (s[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..n];
}

fn apply(s: *Settings, key_raw: []const u8, value_raw: []const u8) void {
    var kb: [40]u8 = undefined;
    var vb: [40]u8 = undefined;
    const key = lower(&kb, std.mem.trim(u8, key_raw, " \t"));
    const value = lower(&vb, std.mem.trim(u8, value_raw, " \t"));
    const eql = std.mem.eql;
    if (eql(u8, value, "unset")) {
        if (eql(u8, key, "indent_style")) s.indent_style = null;
        if (eql(u8, key, "indent_size")) {
            s.indent_size = null;
            s.indent_size_is_tab = false;
        }
        if (eql(u8, key, "tab_width")) s.tab_width = null;
        if (eql(u8, key, "end_of_line")) s.end_of_line = null;
        if (eql(u8, key, "trim_trailing_whitespace")) s.trim_trailing_whitespace = null;
        if (eql(u8, key, "insert_final_newline")) s.insert_final_newline = null;
        return;
    }
    if (eql(u8, key, "indent_style")) {
        s.indent_style = if (eql(u8, value, "tab")) .tab else if (eql(u8, value, "space")) .space else s.indent_style;
    } else if (eql(u8, key, "indent_size")) {
        if (eql(u8, value, "tab")) {
            s.indent_size_is_tab = true;
            s.indent_size = null;
        } else if (std.fmt.parseInt(u8, value, 10)) |n| {
            if (n >= 1 and n <= 16) {
                s.indent_size = n;
                s.indent_size_is_tab = false;
            }
        } else |_| {}
    } else if (eql(u8, key, "tab_width")) {
        if (std.fmt.parseInt(u8, value, 10)) |n| {
            if (n >= 1 and n <= 16) s.tab_width = n;
        } else |_| {}
    } else if (eql(u8, key, "end_of_line")) {
        s.end_of_line = if (eql(u8, value, "lf")) .lf else if (eql(u8, value, "crlf")) .crlf else if (eql(u8, value, "cr")) .cr else s.end_of_line;
    } else if (eql(u8, key, "trim_trailing_whitespace")) {
        if (eql(u8, value, "true")) s.trim_trailing_whitespace = true else if (eql(u8, value, "false")) s.trim_trailing_whitespace = false;
    } else if (eql(u8, key, "insert_final_newline")) {
        if (eql(u8, value, "true")) s.insert_final_newline = true else if (eql(u8, value, "false")) s.insert_final_newline = false;
    }
}

/// Applies the sections of one .editorconfig `text` that match `rel_path` onto `s` (later sections win). Returns
/// whether the file said `root = true` before its first section.
pub fn applyFile(text: []const u8, rel_path: []const u8, s: *Settings) bool {
    var root = false;
    var in_match = false;
    var in_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[' and line[line.len - 1] == ']') {
            in_section = true;
            in_match = globMatches(line[1 .. line.len - 1], rel_path);
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!in_section) {
            var kb: [16]u8 = undefined;
            if (std.mem.eql(u8, lower(&kb, std.mem.trim(u8, line[0..eq], " \t")), "root")) {
                var vb: [8]u8 = undefined;
                root = std.mem.eql(u8, lower(&vb, std.mem.trim(u8, line[eq + 1 ..], " \t")), "true");
            }
            continue;
        }
        if (in_match) apply(s, line[0..eq], line[eq + 1 ..]);
    }
    return root;
}

/// True when `path` (after links) is a regular file, found without opening it.
fn isRegularFile(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.c.AT.FDCWD, z, 0, .{ .TYPE = true }, &st);
    return std.os.linux.errno(rc) == .SUCCESS and (st.mode & 0o170000) == 0o100000;
}

test "only a regular file counts as an .editorconfig" {
    try std.testing.expect(!isRegularFile("/dev/null"));
    try std.testing.expect(!isRegularFile("/nonexistent/.editorconfig"));
    try std.testing.expect(isRegularFile("/etc/passwd"));
}

/// The settings for the file at absolute `path`, reading `.editorconfig` files from its folder upward. Files nearer
/// the file win over those above them.
pub fn forPath(gpa: std.mem.Allocator, path: []const u8) Settings {
    // Collect from the file's folder up to the root of the filesystem or a "root = true" file, then apply from the top.
    var found: std.ArrayList([]u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (found.items) |t| gpa.free(t);
        found.deinit(gpa);
        dirs.deinit(gpa);
    }
    var dir: []const u8 = std.fs.path.dirname(path) orelse return .{};
    var depth: usize = 0;
    while (depth < 40) : (depth += 1) {
        const file = std.fmt.allocPrint(gpa, "{s}/.editorconfig", .{if (dir.len == 0) "" else dir}) catch break;
        defer gpa.free(file);
        // Only a regular file is read: opening a pipe would wait for ever.
        const text = if (isRegularFile(file)) @import("common").fsio.readFile(gpa, file, 256 * 1024) catch null else null;
        if (text) |t| {
            found.append(gpa, t) catch {
                gpa.free(t);
                break;
            };
            dirs.append(gpa, dir) catch break;
            if (rootOf(t)) break;
        }
        const up = std.fs.path.dirname(dir) orelse break;
        if (up.len == dir.len) break;
        dir = up;
    }
    var s: Settings = .{};
    var i = found.items.len;
    while (i > 0) {
        i -= 1;
        const base = dirs.items[i];
        const rel = relativeTo(path, base);
        _ = applyFile(found.items[i], rel, &s);
    }
    return s;
}

/// `path` below the folder `base` (no leading slash); the folder "/" already ends in one.
fn relativeTo(path: []const u8, base: []const u8) []const u8 {
    const skip = base.len + @intFromBool(!std.mem.endsWith(u8, base, "/"));
    return if (path.len > skip) path[skip..] else path;
}

test "the path below a folder, also below the root" {
    try std.testing.expectEqualStrings("b/c.zig", relativeTo("/a/b/c.zig", "/a"));
    try std.testing.expectEqualStrings("a/c.zig", relativeTo("/a/c.zig", "/"));
    try std.testing.expectEqualStrings("c.zig", relativeTo("/c.zig", "/"));
}

fn rootOf(text: []const u8) bool {
    var s: Settings = .{};
    return applyFile(text, "", &s);
}

test "globs" {
    try std.testing.expect(globMatches("*", "a.txt"));
    try std.testing.expect(globMatches("*.zig", "src/a.zig"));
    try std.testing.expect(!globMatches("*.zig", "a.c"));
    try std.testing.expect(globMatches("*.{c,h}", "x/y.h"));
    try std.testing.expect(!globMatches("*.{c,h}", "x/y.o"));
    try std.testing.expect(globMatches("lib/**.js", "lib/a/b/c.js"));
    try std.testing.expect(!globMatches("lib/*.js", "lib/a/b.js"));
    try std.testing.expect(globMatches("lib/*.js", "lib/b.js"));
    try std.testing.expect(globMatches("Makefile", "sub/Makefile"));
    try std.testing.expect(globMatches("file?.txt", "file1.txt"));
    try std.testing.expect(globMatches("[ab].c", "a.c"));
    try std.testing.expect(!globMatches("[!ab].c", "a.c"));
    try std.testing.expect(globMatches("f{1..3}.x", "f2.x"));
    try std.testing.expect(!globMatches("f{1..3}.x", "f4.x"));
    try std.testing.expect(globMatches("{a,b{c,d}}.x", "bd.x"));
    try std.testing.expect(globMatches("[", "["));
    // Gives up instead of taking for ever.
    try std.testing.expect(!globMatches("*a*a*a*a*a*a*a*b", &@as([200]u8, @splat('a'))));
}

test "a file's sections apply in order and root is noticed" {
    const text =
        \\# comment
        \\root = true
        \\
        \\[*]
        \\indent_style = space
        \\indent_size = 2
        \\end_of_line = lf
        \\[*.go]
        \\indent_style = tab
        \\indent_size = tab
        \\tab_width = 8
        \\[Makefile]
        \\trim_trailing_whitespace = false
        \\insert_final_newline = TRUE
    ;
    var s: Settings = .{};
    try std.testing.expect(applyFile(text, "main.go", &s));
    try std.testing.expectEqual(IndentStyle.tab, s.indent_style.?);
    try std.testing.expectEqual(@as(?u8, 8), s.indentWidth());
    try std.testing.expectEqual(EndOfLine.lf, s.end_of_line.?);
    try std.testing.expectEqual(@as(?bool, null), s.trim_trailing_whitespace);
    var s2: Settings = .{};
    _ = applyFile(text, "a/Makefile", &s2);
    try std.testing.expectEqual(@as(?u8, 2), s2.indentWidth());
    try std.testing.expectEqual(@as(?bool, false), s2.trim_trailing_whitespace);
    try std.testing.expectEqual(@as(?bool, true), s2.insert_final_newline);
    // unset, junk values and out-of-range numbers change nothing wrong.
    var s3: Settings = .{};
    _ = applyFile("[*]\nindent_size = 99\nindent_style = wobble\nend_of_line = cr\nend_of_line = unset\n", "x", &s3);
    try std.testing.expectEqual(@as(?u8, null), s3.indent_size);
    try std.testing.expectEqual(@as(?IndentStyle, null), s3.indent_style);
    try std.testing.expectEqual(@as(?EndOfLine, null), s3.end_of_line);
}

test "fuzz: editorconfig text and patterns never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [200]u8 = undefined;
            const n = smith.slice(&buf);
            var s: Settings = .{};
            _ = applyFile(buf[0..n], "dir/file.txt", &s);
            _ = globMatches(buf[0 .. n / 2], buf[n / 2 .. n]);
        }
    }.run, .{ .corpus = &.{ "", "[*\nx=1", "[{a,{b,}]", "[**]\nindent_size=2", "[[[[[", "[{1..9999999999}]" } });
}
