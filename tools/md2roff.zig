// SPDX-License-Identifier: GPL-2.0-or-later
//! Turns the manual pages in docs/manpages (Markdown) into roff, for `man`.
//!
//!   md2roff OUTDIR PAGE.md...
//!
//! writes OUTDIR/manN/NAME.N for every page (the file name is NAME.N.md). It
//! reads only what those pages use: the `% TITLE(N) Version V | MANUAL`,
//! author and date lines, `#` and `##` headings, paragraphs (two trailing
//! spaces break the line), `-`, `*` and `1.` lists, fenced and indented code,
//! pipe tables (set with tbl), `**bold**`, `*italic*`, `` `code` `` and
//! backslash escapes. There is no dependency; dkman's renderer drops tables.

const std = @import("std");

const max_page = 4 << 20;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: md2roff OUTDIR PAGE.N.md...\n", .{});
        std.process.exit(2);
    }
    const out_dir = args[1];
    for (args[2..]) |path| {
        const base = std.fs.path.basename(path);
        if (!std.mem.endsWith(u8, base, ".md")) continue;
        const stem = base[0 .. base.len - 3]; // NAME.N
        const dot = std.mem.lastIndexOfScalar(u8, stem, '.') orelse {
            std.debug.print("md2roff: {s}: no section number in the file name\n", .{path});
            std.process.exit(1);
        };
        const section = stem[dot + 1 ..];
        if (section.len != 1 or section[0] < '1' or section[0] > '9') {
            std.debug.print("md2roff: {s}: not a manual page name (NAME.N.md)\n", .{path});
            std.process.exit(1);
        }
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_page)) catch |err| {
            std.debug.print("md2roff: {s}: {t}\n", .{ path, err });
            std.process.exit(1);
        };
        defer gpa.free(text);
        const roff = convert(gpa, text, stem[0..dot], section) catch |err| {
            std.debug.print("md2roff: {s}: {t}\n", .{ path, err });
            std.process.exit(1);
        };
        defer gpa.free(roff);
        const sub = try std.fmt.allocPrint(gpa, "{s}/man{s}", .{ out_dir, section });
        defer gpa.free(sub);
        try std.Io.Dir.cwd().createDirPath(io, sub);
        const dest = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ sub, stem });
        defer gpa.free(dest);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = roff });
    }
}

const Writer = std.ArrayList(u8);

/// One page of Markdown as roff (man macros). `name` and `section` come from the file name.
pub fn convert(gpa: std.mem.Allocator, md: []const u8, name: []const u8, section: []const u8) ![]u8 {
    var out: Writer = .empty;
    errdefer out.deinit(gpa);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, md, '\n');
    while (it.next()) |l| try lines.append(gpa, std.mem.trimEnd(u8, l, "\r"));
    // A trailing empty piece after the last newline.
    if (lines.items.len > 0 and lines.getLast().len == 0) _ = lines.pop();

    var i: usize = 0;
    // The three header lines (the template has a blank line first).
    while (i < lines.items.len and lines.items[i].len == 0) i += 1;
    var head: [3][]const u8 = .{ "", "", "" };
    var nhead: usize = 0;
    while (i < lines.items.len and nhead < 3 and std.mem.startsWith(u8, lines.items[i], "%")) : (i += 1) {
        head[nhead] = std.mem.trim(u8, lines.items[i][1..], " \t");
        nhead += 1;
    }
    try writeTitle(gpa, &out, head[0], head[2], name, section);

    var para: std.ArrayList(u8) = .empty; // the paragraph being collected, Markdown still
    defer para.deinit(gpa);
    var list_item = false; // the collected text is a list item, not a paragraph
    var list_mark: []const u8 = "";
    var list_mark_buf: [16]u8 = undefined;

    while (i < lines.items.len) {
        const line = lines.items[i];
        const trimmed = std.mem.trim(u8, line, " \t");

        if (trimmed.len == 0) {
            try flushPara(gpa, &out, &para, list_item, list_mark);
            list_item = false;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, line, "```") or std.mem.startsWith(u8, line, "~~~")) {
            try flushPara(gpa, &out, &para, list_item, list_mark);
            list_item = false;
            const fence = line[0..3];
            i += 1;
            const start = i;
            while (i < lines.items.len and !std.mem.startsWith(u8, lines.items[i], fence)) i += 1;
            try writeCode(gpa, &out, lines.items[start..i]);
            if (i < lines.items.len) i += 1; // the closing fence
            continue;
        }
        if (line[0] == '#') {
            var level: usize = 0;
            while (level < line.len and line[level] == '#') level += 1;
            if (level <= 6 and level < line.len and line[level] == ' ') {
                try flushPara(gpa, &out, &para, list_item, list_mark);
                list_item = false;
                const title = std.mem.trim(u8, line[level..], " \t#");
                try out.appendSlice(gpa, if (level == 1) ".SH \"" else ".SS \"");
                var tmp: Writer = .empty;
                defer tmp.deinit(gpa);
                try inline_(gpa, &tmp, title);
                // Headings are plain text in quotes: no font changes, no quote marks.
                for (tmp.items) |c| try out.append(gpa, if (c == '"') '\'' else c);
                try out.appendSlice(gpa, "\"\n");
                i += 1;
                continue;
            }
        }
        if (line[0] == '|' or (std.mem.indexOfScalar(u8, line, '\t') != null and !list_item)) {
            try flushPara(gpa, &out, &para, list_item, list_mark);
            list_item = false;
            const start = i;
            while (i < lines.items.len and lines.items[i].len > 0 and (lines.items[i][0] == '|' or std.mem.indexOfScalar(u8, lines.items[i], '\t') != null)) i += 1;
            try writeTable(gpa, &out, lines.items[start..i]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "    ") and !list_item and para.items.len == 0) {
            const start = i;
            while (i < lines.items.len and (std.mem.startsWith(u8, lines.items[i], "    ") or std.mem.trim(u8, lines.items[i], " \t").len == 0)) i += 1;
            var end = i;
            while (end > start and std.mem.trim(u8, lines.items[end - 1], " \t").len == 0) end -= 1;
            var stripped: std.ArrayList([]const u8) = .empty;
            defer stripped.deinit(gpa);
            for (lines.items[start..end]) |l| try stripped.append(gpa, if (l.len >= 4) l[4..] else "");
            try writeCode(gpa, &out, stripped.items);
            continue;
        }
        if (listMarker(line)) |m| {
            try flushPara(gpa, &out, &para, list_item, list_mark);
            list_item = true;
            list_mark = if (m.number) |n| std.fmt.bufPrint(&list_mark_buf, "{d}.", .{n}) catch "" else "";
            try para.appendSlice(gpa, line[m.len..]);
            i += 1;
            continue;
        }
        // Paragraph text, or the continuation of a list item.
        if (para.items.len > 0) try para.append(gpa, '\n');
        try para.appendSlice(gpa, if (list_item) trimmed else std.mem.trimStart(u8, line, " \t"));
        // The hard break marker (two trailing spaces) stays in `para` through the line's own text.
        if (std.mem.endsWith(u8, line, "  ")) try para.appendSlice(gpa, "\x01");
        i += 1;
    }
    try flushPara(gpa, &out, &para, list_item, list_mark);
    return out.toOwnedSlice(gpa);
}

const Marker = struct { len: usize, number: ?u32 };

fn listMarker(line: []const u8) ?Marker {
    if (line.len >= 2 and (line[0] == '-' or line[0] == '*' or line[0] == '+') and line[1] == ' ') return .{ .len = 2, .number = null };
    var n: usize = 0;
    while (n < line.len and n < 4 and std.ascii.isDigit(line[n])) n += 1;
    if (n > 0 and n + 1 < line.len and line[n] == '.' and line[n + 1] == ' ') {
        return .{ .len = n + 2, .number = std.fmt.parseInt(u32, line[0..n], 10) catch 1 };
    }
    return null;
}

fn writeTitle(gpa: std.mem.Allocator, out: *Writer, head: []const u8, date: []const u8, name: []const u8, section: []const u8) !void {
    // "NAME(N) Version V | MANUAL"
    var version: []const u8 = "";
    var manual: []const u8 = "DKDE Manual";
    var rest = head;
    if (std.mem.indexOfScalar(u8, rest, '|')) |bar| {
        manual = std.mem.trim(u8, rest[bar + 1 ..], " \t");
        rest = std.mem.trim(u8, rest[0..bar], " \t");
    }
    if (std.mem.indexOf(u8, rest, " Version ")) |v| version = std.mem.trim(u8, rest[v + " Version ".len ..], " \t");
    if (manual.len == 0) manual = "DKDE Manual";
    try out.appendSlice(gpa, ".\\\" Generated by tools/md2roff.zig from docs/manpages; edit the Markdown, not this file.\n");
    try out.appendSlice(gpa, ".TH \"");
    for (name) |c| try out.append(gpa, std.ascii.toUpper(c));
    try out.appendSlice(gpa, "\" \"");
    try out.appendSlice(gpa, section);
    try out.appendSlice(gpa, "\" \"");
    try quoted(gpa, out, date);
    try out.appendSlice(gpa, "\" \"");
    try out.appendSlice(gpa, "dkde");
    if (version.len > 0) {
        try out.append(gpa, ' ');
        try quoted(gpa, out, version);
    }
    try out.appendSlice(gpa, "\" \"");
    try quoted(gpa, out, manual);
    try out.appendSlice(gpa, "\"\n.nh\n.ad l\n");
}

/// Text for a quoted macro argument: backslashes doubled, no quote marks.
fn quoted(gpa: std.mem.Allocator, out: *Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '"' => try out.append(gpa, '\''),
        '\\' => try out.appendSlice(gpa, "\\e"),
        else => try out.append(gpa, c),
    };
}

fn flushPara(gpa: std.mem.Allocator, out: *Writer, para: *std.ArrayList(u8), is_item: bool, mark: []const u8) !void {
    if (para.items.len == 0) return;
    defer para.clearRetainingCapacity();
    if (is_item) {
        if (mark.len == 0) {
            try out.appendSlice(gpa, ".IP \\(bu 3\n");
        } else {
            try out.print(gpa, ".IP \"{s}\" 4\n", .{mark});
        }
    } else {
        try out.appendSlice(gpa, ".PP\n");
    }
    var body: Writer = .empty;
    defer body.deinit(gpa);
    // Lines of the paragraph are joined by single spaces; a hard break marker ends a line.
    var parts = std.mem.splitScalar(u8, para.items, '\n');
    var first = true;
    while (parts.next()) |part| {
        var p = part;
        var brk = false;
        if (p.len > 0 and p[p.len - 1] == 0x01) {
            brk = true;
            p = p[0 .. p.len - 1];
        }
        if (!first) try body.append(gpa, if (std.mem.endsWith(u8, body.items, "\x02")) '\n' else ' ');
        first = false;
        try body.appendSlice(gpa, std.mem.trim(u8, p, " \t"));
        if (brk) try body.appendSlice(gpa, "\x02");
    }
    try emitText(gpa, out, body.items);
}

/// Markdown inline text to roff, wrapped into input lines, ending with a newline. A \x02 marks a hard break.
fn emitText(gpa: std.mem.Allocator, out: *Writer, md: []const u8) !void {
    var segs = std.mem.splitScalar(u8, md, '\n');
    while (segs.next()) |seg| {
        var hard = false;
        var s = seg;
        if (std.mem.endsWith(u8, s, "\x02")) {
            hard = true;
            s = s[0 .. s.len - 1];
        }
        var rendered: Writer = .empty;
        defer rendered.deinit(gpa);
        try inline_(gpa, &rendered, s);
        try wrapInto(gpa, out, rendered.items);
        if (hard) try out.appendSlice(gpa, ".br\n");
    }
}

/// Copies `text` as input lines of about 90 columns, breaking at spaces only (never after a
/// sentence end, which roff would set with extra space), and guarding a leading `.` or `'`.
fn wrapInto(gpa: std.mem.Allocator, out: *Writer, text: []const u8) !void {
    var col: usize = 0;
    var at_start = true;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    var prev_end_ok = true;
    while (words.next()) |w| {
        if (!at_start) {
            if (col + w.len >= 90 and prev_end_ok) {
                try out.append(gpa, '\n');
                col = 0;
                at_start = true;
            } else {
                try out.append(gpa, ' ');
                col += 1;
            }
        }
        if (at_start and (w[0] == '.' or w[0] == '\'')) {
            try out.appendSlice(gpa, "\\&");
        }
        try out.appendSlice(gpa, w);
        col += w.len;
        at_start = false;
        prev_end_ok = switch (w[w.len - 1]) {
            '.', '?', '!', ':' => false,
            else => true,
        };
    }
    try out.append(gpa, '\n');
}

fn writeCode(gpa: std.mem.Allocator, out: *Writer, lines: []const []const u8) !void {
    try out.appendSlice(gpa, ".PP\n.RS 4\n.EX\n");
    for (lines) |l| {
        if (l.len > 0 and (l[0] == '.' or l[0] == '\'')) try out.appendSlice(gpa, "\\&");
        for (l) |c| switch (c) {
            '\\' => try out.appendSlice(gpa, "\\e"),
            '-' => try out.appendSlice(gpa, "\\-"),
            else => try out.append(gpa, c),
        };
        try out.append(gpa, '\n');
    }
    try out.appendSlice(gpa, ".EE\n.RE\n");
}

// ---------------------------------------------------------------- inline text

const Fonts = struct {
    bold: bool = false,
    italic: bool = false,
    code: bool = false,

    fn escape(f: Fonts) []const u8 {
        const b = f.bold or f.code;
        if (b and f.italic) return "\\f[BI]";
        if (b) return "\\fB";
        if (f.italic) return "\\fI";
        return "\\fR";
    }
};

/// Inline Markdown to roff text (no line breaking).
fn inline_(gpa: std.mem.Allocator, out: *Writer, s: []const u8) !void {
    var f: Fonts = .{};
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len and isEscapable(s[i + 1])) {
            try literal(gpa, out, s[i + 1]);
            i += 2;
            continue;
        }
        if (c == '`') {
            // A code span: up to the next backtick run of the same length; contents are literal.
            var n: usize = 0;
            while (i + n < s.len and s[i + n] == '`') n += 1;
            if (findRun(s, i + n, n)) |close| {
                const before = f;
                f.code = true;
                try out.appendSlice(gpa, f.escape());
                const inner = std.mem.trim(u8, s[i + n .. close], " ");
                for (inner) |ch| try literal(gpa, out, ch);
                f = before;
                try out.appendSlice(gpa, f.escape());
                i = close + n;
                continue;
            }
            for (0..n) |_| try out.append(gpa, '`');
            i += n;
            continue;
        }
        if (c == '*') {
            var n: usize = 0;
            while (i + n < s.len and s[i + n] == '*') n += 1;
            const prev_space = i == 0 or s[i - 1] == ' ';
            const next_space = i + n >= s.len or s[i + n] == ' ';
            // Closing: preceded by text; opening: followed by text and closed later.
            const closing = (f.bold or f.italic) and !prev_space;
            if (closing and n >= 2 and f.bold) {
                f.bold = false;
                try out.appendSlice(gpa, f.escape());
                i += 2;
                if (n == 3 and f.italic) {
                    f.italic = false;
                    try out.appendSlice(gpa, f.escape());
                    i += 1;
                }
                continue;
            }
            if (closing and f.italic and !(n >= 2 and f.bold)) {
                f.italic = false;
                try out.appendSlice(gpa, f.escape());
                i += 1;
                continue;
            }
            if (!next_space and n >= 2 and !f.bold and hasCloser(s, i + 2, 2)) {
                f.bold = true;
                try out.appendSlice(gpa, f.escape());
                i += 2;
                continue;
            }
            if (!next_space and !f.italic and hasCloser(s, i + 1, 1)) {
                f.italic = true;
                try out.appendSlice(gpa, f.escape());
                i += 1;
                continue;
            }
            for (0..n) |_| try out.append(gpa, '*');
            i += n;
            continue;
        }
        try literal(gpa, out, c);
        i += 1;
    }
    if (f.bold or f.italic or f.code) try out.appendSlice(gpa, "\\fR");
}

fn isEscapable(c: u8) bool {
    return std.mem.indexOfScalar(u8, "\\`*_{}[]()#+-.!|<>~\"'$%&/=:;,?@^", c) != null;
}

/// One character as roff text.
fn literal(gpa: std.mem.Allocator, out: *Writer, c: u8) !void {
    switch (c) {
        '\\' => try out.appendSlice(gpa, "\\e"),
        '-' => try out.appendSlice(gpa, "\\-"),
        '\x01', '\x02' => {},
        else => try out.append(gpa, c),
    }
}

fn findRun(s: []const u8, from: usize, n: usize) ?usize {
    var i = from;
    while (i < s.len) {
        if (s[i] == '`') {
            var m: usize = 0;
            while (i + m < s.len and s[i + m] == '`') m += 1;
            if (m == n) return i;
            i += m;
        } else i += 1;
    }
    return null;
}

/// Is there a closing marker of `n` stars later, preceded by text (code spans skipped)?
fn hasCloser(s: []const u8, from: usize, n: usize) bool {
    var i = from;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            i += 2;
            continue;
        }
        if (c == '`') {
            var m: usize = 0;
            while (i + m < s.len and s[i + m] == '`') m += 1;
            i = if (findRun(s, i + m, m)) |close| close + m else i + m;
            continue;
        }
        if (c == '*') {
            var m: usize = 0;
            while (i + m < s.len and s[i + m] == '*') m += 1;
            if (m >= n and i > from and s[i - 1] != ' ') return true;
            i += m;
            continue;
        }
        i += 1;
    }
    return false;
}

// --------------------------------------------------------------------- tables

/// Cells of one table row, split at unescaped pipes outside code spans.
fn splitRow(gpa: std.mem.Allocator, line: []const u8, cells: *std.ArrayList([]const u8)) !void {
    var s = std.mem.trim(u8, line, " \t");
    if (s.len > 0 and s[0] == '|') s = s[1..];
    // Drop one closing pipe that is not escaped.
    if (s.len > 0 and s[s.len - 1] == '|' and !(s.len > 1 and s[s.len - 2] == '\\')) s = s[0 .. s.len - 1];
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 2;
        } else if (s[i] == '|') {
            try cells.append(gpa, std.mem.trim(u8, s[start..i], " \t"));
            i += 1;
            start = i;
        } else i += 1;
    }
    try cells.append(gpa, std.mem.trim(u8, s[start..], " \t"));
}

fn isSeparator(line: []const u8) bool {
    for (line) |c| if (std.mem.indexOfScalar(u8, "|-: \t", c) == null) return false;
    return std.mem.indexOfScalar(u8, line, '-') != null;
}

fn writeTable(gpa: std.mem.Allocator, out: *Writer, rows_md: []const []const u8) !void {
    var rows: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    defer {
        for (rows.items) |*r| r.deinit(gpa);
        rows.deinit(gpa);
    }
    var has_header = false;
    // A block of lines that hold tabs is a table whose first line is the header; rows with
    // pipes are cut at the pipes. A pipe table has its header before a `---` line.
    if (rows_md.len > 0 and rows_md[0].len > 0 and rows_md[0][0] != '|') has_header = true;
    for (rows_md, 0..) |l, n| {
        if (n == 1 and isSeparator(l)) {
            has_header = true;
            continue;
        }
        var cells: std.ArrayList([]const u8) = .empty;
        errdefer cells.deinit(gpa);
        if (l.len > 0 and l[0] == '|') {
            try splitRow(gpa, l, &cells);
        } else {
            var parts = std.mem.splitScalar(u8, l, '\t');
            while (parts.next()) |cell| try cells.append(gpa, std.mem.trim(u8, cell, " \t"));
        }
        try rows.append(gpa, cells);
    }
    if (rows.items.len == 0) return;
    var ncol: usize = 0;
    for (rows.items) |r| ncol = @max(ncol, r.items.len);

    // A column whose cells are all short is set as it is; the others share the line and wrap.
    const wide = try gpa.alloc(bool, ncol);
    defer gpa.free(wide);
    @memset(wide, false);
    for (rows.items) |r| for (r.items, 0..) |cell, c| {
        if (cell.len > 22) wide[c] = true;
    };

    try out.appendSlice(gpa, ".PP\n.TS\nallbox;\n");
    if (has_header) {
        for (0..ncol) |c| {
            if (c > 0) try out.append(gpa, ' ');
            try out.appendSlice(gpa, if (wide[c]) "lbx" else "lb");
        }
        try out.append(gpa, '\n');
    }
    for (0..ncol) |c| {
        if (c > 0) try out.append(gpa, ' ');
        try out.appendSlice(gpa, if (wide[c]) "lx" else "l");
    }
    try out.appendSlice(gpa, ".\n");

    for (rows.items) |r| {
        for (0..ncol) |c| {
            if (c > 0) try out.append(gpa, '\t');
            const cell = if (c < r.items.len) r.items[c] else "";
            var rendered: Writer = .empty;
            defer rendered.deinit(gpa);
            try inline_(gpa, &rendered, cell);
            if (wide[c]) {
                try out.appendSlice(gpa, "T{\n");
                try wrapInto(gpa, out, rendered.items);
                try out.appendSlice(gpa, "T}");
            } else {
                // Never a bare "_", "=" or leading dot: tbl and roff would read them as commands.
                try out.appendSlice(gpa, "\\&");
                try out.appendSlice(gpa, rendered.items);
            }
        }
        try out.append(gpa, '\n');
    }
    try out.appendSlice(gpa, ".TE\n");
}

// ---------------------------------------------------------------------- tests

fn expectContains(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ needle, hay });
        return error.TestExpectedEqual;
    }
}

test "header, headings and inline" {
    const gpa = std.testing.allocator;
    const out = try convert(gpa,
        \\% DKDE-TERM(1) Version 0.3.9 | DKDE Manual
        \\% DKDE contributors
        \\% 2026-12-13
        \\
        \\# NAME
        \\dkde-term - a **bold** and *it* with `a-b\c` and \*literal\* and *.toml
        \\
    , "dkde-term", "1");
    defer gpa.free(out);
    try expectContains(out, ".TH \"DKDE-TERM\" \"1\" \"2026-12-13\" \"dkde 0.3.9\" \"DKDE Manual\"");
    try expectContains(out, ".SH \"NAME\"");
    try expectContains(out, "dkde\\-term \\- a \\fBbold\\fR and \\fIit\\fR with \\fBa\\-b\\ec\\fR and *literal* and *.toml");
    try std.testing.expect(std.mem.indexOf(u8, out, "% ") == null);
}

test "pages with a short header" {
    const gpa = std.testing.allocator;
    const out = try convert(gpa, "% DKDE-SNAP(1)\n% dkde\n% 2026\n\n# NAME\nx\n", "dkde-snap", "1");
    defer gpa.free(out);
    try expectContains(out, ".TH \"DKDE-SNAP\" \"1\" \"2026\" \"dkde\" \"DKDE Manual\"");
}

test "lists, code and hard breaks" {
    const gpa = std.testing.allocator;
    const out = try convert(gpa,
        \\% X(1)
        \\% a
        \\% b
        \\
        \\- one
        \\  continued
        \\* two
        \\
        \\1. first
        \\2. second
        \\
        \\```text
        \\.hidden \ here
        \\```
    , "x", "1");
    defer gpa.free(out);
    try expectContains(out, ".IP \\(bu 3\none continued\n.IP \\(bu 3\ntwo\n");
    try expectContains(out, ".IP \"1.\" 4\nfirst\n.IP \"2.\" 4\nsecond\n");
    try expectContains(out, ".EX\n\\&.hidden \\e here\n.EE");
}

test "two trailing spaces break the line" {
    const gpa = std.testing.allocator;
    const out = try convert(gpa, "% X(1)\n% a\n% b\n\nline one  \nline two\n", "x", "1");
    defer gpa.free(out);
    try expectContains(out, "line one\n.br\nline two\n");
}

test "tables keep every cell, escaped pipes and long cells" {
    const gpa = std.testing.allocator;
    const out = try convert(gpa,
        \\% X(1)
        \\% a
        \\% b
        \\
        \\| Key | Meaning |
        \\|---|---|
        \\| a\|b | a very long meaning that needs a wrapped text block in the table |
        \\| `_` | **x** |
        \\
    , "x", "1");
    defer gpa.free(out);
    try expectContains(out, ".TS\nallbox;\nlb lbx\nl lx.\n");
    try expectContains(out, "\\&a|b\tT{\na very long meaning");
    try expectContains(out, "\\&\\fB_\\fR\tT{\n\\fBx\\fR\nT}");
    try expectContains(out, ".TE\n");
    // The header row is a row of the table, the separator is not.
    try std.testing.expect(std.mem.indexOf(u8, out, "---") == null);
}

test "tab separated tables" {
    const gpa = std.testing.allocator;
    const out = try convert(gpa, "% X(1)\n% a\n% b\n\n# EXIT STATUS\nStatus\tMeaning\n0\tNormal exit.\n| 2 | Bad option. |\n\ntext\n", "x", "1");
    defer gpa.free(out);
    try expectContains(out, ".TS\nallbox;\nlb lb\nl l.\n\\&Status\t\\&Meaning\n\\&0\t\\&Normal exit.\n\\&2\t\\&Bad option.\n.TE\n");
}
