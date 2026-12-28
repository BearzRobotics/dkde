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
    /// Calendars the last "Find" turned up, as buttons.
    found_box: *gtk.Box,
    find_button: *gtk.Button,
    add_button: *gtk.Button,
    /// The search in progress, if any.
    searching: ?*Find = null,
    /// The keyring call of an account being added, if one is under way.
    keying: ?*KeyJob = null,
    /// The question about removing an account, while it is open: told (`page = null`) when this page goes first.
    asking: ?*Ask = null,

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
            .found_box = gtk.Box.new(.vertical, 4),
            .find_button = gtk.Button.newWithLabel(common.tr("Find my calendars")),
            .add_button = gtk.Button.newWithLabel(common.tr("Add calendar server")),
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

        const add_button = self.add_button;
        add_button.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(add_button, *Section, &onAdd, self, .{});
        self.find_button.as(gtk.Widget).setTooltipText(common.tr("Asks the server (once, now) which calendars this user has, so you only need the server's address. Fill in the address, user name and password first."));
        _ = gtk.Button.signals.clicked.connect(self.find_button, *Section, &onFind, self, .{});
        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.append(self.find_button.as(gtk.Widget));
        buttons.append(add_button.as(gtk.Widget));
        buttons.as(gtk.Widget).setHalign(.start);
        page.append(buttons.as(gtk.Widget));
        page.append(self.found_box.as(gtk.Widget));

        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));
        self.reload();
    }

    fn onDestroy(_: *gtk.Box, self: *Section) callconv(.c) void {
        // A search still running finishes by freeing itself, touching nothing of the page.
        if (self.searching) |f| f.job.abandoned = true;
        if (self.keying) |k| k.job.abandoned = true;
        if (self.asking) |ask| ask.page = null;
        gpa.destroy(self);
    }

    const Ask = struct { page: ?*Section, id: [:0]u8 };

    // ---- finding the calendars of an address --------------------------------------------------------

    /// One search, run away from the window (it waits for the network). It owns copies of what it needs.
    const Find = struct {
        job: common.background.Job = .{ .work = work, .finish = finish },
        page: *Section,
        url: [:0]u8,
        user: [:0]u8,
        password: [:0]u8,
        found: ?[]common.davdiscover.Found = null,
        err: ?anyerror = null,

        fn work(job: *common.background.Job) void {
            const f: *Find = @fieldParentPtr("job", job);
            var threaded = std.Io.Threaded.init(gpa, .{});
            defer threaded.deinit();
            if (common.davdiscover.find(gpa, threaded.io(), f.url, .{ .user = f.user, .password = f.password })) |list| {
                f.found = list;
            } else |e| f.err = e;
        }

        fn release(f: *Find) void {
            std.crypto.secureZero(u8, f.password);
            gpa.free(f.password);
            gpa.free(f.user);
            gpa.free(f.url);
            if (f.found) |l| common.davdiscover.freeFound(gpa, l);
            gpa.destroy(f);
        }

        fn finish(job: *common.background.Job) void {
            const f: *Find = @fieldParentPtr("job", job);
            defer f.release();
            if (job.abandoned) return;
            const page = f.page;
            page.searching = null;
            page.find_button.as(gtk.Widget).setSensitive(1);
            if (f.found) |list| {
                page.showFound(list);
            } else page.say(describeFind(f.err orelse error.ServerError));
        }
    };

    /// One call to the keyring (Secret Service), run away from the window: a keyring that is locked, slow or gone
    /// waits up to several seconds, and Settings must go on answering meanwhile.
    const KeyJob = struct {
        job: common.background.Job = .{ .work = work, .finish = finish },
        /// Null for a job nobody waits for (a password forgotten after the account is gone).
        page: ?*Section,
        op: enum { store, forget },
        id: [:0]u8,
        password: [:0]u8,
        name: [:0]u8,
        url: [:0]u8,
        user: [:0]u8,
        err: ?caldav.KeyError = null,

        fn make(page: ?*Section, op: @FieldType(KeyJob, "op"), id: []const u8, password: []const u8, name: []const u8, url: []const u8, user: []const u8) ?*KeyJob {
            return create(page, op, id, password, name, url, user) catch null;
        }

        fn create(page: ?*Section, op: @FieldType(KeyJob, "op"), id: []const u8, password: []const u8, name: []const u8, url: []const u8, user: []const u8) !*KeyJob {
            const k = try gpa.create(KeyJob);
            errdefer gpa.destroy(k);
            const id_z = try gpa.dupeSentinel(u8, id, 0);
            errdefer gpa.free(id_z);
            const password_z = try gpa.dupeSentinel(u8, password, 0);
            errdefer gpa.free(password_z);
            const name_z = try gpa.dupeSentinel(u8, name, 0);
            errdefer gpa.free(name_z);
            const url_z = try gpa.dupeSentinel(u8, url, 0);
            errdefer gpa.free(url_z);
            const user_z = try gpa.dupeSentinel(u8, user, 0);
            k.* = .{ .page = page, .op = op, .id = id_z, .password = password_z, .name = name_z, .url = url_z, .user = user_z };
            return k;
        }

        fn work(job: *common.background.Job) void {
            const k: *KeyJob = @fieldParentPtr("job", job);
            switch (k.op) {
                .store => caldav.storePassword(gpa, k.id, k.password) catch |e| {
                    k.err = e;
                },
                .forget => caldav.forgetPassword(k.id) catch {},
            }
        }

        fn release(k: *KeyJob) void {
            std.crypto.secureZero(u8, k.password);
            gpa.free(k.password);
            gpa.free(k.id);
            gpa.free(k.name);
            gpa.free(k.url);
            gpa.free(k.user);
            gpa.destroy(k);
        }

        fn finish(job: *common.background.Job) void {
            const k: *KeyJob = @fieldParentPtr("job", job);
            defer k.release();
            if (k.op == .forget) return;
            // The window has gone, or the page was left: the password was stored for an account that will not be added.
            if (job.abandoned) {
                if (k.err == null) forgetLater(k.id);
                return;
            }
            const page = k.page.?;
            page.keying = null;
            page.add_button.as(gtk.Widget).setSensitive(1);
            if (k.err) |e| return page.say(caldav.describeKey(e));
            var cfg = common.Config.load(gpa, "dkde.toml") catch {
                forgetLater(k.id);
                return page.say("dkde.toml could not be read.");
            };
            defer cfg.deinit();
            caldav.saveAccount(gpa, &cfg, .{ .id = k.id, .name = k.name, .url = k.url, .user = k.user }) catch |e| {
                forgetLater(k.id);
                return page.say(@errorName(e));
            };
            page.name_entry.as(gtk.Editable).setText("");
            page.url_entry.as(gtk.Editable).setText("");
            page.user_entry.as(gtk.Editable).setText("");
            page.pass_entry.as(gtk.Editable).setText("");
            page.say("Added. Open dkde-calendar and choose Sync now (Options menu) to bring its events in.");
            page.reload();
        }
    };

    /// Removes the stored password of `id` without waiting for the keyring.
    fn forgetLater(id: []const u8) void {
        const k = KeyJob.make(null, .forget, id, "", "", "", "") orelse return;
        _ = k.job.start(0);
    }

    fn describeFind(err: anyerror) []const u8 {
        return switch (err) {
            error.AuthFailed => "The server refused the user name or password.",
            error.NoCalendars => "The server answered, but this user has no calendars there.",
            error.OtherServer => "That address sends the sign-in on to another server, which is not done. Enter the other server's address.",
            error.NotHttps => "Use an https:// address (http is only accepted for this computer).",
            error.TimedOut => "The server did not answer in time.",
            error.BadUrl => "That is not a usable address.",
            else => "The server did not give a list of calendars. Try the address of one calendar instead.",
        };
    }

    fn makeFind(page: *Section, url: []const u8, user: []const u8, password: []const u8) !*Find {
        const f = try gpa.create(Find);
        errdefer gpa.destroy(f);
        const url_z = try gpa.dupeSentinel(u8, url, 0);
        errdefer gpa.free(url_z);
        const user_z = try gpa.dupeSentinel(u8, user, 0);
        errdefer gpa.free(user_z);
        const password_z = try gpa.dupeSentinel(u8, password, 0);
        f.* = .{ .page = page, .url = url_z, .user = user_z, .password = password_z };
        return f;
    }

    fn onFind(_: *gtk.Button, self: *Section) callconv(.c) void {
        if (self.searching != null) return;
        const url = (caldav.normalizeUrl(gpa, std.mem.span(self.url_entry.as(gtk.Editable).getText())) catch null) orelse
            return self.say("Enter the server's address, starting with https://");
        defer gpa.free(url);
        const user = std.mem.trim(u8, std.mem.span(self.user_entry.as(gtk.Editable).getText()), " \t");
        if (user.len == 0) return self.say("Enter the user name.");
        const password = std.mem.span(self.pass_entry.as(gtk.Editable).getText());
        if (password.len == 0) return self.say("Enter the password.");
        const f = makeFind(self, url, user, password) catch return self.say("Out of memory.");
        self.searching = f;
        self.find_button.as(gtk.Widget).setSensitive(0);
        self.clearFound();
        self.say("Asking the server...");
        if (f.job.start(300) == .finished) return; // finish has run and freed it
    }

    fn clearFound(self: *Section) void {
        common.widgets.clear(self.found_box);
    }

    const FoundCtx = struct { page: *Section, name: [:0]u8, url: [:0]u8 };

    fn showFound(self: *Section, list: []common.davdiscover.Found) void {
        self.clearFound();
        self.say(if (list.len == 1) "Found 1 calendar. Choose it, then Add calendar server." else "Found these calendars. Choose one, then Add calendar server (add the others the same way).");
        for (list) |item| {
            const ctx = gpa.create(FoundCtx) catch return;
            const name_z = gpa.dupeSentinel(u8, item.name, 0) catch return gpa.destroy(ctx);
            const url_z = gpa.dupeSentinel(u8, item.url, 0) catch {
                gpa.free(name_z);
                return gpa.destroy(ctx);
            };
            ctx.* = .{ .page = self, .name = name_z, .url = url_z };
            var buf: [300]u8 = undefined;
            const button = gtk.Button.newWithLabel(std.fmt.bufPrintSentinel(&buf, "{s}   {s}", .{ item.name, item.url }, 0) catch "calendar");
            button.as(gtk.Widget).setHalign(.start);
            _ = gtk.Widget.signals.destroy.connect(button, *FoundCtx, &onFoundDestroy, ctx, .{});
            _ = gtk.Button.signals.clicked.connect(button, *FoundCtx, &onFoundPicked, ctx, .{});
            self.found_box.append(button.as(gtk.Widget));
        }
    }

    fn onFoundDestroy(_: *gtk.Button, ctx: *FoundCtx) callconv(.c) void {
        gpa.free(ctx.name);
        gpa.free(ctx.url);
        gpa.destroy(ctx);
    }

    fn onFoundPicked(_: *gtk.Button, ctx: *FoundCtx) callconv(.c) void {
        ctx.page.name_entry.as(gtk.Editable).setText(ctx.name);
        ctx.page.url_entry.as(gtk.Editable).setText(ctx.url);
        ctx.page.say("Chosen. Press Add calendar server to keep it.");
    }

    fn say(self: *Section, text: []const u8) void {
        var buf: [500]u8 = undefined;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "");
    }

    const RowCtx = struct { page: *Section, id: [:0]u8 };

    fn reload(self: *Section) void {
        common.widgets.clear(self.list);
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

    fn answeredRemove(ask: *Ask, index: c_int) void {
        defer gpa.destroy(ask);
        defer gpa.free(ask.id);
        if (ask.page) |page| page.asking = null;
        if (index != 1) return;
        var cfg = common.Config.load(gpa, "dkde.toml") catch return;
        defer cfg.deinit();
        // The page may have gone while the question was open (`page` is null then): the account is still removed.
        caldav.removeAccountKeepingPassword(gpa, &cfg, ask.id) catch |e| return if (ask.page) |page| page.say(@errorName(e));
        forgetLater(ask.id);
        const page = ask.page orelse return;
        page.say("Removed. The events already synced stay in your calendar; delete the calendar there to remove them.");
        page.reload();
    }

    fn onRemove(button: *gtk.Button, ctx: *RowCtx) callconv(.c) void {
        if (ctx.page.asking != null) return;
        const ask = gpa.create(Ask) catch return;
        ask.* = .{ .page = ctx.page, .id = gpa.dupeSentinel(u8, ctx.id, 0) catch {
            gpa.destroy(ask);
            return;
        } };
        ctx.page.asking = ask;
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        common.dialogs.choose(parent, common.tr("Remove this calendar server?"), common.tr("Its password is removed from the keyring. Events already synced stay in your calendar."), &.{ "Cancel", "Remove" }, 0, Ask, answeredRemove, ask);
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

        if (self.keying != null) return;
        var idbuf: [32]u8 = undefined;
        const id = common.events.newId(&idbuf, glib.getRealTime());
        // The password first: an account that cannot be synced is not added. The keyring is asked away from
        // the window; `KeyJob.finish` saves the account when it answers.
        const k = KeyJob.make(self, .store, id, password, name, url, user) orelse return self.say("Out of memory.");
        self.keying = k;
        self.add_button.as(gtk.Widget).setSensitive(0);
        self.say("Saving the password in the keyring...");
        if (k.job.start(300) == .finished) return; // finish has run and freed it
    }
};
