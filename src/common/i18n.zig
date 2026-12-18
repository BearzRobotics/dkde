// SPDX-License-Identifier: GPL-2.0-or-later
//! Translations. Every user-visible string goes through `tr`, which returns the
//! translation of the string in the language the user chose (Settings, Language
//! & region: `LANG` and `LANGUAGE`), or the string itself (English) when there is
//! none.
//!
//! The catalogs are ordinary GNU message catalogs (`.mo`), so translators can use
//! any gettext tool (Poedit, Weblate, `msgfmt`). They are read here, not by libc's
//! gettext, because musl (FenrirOS) has no working one. A catalog is found like the
//! rest of the program's data: `locale/<language>/LC_MESSAGES/dkde.mo` in
//! `$DKDE_DATA_DIR`, next to the program (`<prefix>/share/dkde`) or in
//! `$XDG_DATA_DIRS/dkde`. `tools/i18n.py` makes the template (`po/dkde.pot`) from the
//! source and compiles the `.po` files in `po/` into those catalogs.
//!
//! Which language: like gettext, `LC_ALL`, `LC_MESSAGES` or `LANG` (the first set) names
//! the locale; `C` and `POSIX` mean untranslated; otherwise `LANGUAGE` (a list, `de:fr`)
//! wins when it is set. Each name is tried whole (`pt_BR`) and then without the country
//! (`pt`).

const std = @import("std");
const glib = @import("glib2");
const paths = @import("paths.zig");
const fsio = @import("fsio.zig");
const plural = @import("plural.zig");

const log = std.log.scoped(.i18n);

/// The most a catalog may be: a big one is a few hundred kilobytes.
const max_catalog_bytes = 16 * 1024 * 1024;

pub fn tr(comptime msg: [:0]const u8) [:0]const u8 {
    return translate(msg);
}

/// The translation of `msg`, or `msg`. The answer lives as long as the program.
pub fn translate(msg: [:0]const u8) [:0]const u8 {
    ensureLoaded();
    const cat = catalog orelse return msg;
    return cat.find(msg) orelse msg;
}

/// For a sentence with a number in it: `one` or `many` in English, and the
/// language's own form for `n` when it is translated. The number is not put in;
/// write `{n}` where it goes and use `fill`.
pub fn trn(comptime one: [:0]const u8, comptime many: [:0]const u8, n: u64) [:0]const u8 {
    ensureLoaded();
    if (catalog) |cat| if (cat.findPlural(one ++ "\x00" ++ many, n)) |t| return t;
    return if (n == 1) one else many;
}

/// `text` with every `{name}` replaced, in `buf`; cut short, between two
/// characters, rather than failing. Translations cannot be Zig format strings,
/// which are fixed when compiling.
pub fn fill(buf: []u8, text: []const u8, name: []const u8, value: []const u8) [:0]const u8 {
    std.debug.assert(buf.len > 0 and name.len > 0);
    var out: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const hit = text[i] == '{' and std.mem.startsWith(u8, text[i + 1 ..], name) and
            i + 1 + name.len < text.len and text[i + 1 + name.len] == '}';
        if (hit) {
            if (!append(buf, &out, value)) break;
            i += name.len + 2;
        } else {
            const n = characterAt(text[i..]) orelse 1;
            if (!append(buf, &out, text[i..][0..n])) break;
            i += n;
        }
    }
    buf[out] = 0;
    return buf[0..out :0];
}

/// The length of the UTF-8 character `bytes` starts with, or null when it
/// starts with none.
fn characterAt(bytes: []const u8) ?usize {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (n > bytes.len or !std.unicode.utf8ValidateSlice(bytes[0..n])) return null;
    return n;
}

/// Adds whole characters while they fit, leaving room for the end mark. A byte
/// that is no character (a Latin-1 file name) becomes U+FFFD: the message must
/// stay UTF-8. False when the buffer is full.
fn append(buf: []u8, out: *usize, piece: []const u8) bool {
    var i: usize = 0;
    while (i < piece.len) {
        const n = characterAt(piece[i..]);
        const character = if (n) |len| piece[i..][0..len] else "\u{FFFD}";
        if (out.* + character.len > buf.len - 1) return false;
        @memcpy(buf[out.*..][0..character.len], character);
        out.* += character.len;
        i += n orelse 1;
    }
    return true;
}

// ---- the catalog ---------------------------------------------------------------------------------

pub const Catalog = struct {
    data: []const u8,
    count: u32,
    originals: u32,
    translations: u32,
    swap: bool,

    const magic: u32 = 0x950412de;

    /// Checks the layout; null if it is not a message catalog or points outside itself.
    pub fn parse(data: []const u8) ?Catalog {
        if (data.len < 28) return null;
        const first = std.mem.readInt(u32, data[0..4], .little);
        const swap = switch (first) {
            magic => false,
            @byteSwap(magic) => true,
            else => return null,
        };
        const endian: std.builtin.Endian = if (swap) .big else .little;
        const revision = std.mem.readInt(u32, data[4..8], endian);
        if (revision >> 16 != 0) return null; // major revision 0 only
        const count = std.mem.readInt(u32, data[8..12], endian);
        const originals = std.mem.readInt(u32, data[12..16], endian);
        const translations = std.mem.readInt(u32, data[16..20], endian);
        const table_bytes = @as(u64, count) * 8;
        if (@as(u64, originals) + table_bytes > data.len or @as(u64, translations) + table_bytes > data.len) return null;
        const cat: Catalog = .{ .data = data, .count = count, .originals = originals, .translations = translations, .swap = swap };
        // Every string must be inside the file and end with a NUL, which `find` relies on.
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            _ = cat.string(originals, i) orelse return null;
            _ = cat.string(translations, i) orelse return null;
        }
        return cat;
    }

    fn word(self: Catalog, at: usize) u32 {
        return std.mem.readInt(u32, self.data[at..][0..4], if (self.swap) .big else .little);
    }

    /// String `i` of the table at `table`, without its NUL; null if it lies outside the file
    /// or is not followed by one.
    fn string(self: Catalog, table: u32, i: u32) ?[:0]const u8 {
        const entry = @as(usize, table) + @as(usize, i) * 8;
        const len = self.word(entry);
        const offset = self.word(entry + 4);
        const end = @as(u64, offset) + len;
        if (end >= self.data.len) return null;
        if (self.data[@intCast(end)] != 0) return null;
        return self.data[offset..@intCast(end) :0];
    }

    /// The form for `n` of a plural entry, whose original is "one\0many" and
    /// whose translation is every form, separated by zeros.
    pub fn findPlural(self: Catalog, key: []const u8, n: u64) ?[:0]const u8 {
        const forms = self.find(key) orelse return null;
        const header = self.find("") orelse "";
        var index = plural.formOf(header, n) orelse @intFromBool(n != 1);
        var rest: [:0]const u8 = forms;
        while (index > 0) : (index -= 1) {
            const zero = std.mem.indexOfScalar(u8, rest, 0) orelse return null;
            rest = rest[zero + 1 ..];
        }
        const form = std.mem.sliceTo(rest, 0);
        return if (form.len == 0) null else rest[0..form.len :0];
    }

    /// The translation of `msg`; null when there is none or it is empty (untranslated).
    pub fn find(self: Catalog, msg: []const u8) ?[:0]const u8 {
        // The originals are sorted by their bytes.
        var lo: u32 = 0;
        var hi: u32 = self.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const original = self.string(self.originals, mid) orelse return null;
            switch (std.mem.order(u8, msg, original)) {
                .eq => {
                    const t = self.string(self.translations, mid) orelse return null;
                    return if (t.len == 0) null else t;
                },
                .lt => hi = mid,
                .gt => lo = mid + 1,
            }
        }
        return null;
    }
};

var state = std.atomic.Value(u8).init(0); // 0 not loaded, 1 loading, 2 loaded
var catalog: ?Catalog = null;

fn ensureLoaded() void {
    if (state.load(.acquire) == 2) return;
    if (state.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) {
        // Another thread is loading: it takes a moment.
        while (state.load(.acquire) != 2) std.atomic.spinLoopHint();
        return;
    }
    catalog = load();
    state.store(2, .release);
}

fn envValue(name: [:0]const u8) []const u8 {
    const v = glib.getenv(name) orelse return "";
    return std.mem.span(v);
}

fn load() ?Catalog {
    var names: [Names.capacity][]const u8 = undefined;
    const list = languages(&names, envValue("LANGUAGE"), envValue("LC_ALL"), envValue("LC_MESSAGES"), envValue("LANG"));
    const gpa = std.heap.c_allocator;
    for (list) |name| {
        var file_buf: [160]u8 = undefined;
        const file = std.fmt.bufPrint(&file_buf, "locale/{s}/LC_MESSAGES/dkde.mo", .{name}) catch continue;
        const path = (paths.systemDataFile(gpa, file) catch null) orelse continue;
        defer gpa.free(path);
        const bytes = (fsio.readFile(gpa, path, max_catalog_bytes) catch null) orelse continue;
        if (Catalog.parse(bytes)) |cat| {
            log.debug("translations: {s}", .{path});
            return cat; // kept for the life of the program
        }
        log.warn("{s} is not a message catalog", .{path});
        gpa.free(bytes);
    }
    return null;
}

const Names = struct {
    const capacity = 16;
};

/// The catalog names to try, best first, from the environment as gettext reads it.
pub fn languages(out: *[Names.capacity][]const u8, language: []const u8, lc_all: []const u8, lc_messages: []const u8, lang: []const u8) [][]const u8 {
    const locale = if (lc_all.len > 0) lc_all else if (lc_messages.len > 0) lc_messages else lang;
    if (locale.len == 0 or std.mem.eql(u8, locale, "C") or std.mem.eql(u8, locale, "POSIX")) return out[0..0];
    var n: usize = 0;
    const source = if (language.len > 0) language else locale;
    var parts = std.mem.splitScalar(u8, source, ':');
    while (parts.next()) |raw| {
        const name = bare(raw);
        if (name.len == 0 or std.mem.eql(u8, name, "C") or std.mem.eql(u8, name, "POSIX")) continue;
        if (!safeName(name)) continue;
        if (n < out.len) {
            out[n] = name;
            n += 1;
        }
        // Without the country: pt_BR then pt.
        if (std.mem.indexOfScalar(u8, name, '_')) |i| if (n < out.len and i > 0) {
            out[n] = name[0..i];
            n += 1;
        };
    }
    return out[0..n];
}

/// `de_DE.UTF-8@euro` without the encoding and the modifier.
fn bare(name: []const u8) []const u8 {
    var end = name.len;
    if (std.mem.indexOfScalar(u8, name, '@')) |i| end = i;
    if (std.mem.indexOfScalar(u8, name[0..end], '.')) |i| end = i;
    return name[0..end];
}

/// The name becomes part of a file path: letters, digits, `_` and `-` only.
fn safeName(name: []const u8) bool {
    if (name.len > 40) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

// ---- tests ---------------------------------------------------------------------------------------

/// A catalog in memory for the tests, built the way `msgfmt` lays it out.
fn buildCatalog(allocator: std.mem.Allocator, pairs: []const [2][]const u8, big_endian: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const endian: std.builtin.Endian = if (big_endian) .big else .little;
    const n: u32 = @intCast(pairs.len);
    const header = 28;
    const orig_table = header;
    const trans_table = header + n * 8;
    var strings: usize = trans_table + n * 8;
    try out.resize(allocator, strings);
    @memset(out.items, 0);
    std.mem.writeInt(u32, out.items[0..4], 0x950412de, endian);
    std.mem.writeInt(u32, out.items[8..12], n, endian);
    std.mem.writeInt(u32, out.items[12..16], orig_table, endian);
    std.mem.writeInt(u32, out.items[16..20], trans_table, endian);
    for (pairs, 0..) |pair, i| {
        for ([2]struct { text: []const u8, table: usize }{ .{ .text = pair[0], .table = orig_table }, .{ .text = pair[1], .table = trans_table } }) |item| {
            const entry = item.table + i * 8;
            std.mem.writeInt(u32, out.items[entry..][0..4], @intCast(item.text.len), endian);
            std.mem.writeInt(u32, out.items[entry + 4 ..][0..4], @intCast(strings), endian);
            try out.appendSlice(allocator, item.text);
            try out.append(allocator, 0);
            strings += item.text.len + 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

test "a catalog finds translations and leaves the rest" {
    const a = std.testing.allocator;
    // Sorted by the original, as msgfmt writes them.
    const pairs = [_][2][]const u8{ .{ "", "Content-Type: text/plain; charset=UTF-8\n" }, .{ "Cancel", "Abbrechen" }, .{ "Open", "\u{d6}ffnen" }, .{ "Save", "" } };
    inline for (.{ false, true }) |big| {
        const bytes = try buildCatalog(a, &pairs, big);
        defer a.free(bytes);
        const cat = Catalog.parse(bytes).?;
        try std.testing.expectEqualStrings("Abbrechen", cat.find("Cancel").?);
        try std.testing.expectEqualStrings("\u{d6}ffnen", cat.find("Open").?);
        // The answer is NUL-terminated, as `tr` promises.
        try std.testing.expectEqual(@as(u8, 0), cat.find("Open").?[cat.find("Open").?.len]);
        try std.testing.expect(cat.find("Save") == null); // empty: not translated yet
        try std.testing.expect(cat.find("Close") == null);
        try std.testing.expect(cat.find("Z") == null);
    }
}

test "a damaged catalog is refused, not trusted" {
    const a = std.testing.allocator;
    try std.testing.expect(Catalog.parse("") == null);
    try std.testing.expect(Catalog.parse("not a catalog at all, just text of some length") == null);
    const pairs = [_][2][]const u8{ .{ "Cancel", "Abbrechen" } };
    const bytes = try buildCatalog(a, &pairs, false);
    defer a.free(bytes);
    // Cut short: the strings are no longer all inside the file.
    try std.testing.expect(Catalog.parse(bytes[0 .. bytes.len - 3]) == null);
    // A huge count cannot reach outside the file.
    const copy = try a.dupe(u8, bytes);
    defer a.free(copy);
    std.mem.writeInt(u32, copy[8..12], 0x7fffffff, .little);
    try std.testing.expect(Catalog.parse(copy) == null);
    // A string whose end is not a NUL.
    const copy2 = try a.dupe(u8, bytes);
    defer a.free(copy2);
    copy2[copy2.len - 1] = 'x';
    try std.testing.expect(Catalog.parse(copy2) == null);
}

test "plural forms and filling in" {
    const a = std.testing.allocator;
    const pairs = [_][2][]const u8{
        .{ "", "Plural-Forms: nplurals=3; plural=n==1 ? 0 : n<5 ? 1 : 2;\n" },
        .{ "{n} file\x00{n} files", "{n} soubor\x00{n} soubory\x00{n} souboru" },
    };
    const bytes = try buildCatalog(a, &pairs, false);
    defer a.free(bytes);
    const cat = Catalog.parse(bytes).?;
    try std.testing.expectEqualStrings("{n} soubor", cat.findPlural("{n} file\x00{n} files", 1).?);
    try std.testing.expectEqualStrings("{n} soubory", cat.findPlural("{n} file\x00{n} files", 3).?);
    try std.testing.expectEqualStrings("{n} souboru", cat.findPlural("{n} file\x00{n} files", 9).?);
    try std.testing.expect(cat.findPlural("{n} day\x00{n} days", 2) == null);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("12 files of 12", fill(&buf, "{n} files of {n}", "n", "12"));
    try std.testing.expectEqualStrings("{m} {n", fill(&buf, "{m} {n", "n", "1"));
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("ab", fill(&small, "ab\u{e9}", "n", ""));
}

test "a value that is not UTF-8 does not cut the message off" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("caf\u{FFFD} could not be opened", fill(&buf, "{file} could not be opened", "file", "caf\xe9"));
    var small: [4]u8 = undefined;
    // Cut between characters.
    try std.testing.expectEqualStrings("a\u{e9}", fill(&small, "a\u{e9}\u{e9}", "file", ""));
}

test "which catalogs are tried" {
    var buf: [Names.capacity][]const u8 = undefined;
    // The locale decides first: C means English whatever LANGUAGE says.
    try std.testing.expectEqual(@as(usize, 0), languages(&buf, "de", "", "", "C").len);
    try std.testing.expectEqual(@as(usize, 0), languages(&buf, "", "", "", "").len);
    try std.testing.expectEqual(@as(usize, 0), languages(&buf, "de", "POSIX", "", "de_DE.UTF-8").len);
    var got = languages(&buf, "", "", "", "pt_BR.UTF-8");
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("pt_BR", got[0]);
    try std.testing.expectEqualStrings("pt", got[1]);
    // LANGUAGE is a list and wins when the locale is not C.
    got = languages(&buf, "fr:de_AT@euro:C", "", "", "en_US.UTF-8");
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("fr", got[0]);
    try std.testing.expectEqualStrings("de_AT", got[1]);
    try std.testing.expectEqualStrings("de", got[2]);
    // A name that could leave the folder is dropped.
    try std.testing.expectEqual(@as(usize, 0), languages(&buf, "../../etc", "", "", "de").len);
}

test {
    _ = plural;
}
