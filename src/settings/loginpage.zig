// SPDX-License-Identifier: GPL-2.0-or-later
//! Settings > Login screen: how dkde-greeter (the login screen greetd shows) looks. It edits
//! /etc/dkde/greeter.toml, which is the administrator's, so the page works on a copy in the user's
//! cache and "Apply" writes that copy over the real file as the administrator. Keys the page does not
//! show, and comments, stay (the copy is edited with the same code as every other settings file).
//! The two choices that belong to the signed-in account (share my background and picture) are
//! written to the account's own dkde.toml and need no administrator.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");
const common = @import("common");

const win = @import("window.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.loginpage);

pub const system_file = "/etc/dkde/greeter.toml";
const greetd_file = "/etc/greetd/config.toml";

pub const LoginPage = struct {
    window: *SettingsWindow,
    cfg: common.Config,
    work_path: [:0]u8,
    body: *gtk.Box,
    status: *gtk.Label,
    /// The login screen's file exists and could not be read: the copy lacks what it holds, so it must
    /// not replace the file.
    unreadable: bool = false,
    /// The page was destroyed: an administrator command that finishes later must not touch its widgets.
    closed: bool = false,

    /// The page lives as long as the window: the controls keep pointers to `cfg`.
    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = SettingsWindow.newPage(common.tr("Login screen"));
        const self = gpa.create(LoginPage) catch @panic("OOM");
        self.* = .{
            .window = window,
            .cfg = undefined,
            .work_path = workPath(),
            .body = gtk.Box.new(.vertical, 12),
            .status = gtk.Label.new(""),
        };
        _ = gtk.Widget.signals.destroy.connect(page, *LoginPage, &onDestroy, self, .{});
        self.copyCurrent();
        self.cfg = common.Config.load(gpa, "greeter.toml") catch @panic("greeter.toml");
        self.reloadCopy();
        page.append(self.body.as(gtk.Widget));
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));
        const bar = gtk.Box.new(.horizontal, 8);
        const apply = gtk.Button.newWithLabel(common.tr("Apply to the login screen"));
        apply.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(apply, *LoginPage, &onApply, self, .{});
        const reset = gtk.Button.newWithLabel(common.tr("Restore the defaults"));
        _ = gtk.Button.signals.clicked.connect(reset, *LoginPage, &onReset, self, .{});
        common.elevate.gate(apply.as(gtk.Widget));
        common.elevate.gate(reset.as(gtk.Widget));
        bar.append(apply.as(gtk.Widget));
        bar.append(reset.as(gtk.Widget));
        page.append(bar.as(gtk.Widget));
        self.fill();
        return page;
    }

    /// Only the flag: the children are going away in this same call.
    fn onDestroy(_: *gtk.Box, self: *LoginPage) callconv(.c) void {
        self.closed = true;
    }

    fn workPath() [:0]u8 {
        const dir = std.fmt.allocPrint(
            gpa,
            "{s}/dkde",
            .{std.mem.span(glib.getUserCacheDir())},
        ) catch @panic("OOM");
        defer gpa.free(dir);
        const dir_z = gpa.dupeSentinel(u8, dir, 0) catch @panic("OOM");
        defer gpa.free(dir_z);
        _ = glib.mkdirWithParents(dir_z, 0o755);
        return std.fmt.allocPrintSentinel(gpa, "{s}/greeter-edit.toml", .{dir}, 0) catch @panic("OOM");
    }

    /// The copy starts as what is in /etc/dkde now (nothing, if there is no such file).
    fn copyCurrent(self: *LoginPage) void {
        self.unreadable = false;
        const found = common.fsio.readFile(gpa, system_file, 256 * 1024) catch |err| blk: {
            log.warn("cannot read {s}: {s}", .{ system_file, @errorName(err) });
            self.unreadable = true;
            self.sayUnreadable();
            break :blk null;
        };
        const text = found orelse gpa.dupe(u8, "") catch return;
        defer gpa.free(text);
        common.fsio.writeFileAtomic(self.work_path, text) catch |err| log.warn("cannot make the working copy: {s}", .{@errorName(err)});
    }

    fn sayUnreadable(self: *LoginPage) void {
        self.status.setText(common.tr("/etc/dkde/greeter.toml exists but cannot be read, so it is not changed here. Check its permissions and size."));
    }

    fn reloadCopy(self: *LoginPage) void {
        self.cfg.user_path_override = self.work_path;
        self.cfg.reload() catch |err| log.warn("{s}: {s}", .{ self.work_path, @errorName(err) });
    }

    // ---- the controls ----

    fn fill(self: *LoginPage) void {
        common.widgets.clear(self.body);
        const w = self.window;
        const body = self.body;

        if (greetdNote()) |n| {
            const label = gtk.Label.new(n);
            label.setXalign(0);
            label.setWrap(1);
            label.as(gtk.Widget).addCssClass("dim-label");
            body.append(label.as(gtk.Widget));
        }

        heading(body, common.tr("Layout"));
        SettingsWindow.addRowDesc(body, common.tr("Style"), common.tr("A list shows every account; the chosen one opens for its password. The box shows one account with arrows between them."), self.labelled("layout", "style", &.{
            .{ "list", common.tr("List of accounts") },
            .{ "card", common.tr("One login box") },
        }, "list").as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Position"), null, self.labelled("layout", "position", &.{
            .{ "left", common.tr("Left") },
            .{ "center", common.tr("Centre") },
            .{ "bottom-left", common.tr("Bottom left") },
            .{ "bottom-right", common.tr("Bottom right") },
            .{ "top-left", common.tr("Top left") },
        }, "left").as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Width"), common.tr("Of the list or the box, in pixels."), w.spin(&self.cfg, "layout", "width", 240, 600, 320).as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Rounded corners"), common.tr("How round the list, the box and the password field are, in pixels. 0 is square."), w.spin(&self.cfg, "layout", "corner-radius", 0, 24, 10).as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Computer name"), common.tr("Shown at the top left."), w.toggle(&self.cfg, "layout", "show-hostname", true).as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Pictures"), common.tr("Each account's picture, or its initial."), w.toggle(&self.cfg, "layout", "show-avatar", false).as(gtk.Widget));

        heading(body, common.tr("Background"));
        SettingsWindow.addRowDesc(body, common.tr("Each account's own background"), common.tr("Shows the desktop background of the account that is chosen. Each account can turn this off for itself below."), w.toggle(&self.cfg, "theme", "user-background", true).as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Background picture"), common.tr("Used when an account has none (or this is off). A path to a picture; empty shows the colour."), w.textEntry(&self.cfg, "theme", "background", "").as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Logo"), common.tr("A small picture in the bottom corner. A path; empty for none."), w.textEntry(&self.cfg, "theme", "logo", "").as(gtk.Widget));

        heading(body, common.tr("Colours"));
        self.colourRow("Accent", "accent", "Buttons, the chosen account and the entry field's outline.");
        self.colourRow("Background", "background", "Behind everything, when there is no picture.");
        self.colourRow("Accounts and box", "card", "The bubbles and the login box. Transparent colours let the picture through.");
        self.colourRow("Text", "text", "");
        self.colourRow("Top bar", "panel", "");

        heading(body, common.tr("Top bar"));
        const items = self.indicatorsRow();
        SettingsWindow.addRowDesc(body, common.tr("Shown"), common.tr("The desktop choice appears here only in the one-box style; in the list it is a button on the chosen account."), items.as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Clock"), null, self.labelled("indicators", "clock-format", &.{
            .{ "%H:%M", common.tr("24-hour") },
            .{ "%I:%M %p", common.tr("12-hour") },
        }, "%H:%M").as(gtk.Widget));

        heading(body, common.tr("For your account"));
        SettingsWindow.addRowDesc(body, common.tr("Show my desktop background"), common.tr("Leaves a small copy of it where the login screen can read it. Takes effect the next time you sign in."), w.toggle(&w.shared, "greeter", "share-background", true).as(gtk.Widget));
        SettingsWindow.addRowDesc(body, common.tr("Show my picture"), common.tr("Your profile picture, the same way."), w.toggle(&w.shared, "greeter", "share-picture", true).as(gtk.Widget));
    }

    fn heading(body: *gtk.Box, title: [:0]const u8) void {
        const l = gtk.Label.new(title);
        l.setXalign(0);
        l.as(gtk.Widget).addCssClass("heading");
        l.as(gtk.Widget).setMarginTop(8);
        body.append(l.as(gtk.Widget));
    }

    /// Why the settings might do nothing, when greetd is not set up to use this login screen.
    fn greetdNote() ?[:0]const u8 {
        const text = (common.fsio.readFile(gpa, greetd_file, 64 * 1024) catch null) orelse
            return common.tr("greetd is not set up on this computer, so there is no login screen to change yet.");
        defer gpa.free(text);
        if (std.mem.indexOf(u8, text, "dkde-greeter") == null)
            return common.tr("greetd here runs a different login screen. These settings only change dkde's own.");
        return null;
    }

    // ---- a drop-down with names for the values it stores ----

    const Pair = struct { []const u8, [:0]const u8 };

    const Choice = struct {
        page: *LoginPage,
        group: [:0]const u8,
        key: [:0]const u8,
        values: []const []const u8,
    };

    fn labelled(self: *LoginPage, group: [:0]const u8, key: [:0]const u8, pairs: []const Pair, default: []const u8) *gtk.Widget {
        const strings = gtk.StringList.new(null);
        const values = gpa.alloc([]const u8, pairs.len) catch @panic("OOM");
        for (pairs, 0..) |p, i| {
            strings.append(p[1].ptr);
            values[i] = p[0];
        }
        const dd = gtk.DropDown.new(strings.as(@import("gio2").ListModel), null);
        const current = self.cfg.getString(gpa, group, key, default) catch null;
        defer if (current) |c| gpa.free(c);
        for (pairs, 0..) |p, i| if (std.mem.eql(u8, current orelse default, p[0])) dd.setSelected(@intCast(i));
        const ctx = gpa.create(Choice) catch @panic("OOM");
        ctx.* = .{ .page = self, .group = group, .key = key, .values = values };
        _ = gobject.Object.signals.notify.connect(dd, *Choice, &onChoice, ctx, .{ .detail = "selected" });
        return dd.as(gtk.Widget);
    }

    fn onChoice(dd: *gtk.DropDown, _: *gobject.ParamSpec, c: *Choice) callconv(.c) void {
        const i = dd.getSelected();
        if (i >= c.values.len) return;
        const value = gpa.dupeSentinel(u8, c.values[i], 0) catch return;
        defer gpa.free(value);
        c.page.cfg.setString(c.group, c.key, value) catch |err| log.warn("cannot save {s}: {s}", .{ c.key, @errorName(err) });
        c.page.status.setText(common.tr("Not applied yet."));
    }

    // ---- colours ----

    const Colour = struct { page: *LoginPage, key: [:0]const u8 };

    fn colourRow(self: *LoginPage, label: [:0]const u8, key: [:0]const u8, desc: [:0]const u8) void {
        const current = self.cfg.getString(gpa, "colors", key, "") catch null;
        defer if (current) |c| gpa.free(c);
        var buf: [96]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{current orelse ""}, 0) catch "";
        var rgba: gdk.RGBA = .{ .f_red = 0, .f_green = 0, .f_blue = 0, .f_alpha = 1 };
        _ = rgba.parse(z);
        const ctx = gpa.create(Colour) catch @panic("OOM");
        ctx.* = .{ .page = self, .key = key };
        const button = common.colorpicker.Button.new(rgba, true, label, Colour, onColour, ctx);
        SettingsWindow.addRowDesc(self.body, label, if (desc.len > 0) desc else null, button.as(gtk.Widget));
    }

    fn onColour(c: *Colour, rgba: gdk.RGBA) void {
        const text = rgba.toString();
        defer glib.free(text);
        c.page.cfg.setString("colors", c.key, std.mem.span(text)) catch |err| log.warn("cannot save {s}: {s}", .{ c.key, @errorName(err) });
        c.page.status.setText(common.tr("Not applied yet."));
    }

    // ---- the indicators in the top bar: which of session, power and clock ----

    const names = [_][:0]const u8{ "session", "keyboard", "power", "clock" };

    const Indicators = struct { page: *LoginPage, switches: [4]*gtk.Switch = undefined };

    fn indicatorsRow(self: *LoginPage) *gtk.Box {
        const row = gtk.Box.new(.horizontal, 12);
        const ctx = gpa.create(Indicators) catch @panic("OOM");
        ctx.* = .{ .page = self };
        const listed = self.cfg.getStringList(gpa, "indicators", "items") catch null;
        defer if (listed) |l| common.config.freeStringList(gpa, l);
        const titles = [_][:0]const u8{ common.tr("Desktop"), common.tr("Keyboard"), common.tr("Power"), common.tr("Clock") };
        for (names, 0..) |name, i| {
            var on = listed == null;
            if (listed) |l| for (l) |item| if (std.mem.eql(u8, item, name)) {
                on = true;
            };
            const sw = gtk.Switch.new();
            sw.setActive(@intFromBool(on));
            sw.as(gtk.Widget).setValign(.center);
            ctx.switches[i] = sw;
            _ = gobject.Object.signals.notify.connect(sw, *Indicators, &onIndicator, ctx, .{ .detail = "active" });
            row.append(gtk.Label.new(titles[i]).as(gtk.Widget));
            row.append(sw.as(gtk.Widget));
        }
        return row;
    }

    fn onIndicator(_: *gtk.Switch, _: *gobject.ParamSpec, c: *Indicators) callconv(.c) void {
        var chosen: [4][]const u8 = undefined;
        var n: usize = 0;
        for (names, 0..) |name, i| if (c.switches[i].getActive() != 0) {
            chosen[n] = name;
            n += 1;
        };
        c.page.cfg.setStringList("indicators", "items", chosen[0..n]) catch |err| log.warn("cannot save the indicators: {s}", .{@errorName(err)});
        c.page.status.setText(common.tr("Not applied yet."));
    }

    // ---- apply and restore ----

    /// The copy replaces the real file in one step, made by the administrator: a temporary file
    /// beside it, then a rename, so the login screen never reads half of it.
    fn onApply(_: *gtk.Button, self: *LoginPage) callconv(.c) void {
        if (self.unreadable) return self.sayUnreadable();
        const text = (common.fsio.readFile(gpa, self.work_path, 256 * 1024) catch null) orelse {
            self.status.setText(common.tr("The changes could not be read back."));
            return;
        };
        defer gpa.free(text);
        const script = "mkdir -p /etc/dkde && cat > " ++ system_file ++ ".new && chmod 644 " ++ system_file ++ ".new && mv " ++ system_file ++ ".new " ++ system_file;
        self.status.setText(common.tr("Waiting for the administrator\u{2026}"));
        common.elevate.run(self.window.window.as(gtk.Window), common.tr("Change the login screen."), &.{ "sh", "-c", script }, text, LoginPage, onApplied, self);
    }

    fn onApplied(self: *LoginPage, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) return;
        switch (outcome) {
            .ok => self.status.setText(common.tr("Applied. The login screen shows it the next time it appears.")),
            .cancelled => self.status.setText(common.tr("Not applied.")),
            .failed => {
                var buf: [400]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{message}, 0) catch "";
                common.dialogs.showError(self.window.window.as(gtk.Window), common.tr("The login screen could not be changed"), text);
                self.status.setText(common.tr("Not applied."));
            },
        }
    }

    fn onReset(_: *gtk.Button, self: *LoginPage) callconv(.c) void {
        self.status.setText(common.tr("Waiting for the administrator\u{2026}"));
        common.elevate.run(self.window.window.as(gtk.Window), common.tr("Restore the login screen's defaults."), &.{ "rm", "-f", system_file }, "", LoginPage, onResetDone, self);
    }

    fn onResetDone(self: *LoginPage, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) return;
        if (outcome == .failed) {
            var buf: [400]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{message}, 0) catch "";
            common.dialogs.showError(self.window.window.as(gtk.Window), common.tr("The defaults could not be restored"), text);
        }
        if (outcome != .ok) return;
        self.copyCurrent();
        self.reloadCopy();
        self.fill();
        self.status.setText(common.tr("The defaults are back."));
    }
};
