// SPDX-License-Identifier: GPL-2.0-or-later
//! The order of a SimpleList's rows and which one stays selected. A page
//! replaces its rows first and asks for the update afterwards, so a position
//! from before means nothing in the new data: the selection is followed by the
//! key the row had when it was shown.

const std = @import("std");

/// What a page's rows can be asked.
pub const Rows = struct {
    owner: *anyopaque,
    less: *const fn (owner: *anyopaque, a: usize, b: usize, col: usize) bool,
    key: *const fn (owner: *anyopaque, row: usize) u64,
};

pub const Order = struct {
    /// Display position to data row.
    rows: std.ArrayList(usize) = .empty,
    /// The key shown at each display position.
    keys: std.ArrayList(u64) = .empty,

    pub fn deinit(self: *Order, gpa: std.mem.Allocator) void {
        self.rows.deinit(gpa);
        self.keys.deinit(gpa);
    }

    pub const Result = struct {
        /// The positions hold other rows than before: the list must be redrawn.
        changed: bool,
        /// Where the row selected before is now; null when it is gone, or none was.
        selected: ?usize,
    };

    /// Orders `count` rows of the new data. `selected` is the position that was
    /// selected in what is on screen.
    pub fn update(self: *Order, gpa: std.mem.Allocator, data: Rows, count: usize, col: usize, descending: bool, selected: ?usize) !Result {
        const selected_key: ?u64 = if (selected) |p| (if (p < self.keys.items.len) self.keys.items[p] else null) else null;

        var rows: std.ArrayList(usize) = .empty;
        errdefer rows.deinit(gpa);
        try rows.ensureTotalCapacity(gpa, count);
        for (0..count) |i| rows.appendAssumeCapacity(i);
        const By = struct {
            data: Rows,
            col: usize,
            descending: bool,

            fn lt(by: @This(), a: usize, b: usize) bool {
                if (by.descending) return by.data.less(by.data.owner, b, a, by.col);
                return by.data.less(by.data.owner, a, b, by.col);
            }
        };
        std.mem.sort(usize, rows.items, By{ .data = data, .col = col, .descending = descending }, By.lt);

        var keys: std.ArrayList(u64) = .empty;
        errdefer keys.deinit(gpa);
        try keys.ensureTotalCapacity(gpa, count);
        for (rows.items) |row| keys.appendAssumeCapacity(data.key(data.owner, row));

        const changed = !std.mem.eql(u64, keys.items, self.keys.items);
        self.deinit(gpa);
        self.rows = rows;
        self.keys = keys;
        return .{ .changed = changed, .selected = if (selected_key) |k| std.mem.indexOfScalar(u64, self.keys.items, k) else null };
    }
};

const Names = struct {
    names: []const []const u8,

    fn less(owner: *anyopaque, a: usize, b: usize, _: usize) bool {
        const self: *Names = @ptrCast(@alignCast(owner));
        return std.mem.lessThan(u8, self.names[a], self.names[b]);
    }
    fn key(owner: *anyopaque, row: usize) u64 {
        const self: *Names = @ptrCast(@alignCast(owner));
        // Asking about a row that is not there is the old crash.
        return std.hash.Wyhash.hash(0, self.names[row]);
    }
    fn rows(self: *Names) Rows {
        return .{ .owner = self, .less = less, .key = key };
    }
};

test "the selection follows its row as rows come, go and are re-sorted" {
    const gpa = std.testing.allocator;
    var order: Order = .{};
    defer order.deinit(gpa);
    var data: Names = .{ .names = &.{ "cron", "sshd", "ufw", "zram" } };
    var r = try order.update(gpa, data.rows(), 4, 0, false, null);
    try std.testing.expect(r.changed and r.selected == null);

    // The same rows: nothing to redraw, and the last stays selected.
    r = try order.update(gpa, data.rows(), 4, 0, false, 3);
    try std.testing.expect(!r.changed);
    try std.testing.expectEqual(@as(?usize, 3), r.selected);

    // A search leaves fewer rows than the selected position.
    data.names = &.{ "cron", "zram" };
    r = try order.update(gpa, data.rows(), 2, 0, false, 3);
    try std.testing.expect(r.changed);
    try std.testing.expectEqual(@as(?usize, 1), r.selected);

    // A row appears above the selected one: it is followed, not its neighbour.
    data.names = &.{ "zram", "acpid", "cron" };
    r = try order.update(gpa, data.rows(), 3, 0, false, 1);
    try std.testing.expectEqual(@as(?usize, 2), r.selected);
    try std.testing.expectEqualStrings("zram", data.names[order.rows.items[r.selected.?]]);

    // The selected row goes: nothing is selected, whatever took its place.
    data.names = &.{ "acpid", "cron", "dbus" };
    r = try order.update(gpa, data.rows(), 3, 0, false, 2);
    try std.testing.expect(r.selected == null);

    // Sorted the other way round.
    r = try order.update(gpa, data.rows(), 3, 0, true, 0);
    try std.testing.expect(r.changed);
    try std.testing.expectEqual(@as(?usize, 2), r.selected);

    // Everything goes.
    data.names = &.{};
    r = try order.update(gpa, data.rows(), 0, 0, false, 2);
    try std.testing.expect(r.selected == null);
}
