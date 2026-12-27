// SPDX-License-Identifier: GPL-2.0-or-later
//! Renaming many files at once: the pattern engine and the plan, with no GTK so it is tested and fuzzed.
//!
//! A new name is made from a pattern:
//!   [N]  the name without its extension      [E]  the extension with its dot ("" when there is none)
//!   [C]  a counter (start, step and digits are options)
//! then find and replace is applied to the result, then the case. Any other text is kept as typed, and
//! "[" that starts nothing known is kept too. A plan says, per file, what is wrong with its new name,
//! and in what order the renames can be done so a swap (a to b, b to a) loses nothing.

const std = @import("std");

pub const Case = enum { keep, lower, upper };

pub const Options = struct {
    pattern: []const u8 = "[N][E]",
    find: []const u8 = "",
    replace: []const u8 = "",
    start: u32 = 1,
    step: u32 = 1,
    /// Minimum digits of the counter ("007" is 3).
    digits: u8 = 1,
    case: Case = .keep,
};

pub const name_max = 255;

/// Where the extension starts: the last dot, unless it is the first character (a hidden file) or the last.
pub fn extensionAt(name: []const u8) usize {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name.len;
    if (dot == 0 or dot + 1 == name.len) return name.len;
    return dot;
}

/// The new name for `old`, the `index`-th (from 0) of the files being renamed.
pub fn newName(a: std.mem.Allocator, old: []const u8, index: usize, o: Options) ![]u8 {
    const split = extensionAt(old);
    const stem = old[0..split];
    const ext = old[split..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < o.pattern.len) {
        const rest = o.pattern[i..];
        if (std.mem.startsWith(u8, rest, "[N]")) {
            try out.appendSlice(a, stem);
            i += 3;
        } else if (std.mem.startsWith(u8, rest, "[E]")) {
            try out.appendSlice(a, ext);
            i += 3;
        } else if (std.mem.startsWith(u8, rest, "[C]")) {
            const n: u64 = @as(u64, o.start) + @as(u64, o.step) * @as(u64, index);
            var digits: [20]u8 = undefined;
            const text = std.fmt.bufPrint(&digits, "{d}", .{n}) catch unreachable;
            const want = @min(o.digits, 20);
            if (text.len < want) try out.appendNTimes(a, '0', want - text.len);
            try out.appendSlice(a, text);
            i += 3;
        } else {
            try out.append(a, o.pattern[i]);
            i += 1;
        }
    }
    if (o.find.len > 0) {
        const replaced = try std.mem.replaceOwned(u8, a, out.items, o.find, o.replace);
        out.deinit(a);
        out = .fromOwnedSlice(replaced);
    }
    switch (o.case) {
        .keep => {},
        // Plain ASCII: other letters stay as they are, never turned into something invalid.
        .lower => for (out.items) |*c| {
            c.* = std.ascii.toLower(c.*);
        },
        .upper => for (out.items) |*c| {
            c.* = std.ascii.toUpper(c.*);
        },
    }
    return out.toOwnedSlice(a);
}

pub const Problem = enum {
    none,
    empty,
    /// "/" or a NUL in it, or "." or "..".
    not_a_name,
    too_long,
    /// Another file in the list gets the same new name.
    twice,
    /// A file that is not being renamed has this name.
    taken,
    /// The old or the new name is not UTF-8: GIO cannot rename through such a name, so the file would be left under a temporary one.
    not_utf8,
};

/// Overwrites every byte that is not part of valid UTF-8 with '?', in place, so the text can go to GTK.
pub fn scrubUtf8(text: []u8) void {
    var i: usize = 0;
    while (i < text.len) {
        const n: usize = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (n > 0 and i + n <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..n])) {
            i += n;
        } else {
            text[i] = '?';
            i += 1;
        }
    }
}

pub const Plan = struct {
    new_names: [][]u8,
    problems: []Problem,
    /// Renamed through a temporary name first: its new name is an old name of another file in the list.
    via_temp: []bool,

    pub fn deinit(self: Plan, a: std.mem.Allocator) void {
        for (self.new_names) |n| a.free(n);
        a.free(self.new_names);
        a.free(self.problems);
        a.free(self.via_temp);
    }

    /// Nothing is wrong, and something changes.
    pub fn ok(self: Plan, old_names: []const []const u8) bool {
        var changes = false;
        for (self.problems, self.new_names, old_names) |p, n, old| {
            if (p != .none) return false;
            if (!std.mem.eql(u8, n, old)) changes = true;
        }
        return changes;
    }
};

/// Works out the new names of `old_names` and what is wrong with them. `others` are the names of the
/// other files in the folder (those not being renamed).
pub fn plan(a: std.mem.Allocator, old_names: []const []const u8, others: []const []const u8, o: Options) !Plan {
    const count = old_names.len;
    const names = try a.alloc([]u8, count);
    var made: usize = 0;
    errdefer {
        for (names[0..made]) |n| a.free(n);
        a.free(names);
    }
    while (made < count) : (made += 1) names[made] = try newName(a, old_names[made], made, o);
    const problems = try a.alloc(Problem, count);
    errdefer a.free(problems);
    const via_temp = try a.alloc(bool, count);
    errdefer a.free(via_temp);

    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    defer seen.deinit(a);
    var other_set: std.StringHashMapUnmanaged(void) = .empty;
    defer other_set.deinit(a);
    for (others) |n| try other_set.put(a, n, {});
    var old_set: std.StringHashMapUnmanaged(usize) = .empty;
    defer old_set.deinit(a);
    for (old_names, 0..) |n, i| try old_set.put(a, n, i);

    for (names, 0..) |n, i| {
        via_temp[i] = false;
        problems[i] = if (n.len == 0)
            .empty
        else if (std.mem.indexOfAny(u8, n, "/\x00") != null or std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, ".."))
            .not_a_name
        else if (n.len > name_max)
            .too_long
        else if (!std.unicode.utf8ValidateSlice(n) or (!std.mem.eql(u8, n, old_names[i]) and !std.unicode.utf8ValidateSlice(old_names[i])))
            .not_utf8
        else
            .none;
        if (problems[i] != .none) continue;
        const got = try seen.getOrPut(a, n);
        if (got.found_existing) {
            problems[i] = .twice;
            // The first one with this name is wrong too.
            if (problems[got.value_ptr.*] == .none) problems[got.value_ptr.*] = .twice;
            continue;
        }
        got.value_ptr.* = i;
    }
    for (names, 0..) |n, i| {
        if (problems[i] != .none) continue;
        if (other_set.contains(n)) {
            problems[i] = .taken;
            continue;
        }
        if (old_set.get(n)) |owner| if (owner != i) {
            via_temp[i] = true;
        };
    }
    return .{ .new_names = names, .problems = problems, .via_temp = via_temp };
}

// ---- tests ---------------------------------------------------------------------------------------

fn expectName(old: []const u8, index: usize, o: Options, want: []const u8) !void {
    const got = try newName(std.testing.allocator, old, index, o);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "patterns, counters, find and replace and case" {
    try expectName("photo.jpg", 0, .{}, "photo.jpg");
    try expectName("photo.jpg", 0, .{ .pattern = "holiday-[C][E]", .digits = 3 }, "holiday-001.jpg");
    try expectName("photo.jpg", 4, .{ .pattern = "[C]_[N][E]", .start = 10, .step = 5, .digits = 2 }, "30_photo.jpg");
    try expectName("archive.tar.gz", 0, .{ .pattern = "[N]-x[E]" }, "archive.tar-x.gz");
    try expectName(".bashrc", 0, .{ .pattern = "[N]-old[E]" }, ".bashrc-old");
    try expectName("README", 0, .{ .pattern = "[N].txt" }, "README.txt");
    try expectName("a.", 0, .{ .pattern = "[N]|[E]" }, "a.|");
    try expectName("my photo 1.jpg", 0, .{ .find = " ", .replace = "_" }, "my_photo_1.jpg");
    try expectName("Mixed Case.TXT", 0, .{ .case = .lower }, "mixed case.txt");
    try expectName("naïve.txt", 0, .{ .case = .upper }, "NAïVE.TXT");
    try expectName("x.txt", 0, .{ .pattern = "[N] [Z] [[" }, "x [Z] [[");
}

fn expectProblems(old: []const []const u8, others: []const []const u8, o: Options, want: []const Problem, temp: []const bool) !void {
    const a = std.testing.allocator;
    const p = try plan(a, old, others, o);
    defer p.deinit(a);
    try std.testing.expectEqualSlices(Problem, want, p.problems);
    try std.testing.expectEqualSlices(bool, temp, p.via_temp);
}

test "a plan names what is wrong, and what needs a temporary name" {
    // Two files given one name: both are wrong.
    try expectProblems(&.{ "a.txt", "b.txt" }, &.{}, .{ .pattern = "same[E]" }, &.{ .twice, .twice }, &.{ false, false });
    // A name a file outside the list has.
    try expectProblems(&.{"a.txt"}, &.{"x.txt"}, .{ .pattern = "x[E]" }, &.{.taken}, &.{false});
    // Bad names.
    try expectProblems(&.{"a.txt"}, &.{}, .{ .pattern = "" }, &.{.empty}, &.{false});
    try expectProblems(&.{"a.txt"}, &.{}, .{ .pattern = "dir/[N]" }, &.{.not_a_name}, &.{false});
    try expectProblems(&.{"a.txt"}, &.{}, .{ .pattern = ".." }, &.{.not_a_name}, &.{false});
    // A shift: file1 becomes file2, file2 becomes file3: the first two want a name another one has now.
    try expectProblems(&.{ "file1", "file2", "file3" }, &.{}, .{ .pattern = "file[C]", .start = 2 }, &.{ .none, .none, .none }, &.{ true, true, false });
    // A name that is not UTF-8 cannot be renamed through GIO.
    try expectProblems(&.{"caf\xe9.txt"}, &.{}, .{ .pattern = "x[E]" }, &.{.not_utf8}, &.{false});
    // Nothing changes: fine, but there is nothing to do.
    const a = std.testing.allocator;
    const p = try plan(a, &.{"a"}, &.{}, .{});
    defer p.deinit(a);
    try std.testing.expect(!p.ok(&.{"a"}));
}

/// Applies a plan to a model of a folder (a set of names) the way the window does, and returns false if
/// any step would have replaced a file. `via_temp` ones go through a temporary name first.
fn applyToModel(a: std.mem.Allocator, folder: *std.StringHashMapUnmanaged(void), old: []const []const u8, p: Plan) !bool {
    var temps: std.ArrayList([]u8) = .empty;
    defer {
        for (temps.items) |t| a.free(t);
        temps.deinit(a);
    }
    for (old, 0..) |name, i| {
        if (!p.via_temp[i]) {
            try temps.append(a, try a.dupe(u8, ""));
            continue;
        }
        const tmp = try std.fmt.allocPrint(a, ".dkde-rename-{d}", .{i});
        if (folder.contains(tmp)) return false;
        _ = folder.remove(name);
        try folder.put(a, tmp, {});
        try temps.append(a, tmp);
    }
    for (old, 0..) |name, i| {
        const from: []const u8 = if (p.via_temp[i]) temps.items[i] else name;
        if (std.mem.eql(u8, from, p.new_names[i])) continue;
        if (folder.contains(p.new_names[i])) return false;
        _ = folder.remove(from);
        try folder.put(a, p.new_names[i], {});
    }
    return true;
}

fn fuzzBulk(_: void, smith: *std.testing.Smith) anyerror!void {
    const a = std.testing.allocator;
    var buf: [200]u8 = undefined;
    const len = smith.slice(&buf);
    const data = buf[0..len];
    // From the bytes: a pattern, find/replace, and up to six file names built from a small alphabet so
    // that collisions and swaps actually happen.
    const alphabet = "ab.1";
    var names: [6][3]u8 = undefined;
    var old: [6][]const u8 = undefined;
    var count: usize = 0;
    var i: usize = 0;
    while (i + 3 <= data.len and count < 6) : (i += 3) {
        for (0..3) |j| names[count][j] = alphabet[data[i + j] % alphabet.len];
        old[count] = &names[count];
        count += 1;
    }
    // Duplicate old names cannot happen in one folder.
    for (old[0..count], 0..) |x, xi| for (old[0..xi]) |y| if (std.mem.eql(u8, x, y)) return;
    const tail = data[@min(i, data.len)..];
    const half = tail.len / 2;
    const o: Options = .{
        .pattern = if (tail.len > 0) tail[0..half] else "[N][E]",
        .find = if (tail.len > 1) tail[half..@min(half + 2, tail.len)] else "",
        .replace = if (tail.len > 3) tail[tail.len - 2 ..] else "",
        .start = if (tail.len > 0) tail[0] else 1,
        .step = if (tail.len > 1) tail[1] % 4 else 1,
        .digits = if (tail.len > 2) tail[2] % 6 else 1,
        .case = if (tail.len > 4) @fromBackingInt(@intCast(tail[4] % 3)) else .keep,
    };
    const p = try plan(a, old[0..count], &.{}, o);
    defer p.deinit(a);
    for (p.new_names, p.problems) |n, pr| {
        if (pr == .none) {
            try std.testing.expect(n.len > 0 and n.len <= name_max);
            try std.testing.expect(std.mem.indexOfAny(u8, n, "/\x00") == null);
        }
    }
    // A plan with no problems is carried out without ever replacing a file, and ends with the new names.
    var any_problem = false;
    for (p.problems) |pr| if (pr != .none) {
        any_problem = true;
    };
    if (any_problem) return;
    var folder: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = folder.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, ".dkde-rename-")) a.free(k.*);
        }
        folder.deinit(a);
    }
    for (old[0..count]) |n| try folder.put(a, n, {});
    // The temporary names the model makes are owned by it; free them as they leave.
    const ok = try applyToModelOwned(a, &folder, old[0..count], p);
    try std.testing.expect(ok);
    try std.testing.expectEqual(count, folder.count());
    for (p.new_names) |n| try std.testing.expect(folder.contains(n));
}

/// `applyToModel`, with the temporary names released at the end.
fn applyToModelOwned(a: std.mem.Allocator, folder: *std.StringHashMapUnmanaged(void), old: []const []const u8, p: Plan) !bool {
    const ok = try applyToModel(a, folder, old, p);
    // Temporary names are gone after a correct run; if one is left, the run was wrong.
    var it = folder.keyIterator();
    while (it.next()) |k| if (std.mem.startsWith(u8, k.*, ".dkde-rename-")) return false;
    return ok;
}

test "fuzz: a plan without problems loses and replaces nothing, swaps included" {
    try std.testing.fuzz({}, fuzzBulk, .{ .corpus = &.{
        "",
        "abaabbaab[N][E]",
        "abababa.b.a.b[C][E]\x01\x01\x01",
        "a1ab1.b.1a.[C]\x02\x01\x02\x00",
        "aaa.a.b.ba[N]x[E]ab\x00",
    } });
}

test "scrubUtf8 leaves valid text and masks the rest" {
    var ok = "caf\xc3\xa9".*;
    scrubUtf8(&ok);
    try std.testing.expectEqualStrings("caf\xc3\xa9", &ok);
    var bad = "caf\xe9.txt".*;
    scrubUtf8(&bad);
    try std.testing.expectEqualStrings("caf?.txt", &bad);
}
