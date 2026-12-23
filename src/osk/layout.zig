// SPDX-License-Identifier: GPL-2.0-or-later
//! What the on-screen keyboard shows and types: the physical board that the system's layouts are drawn on, the
//! custom layouts people write in a small text file, the names that pick a layout, and the keymap that makes a
//! custom layout type its characters.

const std = @import("std");

// ---- picking a layout ------------------------------------------------------------------------

/// "us", "de(nodeadkeys)" or "custom:NAME".
pub const Id = union(enum) {
    xkb: struct { layout: []const u8, variant: []const u8 },
    custom: []const u8,
};

fn plainName(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '+' or c == '.';
}

/// Reads a layout name from the config. Null for anything that is not a layout name.
pub fn parseId(text: []const u8) ?Id {
    if (text.len == 0 or text.len > 64) return null;
    if (std.mem.startsWith(u8, text, "custom:")) {
        const name = text["custom:".len..];
        if (name.len == 0) return null;
        for (name) |c| if (!plainName(c)) return null;
        // A name is a file name: never a path.
        if (std.mem.indexOf(u8, name, "..") != null or name[0] == '.') return null;
        return .{ .custom = name };
    }
    const open = std.mem.indexOfScalar(u8, text, '(');
    const layout = if (open) |o| text[0..o] else text;
    var variant: []const u8 = "";
    if (open) |o| {
        if (text[text.len - 1] != ')' or text.len < o + 2) return null;
        variant = text[o + 1 .. text.len - 1];
        for (variant) |c| if (!plainName(c)) return null;
    }
    if (layout.len == 0) return null;
    for (layout) |c| if (!plainName(c)) return null;
    return .{ .xkb = .{ .layout = layout, .variant = variant } };
}

test "layout names" {
    try std.testing.expectEqualStrings("de", parseId("de(nodeadkeys)").?.xkb.layout);
    try std.testing.expectEqualStrings("nodeadkeys", parseId("de(nodeadkeys)").?.xkb.variant);
    try std.testing.expectEqualStrings("us", parseId("us").?.xkb.layout);
    try std.testing.expectEqualStrings("mine", parseId("custom:mine").?.custom);
    try std.testing.expect(parseId("custom:") == null);
    try std.testing.expect(parseId("custom:../etc/passwd") == null);
    try std.testing.expect(parseId("custom:.hidden") == null);
    try std.testing.expect(parseId("") == null);
    try std.testing.expect(parseId("de(") == null);
    try std.testing.expect(parseId("de()x") == null);
    try std.testing.expect(parseId("a b") == null);
}

test "fuzz: parseId only accepts plain names" {
    try std.testing.fuzz({}, fuzzId, .{ .corpus = &.{ "us", "de(nodeadkeys)", "custom:x", "((", "custom:custom:" } });
}

fn fuzzId(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [80]u8 = undefined;
    const n = smith.slice(&buf);
    const got = parseId(buf[0..n]) orelse return;
    switch (got) {
        .xkb => |x| {
            for (x.layout) |c| try std.testing.expect(plainName(c));
            for (x.variant) |c| try std.testing.expect(plainName(c));
        },
        .custom => |name| {
            try std.testing.expect(name.len > 0 and name[0] != '.');
            try std.testing.expect(std.mem.indexOfScalar(u8, name, '/') == null);
        },
    }
}

// ---- the physical board ----------------------------------------------------------------------

/// A key of the board: its Linux input code and its width in quarter keys. `code` 0 is a gap.
pub const Cell = struct { code: u16, w: u8 };

/// Linux input event codes.
pub const code = struct {
    pub const esc = 1;
    pub const backspace = 14;
    pub const tab = 15;
    pub const enter = 28;
    pub const ctrl = 29;
    pub const lshift = 42;
    pub const rshift = 54;
    pub const alt = 56;
    pub const space = 57;
    pub const caps = 58;
    pub const f1 = 59;
    pub const home = 102;
    pub const up = 103;
    pub const left = 105;
    pub const right = 106;
    pub const end = 107;
    pub const down = 108;
    pub const delete = 111;
    pub const altgr = 100;
    pub const super = 125;
    pub const iso = 86;
};

pub const rows_standard = [_][]const Cell{
    &.{ .{ .code = 41, .w = 4 }, .{ .code = 2, .w = 4 }, .{ .code = 3, .w = 4 }, .{ .code = 4, .w = 4 }, .{ .code = 5, .w = 4 }, .{ .code = 6, .w = 4 }, .{ .code = 7, .w = 4 }, .{ .code = 8, .w = 4 }, .{ .code = 9, .w = 4 }, .{ .code = 10, .w = 4 }, .{ .code = 11, .w = 4 }, .{ .code = 12, .w = 4 }, .{ .code = 13, .w = 4 }, .{ .code = code.backspace, .w = 8 } },
    &.{ .{ .code = code.tab, .w = 6 }, .{ .code = 16, .w = 4 }, .{ .code = 17, .w = 4 }, .{ .code = 18, .w = 4 }, .{ .code = 19, .w = 4 }, .{ .code = 20, .w = 4 }, .{ .code = 21, .w = 4 }, .{ .code = 22, .w = 4 }, .{ .code = 23, .w = 4 }, .{ .code = 24, .w = 4 }, .{ .code = 25, .w = 4 }, .{ .code = 26, .w = 4 }, .{ .code = 27, .w = 4 }, .{ .code = 43, .w = 6 } },
    &.{ .{ .code = code.caps, .w = 7 }, .{ .code = 30, .w = 4 }, .{ .code = 31, .w = 4 }, .{ .code = 32, .w = 4 }, .{ .code = 33, .w = 4 }, .{ .code = 34, .w = 4 }, .{ .code = 35, .w = 4 }, .{ .code = 36, .w = 4 }, .{ .code = 37, .w = 4 }, .{ .code = 38, .w = 4 }, .{ .code = 39, .w = 4 }, .{ .code = 40, .w = 4 }, .{ .code = code.enter, .w = 9 } },
    &.{ .{ .code = code.lshift, .w = 5 }, .{ .code = code.iso, .w = 4 }, .{ .code = 44, .w = 4 }, .{ .code = 45, .w = 4 }, .{ .code = 46, .w = 4 }, .{ .code = 47, .w = 4 }, .{ .code = 48, .w = 4 }, .{ .code = 49, .w = 4 }, .{ .code = 50, .w = 4 }, .{ .code = 51, .w = 4 }, .{ .code = 52, .w = 4 }, .{ .code = 53, .w = 4 }, .{ .code = code.rshift, .w = 11 } },
    &.{ .{ .code = code.ctrl, .w = 5 }, .{ .code = code.super, .w = 5 }, .{ .code = code.alt, .w = 5 }, .{ .code = code.space, .w = 24 }, .{ .code = code.altgr, .w = 5 }, .{ .code = code.left, .w = 4 }, .{ .code = code.up, .w = 4 }, .{ .code = code.down, .w = 4 }, .{ .code = code.right, .w = 4 } },
};

/// Keys that are not letters, whose caps are names, not what the layout types.
const fkeys = [_][]const u8{ "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10" };

pub fn capName(c: u16) ?[]const u8 {
    return switch (c) {
        code.esc => "Esc",
        code.backspace => "\u{232b}",
        code.tab => "Tab",
        code.enter => "\u{23ce}",
        code.ctrl => "Ctrl",
        code.lshift, code.rshift => "\u{21e7}",
        code.alt => "Alt",
        code.caps => "Caps",
        code.altgr => "AltGr",
        code.super => "\u{2756}",
        code.space => "",
        code.left => "\u{2190}",
        code.up => "\u{2191}",
        code.down => "\u{2193}",
        code.right => "\u{2192}",
        code.home => "Home",
        code.end => "End",
        code.delete => "Del",
        59...68 => |f| fkeys[f - 59],
        87 => "F11",
        88 => "F12",
        else => null,
    };
}

test "every row is as wide as the others" {
    // Row 4 has a variable left shift when the ISO key is absent; the widths below are for it present.
    for (rows_standard[0..4]) |row| {
        var sum: u32 = 0;
        for (row) |cell| sum += cell.w;
        try std.testing.expectEqual(@as(u32, 60), sum);
    }
    var last: u32 = 0;
    for (rows_standard[4]) |cell| last += cell.w;
    try std.testing.expectEqual(@as(u32, 60), last);
}

// ---- custom layouts --------------------------------------------------------------------------

pub const Special = enum { shift, back, enter, space, tab, caps, ctrl, alt };

pub const max_rows = 6;
pub const max_row_keys = 20;
pub const max_chars = 160;
pub const first_code: u16 = 200;

pub const CustomKey = union(enum) {
    /// A character key: what it types plain and with Shift, and the input code it is sent as.
    char: struct { normal: u21, shifted: u21, code: u16 },
    special: Special,
};

pub const Custom = struct {
    name: [64]u8 = undefined,
    name_len: usize = 0,
    rows: [max_rows][max_row_keys]CustomKey = undefined,
    row_len: [max_rows]usize = @splat(0),
    row_count: usize = 0,
    chars: usize = 0,

    pub fn title(self: *const Custom) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const ParseError = error{ TooManyRows, TooManyKeys, TooManyChars, BadKey, NoRows };

fn specialFor(token: []const u8) ?Special {
    const names = [_]struct { []const u8, Special }{
        .{ "<shift>", .shift }, .{ "<back>", .back },   .{ "<enter>", .enter }, .{ "<space>", .space },
        .{ "<tab>", .tab },     .{ "<caps>", .caps },   .{ "<ctrl>", .ctrl },   .{ "<alt>", .alt },
    };
    for (names) |n| if (std.mem.eql(u8, token, n[0])) return n[1];
    return null;
}

/// One codepoint at the start of `text`: it and its length. Controls and surrogates are refused.
fn firstChar(text: []const u8) ?struct { cp: u21, len: usize } {
    if (text.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (len > text.len) return null;
    const cp = std.unicode.utf8Decode(text[0..len]) catch return null;
    if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp < 0xa0)) return null;
    return .{ .cp = cp, .len = len };
}

/// The upper case of an ASCII letter, else the same character.
fn upperOf(cp: u21) u21 {
    return if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
}

/// Reads a custom layout file:
///
///     name = Greek
///     row = <tab> q/Q w/W e/E <back>
///     row = a s d f <enter>
///
/// A key is one character, or "plain/shifted"; a single ASCII letter gets its capital for Shift; <shift>, <back>,
/// <enter>, <space>, <tab>, <caps>, <ctrl> and <alt> are the usual keys. "#" starts a comment line.
pub fn parseCustom(text: []const u8) ParseError!Custom {
    var out: Custom = .{};
    const default_name = "Custom";
    @memcpy(out.name[0..default_name.len], default_name);
    out.name_len = default_name.len;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, key, "name")) {
            const n = @min(value.len, out.name.len);
            // Not through the middle of a character.
            var end = n;
            while (end > 0 and end < value.len and value[end] & 0xc0 == 0x80) end -= 1;
            if (end > 0) {
                @memcpy(out.name[0..end], value[0..end]);
                out.name_len = end;
            }
            continue;
        }
        if (!std.mem.eql(u8, key, "row")) continue;
        if (out.row_count >= max_rows) return error.TooManyRows;
        const r = out.row_count;
        var n: usize = 0;
        var tokens = std.mem.tokenizeAny(u8, value, " \t");
        while (tokens.next()) |token| {
            if (n >= max_row_keys) return error.TooManyKeys;
            if (specialFor(token)) |s| {
                out.rows[r][n] = .{ .special = s };
                n += 1;
                continue;
            }
            const first = firstChar(token) orelse return error.BadKey;
            var shifted = upperOf(first.cp);
            var used = first.len;
            if (token.len > used) {
                if (token[used] != '/') return error.BadKey;
                const second = firstChar(token[used + 1 ..]) orelse return error.BadKey;
                shifted = second.cp;
                used += 1 + second.len;
                if (used != token.len) return error.BadKey;
            }
            if (out.chars >= max_chars) return error.TooManyChars;
            out.rows[r][n] = .{ .char = .{ .normal = first.cp, .shifted = shifted, .code = first_code + @as(u16, @intCast(out.chars)) } };
            out.chars += 1;
            n += 1;
        }
        if (n == 0) continue;
        out.row_len[r] = n;
        out.row_count += 1;
    }
    if (out.row_count == 0) return error.NoRows;
    return out;
}

test "a custom layout is read" {
    const c = try parseCustom("# a test\nname = Mine\nrow = a/A b <shift> \u{e9}/\u{c9}\nrow = x <space>\n");
    try std.testing.expectEqualStrings("Mine", c.title());
    try std.testing.expectEqual(@as(usize, 2), c.row_count);
    try std.testing.expectEqual(@as(usize, 4), c.row_len[0]);
    try std.testing.expectEqual(@as(u21, 'A'), c.rows[0][0].char.shifted);
    try std.testing.expectEqual(@as(u21, 'B'), c.rows[0][1].char.shifted); // a lone letter gets its capital
    try std.testing.expectEqual(Special.shift, c.rows[0][2].special);
    try std.testing.expectEqual(@as(u21, 0xe9), c.rows[0][3].char.normal);
    try std.testing.expectEqual(@as(u21, 0xc9), c.rows[0][3].char.shifted);
    try std.testing.expectEqual(@as(usize, 4), c.chars);
    try std.testing.expectEqual(first_code + 3, c.rows[1][0].char.code);
}

test "custom layouts: bad files are refused, not half read" {
    try std.testing.expectError(error.NoRows, parseCustom(""));
    try std.testing.expectError(error.NoRows, parseCustom("name = x\n"));
    try std.testing.expectError(error.BadKey, parseCustom("row = ab\n"));
    try std.testing.expectError(error.BadKey, parseCustom("row = a/\n"));
    try std.testing.expectError(error.BadKey, parseCustom("row = a/b/c\n"));
    try std.testing.expectError(error.BadKey, parseCustom("row = \x01\n"));
    try std.testing.expectError(error.BadKey, parseCustom("row = \xff\n"));
    var many: [200]u8 = undefined;
    for (&many, 0..) |*b, i| b.* = if (i % 2 == 0) 'a' else ' ';
    var text: [260]u8 = undefined;
    const t = std.fmt.bufPrint(&text, "row = {s}\n", .{many[0..]}) catch unreachable;
    try std.testing.expectError(error.TooManyKeys, parseCustom(t));
    try std.testing.expectError(error.TooManyRows, parseCustom("row = a\nrow = a\nrow = a\nrow = a\nrow = a\nrow = a\nrow = a\n"));
}

// ---- the keymap of a custom layout -------------------------------------------------------------

/// The keys of every layout that are not characters, as (xkb name, input code, keysym, modifier it is).
const fixed_keys = [_]struct { []const u8, u16, []const u8, []const u8 }{
    .{ "ESC", 1, "Escape", "" },        .{ "BKSP", 14, "BackSpace", "" },  .{ "TAB", 15, "Tab", "" },
    .{ "RTRN", 28, "Return", "" },      .{ "LCTL", 29, "Control_L", "Control" }, .{ "LFSH", 42, "Shift_L", "Shift" },
    .{ "LALT", 56, "Alt_L", "Mod1" },   .{ "SPCE", 57, "space", "" },      .{ "CAPS", 58, "Caps_Lock", "Lock" },
    .{ "FK01", 59, "F1", "" },          .{ "FK02", 60, "F2", "" },         .{ "FK03", 61, "F3", "" },
    .{ "FK04", 62, "F4", "" },          .{ "FK05", 63, "F5", "" },         .{ "FK06", 64, "F6", "" },
    .{ "FK07", 65, "F7", "" },          .{ "FK08", 66, "F8", "" },         .{ "FK09", 67, "F9", "" },
    .{ "FK10", 68, "F10", "" },         .{ "FK11", 87, "F11", "" },        .{ "FK12", 88, "F12", "" },
    .{ "HOME", 102, "Home", "" },       .{ "UP", 103, "Up", "" },          .{ "LEFT", 105, "Left", "" },
    .{ "RGHT", 106, "Right", "" },      .{ "END", 107, "End", "" },        .{ "DOWN", 108, "Down", "" },
    .{ "DELE", 111, "Delete", "" },     .{ "LWIN", 125, "Super_L", "Mod4" },
};

/// The xkb keymap text for a custom layout: its characters on the keys from `first_code` up, and the usual
/// non-character keys at their usual codes. Caller frees.
pub fn buildKeymap(allocator: std.mem.Allocator, custom: *const Custom) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "xkb_keymap {\nxkb_keycodes \"dkde-osk\" {\n minimum = 8; maximum = 600;\n");
    for (fixed_keys) |k| try out.print(allocator, " <{s}> = {d};\n", .{ k[0], k[1] + 8 });
    var i: usize = 0;
    while (i < custom.chars) : (i += 1) try out.print(allocator, " <C{d:0>3}> = {d};\n", .{ i, first_code + i + 8 });
    try out.appendSlice(allocator, "};\nxkb_types \"complete\" { include \"complete\" };\nxkb_compat \"complete\" { include \"complete\" };\nxkb_symbols \"dkde-osk\" {\n");
    for (fixed_keys) |k| try out.print(allocator, " key <{s}> {{ [ {s} ] }};\n", .{ k[0], k[2] });
    for (custom.rows[0..custom.row_count], 0..) |row, r| {
        for (row[0..custom.row_len[r]]) |key| switch (key) {
            .char => |ch| {
                const idx = ch.code - first_code;
                if (ch.normal == ch.shifted) {
                    try out.print(allocator, " key <C{d:0>3}> {{ [ U{X:0>4} ] }};\n", .{ idx, ch.normal });
                } else {
                    try out.print(allocator, " key <C{d:0>3}> {{ [ U{X:0>4}, U{X:0>4} ] }};\n", .{ idx, ch.normal, ch.shifted });
                }
            },
            .special => {},
        };
    }
    for (fixed_keys) |k| if (k[3].len > 0) try out.print(allocator, " modifier_map {s} {{ <{s}> }};\n", .{ k[3], k[0] });
    try out.appendSlice(allocator, "};\n};\n");
    return out.toOwnedSlice(allocator);
}

const xkb = @import("xkb.zig");

test "a custom layout's keymap compiles and types its characters" {
    const a = std.testing.allocator;
    const custom = try parseCustom("row = a/A \u{3b1}/\u{391} <shift>\n");
    const text = try buildKeymap(a, &custom);
    defer a.free(text);
    const buf = try a.alloc(u8, text.len + 1);
    defer a.free(buf);
    var km = xkb.Keymap.fromText(text, buf) orelse return error.KeymapDidNotCompile;
    defer km.deinit();
    var label: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a", km.label(first_code, &label));
    try std.testing.expectEqualStrings("\u{3b1}", km.label(first_code + 1, &label));
    km.setMods(1); // Shift
    try std.testing.expectEqualStrings("A", km.label(first_code, &label));
    try std.testing.expectEqualStrings("\u{391}", km.label(first_code + 1, &label));
}

test "fuzz: any custom layout that parses also compiles" {
    try std.testing.fuzz({}, fuzzCustom, .{ .corpus = &.{ "row = a/A b\n", "row = <shift> x <back>\n", "name = z\nrow = \u{3b1}\n" } });
}

fn fuzzCustom(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const n = smith.slice(&buf);
    const custom = parseCustom(buf[0..n]) catch return;
    try std.testing.expect(custom.row_count >= 1 and custom.row_count <= max_rows);
    try std.testing.expect(custom.chars <= max_chars);
    const a = std.testing.allocator;
    const text = try buildKeymap(a, &custom);
    defer a.free(text);
    const zbuf = try a.alloc(u8, text.len + 1);
    defer a.free(zbuf);
    var km = xkb.Keymap.fromText(text, zbuf) orelse return error.KeymapDidNotCompile;
    km.deinit();
}
