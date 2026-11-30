// SPDX-License-Identifier: GPL-2.0-or-later
//! One entry being worked out away from the window (`common.background`). The
//! job has its own memory and a copy of the variables, and a pointer to the
//! exchange rates in use when it began; the window takes the copy over when it
//! keeps the answer. Nothing here touches a widget.

const std = @import("std");
const common = @import("common");
const eval = @import("eval.zig");
const bigreal = @import("bigreal.zig");
const quantity = @import("quantity.zig");
const convert = @import("convert.zig");
const units = @import("units.zig");

pub const Kind = union(enum) {
    /// The entry itself.
    plain,
    /// "255 to hex": the number before "to", then written another way.
    convert: convert.Request,
    /// "5 km in mi": the amount, then changed to the other unit.
    shortcut: units.Request,
};

pub const Pending = struct {
    job: common.background.Job,
    /// Holds the entry's text and everything the answer is made of.
    arena: std.heap.ArenaAllocator,
    session: eval.Session,
    cancel: std.atomic.Value(bool) = .init(false),
    mode: eval.Mode = .{},
    rates: []const quantity.Currency = &.{},
    kind: Kind = .plain,
    /// The whole entry, without the spaces that group digits.
    text: []const u8 = "",
    /// The entry as it was typed, for the history.
    shown: []const u8 = "",
    /// What is worked out.
    expr: []const u8 = "",
    problem: eval.Problem = .{},
    result: eval.Error!eval.Outcome = error.Syntax,
    used_rates: []const quantity.Currency = &.{},
    /// The window that asked; null once it has gone.
    owner: ?*anyopaque,
    /// The answer came while the caller still waited.
    quick: bool = true,

    const gpa = std.heap.c_allocator;

    pub fn create(owner: *anyopaque, finish: *const fn (*common.background.Job) void) !*Pending {
        const self = try gpa.create(Pending);
        self.* = .{
            .job = .{ .work = work, .finish = finish },
            .arena = std.heap.ArenaAllocator.init(gpa),
            .session = .{ .gpa = gpa },
            .owner = owner,
        };
        return self;
    }

    pub fn destroy(self: *Pending) void {
        self.session.deinit();
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn work(job: *common.background.Job) void {
        const self: *Pending = @fieldParentPtr("job", job);
        const a = self.arena.allocator();
        quantity.setCurrencies(self.rates);
        quantity.resetUsed();
        self.mode.cancel = &self.cancel;
        self.result = eval.run(a, &self.session, self.expr, self.mode, &self.problem);
        self.used_rates = a.dupe(quantity.Currency, quantity.usedRates()) catch &.{};
        // The thread ends after this, and its caches would be lost with it. (On
        // the window's own thread, when no other could be had, they are made again.)
        bigreal.dropCaches();
    }
};
