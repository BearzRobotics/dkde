// SPDX-License-Identifier: GPL-2.0-or-later
//! Listing the manual pages, and loading one, away from the window
//! (`common.background`): the list is thousands of files, and a long page takes
//! a while to set. Nothing here touches a widget.

const std = @import("std");
const common = @import("common");
const dkman = @import("dkman");
const index = @import("index.zig");
const render = @import("render.zig");

const gpa = std.heap.c_allocator;

/// Everything the page list is made of. The window takes `arena` over.
pub const IndexJob = struct {
    job: common.background.Job,
    arena: std.heap.ArenaAllocator,
    manpath: ?[]const u8 = null,
    help_dir: ?[]const u8 = null,
    /// The user's own folders, absolute.
    folders: []const index.Folder = &.{},
    dirs: []const []const u8 = &.{},
    entries: []index.Entry = &.{},
    owner: *anyopaque,
    taken: bool = false,

    pub fn create(owner: *anyopaque, finish: *const fn (*common.background.Job) void) !*IndexJob {
        const self = try gpa.create(IndexJob);
        self.* = .{ .job = .{ .work = work, .finish = finish }, .arena = std.heap.ArenaAllocator.init(gpa), .owner = owner };
        return self;
    }

    pub fn destroy(self: *IndexJob) void {
        if (!self.taken) self.arena.deinit();
        gpa.destroy(self);
    }

    fn work(job: *common.background.Job) void {
        const self: *IndexJob = @fieldParentPtr("job", job);
        const a = self.arena.allocator();
        self.dirs = dkman.paths.searchDirs(a, self.manpath, &dkman.paths.default_dirs) catch &.{};
        self.entries = index.all(a, common.fsio.io(), self.help_dir, self.manpath, self.folders) catch &.{};
    }
};

/// Largest page file shown (a compressed one expands, and is limited again after that).
const max_page_file: u64 = 2 * 1024 * 1024;

pub const PageJob = struct {
    job: common.background.Job,
    path: []u8,
    /// Borrowed from the page list, which outlives every job.
    dirs: []const []const u8,
    result: index.LoadError!render.Rendered = error.OutOfMemory,
    owner: *anyopaque,
    /// The tab's view that asked; it is held until the job ends.
    view: *anyopaque,
    quick: bool = true,

    pub fn create(owner: *anyopaque, view: *anyopaque, finish: *const fn (*common.background.Job) void, path: []const u8, dirs: []const []const u8) !*PageJob {
        const copy = try gpa.dupe(u8, path);
        errdefer gpa.free(copy);
        const self = try gpa.create(PageJob);
        self.* = .{ .job = .{ .work = work, .finish = finish }, .path = copy, .dirs = dirs, .owner = owner, .view = view };
        return self;
    }

    pub fn destroy(self: *PageJob) void {
        if (self.result) |r| r.deinit(gpa) else |_| {}
        gpa.free(self.path);
        gpa.destroy(self);
    }

    fn work(job: *common.background.Job) void {
        const self: *PageJob = @fieldParentPtr("job", job);
        // A page this large (as a file) takes seconds and hundreds of megabytes to read and lay out: not shown.
        if (std.Io.Dir.cwd().statFile(common.fsio.io(), self.path, .{})) |st| {
            if (st.size > max_page_file) {
                self.result = error.PageTooLarge;
                return;
            }
        } else |_| {}
        self.result = index.load(gpa, common.fsio.io(), self.path, self.dirs);
    }
};
