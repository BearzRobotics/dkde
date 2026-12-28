// SPDX-License-Identifier: GPL-2.0-or-later
//! What programs say about themselves through the terminal, for the tab's
//! label: a progress bar (OSC 9;4, as systemd, ninja and others send) and
//! program status reports (OSC 7501: working, blocked, done, error). Only std
//! is used, so the tests run without GTK; view.zig turns libghostty-vt's
//! reports into these calls.

const std = @import("std");

pub const ProgressState = enum { remove, set, @"error", indeterminate, pause };
pub const AgentState = enum { idle, working, done, blocked, @"error", clear };
pub const Kind = enum { permission, question, auth };

const max_records = 16;
const max_id = 128;

const Record = struct {
    id: [max_id]u8 = undefined,
    id_len: u8 = 0,
    state: AgentState = .idle,
    kind: ?Kind = null,
    percent: ?u8 = null,

    fn name(self: *const Record) []const u8 {
        return self.id[0..self.id_len];
    }
};

pub const Status = struct {
    progress: ProgressState = .remove,
    percent: u8 = 0,
    records: [max_records]Record = undefined,
    count: usize = 0,

    pub fn setProgress(self: *Status, state: ProgressState, percent: ?u8) void {
        self.progress = state;
        self.percent = @min(percent orelse 0, 100);
    }

    /// A status report; `id` is empty for the root record. Returns false when
    /// there is no room for one more (reports for new ids are dropped).
    pub fn report(self: *Status, id: []const u8, state: AgentState, kind: ?Kind, percent: ?u8) bool {
        if (id.len > max_id) return false;
        if (state == .clear) {
            if (id.len == 0) {
                self.count = 0;
                return true;
            }
            var i: usize = 0;
            while (i < self.count) {
                const n = self.records[i].name();
                const under = std.mem.eql(u8, n, id) or (n.len > id.len and std.mem.startsWith(u8, n, id) and n[id.len] == '/');
                if (under) {
                    self.records[i] = self.records[self.count - 1];
                    self.count -= 1;
                } else i += 1;
            }
            return true;
        }
        for (self.records[0..self.count]) |*r| {
            if (std.mem.eql(u8, r.name(), id)) {
                r.state = state;
                r.kind = kind;
                r.percent = percent;
                return true;
            }
        }
        if (self.count == max_records) return false;
        var r: Record = .{ .id_len = @intCast(id.len), .state = state, .kind = kind, .percent = percent };
        @memcpy(r.id[0..id.len], id);
        self.records[self.count] = r;
        self.count += 1;
        return true;
    }

    /// A full reset removes everything.
    pub fn reset(self: *Status) void {
        self.* = .{};
    }

    /// The user has looked: "done" no longer needs attention. Returns whether anything changed.
    pub fn seen(self: *Status) bool {
        var changed = false;
        var i: usize = 0;
        while (i < self.count) {
            if (self.records[i].state == .done) {
                self.records[i] = self.records[self.count - 1];
                self.count -= 1;
                changed = true;
            } else i += 1;
        }
        return changed;
    }

    fn most(self: *const Status, state: AgentState) ?*const Record {
        for (self.records[0..self.count]) |*r| if (r.state == state) return r;
        return null;
    }

    /// A short mark for the front of the tab's label, or null when there is nothing to say.
    /// The most urgent thing wins: blocked, error, then work in progress, then done.
    pub fn mark(self: *const Status, buf: []u8) ?[]const u8 {
        if (self.most(.blocked)) |r| {
            return std.fmt.bufPrint(buf, "{s} ", .{switch (r.kind orelse .question) {
                .permission => "\u{1F512}",
                .question => "\u{2753}",
                .auth => "\u{1F511}",
            }}) catch null;
        }
        if (self.most(.@"error") != null or self.progress == .@"error") return std.fmt.bufPrint(buf, "\u{2716} ", .{}) catch null;
        if (self.most(.working)) |r| {
            if (r.percent) |p| return std.fmt.bufPrint(buf, "{d}% ", .{@min(p, 100)}) catch null;
            return std.fmt.bufPrint(buf, "\u{2699} ", .{}) catch null;
        }
        switch (self.progress) {
            .set => return std.fmt.bufPrint(buf, "{d}% ", .{self.percent}) catch null,
            .indeterminate => return std.fmt.bufPrint(buf, "\u{23F3} ", .{}) catch null,
            .pause => return std.fmt.bufPrint(buf, "\u{23F8} ", .{}) catch null,
            else => {},
        }
        if (self.most(.done) != null) return std.fmt.bufPrint(buf, "\u{2714} ", .{}) catch null;
        return null;
    }
};

test "progress and records pick the most urgent mark" {
    var s: Status = .{};
    var buf: [32]u8 = undefined;
    try std.testing.expect(s.mark(&buf) == null);
    s.setProgress(.set, 40);
    try std.testing.expectEqualStrings("40% ", s.mark(&buf).?);
    s.setProgress(.set, 200);
    try std.testing.expectEqualStrings("100% ", s.mark(&buf).?);
    try std.testing.expect(s.report("a", .done, null, null));
    try std.testing.expectEqualStrings("100% ", s.mark(&buf).?);
    s.setProgress(.remove, null);
    try std.testing.expectEqualStrings("\u{2714} ", s.mark(&buf).?);
    try std.testing.expect(s.report("b", .working, null, 7));
    try std.testing.expectEqualStrings("7% ", s.mark(&buf).?);
    // A program's own percentage is not trusted to be at most 100.
    try std.testing.expect(s.report("b", .working, null, 255));
    try std.testing.expectEqualStrings("100% ", s.mark(&buf).?);
    try std.testing.expect(s.report("b", .working, null, 7));
    try std.testing.expect(s.report("b/c", .blocked, .permission, null));
    try std.testing.expectEqualStrings("\u{1F512} ", s.mark(&buf).?);
    // Done is dropped when seen; the rest stays.
    try std.testing.expect(s.seen());
    try std.testing.expect(!s.seen());
    // Clearing "b" removes b and b/c, not another id that only starts the same way.
    try std.testing.expect(s.report("bb", .working, null, null));
    try std.testing.expect(s.report("b", .clear, null, null));
    try std.testing.expectEqual(@as(usize, 1), s.count);
    try std.testing.expectEqualStrings("\u{2699} ", s.mark(&buf).?);
    try std.testing.expect(s.report("", .clear, null, null));
    try std.testing.expect(s.mark(&buf) == null);
}

test "the record table is bounded" {
    var s: Status = .{};
    var name: [4]u8 = "id00".*;
    for (0..max_records) |i| {
        name[2] = 'a' + @as(u8, @intCast(i));
        try std.testing.expect(s.report(&name, .working, null, null));
    }
    try std.testing.expect(!s.report("another", .working, null, null));
    // An existing id can still change.
    name[2] = 'a';
    try std.testing.expect(s.report(&name, .done, null, null));
    var long: [200]u8 = @splat('x');
    try std.testing.expect(!s.report(&long, .working, null, null));
}

/// The text of a "command finished" notice: what ran, how long it took and
/// how it ended. The command comes from the program's output, so control
/// characters and bad bytes are replaced and a long one is cut between characters.
pub fn finishedText(buf: []u8, command: []const u8, took_s: i64, exit_code: ?i32) []const u8 {
    var cmd: [120]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < command.len) {
        // A character that is whole and valid is kept whole; any other byte becomes '?'.
        const want = std.unicode.utf8ByteSequenceLength(command[i]) catch 1;
        const whole = want > 1 and i + want <= command.len and std.unicode.utf8ValidateSlice(command[i .. i + want]);
        const take: usize = if (whole) want else 1;
        if (n + take > cmd.len) break;
        if (whole) {
            @memcpy(cmd[n .. n + take], command[i .. i + take]);
        } else {
            const c = command[i];
            cmd[n] = if (c < 0x20 or c == 0x7f) ' ' else if (c >= 0x80) '?' else c;
        }
        n += take;
        i += take;
    }
    const name: []const u8 = if (n == 0) "A command" else cmd[0..n];
    if (exit_code) |code| return std.fmt.bufPrint(buf, "{s} ({d}s, exit {d})", .{ name, took_s, code }) catch buf[0..0];
    return std.fmt.bufPrint(buf, "{s} ({d}s)", .{ name, took_s }) catch buf[0..0];
}

test "a finished command is described" {
    var b: [300]u8 = undefined;
    try std.testing.expectEqualStrings("make all (42s, exit 2)", finishedText(&b, "make all", 42, 2));
    try std.testing.expectEqualStrings("A command (11s)", finishedText(&b, "", 11, null));
    try std.testing.expectEqualStrings("a ]b (1s, exit 0)", finishedText(&b, "a\x1b]b", 1, 0));
    var long: [400]u8 = undefined;
    @memset(&long, 0xe2);
    try std.testing.expect(std.unicode.utf8ValidateSlice(finishedText(&b, &long, 5, 0)));
    // A bad byte in the middle costs that byte only, not the rest of the command.
    try std.testing.expectEqualStrings("echo ?hi é (3s)", finishedText(&b, "echo \xffhi \xc3\xa9", 3, null));
}
