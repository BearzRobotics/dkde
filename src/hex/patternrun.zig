// SPDX-License-Identifier: GPL-2.0-or-later
//! Patterns being run over the bytes away from the window
//! (`common.background`): one that was chosen, or several to find the first
//! that describes the whole file. The job has its own copy of the bytes, so the
//! editor can go on being edited, and holds the engines until the window takes
//! one. Nothing here touches a widget.

const std = @import("std");
const common = @import("common");
const structure = @import("structure.zig");
const interp = @import("ksy/interp.zig");

pub const Run = struct {
    job: common.background.Job,
    /// In the order to try them. Never empty.
    engines: std.ArrayList(structure.Engine),
    data: []u8,
    /// The buffer's revision the copy was made at.
    revision: u64,
    /// Which engine the result is from; with `result`, what the window takes.
    chosen: usize = 0,
    result: ?*interp.Result = null,
    /// The engine was the one on show, which this job holds meanwhile.
    reparse: bool = false,
    owner: *anyopaque,
    quick: bool = true,

    const gpa = std.heap.c_allocator;

    /// Takes over `engines`, also when it fails.
    pub fn create(owner: *anyopaque, finish: *const fn (*common.background.Job) void, engines: std.ArrayList(structure.Engine), data: []const u8, revision: u64) !*Run {
        var list = engines;
        errdefer {
            for (list.items) |e| e.deinit();
            list.deinit(gpa);
        }
        const copy = try gpa.dupe(u8, data);
        errdefer gpa.free(copy);
        const self = try gpa.create(Run);
        self.* = .{ .job = .{ .work = work, .finish = finish }, .engines = list, .data = copy, .revision = revision, .owner = owner };
        return self;
    }

    /// The engine the result is from, which is then the caller's.
    pub fn takeEngine(self: *Run) structure.Engine {
        return self.engines.orderedRemove(self.chosen);
    }

    pub fn destroy(self: *Run) void {
        if (self.result) |r| r.deinit();
        for (self.engines.items) |e| e.deinit();
        self.engines.deinit(gpa);
        gpa.free(self.data);
        gpa.destroy(self);
    }

    /// The first engine that gets through the whole file without an error;
    /// else the first, the best guess, whose error is then shown.
    fn work(job: *common.background.Job) void {
        const self: *Run = @fieldParentPtr("job", job);
        for (self.engines.items, 0..) |engine, i| {
            const result = engine.run(gpa, self.data) catch continue;
            if (result.message == null) {
                if (self.result) |earlier| earlier.deinit();
                self.result = result;
                self.chosen = i;
                return;
            }
            if (self.result == null) {
                self.result = result;
                self.chosen = i;
            } else result.deinit();
        }
    }
};
