// SPDX-License-Identifier: GPL-2.0-or-later
//! The terminal's shortcut table: every window action, what it is called to
//! people, and its default key. dkde-term reads the keys from here (term.toml
//! `[shortcuts]` overrides them) and Settings lists the same table, so the two
//! cannot disagree about which actions exist or what their defaults are.
//! Toolkit-free; the keys are GTK accelerator strings ("<Control><Shift>t").

const std = @import("std");

pub const Action = struct {
    /// The key in term.toml `[shortcuts]` and the name of the window action.
    name: [:0]const u8,
    /// What Settings shows. Translate it with `i18n.translate`.
    label: [:0]const u8,
    /// The default accelerator, or null when the action has no key until you give it one.
    accel: ?[:0]const u8,
};

/// Order is the order Settings lists them in.
pub const actions = [_]Action{
    .{ .name = "new-tab", .label = "New tab", .accel = "<Control><Shift>t" },
    .{ .name = "new-window", .label = "New window", .accel = "<Control><Shift>n" },
    .{ .name = "close-pane", .label = "Close pane", .accel = "<Control><Shift>w" },
    .{ .name = "close-tab", .label = "Close tab", .accel = null },
    .{ .name = "save-output", .label = "Save output", .accel = "<Control><Shift>s" },
    .{ .name = "quit", .label = "Quit", .accel = "<Control><Shift>q" },
    .{ .name = "copy", .label = "Copy", .accel = "<Control><Shift>c" },
    .{ .name = "copy-html", .label = "Copy as HTML", .accel = null },
    .{ .name = "paste", .label = "Paste", .accel = "<Control><Shift>v" },
    .{ .name = "paste-selection", .label = "Paste selection", .accel = "<Shift>Insert" },
    .{ .name = "select-all", .label = "Select all", .accel = "<Control><Shift>a" },
    .{ .name = "find", .label = "Find", .accel = "<Control><Shift>f" },
    .{ .name = "copy-mode", .label = "Copy mode (select with the keyboard)", .accel = "<Control><Shift>space" },
    .{ .name = "clear-scrollback", .label = "Clear scrollback", .accel = "<Control><Shift>k" },
    .{ .name = "reset", .label = "Reset terminal", .accel = null },
    .{ .name = "read-only", .label = "Read-only", .accel = null },
    .{ .name = "preferences", .label = "Preferences", .accel = "<Control>comma" },
    .{ .name = "zoom-in", .label = "Zoom in", .accel = "<Control>plus" },
    .{ .name = "zoom-out", .label = "Zoom out", .accel = "<Control>minus" },
    .{ .name = "zoom-reset", .label = "Reset zoom", .accel = "<Control>0" },
    .{ .name = "fullscreen", .label = "Full screen", .accel = "F11" },
    .{ .name = "monitor-activity", .label = "Monitor for activity", .accel = null },
    .{ .name = "monitor-silence", .label = "Monitor for silence", .accel = null },
    .{ .name = "split-right", .label = "Split right", .accel = "<Control><Shift>parenleft" },
    .{ .name = "split-down", .label = "Split down", .accel = "<Control><Shift>parenright" },
    .{ .name = "maximize-pane", .label = "Maximize pane", .accel = "<Control><Shift>e" },
    .{ .name = "grow-pane", .label = "Grow pane", .accel = "<Control><Shift>bracketright" },
    .{ .name = "shrink-pane", .label = "Shrink pane", .accel = "<Control><Shift>bracketleft" },
    .{ .name = "equal-panes", .label = "Equal panes", .accel = null },
    // Ctrl+Alt+arrows switch desktops in labwc: Alt+Shift, as Windows Terminal.
    .{ .name = "focus-left", .label = "Focus pane left", .accel = "<Alt><Shift>Left" },
    .{ .name = "focus-right", .label = "Focus pane right", .accel = "<Alt><Shift>Right" },
    .{ .name = "focus-up", .label = "Focus pane up", .accel = "<Alt><Shift>Up" },
    .{ .name = "focus-down", .label = "Focus pane down", .accel = "<Alt><Shift>Down" },
    .{ .name = "rename-tab", .label = "Rename tab", .accel = "<Control><Alt>s" },
    .{ .name = "move-tab-left", .label = "Move tab left", .accel = "<Control><Shift>Page_Up" },
    .{ .name = "move-tab-right", .label = "Move tab right", .accel = "<Control><Shift>Page_Down" },
    .{ .name = "detach-tab", .label = "Detach tab", .accel = null },
    .{ .name = "next-tab", .label = "Next tab", .accel = "<Control>Page_Down" },
    .{ .name = "prev-tab", .label = "Previous tab", .accel = "<Control>Page_Up" },
    // What the view used to catch itself, where no setting could reach it.
    .{ .name = "prompt-previous", .label = "Previous prompt", .accel = "<Control><Shift>Up" },
    .{ .name = "prompt-next", .label = "Next prompt", .accel = "<Control><Shift>Down" },
    .{ .name = "page-up", .label = "Scroll page up", .accel = "<Shift>Page_Up" },
    .{ .name = "page-down", .label = "Scroll page down", .accel = "<Shift>Page_Down" },
};

pub fn find(name: []const u8) ?Action {
    for (actions) |a| if (std.mem.eql(u8, a.name, name)) return a;
    return null;
}

test "names are unique and defaults do not collide" {
    for (actions, 0..) |a, i| {
        try std.testing.expect(a.name.len > 0 and a.label.len > 0);
        for (actions[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.name, b.name));
            if (a.accel != null and b.accel != null) try std.testing.expect(!std.mem.eql(u8, a.accel.?, b.accel.?));
        }
    }
}
