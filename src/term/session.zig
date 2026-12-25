// SPDX-License-Identifier: GPL-2.0-or-later
//! What dkde-term keeps between runs and reads from other programs, without
//! GTK: the tabs of the last session, and container names from toolbox and
//! distrobox.
//!
//! The session file (`$XDG_STATE_HOME/dkde/term-session`) has one `W` line
//! for each window, then one line per tab of it, `T<TAB>profile<TAB>title`,
//! followed by its pane tree in prefix order: `S<TAB>h|v<TAB>permille` for a
//! split (its two children follow), `V<TAB>profile<TAB>folder` for a pane.
//! A file without `W` lines (older versions) is one window.
//!
//! The file is the user's, but a damaged or edited one must not start hundreds
//! of shells: a window, a tab and a tab's panes are capped (`most_*`), and what
//! is over the cap is left out.

const std = @import("std");

pub const Node = union(enum) {
    pane: struct { profile: []const u8, directory: []const u8 },
    split: struct { horizontal: bool, permille: u16 },
};

/// The most windows, tabs in a window and nodes (splits and panes) in a tab that are brought back.
pub const most_windows = 8;
pub const most_tabs = 32;
/// 16 panes and the 15 splits between them.
pub const most_nodes = 31;

pub const Tab = struct {
    title: []const u8,
    /// Index in `nodes` of the tab's tree.
    first: usize,
    /// Which window of the file the tab belongs to (0 for the first).
    window: u16 = 0,
};

pub const Session = struct {
    tabs: []Tab,
    nodes: []Node,

    pub fn deinit(self: *Session, gpa: std.mem.Allocator) void {
        gpa.free(self.tabs);
        gpa.free(self.nodes);
    }
};

/// `text` as one field of the file, or nothing: a folder name with a line
/// break in it would otherwise add tabs of its own choosing, with their
/// commands, at the next start.
pub fn field(text: []const u8) []const u8 {
    for (text) |c| if (c < 0x20 or c == 0x7f) return "";
    return text;
}

test "no field can add a line" {
    try std.testing.expectEqualStrings("/home/a b", field("/home/a b"));
    try std.testing.expectEqualStrings("", field("/x\nT\tRoot\t"));
    try std.testing.expectEqualStrings("", field("a\tb"));
}

fn fields(line: []const u8, comptime n: usize) ?[n][]const u8 {
    var out: [n][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, line, '\t');
    inline for (0..n - 1) |i| out[i] = it.next() orelse return null;
    out[n - 1] = it.rest();
    return out;
}

/// Reads a session; the strings point into `text`. A tab whose tree is
/// broken, or over a cap, is left out.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) !Session {
    var tabs: std.ArrayList(Tab) = .empty;
    errdefer tabs.deinit(gpa);
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(gpa);
    // How many subtrees the current tab still needs (a split adds one).
    var needed: usize = 0;
    // The current tab went over `most_nodes`: the rest of its lines are read and dropped.
    var too_big = false;
    var window: usize = 0;
    var seen_window = false;
    var tabs_in_window: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len < 2 or line[1] != '\t') continue;
        switch (line[0]) {
            'W', 'T' => {
                // The tab before this line must have been complete.
                if ((needed > 0 or too_big) and tabs.items.len > 0) {
                    const broken = tabs.pop().?;
                    nodes.shrinkRetainingCapacity(broken.first);
                    tabs_in_window -|= 1;
                }
                needed = 0;
                too_big = false;
                if (line[0] == 'W') {
                    if (seen_window) window += 1;
                    seen_window = true;
                    tabs_in_window = 0;
                    continue;
                }
                if (window >= most_windows or tabs_in_window >= most_tabs) continue;
                const f = fields(line[2..], 2) orelse continue;
                try tabs.append(gpa, .{ .title = f[1], .first = nodes.items.len, .window = @intCast(window) });
                tabs_in_window += 1;
                needed = 1;
            },
            'S' => {
                if (needed == 0) continue;
                if (nodes.items.len - tabs.items[tabs.items.len - 1].first >= most_nodes) {
                    too_big = true;
                    continue;
                }
                const f = fields(line[2..], 2) orelse continue;
                const permille = std.fmt.parseInt(u16, f[1], 10) catch 500;
                try nodes.append(gpa, .{ .split = .{ .horizontal = std.mem.eql(u8, f[0], "h"), .permille = std.math.clamp(permille, 50, 950) } });
                needed += 1;
            },
            'V' => {
                if (needed == 0) continue;
                if (nodes.items.len - tabs.items[tabs.items.len - 1].first >= most_nodes) {
                    too_big = true;
                    continue;
                }
                const f = fields(line[2..], 2) orelse continue;
                try nodes.append(gpa, .{ .pane = .{ .profile = f[0], .directory = f[1] } });
                needed -= 1;
            },
            else => {},
        }
    }
    if ((needed > 0 or too_big) and tabs.items.len > 0) {
        const broken = tabs.pop().?;
        nodes.shrinkRetainingCapacity(broken.first);
    }
    return .{ .tabs = try tabs.toOwnedSlice(gpa), .nodes = try nodes.toOwnedSlice(gpa) };
}

/// The number of windows in `session`: the highest window index of a tab, plus one (0 for no tabs).
pub fn windowCount(session: Session) usize {
    var n: usize = 0;
    for (session.tabs) |t| n = @max(n, @as(usize, t.window) + 1);
    return n;
}

/// What closing a window does to the saved session (the policy of the audit's D1 and D2).
pub const Closing = struct {
    /// How many windows are open, this one included.
    windows: usize,
    /// The window has no tab left: its last tab's program ended, or its tabs were moved away.
    empty: bool,
    /// The session had been saved, with this window's tabs in it, just before its last tab went.
    saved_before_empty: bool,
    /// An instance run for a command (`-e`) or the drop-down terminal: not part of the session.
    transient: bool,
};

pub const Save = enum {
    /// Leave the file as it is.
    keep,
    /// Write every window, this one included.
    all_windows,
    /// Write every window but this one.
    others,
};

/// What to write to the session file when a window closes. The tabs of the last window are kept when its
/// last program ends (typing `exit` is the commonest way to leave), so "Reopen last tabs" still has them.
pub fn onWindowClose(c: Closing) Save {
    if (c.transient) return .keep;
    if (c.windows > 1) return .others;
    if (c.empty) return if (c.saved_before_empty) .keep else .all_windows;
    return .all_windows;
}

test "closing windows decides what is saved" {
    // The last window, closed with its tabs open: saved.
    try std.testing.expectEqual(Save.all_windows, onWindowClose(.{ .windows = 1, .empty = false, .saved_before_empty = false, .transient = false }));
    // Its last program ended: what was saved just before stays.
    try std.testing.expectEqual(Save.keep, onWindowClose(.{ .windows = 1, .empty = true, .saved_before_empty = true, .transient = false }));
    // One of several: the file loses that window.
    try std.testing.expectEqual(Save.others, onWindowClose(.{ .windows = 3, .empty = true, .saved_before_empty = false, .transient = false }));
    try std.testing.expectEqual(Save.keep, onWindowClose(.{ .windows = 1, .empty = false, .saved_before_empty = false, .transient = true }));
}

/// Container names from `distrobox list --no-color` (columns split by
/// '|') or `toolbox list --containers` (columns split by two or more
/// spaces); the header line is skipped. The names point into `text`.
pub fn containerNames(text: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0) continue;
        if (first) {
            first = false;
            continue;
        }
        const name = if (std.mem.indexOfScalar(u8, line, '|') != null) blk: {
            var cols = std.mem.splitScalar(u8, line, '|');
            _ = cols.next();
            break :blk std.mem.trim(u8, cols.next() orelse continue, " ");
        } else blk: {
            // toolbox: ID, then the name after a run of spaces.
            var i: usize = 0;
            while (i < line.len and line[i] != ' ') i += 1;
            while (i < line.len and line[i] == ' ') i += 1;
            var j = i;
            while (j < line.len and !(line[j] == ' ' and j + 1 < line.len and line[j + 1] == ' ')) j += 1;
            break :blk std.mem.trim(u8, line[i..j], " ");
        };
        if (name.len == 0 or n >= out.len) continue;
        // A name that could not be passed safely as one argument is skipped, and one that
        // starts with '-' would be read as an option.
        const ok = name[0] != '-' and (for (name) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) break false;
        } else true);
        if (!ok) continue;
        out[n] = name;
        n += 1;
    }
    return n;
}

test "a session with splits is read back" {
    const gpa = std.testing.allocator;
    const text = "T\tDefault\t\nV\tDefault\t/home/u\nT\tDefault\tbuild\nS\th\t600\nV\tDefault\t/src\nS\tv\t500\nV\tDefault\t/src/a\nV\tRoot\t/\n";
    var s = try parse(gpa, text);
    defer s.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), s.tabs.len);
    try std.testing.expectEqualStrings("build", s.tabs[1].title);
    try std.testing.expectEqual(@as(usize, 1), s.tabs[1].first);
    try std.testing.expectEqual(@as(usize, 6), s.nodes.len);
    try std.testing.expect(s.nodes[1].split.horizontal);
    try std.testing.expectEqual(@as(u16, 600), s.nodes[1].split.permille);
    try std.testing.expectEqualStrings("Root", s.nodes[5].pane.profile);
}

test "a broken tab is left out" {
    const gpa = std.testing.allocator;
    var s = try parse(gpa, "T\tDefault\t\nS\th\t500\nV\tDefault\t/a\nT\tDefault\t\nV\tDefault\t/b\n");
    defer s.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), s.tabs.len);
    try std.testing.expectEqualStrings("/b", s.nodes[s.tabs[0].first].pane.directory);
}

test "windows are read, and an older file is one window" {
    const gpa = std.testing.allocator;
    var s = try parse(gpa, "W\t\nT\tDefault\ta\nV\tDefault\t/a\nW\t\nT\tDefault\tb\nV\tDefault\t/b\nT\tDefault\tc\nV\tDefault\t/c\n");
    defer s.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), windowCount(s));
    try std.testing.expectEqual(@as(u16, 0), s.tabs[0].window);
    try std.testing.expectEqual(@as(u16, 1), s.tabs[1].window);
    try std.testing.expectEqual(@as(u16, 1), s.tabs[2].window);
    var old = try parse(gpa, "T\tDefault\t\nV\tDefault\t/home/u\n");
    defer old.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), windowCount(old));
}

test "a damaged or huge session is cut to the caps" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    // A tab of 10 000 panes: left out, the tab after it is kept.
    try text.appendSlice(gpa, "T\tDefault\tbig\n");
    for (0..10_000) |_| try text.appendSlice(gpa, "S\th\t500\nV\tDefault\t/x\n");
    try text.appendSlice(gpa, "T\tDefault\tok\nV\tDefault\t/y\n");
    var s = try parse(gpa, text.items);
    defer s.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), s.tabs.len);
    try std.testing.expectEqualStrings("ok", s.tabs[0].title);
    try std.testing.expect(s.nodes.len <= most_nodes);

    // More tabs and windows than the caps: the rest is dropped.
    text.clearRetainingCapacity();
    for (0..most_windows + 4) |_| {
        try text.appendSlice(gpa, "W\t\n");
        for (0..most_tabs + 5) |_| try text.appendSlice(gpa, "T\tDefault\t\nV\tDefault\t/\n");
    }
    var many = try parse(gpa, text.items);
    defer many.deinit(gpa);
    try std.testing.expectEqual(@as(usize, most_windows), windowCount(many));
    try std.testing.expectEqual(@as(usize, most_windows * most_tabs), many.tabs.len);
}

test "container names" {
    var names: [8][]const u8 = undefined;
    const db = "ID           | NAME                 | STATUS             | IMAGE\n0a1b2c3d4e5f | arch                 | Up 2 hours         | archlinux:latest\n9f8e7d6c5b4a | ubuntu-22            | Exited (0)         | ubuntu:22.04\n";
    try std.testing.expectEqual(@as(usize, 2), containerNames(db, &names));
    try std.testing.expectEqualStrings("arch", names[0]);
    try std.testing.expectEqualStrings("ubuntu-22", names[1]);
    const tb = "CONTAINER ID  CONTAINER NAME     CREATED        STATUS   IMAGE NAME\nd7e1a2b3c4d5  fedora-toolbox-40  3 weeks ago    exited   registry.fedoraproject.org/fedora-toolbox:40\n";
    try std.testing.expectEqual(@as(usize, 1), containerNames(tb, &names));
    try std.testing.expectEqualStrings("fedora-toolbox-40", names[0]);
    // A name that starts with '-' is not offered.
    const odd = "ID | NAME | STATUS\n0a | -rf | Up\n0b | fine | Up\n";
    try std.testing.expectEqual(@as(usize, 1), containerNames(odd, &names));
    try std.testing.expectEqualStrings("fine", names[0]);
}
