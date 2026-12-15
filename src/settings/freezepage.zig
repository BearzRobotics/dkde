// SPDX-License-Identifier: GPL-2.0-or-later
//! The Reset on reboot page (System, in Settings): a front end for dkfreeze, the tool that puts an overlay over
//! a read-only root so that every reboot brings the computer back as it was. dkfreeze is optional: where it is
//! not installed the page says so and shows nothing else. Reading its state (`dkfreeze status --json`) needs no
//! rights; every change goes through `common.elevate` (the padlock in the header covers it), and is one
//! dkfreeze command, so the rules stay in dkfreeze.

const std = @import("std");
const gtk = @import("gtk4");
const gobject = @import("gobject2");
const common = @import("common");

const win = @import("window.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;
const t = common.tr;

/// What `dkfreeze status --json` says (schema 1); fields it leaves out keep these values.
pub const Status = struct {
    boot: []const u8 = "none",
    why: []const u8 = "",
    enabled: bool = false,
    next_boot: []const u8 = "unfrozen",
    once: []const u8 = "",
    job: []const u8 = "",
    profile: []const u8 = "protect",
    upper: []const u8 = "tmpfs",
    size: []const u8 = "50%",
    persist: []const []const u8 = &.{},
    freeze_mounts: bool = true,
    maintenance_at: []const u8 = "",
    update: []const u8 = "auto",
};

pub fn parseStatus(a: std.mem.Allocator, text: []const u8) !std.json.Parsed(Status) {
    return std.json.parseFromSlice(Status, a, text, .{ .ignore_unknown_fields = true });
}

/// A directory that may be named to dkfreeze: absolute, one line, no blanks (dkfreeze checks the rest).
pub fn validFolder(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return false;
    for (path) |c| if (c <= ' ' or c == 0x7f) return false;
    return true;
}

/// HH:MM on a 24-hour clock.
pub fn validTime(text: []const u8) bool {
    if (text.len != 5 or text[2] != ':') return false;
    for ([_]usize{ 0, 1, 3, 4 }) |i| if (text[i] < '0' or text[i] > '9') return false;
    const h = (text[0] - '0') * 10 + (text[1] - '0');
    const m = (text[3] - '0') * 10 + (text[4] - '0');
    return h < 24 and m < 60;
}

test "status" {
    const a = std.testing.allocator;
    var p = try parseStatus(a, "{\"schema\":1,\"boot\":\"frozen\",\"enabled\":true,\"profile\":\"lab\",\"persist\":[\"/home\",\"/data\"],\"new\":1}");
    defer p.deinit();
    try std.testing.expect(p.value.enabled);
    try std.testing.expectEqualStrings("lab", p.value.profile);
    try std.testing.expectEqual(@as(usize, 2), p.value.persist.len);
    try std.testing.expectEqualStrings("tmpfs", p.value.upper);
}

test "what may be typed" {
    try std.testing.expect(validFolder("/srv/books"));
    try std.testing.expect(!validFolder("srv"));
    try std.testing.expect(!validFolder("/"));
    try std.testing.expect(!validFolder("/a b"));
    try std.testing.expect(!validFolder("/a\nb"));
    try std.testing.expect(validTime("03:30"));
    try std.testing.expect(!validTime("24:00"));
    try std.testing.expect(!validTime("3:30"));
    try std.testing.expect(!validTime("03:60"));
}

/// The one-line command `dkfreeze update custom` takes: no quote, no backslash, one line, at most 512 bytes.
pub fn validCommand(cmd: []const u8) bool {
    if (cmd.len == 0 or cmd.len > 512) return false;
    for (cmd) |c| if (c == '"' or c == '\\' or c == '\n' or c == '\r' or c == 0) return false;
    return true;
}

pub const Change = struct { type: []const u8 = "?", path: []const u8 = "" };
pub const Changes = struct { changes: []const Change = &.{}, count: usize = 0 };

pub fn parseChanges(a: std.mem.Allocator, text: []const u8) !std.json.Parsed(Changes) {
    return std.json.parseFromSlice(Changes, a, text, .{ .ignore_unknown_fields = true });
}

test "update command and changes" {
    try std.testing.expect(validCommand("my-updater --all"));
    try std.testing.expect(!validCommand(""));
    try std.testing.expect(!validCommand("say \"hi\""));
    try std.testing.expect(!validCommand("a\\b"));
    try std.testing.expect(!validCommand("a\nb"));
    var p = try parseChanges(std.testing.allocator, "{\"schema\":1,\"changes\":[{\"type\":\"A\",\"path\":\"/etc/x\"},{\"type\":\"D\",\"path\":\"/tmp/y\"}],\"count\":2}");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 2), p.value.changes.len);
    try std.testing.expectEqualStrings("/etc/x", p.value.changes[0].path);
}

const profiles = [_][:0]const u8{ "protect", "lab", "public" };
const updaters = [_][:0]const u8{ "auto", "apk", "apt", "dnf", "pacman", "xbps", "zypper", "fenriros", "custom" };

pub const FreezePage = struct {
    window: *SettingsWindow,
    guard: *common.proc.Guard(FreezePage),
    closed: bool = false,
    summary: *gtk.Label,
    status: *gtk.Label,
    profile: *gtk.DropDown,
    kept: *gtk.ListBox,
    folder: *gtk.Entry,
    at: *gtk.Entry,
    mounts: *gtk.Switch,
    /// The switch is being set from dkfreeze's answer, not by a click.
    refreshing: bool = false,
    updater: *gtk.DropDown,
    update_cmd: *gtk.Entry,
    update_line: *gtk.Label,
    frozen: bool = false,
    changes_button: *gtk.Button,
    changes_view: *gtk.TextView,

    const RowCtx = struct { page: *FreezePage, path: [:0]u8 };

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = SettingsWindow.newPage(t("Reset on reboot"));
        const intro = gtk.Label.new(t("dkfreeze puts a temporary layer over the system so that anything done while the computer runs is gone after a reboot. Made for library and lab computers. It is not a security boundary: the administrator can undo it. Changes need the administrator password (the padlock at the top keeps it for a while) and apply from the next boot."));
        intro.setXalign(0);
        intro.setWrap(1);
        intro.as(gtk.Widget).addCssClass("dim-label");
        page.append(intro.as(gtk.Widget));

        // Optional: without dkfreeze there is nothing to show.
        if (!common.proc.hasProgram("dkfreeze")) {
            const missing = gtk.Label.new(t("dkfreeze cannot be found on this computer. Install it to use this page."));
            missing.setXalign(0);
            missing.setWrap(1);
            page.append(missing.as(gtk.Widget));
            return page;
        }

        const self = gpa.create(FreezePage) catch @panic("OOM");
        var names: [profiles.len:null]?[*:0]const u8 = undefined;
        for (profiles, 0..) |p, i| names[i] = p.ptr;
        names[profiles.len] = null;
        var unames: [updaters.len:null]?[*:0]const u8 = undefined;
        for (updaters, 0..) |u, i| unames[i] = u.ptr;
        unames[updaters.len] = null;
        self.* = .{
            .window = window,
            .guard = undefined,
            .summary = gtk.Label.new(""),
            .status = gtk.Label.new(""),
            .profile = gtk.DropDown.newFromStrings(@ptrCast(&names)),
            .kept = gtk.ListBox.new(),
            .folder = gtk.Entry.new(),
            .at = gtk.Entry.new(),
            .mounts = gtk.Switch.new(),
            .updater = gtk.DropDown.newFromStrings(@ptrCast(&unames)),
            .update_cmd = gtk.Entry.new(),
            .update_line = gtk.Label.new(""),
            .changes_button = gtk.Button.newWithLabel(t("Show what has changed since boot")),
            .changes_view = gtk.TextView.new(),
        };
        self.guard = common.proc.Guard(FreezePage).create(self);
        _ = gtk.Widget.signals.destroy.connect(page, *FreezePage, &onDestroy, self, .{});

        self.summary.setXalign(0);
        self.summary.setWrap(1);
        page.append(self.summary.as(gtk.Widget));

        // Freezing.
        _ = heading(page, t("Freezing"));
        note(page, t("protect keeps /home and the logs, lab keeps the logs and /data, public keeps nothing."));
        const bar = gtk.Box.new(.horizontal, 6);
        bar.append(self.profile.as(gtk.Widget));
        const on = gtk.Button.newWithLabel(t("Freeze from the next boot"));
        on.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(on, *FreezePage, &onEnable, self, .{});
        common.elevate.gate(on.as(gtk.Widget));
        bar.append(on.as(gtk.Widget));
        const off = gtk.Button.newWithLabel(t("Stop freezing"));
        _ = gtk.Button.signals.clicked.connect(off, *FreezePage, &onDisable, self, .{});
        common.elevate.gate(off.as(gtk.Widget));
        bar.append(off.as(gtk.Widget));
        page.append(bar.as(gtk.Widget));

        const mounts_row = gtk.Box.new(.horizontal, 12);
        mounts_row.as(gtk.Widget).setMarginTop(8);
        const mounts_label = gtk.Label.new(t("Freeze the other disks and partitions in /etc/fstab too (off: only the system itself)"));
        mounts_label.setXalign(0);
        mounts_label.setWrap(1);
        mounts_label.as(gtk.Widget).setHexpand(1);
        mounts_row.append(mounts_label.as(gtk.Widget));
        self.mounts.as(gtk.Widget).setValign(.center);
        _ = gobject.Object.signals.notify.connect(self.mounts, *FreezePage, &onMounts, self, .{ .detail = "active" });
        common.elevate.gate(self.mounts.as(gtk.Widget));
        mounts_row.append(self.mounts.as(gtk.Widget));
        page.append(mounts_row.as(gtk.Widget));

        // Folders that survive a reboot.
        const kept_head = heading(page, t("Folders kept across reboots"));
        kept_head.as(gtk.Widget).setMarginTop(18);
        self.kept.setSelectionMode(.none);
        self.kept.as(gtk.Widget).addCssClass("boxed-list");
        page.append(self.kept.as(gtk.Widget));
        self.folder.setPlaceholderText(t("A folder to keep, e.g. /srv/books"));
        self.folder.as(gtk.Widget).setHexpand(1);
        _ = gtk.Entry.signals.activate.connect(self.folder, *FreezePage, &onKeepActivate, self, .{});
        const keep_button = gtk.Button.newWithLabel(t("Keep folder"));
        _ = gtk.Button.signals.clicked.connect(keep_button, *FreezePage, &onKeep, self, .{});
        common.elevate.gate(keep_button.as(gtk.Widget));
        const keep_bar = gtk.Box.new(.horizontal, 6);
        keep_bar.append(self.folder.as(gtk.Widget));
        keep_bar.append(keep_button.as(gtk.Widget));
        page.append(keep_bar.as(gtk.Widget));

        // Maintenance.
        const maint = heading(page, t("Maintenance"));
        maint.as(gtk.Widget).setMarginTop(18);
        note(page, t("A maintenance boot is not frozen, so what is installed or changed stays; the boot after it is frozen again. The update command is set with `dkfreeze update`."));
        const mbar = gtk.Box.new(.horizontal, 6);
        const once = gtk.Button.newWithLabel(t("Unfreeze for the next boot"));
        _ = gtk.Button.signals.clicked.connect(once, *FreezePage, &onMaintenance, self, .{});
        common.elevate.gate(once.as(gtk.Widget));
        mbar.append(once.as(gtk.Widget));
        const upgrade = gtk.Button.newWithLabel(t("Update on the next boot"));
        _ = gtk.Button.signals.clicked.connect(upgrade, *FreezePage, &onUpgrade, self, .{});
        common.elevate.gate(upgrade.as(gtk.Widget));
        mbar.append(upgrade.as(gtk.Widget));
        page.append(mbar.as(gtk.Widget));
        self.at.setPlaceholderText(t("HH:MM, every day"));
        self.at.setMaxLength(5);
        const set_at = gtk.Button.newWithLabel(t("Set daily maintenance"));
        _ = gtk.Button.signals.clicked.connect(set_at, *FreezePage, &onAt, self, .{});
        common.elevate.gate(set_at.as(gtk.Widget));
        const no_at = gtk.Button.newWithLabel(t("Remove it"));
        _ = gtk.Button.signals.clicked.connect(no_at, *FreezePage, &onNoAt, self, .{});
        common.elevate.gate(no_at.as(gtk.Widget));
        const at_bar = gtk.Box.new(.horizontal, 6);
        at_bar.append(self.at.as(gtk.Widget));
        at_bar.append(set_at.as(gtk.Widget));
        at_bar.append(no_at.as(gtk.Widget));
        page.append(at_bar.as(gtk.Widget));

        // What "Update on the next boot" runs.
        const upd = heading(page, t("Update command"));
        upd.as(gtk.Widget).setMarginTop(18);
        self.update_line.setXalign(0);
        self.update_line.setWrap(1);
        self.update_line.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.update_line.as(gtk.Widget));
        self.update_cmd.setPlaceholderText(t("For custom: one command, no quotes or backslashes"));
        self.update_cmd.as(gtk.Widget).setHexpand(1);
        const set_upd = gtk.Button.newWithLabel(t("Use this update command"));
        _ = gtk.Button.signals.clicked.connect(set_upd, *FreezePage, &onUpdater, self, .{});
        common.elevate.gate(set_upd.as(gtk.Widget));
        const upd_bar = gtk.Box.new(.horizontal, 6);
        upd_bar.append(self.updater.as(gtk.Widget));
        upd_bar.append(self.update_cmd.as(gtk.Widget));
        upd_bar.append(set_upd.as(gtk.Widget));
        page.append(upd_bar.as(gtk.Widget));

        // What this boot has written to the temporary layer.
        const chg = heading(page, t("Changes since boot"));
        chg.as(gtk.Widget).setMarginTop(18);
        _ = gtk.Button.signals.clicked.connect(self.changes_button, *FreezePage, &onChanges, self, .{});
        self.changes_button.as(gtk.Widget).setHalign(.start);
        self.changes_button.as(gtk.Widget).setSensitive(0);
        page.append(self.changes_button.as(gtk.Widget));
        self.changes_view.setEditable(0);
        self.changes_view.setMonospace(1);
        self.changes_view.setCursorVisible(0);
        const scroller = gtk.ScrolledWindow.new();
        scroller.setMinContentHeight(160);
        scroller.setMaxContentHeight(320);
        scroller.setPropagateNaturalHeight(1);
        scroller.setChild(self.changes_view.as(gtk.Widget));
        page.append(scroller.as(gtk.Widget));

        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));

        self.refresh();
        return page;
    }

    fn heading(page: *gtk.Box, text: [:0]const u8) *gtk.Label {
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.as(gtk.Widget).addCssClass("title-4");
        page.append(label.as(gtk.Widget));
        return label;
    }

    fn note(page: *gtk.Box, text: [:0]const u8) void {
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.setWrap(1);
        label.as(gtk.Widget).addCssClass("dim-label");
        page.append(label.as(gtk.Widget));
    }

    fn onDestroy(_: *gtk.Box, self: *FreezePage) callconv(.c) void {
        self.closed = true;
        self.guard.kill();
        // An elevated change may still be running with its callback pointing here.
        common.elevate.whenIdle(freePage, self);
    }

    fn freePage(data: *anyopaque) void {
        const self: *FreezePage = @ptrCast(@alignCast(data));
        gpa.destroy(self);
    }

    // ---- reading ----

    fn refresh(self: *FreezePage) void {
        common.proc.run(FreezePage, self.guard, &.{ "dkfreeze", "status", "--json" }, onStatus);
        common.proc.run(FreezePage, self.guard, &.{ "dkfreeze", "update" }, onUpdateLine);
    }

    /// `dkfreeze update` says "update: NAME" and "runs: COMMAND".
    fn onUpdateLine(self: *FreezePage, ok: bool, out: []const u8) void {
        if (self.closed) return;
        if (!ok) return;
        var buf: [700]u8 = undefined;
        var lines = std.mem.splitScalar(u8, out, '\n');
        const first = lines.next() orelse return;
        const second = lines.next() orelse "";
        const text = std.fmt.bufPrintSentinel(&buf, "{s}\n{s}", .{ first[0..@min(first.len, 120)], second[0..@min(second.len, 500)] }, 0) catch return;
        self.update_line.setText(text);
    }

    fn onStatus(self: *FreezePage, ok: bool, out: []const u8) void {
        if (self.closed) return;
        if (!ok) {
            self.summary.setText(t("dkfreeze did not answer."));
            return;
        }
        var parsed = parseStatus(gpa, out) catch {
            self.summary.setText(t("dkfreeze answered in a form this page does not know (a newer dkfreeze?)."));
            return;
        };
        defer parsed.deinit();
        const s = parsed.value;
        self.frozen = std.mem.eql(u8, s.boot, "frozen");
        self.changes_button.as(gtk.Widget).setSensitive(@intFromBool(self.frozen));
        self.refreshing = true;
        self.mounts.setActive(@intFromBool(s.freeze_mounts));
        self.refreshing = false;
        for (updaters, 0..) |u, i| if (std.mem.eql(u8, u, s.update)) self.updater.setSelected(@intCast(i));
        var buf: [700]u8 = undefined;
        const this_boot: [:0]const u8 = if (std.mem.eql(u8, s.boot, "frozen")) t("This boot is frozen.") else if (std.mem.eql(u8, s.boot, "maintenance")) t("This boot is a maintenance boot (not frozen).") else if (std.mem.eql(u8, s.boot, "failed")) t("This boot tried to freeze and could not.") else t("This boot is not frozen.");
        const text = std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}\n{s}: {s}. {s}: {s} ({s}).{s}{s}{s}", .{
            this_boot,
            if (s.why.len > 0) " " else "",
            s.why,
            t("Next boot"),
            s.next_boot,
            t("Profile"),
            s.profile,
            s.upper,
            if (s.maintenance_at.len > 0) " " else "",
            if (s.maintenance_at.len > 0) t("Daily maintenance at") else "",
            s.maintenance_at,
        }, 0) catch return;
        self.summary.setText(text);
        // The profile drop-down follows the setting.
        for (profiles, 0..) |p, i| if (std.mem.eql(u8, p, s.profile)) self.profile.setSelected(@intCast(i));
        while (self.kept.as(gtk.Widget).getFirstChild()) |child| self.kept.remove(child);
        for (s.persist) |path| self.addKept(path);
    }

    fn addKept(self: *FreezePage, path: []const u8) void {
        const ctx = gpa.create(RowCtx) catch return;
        ctx.* = .{ .page = self, .path = gpa.dupeSentinel(u8, path, 0) catch {
            gpa.destroy(ctx);
            return;
        } };
        const row = gtk.Box.new(.horizontal, 8);
        row.as(gtk.Widget).setMarginTop(6);
        row.as(gtk.Widget).setMarginBottom(6);
        row.as(gtk.Widget).setMarginStart(10);
        row.as(gtk.Widget).setMarginEnd(10);
        const label = gtk.Label.new(ctx.path.ptr);
        label.setXalign(0);
        label.as(gtk.Widget).setHexpand(1);
        row.append(label.as(gtk.Widget));
        const remove = gtk.Button.newWithLabel(t("Freeze it again"));
        _ = gtk.Button.signals.clicked.connect(remove, *RowCtx, &onUnkeep, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(remove, *RowCtx, &onRowGone, ctx, .{});
        common.elevate.gate(remove.as(gtk.Widget));
        row.append(remove.as(gtk.Widget));
        self.kept.append(row.as(gtk.Widget));
    }

    fn onRowGone(_: *gtk.Button, ctx: *RowCtx) callconv(.c) void {
        gpa.free(ctx.path);
        gpa.destroy(ctx);
    }

    // ---- changing ----

    fn go(self: *FreezePage, reason: [:0]const u8, argv: []const []const u8) void {
        self.status.setText(t("Waiting for the administrator\u{2026}"));
        common.elevate.run(self.window.window.as(gtk.Window), reason, argv, "", FreezePage, onDone, self);
    }

    fn onDone(self: *FreezePage, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) return;
        switch (outcome) {
            .ok => {
                self.status.setText(t("Done. It applies from the next boot."));
                self.refresh();
            },
            .cancelled => {
                self.status.setText(t("Not applied."));
                self.refresh();
            },
            .failed => {
                var buf: [400]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{message}, 0) catch "";
                common.dialogs.showError(self.window.window.as(gtk.Window), t("dkfreeze could not do that"), text);
                self.status.setText(t("Not applied."));
                // The controls show what dkfreeze really has, not what was clicked.
                self.refresh();
            },
        }
    }

    fn onEnable(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        const i = self.profile.getSelected();
        if (i >= profiles.len) return;
        self.go(t("Freeze this computer at every boot."), &.{ "dkfreeze", "enable", "--profile", profiles[i] });
    }

    fn onDisable(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        self.go(t("Stop freezing this computer."), &.{ "dkfreeze", "disable" });
    }

    fn onMaintenance(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        self.go(t("Boot once without freezing."), &.{ "dkfreeze", "maintenance" });
    }

    fn onUpgrade(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        self.go(t("Boot once without freezing, and update."), &.{ "dkfreeze", "maintenance", "--upgrade" });
    }

    fn onKeepActivate(_: *gtk.Entry, self: *FreezePage) callconv(.c) void {
        if (common.elevate.isUnlocked()) self.keep();
    }

    fn onKeep(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        self.keep();
    }

    fn keep(self: *FreezePage) void {
        const text = std.mem.trim(u8, std.mem.span(self.folder.as(gtk.Editable).getText()), " ");
        if (!validFolder(text)) {
            self.status.setText(t("Give a folder as an absolute path without spaces, such as /srv/books."));
            return;
        }
        var buf: [600]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}", .{text}) catch return;
        self.go(t("Keep a folder across reboots."), &.{ "dkfreeze", "exclude", path });
        self.folder.as(gtk.Editable).setText("");
    }

    fn onUnkeep(_: *gtk.Button, ctx: *RowCtx) callconv(.c) void {
        ctx.page.go(t("Freeze a folder again."), &.{ "dkfreeze", "unexclude", ctx.path });
    }

    fn onAt(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        const text = std.mem.trim(u8, std.mem.span(self.at.as(gtk.Editable).getText()), " ");
        if (!validTime(text)) {
            self.status.setText(t("Give the time as HH:MM on a 24-hour clock, such as 03:30."));
            return;
        }
        var buf: [8]u8 = undefined;
        const when = std.fmt.bufPrint(&buf, "{s}", .{text}) catch return;
        self.go(t("Maintain this computer every day."), &.{ "dkfreeze", "maintenance", "--at", when });
    }

    fn onNoAt(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        self.go(t("Stop the daily maintenance."), &.{ "dkfreeze", "maintenance", "--at", "none" });
    }

    fn onMounts(_: *gtk.Switch, _: *gobject.ParamSpec, self: *FreezePage) callconv(.c) void {
        if (self.refreshing) return;
        const on = self.mounts.getActive() != 0;
        self.go(t("Choose whether the other file systems are frozen."), &.{ "dkfreeze", "mounts", if (on) "on" else "off" });
    }

    fn onUpdater(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        const i = self.updater.getSelected();
        if (i >= updaters.len) return;
        if (!std.mem.eql(u8, updaters[i], "custom")) {
            self.go(t("Choose the update command."), &.{ "dkfreeze", "update", updaters[i] });
            return;
        }
        const text = std.mem.trim(u8, std.mem.span(self.update_cmd.as(gtk.Editable).getText()), " ");
        if (!validCommand(text)) {
            self.status.setText(t("Give one command on one line, without quotes or backslashes, at most 512 characters."));
            return;
        }
        var buf: [520]u8 = undefined;
        const cmd = std.fmt.bufPrint(&buf, "{s}", .{text}) catch return;
        self.go(t("Choose the update command."), &.{ "dkfreeze", "update", "custom", cmd });
    }

    // ---- changes since boot ----

    fn onChanges(_: *gtk.Button, self: *FreezePage) callconv(.c) void {
        self.status.setText(t("Reading the changes\u{2026}"));
        // Read with the rights of the person, and as the administrator when the padlock is open: either may be allowed.
        if (common.elevate.isUnlocked()) {
            common.elevate.runCapture(self.window.window.as(gtk.Window), t("Read what has changed since boot."), &.{ "dkfreeze", "changes", "--json" }, FreezePage, onChangesElevated, self);
        } else {
            common.proc.run(FreezePage, self.guard, &.{ "dkfreeze", "changes", "--json" }, onChangesRead);
        }
    }

    fn onChangesElevated(self: *FreezePage, outcome: common.elevate.Outcome, out: []const u8) void {
        if (self.closed) return;
        self.showChanges(outcome == .ok, out);
    }

    fn onChangesRead(self: *FreezePage, ok: bool, out: []const u8) void {
        if (self.closed) return;
        self.showChanges(ok, out);
    }

    fn showChanges(self: *FreezePage, ok: bool, out: []const u8) void {
        const buffer = self.changes_view.getBuffer();
        if (!ok) {
            buffer.setText("", 0);
            self.status.setText(t("The changes could not be read. Unlock the padlock and try again."));
            return;
        }
        var parsed = parseChanges(gpa, out) catch {
            self.status.setText(t("dkfreeze answered in a form this page does not know."));
            return;
        };
        defer parsed.deinit();
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        // A long list is cut: the page is for a look, `dkfreeze changes` has all of it.
        const shown = @min(parsed.value.changes.len, 2000);
        for (parsed.value.changes[0..shown]) |c| text.print(gpa, "{s} {s}\n", .{ c.type, c.path }) catch break;
        if (shown < parsed.value.changes.len) text.print(gpa, "\u{2026} and {d} more (dkfreeze changes lists them all)\n", .{parsed.value.changes.len - shown}) catch {};
        buffer.setText(@ptrCast(text.items.ptr), @intCast(text.items.len));
        var buf: [120]u8 = undefined;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "{d} change(s) since boot (A added, M modified, D deleted).", .{parsed.value.count}, 0) catch "");
    }
};
