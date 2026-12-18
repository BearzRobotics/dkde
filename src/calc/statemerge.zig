// SPDX-License-Identifier: GPL-2.0-or-later
//! Two calculators, one saved state. Each saves what it changed since it last
//! read or wrote the file, on top of what the file holds now, so that neither
//! throws away what the other saved. A record is a line: a variable, function,
//! the answer or the memory goes by its name; a formula of one's own is
//! itself; the history is merged as a sequence.

const std = @import("std");

/// What a line is a record of.
fn keyOf(line: []const u8) []const u8 {
    var fields = std.mem.splitScalar(u8, line, '\t');
    const kind = fields.first();
    // The answer and the memory: one of each. With the tab, which no name can
    // hold, so that variables called "a" or "m" have keys of their own.
    if (std.mem.eql(u8, kind, "a") or std.mem.eql(u8, kind, "m")) return line[0..@min(line.len, 2)];
    if (std.mem.eql(u8, kind, "v") or std.mem.eql(u8, kind, "r") or std.mem.eql(u8, kind, "f")) {
        const name = fields.next() orelse return line;
        const end = @intFromPtr(name.ptr) + name.len - @intFromPtr(line.ptr);
        // A name is a number's or a matrix's: either replaces the other.
        return if (kind[0] == 'f') line[0..end] else line[2..end];
    }
    return line;
}

const Records = std.StringArrayHashMapUnmanaged([]const u8);

fn read(a: std.mem.Allocator, text: []const u8) !Records {
    var out: Records = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (line.len > 0 and !isHistory(line)) try out.put(a, keyOf(line), line);
    return out;
}

/// The history is a sequence, in which the same line may stand many times.
fn isHistory(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "h\t");
}

fn historyOf(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (isHistory(line)) try out.append(a, line);
    return out.items;
}

/// What happened to the history since `was`: entries are only ever taken out
/// or added at the end. `gone` counts the lines taken out; the result is the
/// lines added.
fn historyChanges(a: std.mem.Allocator, was: []const []const u8, have: []const []const u8, gone: *std.StringHashMapUnmanaged(u32)) ![]const []const u8 {
    var i: usize = 0;
    var j: usize = 0;
    while (j < have.len) : (j += 1) {
        var at = i;
        while (at < was.len and !std.mem.eql(u8, was[at], have[j])) at += 1;
        if (at == was.len) break;
        for (was[i..at]) |line| try count(a, gone, line);
        i = at + 1;
    }
    for (was[i..]) |line| try count(a, gone, line);
    return have[j..];
}

fn count(a: std.mem.Allocator, map: *std.StringHashMapUnmanaged(u32), line: []const u8) !void {
    const entry = try map.getOrPutValue(a, line, 0);
    entry.value_ptr.* += 1;
}

fn same(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

/// What to write: `theirs` (the file now) with what `mine` changed since
/// `base`. Allocated from `a`, which also holds what the work needs.
pub fn merge(a: std.mem.Allocator, base: []const u8, mine: []const u8, theirs: []const u8) ![]u8 {
    const was = try read(a, base);
    const have = try read(a, mine);
    const there = try read(a, theirs);
    var gone: std.StringHashMapUnmanaged(u32) = .empty;
    const added = try historyChanges(a, try historyOf(a, base), try historyOf(a, mine), &gone);
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, theirs, '\n');
    // Their history in its place (the oldest of equal lines goes first), and
    // their other records where each first stood.
    var done: std.StringHashMapUnmanaged(void) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (isHistory(line)) {
            if (gone.getPtr(line)) |n| if (n.* > 0) {
                n.* -= 1;
                continue;
            };
            try out.print(a, "{s}\n", .{line});
            continue;
        }
        const key = keyOf(line);
        if ((try done.getOrPut(a, key)).found_existing) continue;
        const latest = there.get(key).?;
        const kept: ?[]const u8 = if (same(have.get(key), was.get(key))) latest else have.get(key);
        if (kept) |text| try out.print(a, "{s}\n", .{text});
    }
    for (have.keys(), have.values()) |key, line| {
        // New or changed here. One unchanged and no longer there was removed by the other.
        if (there.contains(key) or same(line, was.get(key))) continue;
        try out.print(a, "{s}\n", .{line});
    }
    for (added) |line| try out.print(a, "{s}\n", .{line});
    return out.items;
}

pub const Fitted = struct {
    text: []const u8,
    /// Something other than old history had to be left out.
    left_out: bool = false,
};

/// `text` in at most `limit` bytes, whole records only: the oldest history goes
/// first, then the largest of the other records.
pub fn fit(a: std.mem.Allocator, text: []const u8, limit: usize) !Fitted {
    if (text.len <= limit) return .{ .text = text };
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, text, '\n');
    var size: usize = 0;
    while (split.next()) |line| if (line.len > 0) {
        try lines.append(a, line);
        size += line.len + 1;
    };
    const keep = try a.alloc(bool, lines.items.len);
    @memset(keep, true);
    for (lines.items, keep) |line, *k| {
        if (size <= limit) break;
        if (!isHistory(line)) continue;
        k.* = false;
        size -= line.len + 1;
    }
    var left_out = false;
    while (size > limit) {
        var largest: ?usize = null;
        for (lines.items, keep, 0..) |line, k, i| {
            if (k and (largest == null or line.len > lines.items[largest.?].len)) largest = i;
        }
        const i = largest orelse break;
        keep[i] = false;
        size -= lines.items[i].len + 1;
        left_out = true;
    }
    var out: std.ArrayList(u8) = .empty;
    for (lines.items, keep) |line, k| if (k) try out.print(a, "{s}\n", .{line});
    return .{ .text = out.items, .left_out = left_out };
}

test "a state too large to keep loses old history before anything else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "h\told\t1\nh\tnew\t2\nv\tbig\t1111111111111111\nv\tx\t5\n";
    try std.testing.expectEqualStrings(text, (try fit(a, text, text.len)).text);
    const trimmed = try fit(a, text, text.len - 1);
    try std.testing.expectEqualStrings("h\tnew\t2\nv\tbig\t1111111111111111\nv\tx\t5\n", trimmed.text);
    try std.testing.expect(!trimmed.left_out);
    const small = try fit(a, text, 10);
    try std.testing.expectEqualStrings("v\tx\t5\n", small.text);
    try std.testing.expect(small.left_out);
}

test "variables named like the answer and the memory records are kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = "v\ta\t5/1\nv\tm\t9/1\na\t5/1\nm\t3/1\n";
    try std.testing.expectEqualStrings(mine, try merge(a, "", mine, ""));
}

test "a calculation made twice stays twice in the history" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = "h\t1+1\t2\n";
    const two = "h\t2*3\t6\n";
    try std.testing.expectEqualStrings(one ++ two ++ one, try merge(a, "", one ++ two ++ one, ""));
    // Again, on top of what is saved; and the other calculator's entry stays.
    const other = "h\t9-4\t5\n";
    try std.testing.expectEqualStrings(one ++ two ++ other ++ one, try merge(a, one ++ two, one ++ two ++ one, one ++ two ++ other));
    // The oldest dropped for the length limit, one row deleted, then cleared.
    try std.testing.expectEqualStrings(two ++ one, try merge(a, one ++ two, two ++ one, one ++ two));
    try std.testing.expectEqualStrings(one, try merge(a, one ++ two, one, one ++ two));
    try std.testing.expectEqualStrings(other, try merge(a, one ++ two, "", one ++ two ++ other));
}

test "neither calculator loses what the other saved" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "h\t1+1\t2\nv\tx\t1/1\nv\told\t2/1\na\t2/1\n";
    // This one changed x, forgot `old`, and worked something out.
    const mine = "h\t1+1\t2\nh\t2*3\t6\nv\tx\t5/1\na\t6/1\n";
    // The other meanwhile added y and a function, and its own history.
    const theirs = "h\t1+1\t2\nh\t9-4\t5\nv\tx\t1/1\nv\told\t2/1\nv\ty\t7/1\nf\tsq\tn\tn^2\na\t2/1\n";
    try std.testing.expectEqualStrings("h\t1+1\t2\nh\t9-4\t5\nv\tx\t5/1\nv\ty\t7/1\nf\tsq\tn\tn^2\na\t6/1\nh\t2*3\t6\n", try merge(a, base, mine, theirs));
    // Nothing changed here: the file is left as it is.
    try std.testing.expectEqualStrings(theirs, try merge(a, base, base, theirs));
    // A number made a matrix replaces the number.
    try std.testing.expectEqualStrings("r\tx\tm|1|1|1/1,0/1|\n", try merge(a, "v\tx\t1/1\n", "r\tx\tm|1|1|1/1,0/1|\n", "v\tx\t1/1\n"));
}
