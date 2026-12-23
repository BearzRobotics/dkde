// SPDX-License-Identifier: GPL-2.0-or-later
//! The CalDAV part of the Online accounts page: calendars on a server (Radicale, Nextcloud, Baïkal, Xandikos,
//! Fastmail...) that dkde-calendar syncs both ways. The password goes to the desktop's keyring and nowhere else;
//! see src/common/caldav.zig. Nothing is contacted from this page: the sync is Sync now in dkde-calendar.

const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const common = @import("common");

const win = @import("window.zig");
const SettingsWindow = win.SettingsWindow;
const caldav = common.caldav;

const gpa = std.heap.c_allocator;

fn margin(w: *gtk.Widget, px: c_int) void {
    w.setMarginTop(px);
    w.setMarginBottom(px);
    w.setMarginStart(px);
    w.setMarginEnd(px);
}

pub const Section = struct {
    list: *gtk.ListBox,
    status: *gtk.Label,
    name_entry: *gtk.Entry,
    url_entry: *gtk.Entry,
    user_entry: *gtk.Entry,
    pass_entry: *gtk.PasswordEntry,

    /// Builds the section at the end of `page`. The section frees itself with the page.
    pub fn build(page: *gtk.Box) void {
        const self = gpa.create(Section) catch @panic("OOM");
        self.* = .{
            .list = gtk.ListBox.new(),
            .status = gtk.Label.new(""),
            .name_entry = gtk.Entry.new(),
            .url_entry = gtk.Entry.new(),
            .user_entry = gtk.Entry.new(),
            .pass_entry = gtk.PasswordEntry.new(),
        };
        _ = gtk.Widget.signals.destroy.connect(page, *Section, &onDestroy, self, .{});

        const heading = gtk.Label.new(common.tr("Calendar servers (CalDAV)"));
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("title-4");
        heading.as(gtk.Widget).setMarginTop(18);
        page.append(heading.as(gtk.Widget));

        const intro = gtk.Label.new(common.tr("Optional. A calendar on your own server or a provider (Radicale, Nextcloud, Baïkal, Xandikos, Fastmail) that stays in step in both directions: what you add or change here goes to the server, and the server's changes come here. It happens when you choose Sync now in dkde-calendar, never by itself. Enter the address of one calendar, the address your server shows for it. The password is kept in your keyring (GNOME Keyring, KeePassXC or another Secret Service), never in a dkde file. Use https; if you and someone else change the same event, the server's version is kept."));
        intro.setXalign(0);
        intro.setWrap(1);
        intro.as(gtk.Widget).addCssClass("dim-label");
        page.append(intro.as(gtk.Widget));

        self.list.as(gtk.Widget).addCssClass("boxed-list");
        self.list.setSelectionMode(.none);
        page.append(self.list.as(gtk.Widget));

        self.name_entry.setPlaceholderText(common.tr("Name, for example Work"));
        self.name_entry.setMaxLength(60);
        self.url_entry.setPlaceholderText("https://cal.example.org/user/calendar/");
        self.user_entry.setPlaceholderText(common.tr("User name"));
        self.user_entry.setMaxLength(200);
        self.pass_entry.setShowPeekIcon(1);
        self.pass_entry.as(gtk.Widget).setTooltipText(common.tr("Password"));
        page.append(self.name_entry.as(gtk.Widget));
        page.append(self.url_entry.as(gtk.Widget));
        page.append(self.user_entry.as(gtk.Widget));
        page.append(self.pass_entry.as(gtk.Widget));

        const add_button = gtk.Button.newWithLabel(common.tr("Add calendar server"));
        add_button.as(gtk.Widget).addCssClass("suggested-action");
        add_button.as(gtk.Widget).setHalign(.start);
        _ = gtk.Button.signals.clicked.connect(add_button, *Section, &onAdd, self, .{});
        page.append(add_button.as(gtk.Widget));

        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));
        self.reload();
    }

    fn onDestroy(_: *gtk.Box, self: *Section) callconv(.c) void {
        gpa.destroy(self);
    }

    fn say(self: *Section, text: []const u8) void {
        var buf: [500]u8 = undefined;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "");
    }

    const RowCtx = struct { page: *Section, id: [:0]u8 };

    fn reload(self: *Section) void {
        while (self.list.as(gtk.Widget).getFirstChild()) |child| self.list.remove(child);
        var cfg = common.Config.load(gpa, "dkde.toml") catch return;
        defer cfg.deinit();
        var accounts = caldav.loadAccounts(gpa, &cfg) catch return;
        defer accounts.deinit();
        if (accounts.items.len == 0) {
            const none = gtk.Label.new(common.tr("No calendar servers."));
            none.setXalign(0);
            margin(none.as(gtk.Widget), 10);
            none.as(gtk.Widget).addCssClass("dim-label");
            self.list.append(none.as(gtk.Widget));
        }
        for (accounts.items) |acct| self.list.append(self.rowFor(acct).as(gtk.Widget));
    }

    fn rowFor(self: *Section, acct: caldav.Account) *gtk.Box {
        const row = gtk.Box.new(.horizontal, 12);
        margin(row.as(gtk.Widget), 8);
        const texts = gtk.Box.new(.vertical, 2);
        texts.as(gtk.Widget).setHexpand(1);
        const name_z = gpa.dupeSentinel(u8, acct.name, 0) catch @panic("OOM");
        defer gpa.free(name_z);
        const title = gtk.Label.new(name_z);
        title.setXalign(0);
        title.setEllipsize(.end);
        texts.append(title.as(gtk.Widget));
        var buf: [400]u8 = undefined;
        const sub = gtk.Label.new(std.fmt.bufPrintSentinel(&buf, "{s}  ·  {s}", .{ acct.user, acct.url }, 0) catch "");
        sub.setXalign(0);
        sub.setEllipsize(.end);
        sub.as(gtk.Widget).addCssClass("dkde-setting-desc");
        texts.append(sub.as(gtk.Widget));
        row.append(texts.as(gtk.Widget));

        const ctx = gpa.create(RowCtx) catch @panic("OOM");
        ctx.* = .{ .page = self, .id = gpa.dupeSentinel(u8, acct.id, 0) catch @panic("OOM") };
        _ = gtk.Widget.signals.destroy.connect(row, *RowCtx, &onRowDestroy, ctx, .{});

        const on = gtk.Switch.new();
        on.setActive(@intFromBool(acct.enabled));
        on.as(gtk.Widget).setValign(.center);
        on.as(gtk.Widget).setTooltipText(common.tr("Sync this calendar"));
        _ = gtk.Switch.signals.state_set.connect(on, *RowCtx, &onSwitch, ctx, .{});
        row.append(on.as(gtk.Widget));

        const remove = gtk.Button.newWithLabel(common.tr("Remove"));
        remove.as(gtk.Widget).setValign(.center);
        remove.as(gtk.Widget).addCssClass("destructive-action");
        _ = gtk.Button.signals.clicked.connect(remove, *RowCtx, &onRemove, ctx, .{});
        row.append(remove.as(gtk.Widget));
        return row;
    }

    fn onRowDestroy(_: *gtk.Box, ctx: *RowCtx) callconv(.c) void {
        gpa.free(ctx.id);
        gpa.destroy(ctx);
    }

    fn onSwitch(_: *gtk.Switch, state: c_int, ctx: *RowCtx) callconv(.c) c_int {
        const self = ctx.page;
        var cfg = common.Config.load(gpa, "dkde.toml") catch return 0;
        defer cfg.deinit();
        var accounts = caldav.loadAccounts(gpa, &cfg) catch return 0;
        defer accounts.deinit();
        for (accounts.items) |a| if (std.mem.eql(u8, a.id, ctx.id)) {
            var changed = a;
            changed.enabled = state != 0;
            caldav.saveAccount(gpa, &cfg, changed) catch |e| self.say(@errorName(e));
        };
        return 0;
    }

    fn onRemove(button: *gtk.Button, ctx: *RowCtx) callconv(.c) void {
        const Ask = struct {
            page: *Section,
            id: [:0]u8,

            fn answered(ask: *@This(), index: c_int) void {
                defer gpa.destroy(ask);
                defer gpa.free(ask.id);
                if (index != 1) return;
                var cfg = common.Config.load(gpa, "dkde.toml") catch return;
                defer cfg.deinit();
                caldav.removeAccount(gpa, &cfg, ask.id) catch |e| return ask.page.say(@errorName(e));
                ask.page.say("Removed. The events already synced stay in your calendar; delete the calendar there to remove them.");
                ask.page.reload();
            }
        };
        const ask = gpa.create(Ask) catch return;
        ask.* = .{ .page = ctx.page, .id = gpa.dupeSentinel(u8, ctx.id, 0) catch {
            gpa.destroy(ask);
            return;
        } };
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        common.dialogs.choose(parent, common.tr("Remove this calendar server?"), common.tr("Its password is removed from the keyring. Events already synced stay in your calendar."), &.{ "Cancel", "Remove" }, 0, Ask, Ask.answered, ask);
    }

    fn onAdd(_: *gtk.Button, self: *Section) callconv(.c) void {
        const url = (caldav.normalizeUrl(gpa, std.mem.span(self.url_entry.as(gtk.Editable).getText())) catch null) orelse
            return self.say("Enter the calendar's address, starting with https://");
        defer gpa.free(url);
        const user = std.mem.trim(u8, std.mem.span(self.user_entry.as(gtk.Editable).getText()), " \t");
        if (user.len == 0) return self.say("Enter the user name.");
        const password = std.mem.span(self.pass_entry.as(gtk.Editable).getText());
        if (password.len == 0) return self.say("Enter the password.");
        var name: []const u8 = std.mem.trim(u8, std.mem.span(self.name_entry.as(gtk.Editable).getText()), " \t");
        if (name.len == 0) name = "Calendar server";

        var idbuf: [32]u8 = undefined;
        const id = common.events.newId(&idbuf, glib.getRealTime());
        // The password first: an account that cannot be synced is not added.
        caldav.storePassword(gpa, id, password) catch |e| return self.say(caldav.describeKey(e));
        var cfg = common.Config.load(gpa, "dkde.toml") catch return self.say("dkde.toml could not be read.");
        defer cfg.deinit();
        caldav.saveAccount(gpa, &cfg, .{ .id = id, .name = name, .url = url, .user = user }) catch |e| {
            caldav.forgetPassword(id) catch {};
            return self.say(@errorName(e));
        };
        self.name_entry.as(gtk.Editable).setText("");
        self.url_entry.as(gtk.Editable).setText("");
        self.user_entry.as(gtk.Editable).setText("");
        self.pass_entry.as(gtk.Editable).setText("");
        self.say("Added. Open dkde-calendar and choose Sync now (Options menu) to bring its events in.");
        self.reload();
    }
};
