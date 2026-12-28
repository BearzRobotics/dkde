// SPDX-License-Identifier: GPL-2.0-or-later
//! Checksums, the entropy graph and the strings scan, run away from the window
//! (`common.background`). Each job has its own copy of the bytes, so the
//! editor can go on being edited, and a cancel flag the work looks at (a
//! megabyte at a time); the window sets it when whoever asked has gone. The
//! work touches no widget. What `finish` does with the result is the window's.

const std = @import("std");
const common = @import("common");
const analyze = @import("analyze.zig");
const strings = @import("strings.zig");

pub const Kind = enum { checksums, entropy, strings };

pub const Task = struct {
    job: common.background.Job,
    kind: Kind,
    /// A copy, so that edits meanwhile change nothing here.
    data: []u8,
    /// Checksums: the bytes are a selection, not the whole file.
    selection: bool = false,
    /// Strings: the shortest run, and how many to keep.
    min_len: usize = 4,
    max_hits: usize = 2000,
    /// The width the entropy graph is drawn at, at most.
    max_blocks: usize = 640,
    /// Set by the window thread when the answer is no longer wanted.
    cancel: std.atomic.Value(bool) = .init(false),
    /// Who asked, and what for (the window gives them their meaning).
    owner: *anyopaque,
    target: ?*anyopaque = null,
    quick: bool = true,

    // The results; only the one for `kind` is set. Null: cancelled or out of memory.
    sums: ?analyze.Sums = null,
    map: ?analyze.EntropyMap = null,
    histogram: [256]u64 = @splat(0),
    hits: ?[]strings.Hit = null,

    const gpa = std.heap.c_allocator;

    pub fn create(owner: *anyopaque, finish: *const fn (*common.background.Job) void, kind: Kind, data: []const u8) !*Task {
        const copy = try gpa.dupe(u8, data);
        errdefer gpa.free(copy);
        const self = try gpa.create(Task);
        self.* = .{ .job = .{ .work = work, .finish = finish }, .kind = kind, .data = copy, .owner = owner };
        return self;
    }

    /// Gives up the answer: the work stops soon, and `finish` frees what is left.
    pub fn abandon(self: *Task) void {
        self.job.abandoned = true;
        self.cancel.store(true, .release);
    }

    pub fn destroy(self: *Task) void {
        if (self.map) |m| gpa.free(m.values);
        if (self.hits) |h| gpa.free(h);
        gpa.free(self.data);
        gpa.destroy(self);
    }

    fn work(job: *common.background.Job) void {
        const self: *Task = @fieldParentPtr("job", job);
        switch (self.kind) {
            .checksums => self.sums = analyze.sumsCancellable(self.data, &self.cancel),
            .entropy => {
                self.map = analyze.entropyMapCancellable(gpa, self.data, self.max_blocks, &self.cancel) catch null;
                if (self.map != null) {
                    if (analyze.histogramCancellable(self.data, &self.cancel)) |h| {
                        self.histogram = h;
                    } else {
                        gpa.free(self.map.?.values);
                        self.map = null;
                    }
                }
            },
            .strings => self.hits = strings.extractCancellable(gpa, self.data, self.min_len, self.max_hits, &self.cancel) catch null,
        }
    }
};

test "each kind produces its result on a copy of the bytes" {
    var owner: u8 = 0;
    const Fin = struct {
        fn finish(_: *common.background.Job) void {}
    };
    var src = [_]u8{ 'h', 'e', 'l', 'l', 'o', 0, 1, 2 };
    const t = try Task.create(&owner, Fin.finish, .checksums, &src);
    defer t.destroy();
    src[0] = 'X'; // not seen by the job
    t.job.work(&t.job);
    try std.testing.expect(t.sums != null);
    try std.testing.expectEqual(@as(u8, 'h'), t.data[0]);

    const e = try Task.create(&owner, Fin.finish, .entropy, &src);
    defer e.destroy();
    e.job.work(&e.job);
    try std.testing.expect(e.map != null);
    var total: u64 = 0;
    for (e.histogram) |c| total += c;
    try std.testing.expectEqual(@as(u64, src.len), total);

    const s = try Task.create(&owner, Fin.finish, .strings, "\x00hello there\x00");
    defer s.destroy();
    s.job.work(&s.job);
    try std.testing.expectEqual(@as(usize, 1), s.hits.?.len);
}

test "an abandoned task produces nothing and destroy frees it all" {
    var owner: u8 = 0;
    const Fin = struct {
        fn finish(_: *common.background.Job) void {}
    };
    const big = try std.testing.allocator.alloc(u8, 3 << 20);
    defer std.testing.allocator.free(big);
    @memset(big, 0);
    inline for (.{ Kind.checksums, Kind.entropy, Kind.strings }) |k| {
        const t = try Task.create(&owner, Fin.finish, k, big);
        t.abandon();
        t.job.work(&t.job);
        try std.testing.expect(t.sums == null and t.map == null and t.hits == null);
        try std.testing.expect(t.job.abandoned);
        t.destroy();
    }
}
