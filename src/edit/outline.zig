// SPDX-License-Identifier: GPL-2.0-or-later
//! The outline of a file: its headings, functions, types and sections, for "Go to Symbol" and the pinned header.
//! A line-by-line guess from the way each language starts a definition: fast and forgiving, not a parser, so it
//! can miss a definition split over lines and can list a line inside a string. Plain functions over text.

const std = @import("std");

pub const Kind = enum { heading, function, type, section, constant };

pub const Symbol = struct {
    name: []const u8,
    /// Zero-based line.
    line: u32,
    kind: Kind,
    /// How deep it is (a markdown heading's level, the indent of a nested function).
    depth: u8 = 0,
};

pub const Language = enum { markdown, zig, c_like, python, javascript, rust, go, toml, shell, other };

/// The language for a file name or a GtkSourceView language id; `.other` when not known.
pub fn languageFor(file_name: []const u8, source_id: []const u8) Language {
    const ids = [_]struct { id: []const u8, lang: Language }{
        .{ .id = "markdown", .lang = .markdown }, .{ .id = "zig", .lang = .zig },
        .{ .id = "c", .lang = .c_like },          .{ .id = "cpp", .lang = .c_like },
        .{ .id = "chdr", .lang = .c_like },       .{ .id = "java", .lang = .c_like },
        .{ .id = "c-sharp", .lang = .c_like },    .{ .id = "csharp", .lang = .c_like },
        .{ .id = "python", .lang = .python },     .{ .id = "python3", .lang = .python },
        .{ .id = "js", .lang = .javascript },     .{ .id = "typescript", .lang = .javascript },
        .{ .id = "rust", .lang = .rust },         .{ .id = "go", .lang = .go },
        .{ .id = "toml", .lang = .toml },         .{ .id = "sh", .lang = .shell },
    };
    for (ids) |e| if (std.mem.eql(u8, source_id, e.id)) return e.lang;
    const exts = [_]struct { ext: []const u8, lang: Language }{
        .{ .ext = ".md", .lang = .markdown },  .{ .ext = ".zig", .lang = .zig },     .{ .ext = ".c", .lang = .c_like },
        .{ .ext = ".h", .lang = .c_like },     .{ .ext = ".cc", .lang = .c_like },   .{ .ext = ".cpp", .lang = .c_like },
        .{ .ext = ".hpp", .lang = .c_like },   .{ .ext = ".java", .lang = .c_like }, .{ .ext = ".cs", .lang = .c_like },
        .{ .ext = ".py", .lang = .python },    .{ .ext = ".js", .lang = .javascript }, .{ .ext = ".ts", .lang = .javascript },
        .{ .ext = ".mjs", .lang = .javascript }, .{ .ext = ".rs", .lang = .rust },   .{ .ext = ".go", .lang = .go },
        .{ .ext = ".toml", .lang = .toml },    .{ .ext = ".sh", .lang = .shell },
    };
    for (exts) |e| if (std.mem.endsWith(u8, file_name, e.ext)) return e.lang;
    return .other;
}

fn indentOf(line: []const u8) usize {
    var n: usize = 0;
    for (line) |c| {
        if (c == ' ') n += 1 else if (c == '\t') n += 4 else break;
    }
    return n;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn identAt(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and isIdent(s[i])) i += 1;
    return s[0..i];
}

fn afterWord(s: []const u8, word: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, s, word)) return null;
    if (s.len > word.len and isIdent(s[word.len])) return null;
    return std.mem.trimStart(u8, s[word.len..], " \t");
}

fn skipWords(s: []const u8, words: []const []const u8) []const u8 {
    var rest = s;
    var again = true;
    while (again) {
        again = false;
        for (words) |w| {
            if (afterWord(rest, w)) |r| {
                rest = r;
                again = true;
            }
        }
    }
    return rest;
}

fn symbolOf(lang: Language, raw_line: []const u8) ?struct { name: []const u8, kind: Kind } {
    const t = std.mem.trimStart(u8, raw_line, " \t");
    if (t.len == 0) return null;
    switch (lang) {
        .markdown => {
            var n: usize = 0;
            while (n < t.len and t[n] == '#') n += 1;
            if (n == 0 or n > 6 or n >= t.len or t[n] != ' ') return null;
            const name = std.mem.trim(u8, t[n + 1 ..], " \t#");
            return if (name.len == 0) null else .{ .name = name, .kind = .heading };
        },
        .zig => {
            const rest = skipWords(t, &.{ "pub", "export", "inline", "noinline", "extern" });
            if (afterWord(rest, "fn")) |r| {
                const id = identAt(r);
                return if (id.len == 0) null else .{ .name = id, .kind = .function };
            }
            if (afterWord(rest, "const") orelse afterWord(rest, "var")) |r| {
                const id = identAt(r);
                if (id.len == 0) return null;
                const eq = std.mem.indexOf(u8, r, "= ") orelse return null;
                const value = std.mem.trimStart(u8, r[eq + 2 ..], " ");
                const t2 = skipWords(value, &.{ "packed", "extern" });
                if (std.mem.startsWith(u8, t2, "struct") or std.mem.startsWith(u8, t2, "enum") or std.mem.startsWith(u8, t2, "union") or std.mem.startsWith(u8, t2, "opaque")) return .{ .name = id, .kind = .type };
            }
            return null;
        },
        .python => {
            const rest = skipWords(t, &.{"async"});
            if (afterWord(rest, "def")) |r| {
                const id = identAt(r);
                return if (id.len == 0) null else .{ .name = id, .kind = .function };
            }
            if (afterWord(rest, "class")) |r| {
                const id = identAt(r);
                return if (id.len == 0) null else .{ .name = id, .kind = .type };
            }
            return null;
        },
        .javascript => {
            const rest = skipWords(t, &.{ "export", "default", "async" });
            if (afterWord(rest, "function")) |r| {
                const r2 = std.mem.trimStart(u8, r, "* ");
                const id = identAt(r2);
                return if (id.len == 0) null else .{ .name = id, .kind = .function };
            }
            for ([_][]const u8{ "class", "interface", "enum" }) |w| if (afterWord(rest, w)) |r| {
                const id = identAt(r);
                return if (id.len == 0) null else .{ .name = id, .kind = .type };
            };
            if (afterWord(rest, "const") orelse afterWord(rest, "let")) |r| {
                const id = identAt(r);
                if (id.len > 0 and (std.mem.indexOf(u8, r, "=> ") != null or std.mem.indexOf(u8, r, "= function") != null)) return .{ .name = id, .kind = .function };
            }
            return null;
        },
        .rust => {
            const rest = skipWords(t, &.{ "pub", "async", "unsafe", "const", "extern", "default" });
            if (afterWord(rest, "fn")) |r| {
                const id = identAt(r);
                return if (id.len == 0) null else .{ .name = id, .kind = .function };
            }
            for ([_][]const u8{ "struct", "enum", "trait", "type", "mod" }) |w| if (afterWord(rest, w)) |r| {
                const id = identAt(r);
                return if (id.len == 0) null else .{ .name = id, .kind = .type };
            };
            if (afterWord(rest, "impl")) |r| {
                const end = std.mem.indexOfAny(u8, r, "{") orelse r.len;
                const name = std.mem.trim(u8, r[0..end], " \t");
                return if (name.len == 0) null else .{ .name = name, .kind = .type };
            }
            return null;
        },
        .go => {
            if (afterWord(t, "func")) |r| {
                var rest = r;
                // A method: (recv Type) Name
                if (rest.len > 0 and rest[0] == '(') {
                    const close = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
                    rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
                }
                const id = identAt(rest);
                return if (id.len == 0) null else .{ .name = id, .kind = .function };
            }
            if (afterWord(t, "type")) |r| {
                const id = identAt(r);
                return if (id.len == 0) null else .{ .name = id, .kind = .type };
            }
            return null;
        },
        .toml => {
            if (t[0] != '[') return null;
            const name = std.mem.trim(u8, t, "[] \t\r");
            return if (name.len == 0) null else .{ .name = name, .kind = .section };
        },
        .shell => {
            if (afterWord(t, "function")) |r| {
                const id = identAt(r);
                return if (id.len == 0) null else .{ .name = id, .kind = .function };
            }
            const id = identAt(t);
            if (id.len > 0 and std.mem.startsWith(u8, std.mem.trimStart(u8, t[id.len..], " \t"), "()")) return .{ .name = id, .kind = .function };
            return null;
        },
        .c_like => {
            // A definition: a line that starts at the left edge or one tab in, has a "(" and ends in "{" or ")",
            // is not a statement or control flow.
            const keywords = [_][]const u8{ "if", "for", "while", "switch", "return", "else", "do", "catch", "sizeof", "case", "new", "delete", "throw" };
            if (std.mem.startsWith(u8, t, "class ") or std.mem.startsWith(u8, t, "struct ") or std.mem.startsWith(u8, t, "enum ") or std.mem.startsWith(u8, t, "interface ")) {
                const space = std.mem.indexOfScalar(u8, t, ' ').?;
                const id = identAt(std.mem.trimStart(u8, t[space..], " "));
                if (id.len > 0 and !std.mem.endsWith(u8, std.mem.trimEnd(u8, t, " \t\r"), ";")) return .{ .name = id, .kind = .type };
            }
            const paren = std.mem.indexOfScalar(u8, t, '(') orelse return null;
            if (paren == 0) return null;
            var end = paren;
            while (end > 0 and t[end - 1] == ' ') end -= 1;
            var start = end;
            while (start > 0 and (isIdent(t[start - 1]) or t[start - 1] == ':' or t[start - 1] == '~')) start -= 1;
            const name = t[start..end];
            if (name.len == 0 or start == 0) return null; // needs a return type before the name
            for (keywords) |k| if (std.mem.eql(u8, name, k)) return null;
            const tail = std.mem.trimEnd(u8, t, " \t\r");
            if (tail.len == 0) return null;
            const last = tail[tail.len - 1];
            if (last != '{' and last != ')' and last != ',') return null;
            if (std.mem.indexOf(u8, t[0..start], "=") != null) return null;
            return .{ .name = name, .kind = .function };
        },
        .other => return null,
    }
}

/// The symbols of `text`, in order, at most `max` of them. The names point into `text`.
pub fn symbols(gpa: std.mem.Allocator, text: []const u8, lang: Language, max: usize) ![]Symbol {
    var out: std.ArrayList(Symbol) = .empty;
    errdefer out.deinit(gpa);
    var line_no: u32 = 0;
    var fence = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| : (line_no += 1) {
        if (out.items.len >= max) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (lang == .markdown) {
            const t = std.mem.trimStart(u8, line, " \t");
            if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) {
                fence = !fence;
                continue;
            }
            if (fence) continue;
        }
        const s = symbolOf(lang, line) orelse continue;
        var depth: u8 = @intCast(@min(indentOf(line) / 4, 20));
        if (lang == .markdown) {
            var n: u8 = 0;
            const t = std.mem.trimStart(u8, line, " \t");
            while (n < @min(t.len, 20) and t[n] == '#') n += 1;
            depth = n -| 1;
        }
        try out.append(gpa, .{ .name = s.name, .line = line_no, .kind = s.kind, .depth = depth });
    }
    return out.toOwnedSlice(gpa);
}

/// The innermost symbol that contains `line`: the last one at or before it whose depth is at most the line's own indent (a closing brace at the symbol's own depth still belongs to it)
/// For the pinned header while scrolling.
pub fn enclosing(list: []const Symbol, line: u32, line_indent: u8) ?Symbol {
    var i = list.len;
    while (i > 0) {
        i -= 1;
        const s = list[i];
        if (s.line > line) continue;
        if (s.kind == .heading) return s;
        if (s.depth <= line_indent or s.line == line) return s;
    }
    return null;
}

test "markdown headings, not those in fences" {
    const a = std.testing.allocator;
    const t = "# One\ntext\n```\n# not\n```\n## Two ##\n#nospace\n";
    const s = try symbols(a, t, .markdown, 100);
    defer a.free(s);
    try std.testing.expectEqual(@as(usize, 2), s.len);
    try std.testing.expectEqualStrings("One", s[0].name);
    try std.testing.expectEqualStrings("Two", s[1].name);
    try std.testing.expectEqual(@as(u8, 1), s[1].depth);
    try std.testing.expectEqual(@as(u32, 5), s[1].line);
}

test "zig, python, rust, go, javascript, toml, shell" {
    const a = std.testing.allocator;
    {
        const s = try symbols(a, "const std = @import(\"std\");\npub const Foo = struct {\n    pub fn bar() void {}\n};\nfn main() void {}\nconst x = 5;\n", .zig, 100);
        defer a.free(s);
        try std.testing.expectEqual(@as(usize, 3), s.len);
        try std.testing.expectEqualStrings("Foo", s[0].name);
        try std.testing.expectEqual(Kind.type, s[0].kind);
        try std.testing.expectEqualStrings("bar", s[1].name);
        try std.testing.expectEqual(@as(u8, 1), s[1].depth);
        try std.testing.expectEqualStrings("main", s[2].name);
    }
    {
        const s = try symbols(a, "class A:\n    def f(self):\n        pass\nasync def g():\n    pass\n", .python, 100);
        defer a.free(s);
        try std.testing.expectEqual(@as(usize, 3), s.len);
        try std.testing.expectEqualStrings("g", s[2].name);
    }
    {
        const s = try symbols(a, "pub async fn go() {}\nimpl Foo for Bar {\n}\nstruct S;\n", .rust, 100);
        defer a.free(s);
        try std.testing.expectEqual(@as(usize, 3), s.len);
        try std.testing.expectEqualStrings("go", s[0].name);
        try std.testing.expectEqualStrings("Foo for Bar", s[1].name);
    }
    {
        const s = try symbols(a, "func (s *S) Do() {}\nfunc Main() {}\ntype T struct {}\n", .go, 100);
        defer a.free(s);
        try std.testing.expectEqual(@as(usize, 3), s.len);
        try std.testing.expectEqualStrings("Do", s[0].name);
    }
    {
        const s = try symbols(a, "export function a() {}\nconst b = (x) => x;\nclass C {}\nlet d = 3;\n", .javascript, 100);
        defer a.free(s);
        try std.testing.expectEqual(@as(usize, 3), s.len);
    }
    {
        const s = try symbols(a, "[server]\nport = 1\n[server.tls]\n", .toml, 100);
        defer a.free(s);
        try std.testing.expectEqual(@as(usize, 2), s.len);
        try std.testing.expectEqualStrings("server.tls", s[1].name);
    }
    {
        const s = try symbols(a, "build() {\n  x\n}\nfunction deploy {\n}\necho hi\n", .shell, 100);
        defer a.free(s);
        try std.testing.expectEqual(@as(usize, 2), s.len);
    }
}

test "c-like definitions are told from statements" {
    const a = std.testing.allocator;
    const t = "int main(int argc, char **argv) {\n    if (argc > 1) {\n        return foo(argc);\n    }\n}\nstatic void helper(void)\n{\n}\nclass Widget {\n};\nint x = f(3);\n";
    const s = try symbols(a, t, .c_like, 100);
    defer a.free(s);
    try std.testing.expectEqual(@as(usize, 3), s.len);
    try std.testing.expectEqualStrings("main", s[0].name);
    try std.testing.expectEqualStrings("helper", s[1].name);
    try std.testing.expectEqualStrings("Widget", s[2].name);
}

test "the enclosing symbol and the cap" {
    const a = std.testing.allocator;
    const t = "pub const Foo = struct {\n    fn a() void {\n        x;\n    }\n};\nfn b() void {}\n";
    const s = try symbols(a, t, .zig, 100);
    defer a.free(s);
    try std.testing.expectEqualStrings("a", enclosing(s, 2, 2).?.name);
    try std.testing.expectEqualStrings("Foo", enclosing(s, 4, 0).?.name);
    try std.testing.expectEqualStrings("b", enclosing(s, 5, 0).?.name);
    try std.testing.expect(enclosing(s[0..0], 3, 0) == null);
    const capped = try symbols(a, t, .zig, 1);
    defer a.free(capped);
    try std.testing.expectEqual(@as(usize, 1), capped.len);
}

test "languages by name and id" {
    try std.testing.expectEqual(Language.zig, languageFor("x.zig", ""));
    try std.testing.expectEqual(Language.python, languageFor("noext", "python3"));
    try std.testing.expectEqual(Language.other, languageFor("a.txt", ""));
}

test "fuzz: outline never crashes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [300]u8 = undefined;
            const n = smith.slice(&buf);
            for (std.enums.values(Language)) |lang| {
                const s = try symbols(std.testing.allocator, buf[0..n], lang, 50);
                std.testing.allocator.free(s);
            }
        }
    }.run, .{ .corpus = &.{ "", "fn", "pub fn (", "# ", "[", "class", "func (", "const x = " } });
}

test "a tab-indented heading does not crash" {
    const got = try symbols(std.testing.allocator, "\t# x\n  ## y\n", .markdown, 10);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqual(@as(usize, 2), got.len);
}
