// SPDX-License-Identifier: GPL-2.0-or-later
//! Syntax highlighting for the code blocks of a help page: comments, strings,
//! numbers and keywords. No GTK, no allocation beyond the result list, and
//! never more than one pass over the text. A scanner this small cannot be exact
//! (it does not know every language's quirks); it only has to colour the common
//! shapes and never fail, so an unknown language is left plain.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { keyword, string, comment, number };

/// A coloured byte range of the code.
pub const Token = struct { start: u32, end: u32, kind: Kind };

/// How a language writes comments and which words it reserves.
const Lang = struct {
    /// Line comment openers ("//", "#", ...).
    line: []const []const u8 = &.{},
    /// Block comment opener and closer, if any.
    block: ?[2][]const u8 = null,
    keywords: []const []const u8 = &.{},
    /// Quote characters that open a string.
    quotes: []const u8 = "\"'",
};

const c_words = [_][]const u8{ "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue", "return", "goto", "struct", "union", "enum", "typedef", "static", "const", "extern", "inline", "void", "int", "char", "long", "short", "float", "double", "unsigned", "signed", "sizeof", "NULL", "true", "false", "class", "public", "private", "namespace", "template", "new", "delete", "using", "bool", "nullptr" };
const zig_words = [_][]const u8{ "const", "var", "fn", "pub", "if", "else", "while", "for", "switch", "return", "try", "catch", "orelse", "defer", "errdefer", "struct", "enum", "union", "error", "comptime", "inline", "break", "continue", "and", "or", "test", "null", "undefined", "true", "false", "usize", "u8", "u16", "u32", "u64", "i32", "i64", "f32", "f64", "bool", "void", "anytype", "extern", "export", "packed", "async", "await", "unreachable", "noreturn" };
const rust_words = [_][]const u8{ "fn", "let", "mut", "pub", "use", "mod", "struct", "enum", "impl", "trait", "for", "while", "loop", "if", "else", "match", "return", "break", "continue", "const", "static", "self", "Self", "super", "crate", "as", "in", "where", "move", "ref", "async", "await", "unsafe", "true", "false", "type", "dyn" };
const go_words = [_][]const u8{ "func", "package", "import", "var", "const", "type", "struct", "interface", "map", "chan", "go", "defer", "if", "else", "for", "range", "switch", "case", "default", "return", "break", "continue", "select", "nil", "true", "false" };
const py_words = [_][]const u8{ "def", "class", "import", "from", "as", "if", "elif", "else", "for", "while", "return", "yield", "try", "except", "finally", "raise", "with", "pass", "break", "continue", "lambda", "and", "or", "not", "in", "is", "None", "True", "False", "global", "nonlocal", "async", "await" };
const js_words = [_][]const u8{ "function", "var", "let", "const", "if", "else", "for", "while", "do", "switch", "case", "default", "return", "break", "continue", "class", "extends", "new", "this", "try", "catch", "finally", "throw", "import", "export", "from", "async", "await", "null", "undefined", "true", "false", "typeof", "in", "of" };
const sh_words = [_][]const u8{ "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "in", "function", "return", "exit", "export", "local", "readonly", "set", "unset", "source", "echo", "cd", "sudo", "true", "false" };
const dksh_words = [_][]const u8{ "const", "pub", "var", "null", "true", "false", "continue", "finally", "orelse", "return", "switch", "break", "catch", "defer", "while", "yield", "else", "for", "try", "if", "in", "subshell", "extends", "import", "struct", "class", "enum", "as", "fn", "test" };
const lua_words = [_][]const u8{ "function", "local", "end", "if", "then", "else", "elseif", "for", "while", "do", "repeat", "until", "return", "break", "nil", "true", "false", "and", "or", "not", "in" };
const toml_words = [_][]const u8{ "true", "false" };

/// The language named by a code fence's info string ("zig", "sh title=x", "C++"), or null for one not known.
fn lookup(info: []const u8) ?Lang {
    var end: usize = 0;
    while (end < info.len and info[end] != ' ' and info[end] != '\t' and info[end] != '{' and info[end] != ',') end += 1;
    var buf: [16]u8 = undefined;
    if (end == 0 or end > buf.len) return null;
    const name = std.ascii.lowerString(&buf, info[0..end]);
    const is = struct {
        fn any(n: []const u8, list: []const []const u8) bool {
            for (list) |l| if (std.mem.eql(u8, n, l)) return true;
            return false;
        }
    }.any;
    if (is(name, &.{ "c", "h", "cpp", "c++", "cc", "hpp", "cxx", "objc", "java", "cs", "csharp" })) return .{ .line = &.{"//"}, .block = .{ "/*", "*/" }, .keywords = &c_words };
    if (is(name, &.{"zig"})) return .{ .line = &.{"//"}, .keywords = &zig_words };
    if (is(name, &.{ "rust", "rs" })) return .{ .line = &.{"//"}, .block = .{ "/*", "*/" }, .keywords = &rust_words };
    if (is(name, &.{ "go", "golang" })) return .{ .line = &.{"//"}, .block = .{ "/*", "*/" }, .keywords = &go_words, .quotes = "\"'`" };
    if (is(name, &.{ "python", "py", "python3" })) return .{ .line = &.{"#"}, .keywords = &py_words };
    if (is(name, &.{ "js", "javascript", "ts", "typescript", "json5", "jsx", "tsx" })) return .{ .line = &.{"//"}, .block = .{ "/*", "*/" }, .keywords = &js_words, .quotes = "\"'`" };
    if (is(name, &.{ "sh", "bash", "shell", "zsh", "console", "shell-session", "fish", "ksh" })) return .{ .line = &.{"#"}, .keywords = &sh_words };
    if (is(name, &.{"dksh"})) return .{ .line = &.{"#"}, .keywords = &dksh_words };
    if (is(name, &.{ "lua" })) return .{ .line = &.{"--"}, .keywords = &lua_words };
    if (is(name, &.{ "toml", "ini", "conf", "cfg", "yaml", "yml" })) return .{ .line = &.{ "#", ";" }, .keywords = &toml_words };
    if (is(name, &.{"json"})) return .{ .keywords = &.{ "true", "false", "null" }, .quotes = "\"" };
    return null;
}

/// Whether `info` names a language this file knows how to colour.
pub fn knows(info: []const u8) bool {
    return lookup(info) != null;
}

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

/// The coloured ranges of `text`, written in the language `info` names, in order and not overlapping. Empty for a
/// language not known. The caller frees the result.
pub fn tokens(gpa: Allocator, info: []const u8, text: []const u8) Allocator.Error![]Token {
    var out: std.ArrayList(Token) = .empty;
    errdefer out.deinit(gpa);
    const lang = lookup(info) orelse return out.toOwnedSlice(gpa);
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        // Comments.
        if (lang.block) |b| if (std.mem.startsWith(u8, text[i..], b[0])) {
            const close = std.mem.indexOfPos(u8, text, i + b[0].len, b[1]);
            const end = if (close) |p| p + b[1].len else text.len;
            try out.append(gpa, .{ .start = @intCast(i), .end = @intCast(end), .kind = .comment });
            i = end;
            continue;
        };
        var is_line = false;
        for (lang.line) |l| {
            if (!std.mem.startsWith(u8, text[i..], l)) continue;
            // A "#" inside a shell word ($#, ${x#y}) or a URL fragment is not a comment: only at a word start.
            if (l[0] == '#' and i > 0 and !std.ascii.isWhitespace(text[i - 1]) and text[i - 1] != ';') continue;
            is_line = true;
        }
        if (is_line) {
            const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            try out.append(gpa, .{ .start = @intCast(i), .end = @intCast(end), .kind = .comment });
            i = end;
            continue;
        }
        // Strings: to the closing quote on the same line (backticks may run on), honouring backslashes.
        if (std.mem.indexOfScalar(u8, lang.quotes, c) != null) {
            // An apostrophe in the middle of a word is not a string.
            if (c == '\'' and i > 0 and isWordByte(text[i - 1])) {
                i += 1;
                continue;
            }
            var j = i + 1;
            while (j < text.len) : (j += 1) {
                if (text[j] == '\\') {
                    j += 1;
                    continue;
                }
                if (text[j] == c) {
                    j += 1;
                    break;
                }
                if (text[j] == '\n' and c != '`') break;
            }
            const end = @min(j, text.len);
            try out.append(gpa, .{ .start = @intCast(i), .end = @intCast(end), .kind = .string });
            i = end;
            continue;
        }
        // Numbers (not the tail of a word such as x86 or a1).
        if (std.ascii.isDigit(c) and (i == 0 or !isWordByte(text[i - 1]))) {
            var j = i + 1;
            while (j < text.len and (isWordByte(text[j]) or text[j] == '.')) j += 1;
            try out.append(gpa, .{ .start = @intCast(i), .end = @intCast(j), .kind = .number });
            i = j;
            continue;
        }
        // Words: keywords only.
        if (isWordByte(c) and !std.ascii.isDigit(c)) {
            var j = i + 1;
            while (j < text.len and isWordByte(text[j])) j += 1;
            const word = text[i..j];
            // Not a field or flag name: `.end`, `--end`.
            const after_dot = i > 0 and (text[i - 1] == '.' or text[i - 1] == '-');
            if (!after_dot) for (lang.keywords) |k| if (std.mem.eql(u8, k, word)) {
                try out.append(gpa, .{ .start = @intCast(i), .end = @intCast(j), .kind = .keyword });
                break;
            };
            i = j;
            continue;
        }
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

fn expectKinds(info: []const u8, text: []const u8, want: []const struct { []const u8, Kind }) !void {
    const t = try tokens(std.testing.allocator, info, text);
    defer std.testing.allocator.free(t);
    try std.testing.expectEqual(want.len, t.len);
    for (want, t) |w, got| {
        try std.testing.expectEqualStrings(w[0], text[got.start..got.end]);
        try std.testing.expectEqual(w[1], got.kind);
    }
}

test "zig: keywords, strings, numbers and comments" {
    try expectKinds("zig", "const x = 42; // note\nvar s = \"a\\\"b\";", &.{
        .{ "const", .keyword },  .{ "42", .number },     .{ "// note", .comment },
        .{ "var", .keyword },    .{ "\"a\\\"b\"", .string },
    });
}

test "shell: a hash inside a word is not a comment, an apostrophe in a word is not a string" {
    try expectKinds("sh", "echo ${#x} don't # real\n", &.{ .{ "echo", .keyword }, .{ "# real", .comment } });
}

test "c: block comments run to the closer or the end" {
    try expectKinds("c", "int a; /* x */ b /* open", &.{ .{ "int", .keyword }, .{ "/* x */", .comment }, .{ "/* open", .comment } });
}

test "an unknown or empty language is left plain" {
    try expectKinds("klingon", "if x", &.{});
    try expectKinds("", "if x", &.{});
    try std.testing.expect(knows("Zig {.numberLines}"));
    try std.testing.expect(!knows("text"));
}

test "words that merely contain a digit or follow a dot are not coloured" {
    try expectKinds("zig", "x86 a.end 7", &.{.{ "7", .number }});
}

test "never fails and stays in range on odd input" {
    const odd = [_][]const u8{ "\"", "'", "/*", "\\", "\"\\", "#", "`a\nb", "\xff\xfe 1.2.3.4", "" };
    for (odd) |text| for ([_][]const u8{ "c", "zig", "sh", "go", "json", "lua" }) |lang| {
        const t = try tokens(std.testing.allocator, lang, text);
        defer std.testing.allocator.free(t);
        var last: u32 = 0;
        for (t) |tok| {
            try std.testing.expect(tok.start >= last and tok.end > tok.start and tok.end <= text.len);
            last = tok.end;
        }
    };
}

test "fuzz: tokens are ordered and inside the text" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            const n = smith.slice(&buf);
            const text = buf[0..n];
            const t = try tokens(std.testing.allocator, "c", text);
            defer std.testing.allocator.free(t);
            var last: u32 = 0;
            for (t) |tok| {
                try std.testing.expect(tok.start >= last and tok.end > tok.start and tok.end <= text.len);
                last = tok.end;
            }
        }
    }.run, .{});
}

test "dksh has its own words" {
    const t = std.testing;
    const src = "var x = 1 # note\nfn f() {}";
    const got = try tokens(t.allocator, "dksh run", src);
    defer t.allocator.free(got);
    try t.expectEqualStrings("var", src[got[0].start..got[0].end]);
    try t.expectEqual(Kind.keyword, got[0].kind);
    try t.expectEqual(Kind.comment, got[2].kind);
    try t.expectEqualStrings("fn", src[got[3].start..got[3].end]);
}
