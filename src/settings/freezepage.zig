// SPDX-License-Identifier: GPL-2.0-or-later
//! The Reset on reboot page (System, in Settings): a front end for dkfreeze, the tool that puts an overlay over
//! a read-only root so that every reboot brings the computer back as it was. dkfreeze is optional: where it is
//! not installed the page says so and shows nothing else. Reading its state (`dkfreeze status --json`) needs no
//! rights; every change goes through `common.elevate` (the padlock in the header covers it), and is one
//! dkfreeze command, so the rules stay in dkfreeze.

const std = @import("std");
const gtk = @import("gtk4");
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

const profiles = [_][:0]const u8{ "protect", "lab", "public" };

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
        self.* = .{
            .window = window,
            .guard = undefined,
            .summary = gtk.Label.new(""),
            .status = gtk.Label.new(""),
            .profile = gtk.DropDown.newFromStrings(@ptrCast(&names)),
            .kept = gtk.ListBox.new(),
            .folder = gtk.Entry.new(),
            .at = gtk.Entry.new(),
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
            .cancelled => self.status.setText(t("Not applied.")),
            .failed => {
                var buf: [400]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{message}, 0) catch "";
                common.dialogs.showError(self.window.window.as(gtk.Window), t("dkfreeze could not do that"), text);
                self.status.setText(t("Not applied."));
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
};
