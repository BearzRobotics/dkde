// SPDX-License-Identifier: GPL-2.0-or-later
//! Two calculators, one saved state. Each saves what it changed since it last
//! read or wrote the file, on top of what the file holds now, so that neither
//! throws away what the other saved. A record is a line: a variable, function,
//! the answer or the memory goes by its name; a history entry or a formula of
//! one's own is itself.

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
    while (lines.next()) |line| if (line.len > 0) try out.put(a, keyOf(line), line);
    return out;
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
    var out: std.ArrayList(u8) = .empty;
    for (there.keys(), there.values()) |key, line| {
        const kept: ?[]const u8 = if (same(have.get(key), was.get(key))) line else have.get(key);
        if (kept) |text| try out.print(a, "{s}\n", .{text});
    }
    for (have.keys(), have.values()) |key, line| {
        // New or changed here. One unchanged and no longer there was removed by the other.
        if (there.contains(key) or same(line, was.get(key))) continue;
        try out.print(a, "{s}\n", .{line});
    }
    return out.items;
}

test "variables named like the answer and the memory records are kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = "v\ta\t5/1\nv\tm\t9/1\na\t5/1\nm\t3/1\n";
    try std.testing.expectEqualStrings(mine, try merge(a, "", mine, ""));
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
