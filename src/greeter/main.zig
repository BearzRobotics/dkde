// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-greeter: the login screen (SPEC.md 5.10). greetd runs it, under a
//! kiosk labwc, as an unprivileged user. It asks greetd to authenticate the
//! chosen account and, on success, to start the dkde session.

const std = @import("std");
const cli = @import("cli");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const common = @import("common");
const safewrite = @import("safewrite.zig");
const pictures = @import("pictures.zig");

const greetd = @import("greetd.zig");
const theme_mod = @import("theme.zig");

/// One login-manager session entry (share/wayland-sessions or share/xsessions).
const Session = struct {
    name: [:0]u8,
    /// The Exec line, run through `sh -c`.
    exec: [:0]u8,
    x11: bool,
    file: []u8,
};

const session_dirs = [_]struct { dir: []const u8, x11: bool }{
    .{ .dir = "/usr/share/wayland-sessions", .x11 = false },
    .{ .dir = "/usr/local/share/wayland-sessions", .x11 = false },
    .{ .dir = "/usr/share/xsessions", .x11 = true },
    .{ .dir = "/usr/local/share/xsessions", .x11 = true },
};

/// Remembers the last session chosen, when the greeter's account may write it.
const last_session_file = "/var/cache/dkde-greeter/last-session";
const layouts = @import("layouts.zig");

/// One account in the list style: its name, picture, and (when chosen) the sign-in box.
const Row = struct {
    greeter: *Greeter,
    index: u32,
    box: *gtk.Box,
    /// Holds the session menu button while this row is the chosen one.
    head_slot: *gtk.Box,
    /// Holds the password field and button while this row is the chosen one.
    reveal: *gtk.Revealer,
    slot: *gtk.Box,
};

/// One entry of the session menu.
const Choice = struct { greeter: *Greeter, index: u32 };

const Greeter = struct {
    allocator: std.mem.Allocator,
    window: *gtk.ApplicationWindow,
    users: *gtk.DropDown,
    names: std.ArrayList([:0]u8) = .empty,
    /// Which of `names` is the guest account, when it is turned on.
    guest_index: ?usize = null,
    sessions_box: *gtk.DropDown,
    theme: theme_mod.Theme = undefined,
    name_label: *gtk.Label = undefined,
    initial: *gtk.Label = undefined,
    wallpaper: *gtk.Picture = undefined,
    clock: *gtk.Label = undefined,
    clock_timer: c_uint = 0,
    /// The on-screen keyboard this screen started (0: none). There is no session bus here, so a second
    /// `dkde-osk toggle` would be a second keyboard: the button ends this one instead.
    osk_pid: glib.Pid = 0,
    sessions: std.ArrayList(Session) = .empty,
    password: *gtk.PasswordEntry,
    message: *gtk.Label,
    button: *gtk.Button,
    // One sign-in conversation with greetd, answered as its replies arrive.
    connection: ?greetd.Connection = null,
    watch: c_uint = 0,
    /// Says, after a while, that greetd has not answered and how to give up.
    hint_timer: c_uint = 0,
    stage: enum { idle, waiting, asking, starting } = .idle,
    talk: greetd.Talk = .{},
    /// What the sign-in system has said in this conversation.
    notes: std.ArrayList(u8) = .empty,
    starting_session: u32 = 0,
    // The list style (the default): one row per account, the chosen one open for the password.
    rows: std.ArrayList(*Row) = .empty,
    choices: std.ArrayList(*Choice) = .empty,
    login_box: *gtk.Box = undefined,
    login_parent: ?*gtk.Box = null,
    session_button: ?*gtk.MenuButton = null,
    /// The keyboard layout chooser; null when the compositor cannot be told.
    layout_drop: ?*gtk.DropDown = null,
    /// xkb's list of layouts (the entries point into its text, which is kept), filling `layout_count`.
    layout_list: [layouts.most]layouts.Layout = undefined,
    layout_count: usize = 0,
    session_parent: ?*gtk.Box = null,
    /// Where each account's remembered session and layout are kept: a folder of the greeter's own, or empty
    /// when it could not be had (the shared folder is used then). See `safewrite.ownFolderBeside`.
    state_dir: ?[:0]u8 = null,

    fn destroy(self: *Greeter) void {
        // The widgets are gone by now: only the connection is closed.
        self.hangUp();
        if (self.clock_timer != 0) _ = glib.Source.remove(self.clock_timer);
        self.theme.deinit(self.allocator);
        if (self.state_dir) |d| self.allocator.free(d);
        self.notes.deinit(self.allocator);
        for (self.names.items) |n| self.allocator.free(n);
        self.names.deinit(self.allocator);
        for (self.sessions.items) |session| {
            self.allocator.free(session.name);
            self.allocator.free(session.exec);
            self.allocator.free(session.file);
        }
        self.sessions.deinit(self.allocator);
        for (self.rows.items) |r| self.allocator.destroy(r);
        self.rows.deinit(self.allocator);
        for (self.choices.items) |c| self.allocator.destroy(c);
        self.choices.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn activate(app: *gtk.Application, self: *App) callconv(.c) void {
        common.style.load(self.allocator) catch {};
        self.greeter = Greeter.create(self.allocator, app) catch |err| {
            std.log.err("cannot create the login screen: {s}", .{@errorName(err)});
            return;
        };
    }

    fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*Greeter {
        const self = try allocator.create(Greeter);
        self.* = .{
            .allocator = allocator,
            .window = gtk.ApplicationWindow.new(app),
            .users = undefined,
            .sessions_box = undefined,
            .password = blk: {
                common.proc.protectMemory();
                break :blk gtk.PasswordEntry.new();
            },
            .message = gtk.Label.new(""),
            .button = gtk.Button.newWithLabel(common.tr("Sign in")),
        };
        self.theme = theme_mod.Theme.load(allocator);
        if (self.theme.user_cache.len > 0) {
            var state_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (safewrite.ownFolderBeside(&state_buf, self.theme.user_cache)) |dir| {
                self.state_dir = allocator.dupeSentinel(u8, dir, 0) catch null;
            } else std.log.warn("no folder of the greeter's own beside {s}: remembered sessions go in the shared folder", .{self.theme.user_cache});
        }
        self.loadUsers();
        self.loadSessions();

        const window = self.window.as(gtk.Window);
        window.setTitle(common.tr("Sign in"));
        window.as(gtk.Widget).addCssClass("dkde-greeter");
        window.fullscreen();

        self.theme.apply(allocator);

        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(allocator);
        for (self.names.items) |n| try names.append(allocator, n);
        const strings = gtk.StringList.new(null);
        for (names.items) |n| strings.append(@ptrCast(n.ptr));
        // The chosen account. The arrows beside the card change it.
        self.users = gtk.DropDown.new(strings.as(gio.ListModel), null);
        _ = gobject.Object.signals.notify.connect(self.users, *Greeter, &onUserChosen, self, .{ .detail = "selected" });

        // The desktop to start: every installed session entry (Wayland and X11).
        const session_names = gtk.StringList.new(null);
        for (self.sessions.items) |sess| session_names.append(sess.name.ptr);
        self.sessions_box = gtk.DropDown.new(session_names.as(gio.ListModel), null);
        self.sessions_box.as(gtk.Widget).setTooltipText(common.tr("Desktop session"));
        self.sessions_box.setSelected(self.preferredSession());

        const overlay = gtk.Overlay.new();
        self.wallpaper = gtk.Picture.new();
        self.wallpaper.setContentFit(.cover);
        self.wallpaper.setCanShrink(1);
        overlay.setChild(self.wallpaper.as(gtk.Widget));
        overlay.addOverlay(self.buildTopPanel());
        overlay.addOverlay(if (self.theme.style == .list) self.buildList() else self.buildCard());
        if (self.theme.logo.len > 0 and std.c.access(self.theme.logo.ptr, std.c.R_OK) == 0) {
            const logo = gtk.Image.newFromFile(self.theme.logo);
            logo.setPixelSize(64);
            logo.as(gtk.Widget).setHalign(.start);
            logo.as(gtk.Widget).setValign(.end);
            logo.as(gtk.Widget).addCssClass("dkde-greeter-logo");
            // Out of the way of a card in that corner.
            if (self.theme.position == .@"bottom-left") logo.as(gtk.Widget).setHalign(.end);
            overlay.addOverlay(logo.as(gtk.Widget));
        }
        window.setChild(overlay.as(gtk.Widget));
        // Escape ends a sign-in that is waiting (a slow or stuck sign-in module) and makes the window ready again.
        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Greeter, &onKey, self, .{});
        window.as(gtk.Widget).addController(keys.as(gtk.EventController));
        self.showUser();
        self.watchLayout();
        window.present();
        _ = self.password.as(gtk.Widget).grabFocus();
        return self;
    }

    /// The bar along the top: the computer's name; the session, the power menu and the clock.
    fn buildTopPanel(self: *Greeter) *gtk.Widget {
        const bar = gtk.Box.new(.horizontal, 10);
        bar.as(gtk.Widget).addCssClass("dkde-greeter-panel");
        bar.as(gtk.Widget).setValign(.start);
        if (self.theme.show_hostname) bar.append(gtk.Label.new(glib.getHostName()).as(gtk.Widget));
        const space = gtk.Box.new(.horizontal, 0);
        space.as(gtk.Widget).setHexpand(1);
        bar.append(space.as(gtk.Widget));
        var placed_session = false;
        for (self.theme.indicators) |item| switch (item) {
            .session => if (!placed_session and self.theme.style == .card) {
                placed_session = true;
                bar.append(self.sessions_box.as(gtk.Widget));
            },
            .keyboard => {
                if (self.layoutChooser()) |w| bar.append(w);
                if (common.proc.hasProgram("dkde-osk")) bar.append(self.keyboardButton());
            },
            .power => if (common.power.system_probe.has_logind(null)) bar.append(self.powerMenu()),
            .clock => {
                self.clock = gtk.Label.new("");
                self.clock.as(gtk.Widget).addCssClass("dkde-numeric");
                bar.append(self.clock.as(gtk.Widget));
                self.tick();
                if (self.clock_timer == 0) self.clock_timer = glib.timeoutAddSeconds(5, onTick, self);
            },
        };
        return bar.as(gtk.Widget);
    }

    /// The keyboard layout to type the password in. Choosing one rewrites the settings file that
    /// dkde-greeter-session gave our compositor, which reads it again at once.
    fn layoutChooser(self: *Greeter) ?*gtk.Widget {
        if (self.layout_drop != null or glib.getenv("DKDE_COMPOSITOR_CONFIG") == null) return null;
        const who = glib.getenv("DKDE_SESSION_COMPOSITOR") orelse return null;
        if (!std.mem.eql(u8, std.mem.span(who), "dkde-compositor")) return null;
        const root = if (glib.getenv("XKB_CONFIG_ROOT")) |r| std.mem.span(r) else "/usr/share/X11/xkb";
        var path_buf: [600]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/rules/base.lst", .{root}, 0) catch return null;
        var data: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents(path.ptr, @ptrCast(&data), &len, null) == 0) return null;
        self.layout_count = layouts.parseList(data[0..len], &self.layout_list).len;
        if (self.layout_count == 0) return null;
        if (self.layout_count == self.layout_list.len) std.log.warn("{s} lists more than {d} layouts; the rest are not offered", .{ path, self.layout_list.len });
        const names = gtk.StringList.new(null);
        var buf: [256]u8 = undefined;
        const system = std.mem.span(glib.getenv("XKB_DEFAULT_LAYOUT") orelse "us");
        if (std.fmt.bufPrintSentinel(&buf, "{s} ({s})", .{ common.tr("System"), system }, 0)) |label| names.append(label.ptr) else |_| names.append(common.tr("System"));
        for (self.layout_list[0..self.layout_count]) |l| {
            // Every layout takes one place in the list, whatever its name: the chosen index is used to find it.
            const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{l.name}, 0) catch (std.fmt.bufPrintSentinel(&buf, "{s}", .{l.code}, 0) catch @as([:0]const u8, ""));
            names.append(name.ptr);
        }
        const drop = gtk.DropDown.new(names.as(gio.ListModel), null);
        drop.setExpression(gtk.PropertyExpression.new(gtk.StringObject.getGObjectType(), null, "string").as(gtk.Expression));
        drop.setEnableSearch(1);
        drop.as(gtk.Widget).setTooltipText(common.tr("Keyboard layout"));
        _ = gobject.Object.signals.notify.connect(drop, *Greeter, &onLayoutChosen, self, .{ .detail = "selected" });
        self.layout_drop = drop;
        return drop.as(gtk.Widget);
    }

    /// The code of the chosen layout; empty for the system's.
    fn chosenLayout(self: *Greeter) []const u8 {
        const drop = self.layout_drop orelse return "";
        const i = drop.getSelected();
        return if (i == 0 or i > self.layout_count) "" else self.layout_list[i - 1].code;
    }

    fn onLayoutChosen(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *Greeter) callconv(.c) void {
        const path = std.mem.span(glib.getenv("DKDE_COMPOSITOR_CONFIG") orelse return);
        const code = self.chosenLayout();
        const layout = if (code.len > 0) code else std.mem.span(glib.getenv("XKB_DEFAULT_LAYOUT") orelse "us");
        const variant = if (code.len > 0) "" else if (glib.getenv("XKB_DEFAULT_VARIANT")) |v| std.mem.span(v) else "";
        var buf: [400]u8 = undefined;
        const text = layouts.config(&buf, layout, variant) orelse return;
        std.log.scoped(.greeter).debug("keyboard layout '{s}', variant '{s}' written to {s}", .{ layout, variant, path });
        common.fsio.writeFileAtomic(path, text) catch |err| std.log.warn("cannot set the keyboard layout: {s}", .{@errorName(err)});
        _ = self.password.as(gtk.Widget).grabFocus();
    }

    /// The layout `user` last signed in with, beside their remembered session.
    fn layoutFileOf(self: *Greeter, buf: []u8, user: []const u8) ?[:0]const u8 {
        if (self.theme.user_cache.len == 0 or user.len == 0 or std.mem.indexOfScalar(u8, user, '/') != null) return null;
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}.layout", .{ self.stateBase(), user }, 0) catch null;
    }

    fn showLayoutFor(self: *Greeter, user: []const u8) void {
        const drop = self.layout_drop orelse return;
        var path_buf: [600]u8 = undefined;
        var buf: [512]u8 = undefined;
        var want: []const u8 = "";
        if (self.layoutFileOf(&path_buf, user)) |path| if (readOwnFile(&buf, path)) |text| {
            want = std.mem.trim(u8, text, " \n\r\t");
        };
        var selected: c_uint = 0;
        for (self.layout_list[0..self.layout_count], 1..) |l, i| if (std.mem.eql(u8, l.code, want)) {
            selected = @intCast(i);
        };
        drop.setSelected(selected);
    }

    /// Shows or hides the on-screen keyboard (dkde-osk), for a screen without a keyboard.
    fn keyboardButton(self: *Greeter) *gtk.Widget {
        const button = gtk.Button.newFromIconName("input-keyboard-symbolic");
        button.as(gtk.Widget).setTooltipText(common.tr("On-screen keyboard"));
        _ = gtk.Button.signals.clicked.connect(button, *Greeter, &onKeyboard, self, .{});
        return button.as(gtk.Widget);
    }

    fn onKeyboard(_: *gtk.Button, self: *Greeter) callconv(.c) void {
        if (self.osk_pid != 0) {
            _ = std.c.kill(self.osk_pid, .TERM);
            return;
        }
        var argv: [3:null]?[*:0]const u8 = .{ "dkde-osk", "show", null };
        var pid: glib.Pid = 0;
        var err: ?*glib.Error = null;
        if (glib.spawnAsync(null, @ptrCast(&argv), null, .{ .search_path = true, .do_not_reap_child = true }, null, null, &pid, &err) == 0) {
            if (err) |e| {
                std.log.warn("cannot start the on-screen keyboard: {s}", .{e.f_message orelse "unknown error"});
                e.free();
            }
            return;
        }
        self.osk_pid = pid;
        _ = glib.childWatchAdd(pid, onKeyboardEnded, self);
    }

    fn onKeyboardEnded(pid: glib.Pid, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Greeter = @ptrCast(@alignCast(data.?));
        glib.spawnClosePid(pid);
        self.osk_pid = 0;
    }

    fn powerMenu(self: *Greeter) *gtk.Widget {
        const button = gtk.MenuButton.new();
        button.setIconName("system-shutdown-symbolic");
        button.as(gtk.Widget).setTooltipText(common.tr("Power"));
        const popover = gtk.Popover.new();
        const list = gtk.Box.new(.vertical, 2);
        const restart = gtk.Button.newWithLabel(common.tr("Restart"));
        const shutdown = gtk.Button.newWithLabel(common.tr("Shut Down"));
        _ = gtk.Button.signals.clicked.connect(restart, *Greeter, &onRestart, self, .{});
        _ = gtk.Button.signals.clicked.connect(shutdown, *Greeter, &onShutdown, self, .{});
        list.append(restart.as(gtk.Widget));
        list.append(shutdown.as(gtk.Widget));
        popover.setChild(list.as(gtk.Widget));
        button.setPopover(popover);
        return button.as(gtk.Widget);
    }

    fn onRestart(button: *gtk.Button, self: *Greeter) callconv(.c) void {
        self.power(button, "reboot", common.tr("Restarting..."), common.tr("Cannot restart: loginctl did not start."));
    }

    fn onShutdown(button: *gtk.Button, self: *Greeter) callconv(.c) void {
        self.power(button, "poweroff", common.tr("Shutting down..."), common.tr("Cannot shut down: loginctl did not start."));
    }

    /// Runs `loginctl <what>` and says so: the menu closes and the line under the password shows the outcome, so a
    /// press that did nothing is not mistaken for one that worked.
    fn power(self: *Greeter, button: *gtk.Button, what: [:0]const u8, doing: [:0]const u8, failure: [:0]const u8) void {
        if (button.as(gtk.Widget).getAncestor(gtk.Popover.getGObjectType())) |p| @as(*gtk.Popover, @ptrCast(p)).popdown();
        self.message.as(gtk.Widget).removeCssClass("error");
        if (common.appinfo.trySpawn(self.allocator, &.{ "loginctl", what }, null)) {
            self.message.setText(doing);
        } else {
            self.message.as(gtk.Widget).addCssClass("error");
            self.message.setText(failure);
        }
    }

    fn onTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Greeter = @ptrCast(@alignCast(data.?));
        self.tick();
        return 1;
    }

    fn tick(self: *Greeter) void {
        const now = glib.DateTime.newNowLocal() orelse return;
        defer now.unref();
        const text = now.format(self.theme.clock_format) orelse return;
        defer glib.free(text);
        self.clock.setText(text);
    }

    /// The login box between the arrows that go through the accounts.
    fn buildCard(self: *Greeter) *gtk.Widget {
        const card = gtk.Box.new(.vertical, 8);
        card.as(gtk.Widget).addCssClass("dkde-greeter-card");
        card.as(gtk.Widget).setSizeRequest(self.theme.width, -1);

        self.initial = gtk.Label.new("");
        self.initial.as(gtk.Widget).addCssClass("dkde-greeter-avatar");
        self.initial.as(gtk.Widget).setHalign(.center);
        if (self.theme.show_avatar) card.append(self.initial.as(gtk.Widget));
        self.name_label = gtk.Label.new("");
        self.name_label.as(gtk.Widget).addCssClass("dkde-greeter-name");
        self.name_label.setEllipsize(.end);
        card.append(self.name_label.as(gtk.Widget));

        const entry = gtk.Box.new(.horizontal, 6);
        self.password.setShowPeekIcon(1);
        self.password.as(gtk.Widget).setHexpand(1);
        self.password.as(gtk.Widget).addCssClass("dkde-greeter-entry");
        _ = gtk.PasswordEntry.signals.activate.connect(self.password, *Greeter, &onActivateEntry, self, .{});
        entry.append(self.password.as(gtk.Widget));
        self.button.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(self.button, *Greeter, &onSignIn, self, .{});
        entry.append(self.button.as(gtk.Widget));
        card.append(entry.as(gtk.Widget));

        self.message.as(gtk.Widget).addCssClass("error");
        self.message.setWrap(1);
        self.message.setMaxWidthChars(36);
        card.append(self.message.as(gtk.Widget));

        const row = gtk.Box.new(.horizontal, 12);
        row.as(gtk.Widget).addCssClass("dkde-greeter-place");
        const horizontal: gtk.Align, const vertical: gtk.Align = switch (self.theme.position) {
            .left => .{ .start, .center },
            .center => .{ .center, .center },
            .@"bottom-left" => .{ .start, .end },
            .@"bottom-right" => .{ .end, .end },
            .@"top-left" => .{ .start, .start },
        };
        row.as(gtk.Widget).setHalign(horizontal);
        row.as(gtk.Widget).setValign(vertical);
        const several = self.names.items.len > 1;
        if (several) row.append(self.arrow("go-previous-symbolic", common.tr("Previous account"), &onPreviousUser));
        row.append(card.as(gtk.Widget));
        if (several) row.append(self.arrow("go-next-symbolic", common.tr("Next account"), &onNextUser));
        return row.as(gtk.Widget);
    }

    /// The list style: every account in a column, the chosen one open for its password, and a
    /// menu button on its right to pick the desktop when there is more than one.
    fn buildList(self: *Greeter) *gtk.Widget {
        const column = gtk.Box.new(.vertical, 10);
        column.as(gtk.Widget).addCssClass("dkde-greeter-list");
        column.as(gtk.Widget).setSizeRequest(self.theme.width, -1);
        const horizontal: gtk.Align, const vertical: gtk.Align = switch (self.theme.position) {
            .left => .{ .start, .center },
            .center => .{ .center, .center },
            .@"bottom-left" => .{ .start, .end },
            .@"bottom-right" => .{ .end, .end },
            .@"top-left" => .{ .start, .start },
        };
        column.as(gtk.Widget).setHalign(.fill);
        column.as(gtk.Widget).setValign(.start);

        // One sign-in box, moved into whichever row is chosen.
        self.login_box = gtk.Box.new(.vertical, 6);
        // Moved from row to row: taking it out of a row drops the row's reference, which would
        // free the box with the password entry and the button inside. This one keeps it alive.
        _ = self.login_box.as(gobject.Object).ref();
        const entry = gtk.Box.new(.horizontal, 6);
        self.password.setShowPeekIcon(1);
        self.password.as(gtk.Widget).setHexpand(1);
        self.password.as(gtk.Widget).addCssClass("dkde-greeter-entry");
        _ = gtk.PasswordEntry.signals.activate.connect(self.password, *Greeter, &onActivateEntry, self, .{});
        entry.append(self.password.as(gtk.Widget));
        self.button.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(self.button, *Greeter, &onSignIn, self, .{});
        entry.append(self.button.as(gtk.Widget));
        self.login_box.append(entry.as(gtk.Widget));
        self.message.as(gtk.Widget).addCssClass("error");
        self.message.as(gtk.Widget).setHalign(.start);
        self.message.setWrap(1);
        self.message.setMaxWidthChars(36);
        self.login_box.append(self.message.as(gtk.Widget));

        self.session_button = self.buildSessionMenu();
        // Moved from row to row too: see login_box.
        if (self.session_button) |b| _ = b.as(gobject.Object).ref();

        for (self.names.items, 0..) |name, i| {
            const row = self.allocator.create(Row) catch continue;
            const box = gtk.Box.new(.vertical, 0);
            box.as(gtk.Widget).addCssClass("dkde-greeter-user");
            const head = gtk.Box.new(.horizontal, 4);
            const pick = gtk.Button.new();
            pick.as(gtk.Widget).addCssClass("flat");
            pick.as(gtk.Widget).addCssClass("dkde-greeter-pick");
            pick.as(gtk.Widget).setHexpand(1);
            const line = gtk.Box.new(.horizontal, 12);
            line.append(self.avatarFor(name));
            const label = gtk.Label.new(self.shownName(i).ptr);
            label.as(gtk.Widget).addCssClass("dkde-greeter-name");
            label.setEllipsize(.end);
            label.as(gtk.Widget).setHalign(.start);
            label.as(gtk.Widget).setHexpand(1);
            line.append(label.as(gtk.Widget));
            pick.setChild(line.as(gtk.Widget));
            head.append(pick.as(gtk.Widget));
            const head_slot = gtk.Box.new(.horizontal, 0);
            head_slot.as(gtk.Widget).setValign(.center);
            head.append(head_slot.as(gtk.Widget));
            box.append(head.as(gtk.Widget));
            const reveal = gtk.Revealer.new();
            reveal.setTransitionType(.slide_down);
            const slot = gtk.Box.new(.vertical, 0);
            slot.as(gtk.Widget).addCssClass("dkde-greeter-open");
            reveal.setChild(slot.as(gtk.Widget));
            box.append(reveal.as(gtk.Widget));
            row.* = .{ .greeter = self, .index = @intCast(i), .box = box, .head_slot = head_slot, .reveal = reveal, .slot = slot };
            self.rows.append(self.allocator, row) catch {
                self.allocator.destroy(row);
                continue;
            };
            _ = gtk.Button.signals.clicked.connect(pick, *Row, &onRowPicked, row, .{});
            column.append(box.as(gtk.Widget));
        }
        // No accounts: the box stands alone so the message can say so.
        if (self.rows.items.len == 0) self.login_parent = blk: {
            column.append(self.login_box.as(gtk.Widget));
            break :blk null;
        };
        // Many accounts must not push the open row off the screen: the list scrolls.
        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(column.as(gtk.Widget));
        scroller.setPolicy(.never, .automatic);
        scroller.setPropagateNaturalHeight(1);
        scroller.setMaxContentHeight(560);
        scroller.as(gtk.Widget).setHalign(horizontal);
        scroller.as(gtk.Widget).setValign(vertical);
        scroller.as(gtk.Widget).setSizeRequest(self.theme.width, -1);
        return scroller.as(gtk.Widget);
    }

    /// A texture for a picture from the shared cache folder, decoded away from gdk-pixbuf (see `pictures`).
    fn sharedTexture(self: *Greeter, path: [:0]const u8) ?*gdk.Texture {
        const d = pictures.load(self.allocator, path) orelse return null;
        defer d.deinit(self.allocator);
        const bytes = glib.Bytes.new(d.rgba.ptr, d.rgba.len);
        defer bytes.unref();
        const texture = gdk.MemoryTexture.new(@intCast(d.width), @intCast(d.height), .r8g8b8a8, bytes, d.width * 4);
        return texture.as(gdk.Texture);
    }

    /// Puts a wallpaper behind the login box; null for none. The administrator's and the theme's are files
    /// of trusted origin; one from the shared folder goes through `sharedTexture`.
    fn showWallpaper(self: *Greeter, path: ?[:0]const u8) void {
        const file = path orelse return self.wallpaper.setFilename(null);
        if (!theme_mod.sharedPath(self.theme.user_cache, file)) return self.wallpaper.setFilename(file);
        const texture = self.sharedTexture(file) orelse return self.wallpaper.setFilename(null);
        defer texture.as(gobject.Object).unref();
        self.wallpaper.setPaintable(texture.as(gdk.Paintable));
    }

    /// A picture button when the account's panel left a profile picture, else its initial.
    fn avatarFor(self: *Greeter, name: [:0]const u8) *gtk.Widget {
        var buf: [512]u8 = undefined;
        if (self.theme.show_avatar) if (self.theme.avatarFor(&buf, name)) |path| {
            const picture = gtk.Image.new();
            if (self.sharedTexture(path)) |texture| {
                defer texture.as(gobject.Object).unref();
                picture.setFromPaintable(texture.as(gdk.Paintable));
            }
            picture.setPixelSize(48);
            picture.as(gtk.Widget).setHalign(.center);
            picture.as(gtk.Widget).setValign(.center);
            picture.as(gtk.Widget).setOverflow(.hidden);
            picture.as(gtk.Widget).addCssClass("dkde-greeter-face");
            return picture.as(gtk.Widget);
        };
        var initial: [8]u8 = @splat(0);
        const n = if (name.len > 0) std.unicode.utf8ByteSequenceLength(name[0]) catch 1 else 0;
        if (n > 0 and n <= name.len) @memcpy(initial[0..n], name[0..n]);
        if (n == 1) initial[0] = std.ascii.toUpper(initial[0]);
        const label = gtk.Label.new(@ptrCast(&initial));
        label.as(gtk.Widget).addCssClass("dkde-greeter-avatar");
        label.as(gtk.Widget).addCssClass("dkde-greeter-small");
        label.as(gtk.Widget).setHalign(.center);
        if (!self.theme.show_avatar) label.as(gtk.Widget).setVisible(0);
        return label.as(gtk.Widget);
    }

    /// The round button on the right of the chosen account: a menu of the installed desktops.
    /// None when there is only one to choose.
    fn buildSessionMenu(self: *Greeter) ?*gtk.MenuButton {
        if (self.sessions.items.len < 2) return null;
        const button = gtk.MenuButton.new();
        button.setIconName("video-display-symbolic");
        button.as(gtk.Widget).addCssClass("dkde-greeter-session");
        button.as(gtk.Widget).addCssClass("circular");
        const popover = gtk.Popover.new();
        const list = gtk.Box.new(.vertical, 2);
        for (self.sessions.items, 0..) |sess, i| {
            const choice = self.allocator.create(Choice) catch continue;
            choice.* = .{ .greeter = self, .index = @intCast(i) };
            self.choices.append(self.allocator, choice) catch {
                self.allocator.destroy(choice);
                continue;
            };
            const item = gtk.Button.newWithLabel(sess.name.ptr);
            item.as(gtk.Widget).addCssClass("flat");
            _ = gtk.Button.signals.clicked.connect(item, *Choice, &onSessionChosen, choice, .{});
            list.append(item.as(gtk.Widget));
        }
        popover.setChild(list.as(gtk.Widget));
        button.setPopover(popover);
        self.updateSessionTip(button);
        return button;
    }

    fn updateSessionTip(self: *Greeter, button: *gtk.MenuButton) void {
        const chosen = self.sessions_box.getSelected();
        if (chosen < self.sessions.items.len) button.as(gtk.Widget).setTooltipText(self.sessions.items[chosen].name.ptr);
    }

    fn onSessionChosen(_: *gtk.Button, choice: *Choice) callconv(.c) void {
        const self = choice.greeter;
        self.sessions_box.setSelected(choice.index);
        if (self.session_button) |b| {
            if (b.getPopover()) |p| p.popdown();
            self.updateSessionTip(b);
        }
        _ = self.password.as(gtk.Widget).grabFocus();
    }

    fn onRowPicked(_: *gtk.Button, row: *Row) callconv(.c) void {
        const self = row.greeter;
        if (self.stage == .starting) return;
        if (self.users.getSelected() == row.index) {
            _ = self.password.as(gtk.Widget).grabFocus();
            return;
        }
        self.users.setSelected(row.index);
        _ = self.password.as(gtk.Widget).grabFocus();
    }

    /// Opens `index`'s row: the sign-in box and the session button move into it.
    fn selectRow(self: *Greeter, index: u32) void {
        for (self.rows.items) |row| {
            const chosen = row.index == index;
            row.reveal.setRevealChild(@intFromBool(chosen));
            if (chosen) {
                row.box.as(gtk.Widget).addCssClass("selected");
                if (self.login_parent) |old| old.remove(self.login_box.as(gtk.Widget));
                row.slot.append(self.login_box.as(gtk.Widget));
                self.login_parent = row.slot;
                if (self.session_button) |b| {
                    if (self.session_parent) |old| old.remove(b.as(gtk.Widget));
                    row.head_slot.append(b.as(gtk.Widget));
                    self.session_parent = row.head_slot;
                }
            } else row.box.as(gtk.Widget).removeCssClass("selected");
        }
    }

    fn arrow(self: *Greeter, icon: [:0]const u8, tip: [:0]const u8, handler: *const fn (*gtk.Button, *Greeter) callconv(.c) void) *gtk.Widget {
        const button = gtk.Button.newFromIconName(icon);
        button.as(gtk.Widget).addCssClass("dkde-greeter-arrow");
        button.as(gtk.Widget).setValign(.center);
        button.as(gtk.Widget).setTooltipText(tip);
        _ = gtk.Button.signals.clicked.connect(button, *Greeter, handler, self, .{});
        return button.as(gtk.Widget);
    }

    fn onPreviousUser(_: *gtk.Button, self: *Greeter) callconv(.c) void {
        self.stepUser(self.names.items.len - 1);
    }

    fn onNextUser(_: *gtk.Button, self: *Greeter) callconv(.c) void {
        self.stepUser(1);
    }

    fn stepUser(self: *Greeter, step: usize) void {
        // Not while a session is on its way up.
        if (self.names.items.len == 0 or self.stage == .starting) return;
        self.users.setSelected(@intCast((self.users.getSelected() + step) % self.names.items.len));
        _ = self.password.as(gtk.Widget).grabFocus();
    }

    /// What the list shows for an account: its name, or "Guest session".
    fn shownName(self: *Greeter, index: usize) [:0]const u8 {
        if (index >= self.names.items.len) return "";
        if (self.guest_index != null and self.guest_index.? == index) return common.tr("Guest session");
        return self.names.items[index];
    }

    fn isGuest(self: *Greeter, index: usize) bool {
        return self.guest_index != null and self.guest_index.? == index;
    }

    /// The chosen account's name, initial and wallpaper.
    fn showUser(self: *Greeter) void {
        const index = self.users.getSelected();
        const name: [:0]const u8 = if (index < self.names.items.len) self.names.items[index] else "";
        // The guest has no password: the box shows only the button.
        if (self.stage != .asking) self.password.as(gtk.Widget).setVisible(@intFromBool(!self.isGuest(index)));
        if (name.len > 0) self.showLayoutFor(name);
        // Each account starts with the desktop it chose last time.
        if (name.len > 0 and self.sessions.items.len > 1) {
            self.sessions_box.setSelected(self.preferredSessionFor(name));
            if (self.session_button) |b| self.updateSessionTip(b);
        }
        if (self.theme.style == .list) {
            self.selectRow(index);
            var wall: [512]u8 = undefined;
            self.showWallpaper(self.theme.wallpaperFor(&wall, name));
            return;
        }
        self.name_label.setText(self.shownName(index));
        var initial: [8]u8 = @splat(0);
        const n = if (name.len > 0) std.unicode.utf8ByteSequenceLength(name[0]) catch 1 else 0;
        if (n > 0 and n <= name.len) @memcpy(initial[0..n], name[0..n]);
        if (n == 1) initial[0] = std.ascii.toUpper(initial[0]);
        self.initial.setText(@ptrCast(&initial));
        var buf: [512]u8 = undefined;
        self.showWallpaper(self.theme.wallpaperFor(&buf, name));
    }

    /// Local accounts: uid 1000 and up with a real shell.
    fn loadUsers(self: *Greeter) void {
        var contents: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents("/etc/passwd", &contents, &len, null) == 0) return;
        defer glib.free(contents);
        var guest_present = false;
        defer if (guest_present) {
            if (self.allocator.dupeSentinel(u8, self.theme.guest_name, 0)) |g| {
                if (self.names.append(self.allocator, g)) |_| {
                    self.guest_index = self.names.items.len - 1;
                } else |_| self.allocator.free(g);
            } else |_| {}
        };
        var lines = std.mem.splitScalar(u8, contents[0..len], '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, ':');
            const name = f.next() orelse continue;
            _ = f.next();
            const uid = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            _ = f.next();
            _ = f.next();
            _ = f.next();
            const shell = f.next() orelse continue;
            if (uid < 1000 or uid >= 60000) continue;
            if (!std.unicode.utf8ValidateSlice(name) or name.len == 0) continue;
            if (std.mem.endsWith(u8, shell, "nologin") or std.mem.endsWith(u8, shell, "false")) continue;
            // The guest account is not a person: it is offered last, as "Guest session", and only when turned on.
            if (self.theme.guest_enabled and std.mem.eql(u8, name, self.theme.guest_name)) {
                guest_present = true;
                continue;
            }
            const owned = self.allocator.dupeSentinel(u8, name, 0) catch continue;
            self.names.append(self.allocator, owned) catch self.allocator.free(owned);
        }
    }

    fn loadSessions(self: *Greeter) void {
        for (session_dirs) |entry| {
            var dir = std.Io.Dir.cwd().openDir(common.fsio.io(), entry.dir, .{ .iterate = true }) catch continue;
            defer dir.close(common.fsio.io());
            var it = dir.iterate();
            while (it.next(common.fsio.io()) catch null) |item| {
                if (!std.mem.endsWith(u8, item.name, ".desktop")) continue;
                self.addSession(entry.dir, item.name, entry.x11);
            }
        }
        // dkde's own first, then by name.
        std.mem.sort(Session, self.sessions.items, {}, struct {
            fn less(_: void, a: Session, b: Session) bool {
                const ad = std.mem.startsWith(u8, a.file, "dkde");
                const bd = std.mem.startsWith(u8, b.file, "dkde");
                if (ad != bd) return ad;
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        if (self.sessions.items.len == 0) {
            // Nothing listed: the plain dkde session.
            const name = self.allocator.dupeSentinel(u8, "dkde", 0) catch return;
            const exec = self.allocator.dupeSentinel(u8, "dkde-session", 0) catch return;
            self.sessions.append(self.allocator, .{ .name = name, .exec = exec, .x11 = false, .file = self.allocator.dupe(u8, "dkde.desktop") catch return }) catch {};
        }
    }

    fn addSession(self: *Greeter, dir: []const u8, file: []const u8, x11: bool) void {
        const a = self.allocator;
        const path = std.fmt.allocPrint(a, "{s}/{s}", .{ dir, file }) catch return;
        defer a.free(path);
        const text = common.fsio.readFile(a, path, 64 * 1024) catch return orelse return;
        defer a.free(text);
        var name: ?[]const u8 = null;
        var exec: ?[]const u8 = null;
        var try_exec: ?[]const u8 = null;
        var hidden = false;
        var in_entry = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len > 0 and line[0] == '[') {
                in_entry = std.mem.eql(u8, line, "[Desktop Entry]");
                continue;
            }
            if (!in_entry) continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..eq];
            const value = line[eq + 1 ..];
            if (std.mem.eql(u8, key, "Name")) name = value;
            if (std.mem.eql(u8, key, "Exec")) exec = value;
            if (std.mem.eql(u8, key, "TryExec")) try_exec = value;
            if ((std.mem.eql(u8, key, "Hidden") or std.mem.eql(u8, key, "NoDisplay")) and std.mem.eql(u8, value, "true")) hidden = true;
        }
        if (hidden or name == null or exec == null) return;
        // Offer only what is installed.
        if (try_exec) |t| if (!commandExists(a, t)) return;
        const first = firstCommand(exec.?);
        if (first.len > 0 and !commandExists(a, first)) return;
        if (x11 and !startsOwnServer(first)) {
            std.log.info("{s} is not listed: it expects the login screen to start an X server", .{path});
            return;
        }
        for (self.sessions.items) |s| if (std.mem.eql(u8, s.file, file)) return;
        const n = a.dupeSentinel(u8, name.?, 0) catch return;
        const e = a.dupeSentinel(u8, exec.?, 0) catch return;
        const f = a.dupe(u8, file) catch return;
        self.sessions.append(a, .{ .name = n, .exec = e, .x11 = x11, .file = f }) catch {};
    }

    /// The file holding the session `user` chose last, beside the copies of the account's picture.
    fn sessionFileOf(self: *Greeter, buf: []u8, user: []const u8) ?[:0]const u8 {
        if (self.theme.user_cache.len == 0 or user.len == 0 or std.mem.indexOfScalar(u8, user, '/') != null) return null;
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}.session", .{ self.stateBase(), user }, 0) catch null;
    }

    /// The folder for what the greeter remembers: its own when it has one.
    fn stateBase(self: *const Greeter) []const u8 {
        return if (self.state_dir) |d| d else self.theme.user_cache;
    }

    fn indexOfSessionFile(self: *Greeter, path: []const u8) ?u32 {
        var buf: [512]u8 = undefined;
        const text = readOwnFile(&buf, path) orelse return null;
        const want = std.mem.trim(u8, text, " \n\r\t");
        for (self.sessions.items, 0..) |s, i| if (std.mem.eql(u8, s.file, want)) return @intCast(i);
        return null;
    }

    /// The session `user` chose last time; else the last one anybody chose; else the first (dkde's own).
    fn preferredSessionFor(self: *Greeter, user: []const u8) u32 {
        var buf: [600]u8 = undefined;
        if (self.sessionFileOf(&buf, user)) |path| if (self.indexOfSessionFile(path)) |i| return i;
        return self.indexOfSessionFile(last_session_file) orelse 0;
    }

    fn preferredSession(self: *Greeter) u32 {
        return self.indexOfSessionFile(last_session_file) orelse 0;
    }

    fn rememberSession(self: *Greeter, index: usize) void {
        const file = self.sessions.items[index].file;
        safewrite.writeNoFollow(last_session_file, file) catch {};
        const user = self.users.getSelected();
        if (user >= self.names.items.len) return;
        var buf: [600]u8 = undefined;
        if (self.layout_drop != null) if (self.layoutFileOf(&buf, self.names.items[user])) |path| {
            const code = self.chosenLayout();
            safewrite.writeNoFollow(path, if (code.len > 0) code else "system") catch |err| std.log.warn("cannot remember the layout: {s}", .{@errorName(err)});
        };
        if (self.sessionFileOf(&buf, self.names.items[user])) |path| safewrite.writeNoFollow(path, file) catch |err| std.log.warn("cannot remember the session: {s}", .{@errorName(err)});
    }

    fn onActivateEntry(_: *gtk.PasswordEntry, self: *Greeter) callconv(.c) void {
        self.signIn();
    }

    fn onSignIn(_: *gtk.Button, self: *Greeter) callconv(.c) void {
        self.signIn();
    }

    fn fail(self: *Greeter, text: [:0]const u8) void {
        // With whatever the sign-in system said about it (a locked account).
        var buf: [1000]u8 = undefined;
        const shown: [:0]const u8 = if (self.notes.items.len > 0)
            std.fmt.bufPrintSentinel(&buf, "{s}\n{s}", .{ cut(self.notes.items, 400), text }, 0) catch text
        else
            text;
        self.message.as(gtk.Widget).addCssClass("error");
        self.message.setText(shown);
        self.abandon();
        self.password.as(gtk.Editable).setText("");
        _ = self.password.as(gtk.Widget).grabFocus();
    }

    /// With more than one keyboard layout, the field says which one is typing (the compositor switches them
    /// with the keys the system's keyboard options name, for example Alt+Shift) and follows each switch.
    fn watchLayout(self: *Greeter) void {
        const display = gdk.Display.getDefault() orelse return;
        const seat = display.getDefaultSeat() orelse return;
        const keyboard = seat.getKeyboard() orelse return;
        _ = gobject.Object.signals.notify.connect(keyboard, *Greeter, &onLayoutChanged, self, .{ .detail = "active-layout-index" });
        self.showLayout(keyboard);
    }

    fn onLayoutChanged(keyboard: *gdk.Device, _: *gobject.ParamSpec, self: *Greeter) callconv(.c) void {
        self.showLayout(keyboard);
    }

    /// The text widget inside the password entry.
    fn passwordText(self: *Greeter) ?*gtk.Text {
        const delegate = self.password.as(gtk.Editable).getDelegate() orelse return null;
        return gobject.ext.cast(gtk.Text, delegate);
    }

    fn showLayout(self: *Greeter, keyboard: *gdk.Device) void {
        const text = self.passwordText() orelse return;
        const names = keyboard.getLayoutNames() orelse return;
        var count: usize = 0;
        while (count < 16 and @intFromPtr(names[count]) != 0) : (count += 1) {}
        const index = keyboard.getActiveLayoutIndex();
        if (count < 2 or index < 0 or index >= count) {
            text.setPlaceholderText(null);
            return;
        }
        var buf: [96]u8 = undefined;
        const shown = std.fmt.bufPrintSentinel(&buf, "{s}", .{std.mem.span(names[@intCast(index)])}, 0) catch return;
        text.setPlaceholderText(shown.ptr);
    }

    /// A password is hidden; the answer to a question the system marked visible (a user name, a one-time
    /// code it shows) is shown as typed, so it can be checked. The peek icon only makes sense for the first.
    fn maskAnswer(self: *Greeter, secret: bool) void {
        const text = self.passwordText() orelse return;
        text.setVisibility(@intFromBool(!secret));
        self.password.setShowPeekIcon(@intFromBool(secret));
    }

    /// Ends the conversation, if there is one, and makes the window ready again.
    fn abandon(self: *Greeter) void {
        self.maskAnswer(true);
        self.hangUp();
        self.button.as(gtk.Widget).setSensitive(1);
    }

    fn hangUp(self: *Greeter) void {
        if (self.hint_timer != 0) _ = glib.Source.remove(self.hint_timer);
        self.hint_timer = 0;
        if (self.watch != 0) _ = glib.Source.remove(self.watch);
        self.watch = 0;
        if (self.connection) |connection| {
            // After a session has started there is nothing left to cancel.
            if (self.stage != .idle) connection.send(greetd.cancel_session) catch {};
            connection.deinit();
        }
        self.connection = null;
        self.stage = .idle;
        self.talk = .{};
        self.notes.clearRetainingCapacity();
    }

    fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *Greeter) callconv(.c) c_int {
        if (keyval != 0xff1b) return 0; // Escape
        if (self.stage != .waiting and self.stage != .asking) return 0;
        self.abandon();
        self.message.as(gtk.Widget).removeCssClass("error");
        self.message.setText(common.tr("Sign-in cancelled."));
        self.password.as(gtk.Editable).setText("");
        _ = self.password.as(gtk.Widget).grabFocus();
        return 1;
    }

    fn onUserChosen(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *Greeter) callconv(.c) void {
        // What was typed for one account is never sent to another.
        self.password.as(gtk.Editable).setText("");
        self.showUser();
        if (self.stage == .idle or self.stage == .starting) return;
        self.abandon();
        self.message.setText("");
        self.password.as(gtk.Editable).setText("");
    }

    fn signIn(self: *Greeter) void {
        switch (self.stage) {
            .idle => self.begin() catch |err| self.lost(err),
            .asking => self.answer() catch |err| self.lost(err),
            .waiting, .starting => {},
        }
    }

    fn lost(self: *Greeter, err: anyerror) void {
        std.log.warn("login failed: {s}", .{@errorName(err)});
        self.fail(common.tr("Could not talk to the login service (greetd)."));
    }

    fn begin(self: *Greeter) !void {
        const index = self.users.getSelected();
        if (index >= self.names.items.len) return self.fail(common.tr("No accounts to sign in to."));
        self.abandon();
        self.message.setText("");
        const a = self.allocator;
        const sock = glib.getenv("GREETD_SOCK") orelse return error.NoSocket;
        self.connection = try greetd.Connection.open(std.mem.span(sock));
        const first = try greetd.createSession(a, self.names.items[index]);
        defer a.free(first);
        self.stage = .waiting;
        try self.connection.?.send(first);
        self.listen();
    }

    /// Waits for greetd's reply without stopping the window: PAM may take as
    /// long as it takes to touch a fingerprint reader.
    fn listen(self: *Greeter) void {
        self.button.as(gtk.Widget).setSensitive(0);
        // G_IO_IN, G_IO_ERR and G_IO_HUP.
        if (self.watch == 0) self.watch = g_unix_fd_add(self.connection.?.fd, 1 | 8 | 16, onReply, self);
        // PAM may be waiting for a finger or a key, so there is no time limit, but a login service that has
        // stopped answering must not look like a frozen screen.
        if (self.hint_timer != 0) _ = glib.Source.remove(self.hint_timer);
        self.hint_timer = glib.timeoutAddSeconds(20, onHint, self);
    }

    fn onHint(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Greeter = @ptrCast(@alignCast(data.?));
        self.hint_timer = 0;
        if (self.stage == .waiting) self.message.setText(common.tr("Still waiting for the login service. Press Escape to cancel."));
        return 0;
    }

    fn onReply(_: c_int, _: c_uint, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Greeter = @ptrCast(@alignCast(data.?));
        if (self.hint_timer != 0) _ = glib.Source.remove(self.hint_timer);
        self.hint_timer = 0;
        const more = self.reply() catch |err| {
            // The source ends by this return, not by removal.
            self.watch = 0;
            self.lost(err);
            return 0;
        };
        if (more and self.hint_timer == 0) self.hint_timer = glib.timeoutAddSeconds(20, onHint, self);
        return @intFromBool(more);
    }

    /// Deals with one reply; false once no more are awaited.
    fn reply(self: *Greeter) !bool {
        const a = self.allocator;
        const connection = self.connection orelse return error.NoSocket;
        const raw = try connection.receive(a);
        defer a.free(raw);
        var parsed = try greetd.parseReply(a, raw);
        defer parsed.deinit();
        if (self.stage == .starting) {
            self.watch = 0;
            if (std.mem.eql(u8, parsed.value.type, "success")) {
                self.rememberSession(self.starting_session);
                self.stage = .idle;
                self.window.as(gtk.Window).close();
                return false;
            }
            std.log.err("greetd did not start the session: {s}", .{parsed.value.description orelse parsed.value.type});
            // The conversation is over but greetd still holds the session: `fail` releases it.
            self.fail(common.tr("The session could not be started."));
            return false;
        }
        switch (self.talk.next(parsed.value)) {
            .send_password => try self.respond(std.mem.span(self.password.as(gtk.Editable).getText())),
            .show => |text| {
                if (self.notes.items.len > 0) try self.notes.append(a, '\n');
                try self.notes.appendSlice(a, std.mem.trim(u8, text, " \n"));
                self.showPrompt("");
                try self.respond(null);
            },
            .ask => |question| {
                self.watch = 0;
                self.stage = .asking;
                std.log.info("the sign-in system asks a further question", .{});
                self.showPrompt(question.prompt);
                self.password.as(gtk.Editable).setText("");
                self.maskAnswer(question.secret);
                self.password.as(gtk.Widget).setVisible(1);
                self.button.as(gtk.Widget).setSensitive(1);
                _ = self.password.as(gtk.Widget).grabFocus();
                return false;
            },
            .done => {
                try self.startSession();
                return true;
            },
            .refused => |why| {
                self.watch = 0;
                var buf: [300]u8 = undefined;
                const text: [:0]const u8 = if (why.bad_password)
                    common.tr("Incorrect user name or password.")
                else
                    std.fmt.bufPrintSentinel(&buf, "Sign-in failed: {s}", .{why.why orelse "no reason given"}, 0) catch common.tr("Sign-in failed.");
                std.log.warn("sign-in refused: {s}", .{why.why orelse "no reason given"});
                self.fail(text);
                return false;
            },
        }
        return true;
    }

    /// `text` at most `max` bytes long, cut at a character boundary and never inside a UTF-8 sequence (and with
    /// anything that is not valid UTF-8 left out), because GTK refuses invalid text.
    fn cut(text: []const u8, max: usize) []const u8 {
        var end = @min(text.len, max);
        while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
        const part = text[0..end];
        if (std.unicode.utf8ValidateSlice(part)) return part;
        // Invalid bytes: keep the valid start.
        var i: usize = 0;
        while (i < part.len) {
            const n = std.unicode.utf8ByteSequenceLength(part[i]) catch break;
            if (i + n > part.len or !std.unicode.utf8ValidateSlice(part[i .. i + n])) break;
            i += n;
        }
        return part[0..i];
    }

    /// What the sign-in system said, and its question, under the field.
    fn showPrompt(self: *Greeter, prompt: []const u8) void {
        var buf: [1000]u8 = undefined;
        const notes = cut(self.notes.items, 400);
        const text = std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}", .{ notes, if (notes.len > 0 and prompt.len > 0) "\n" else "", cut(prompt, 150) }, 0) catch return;
        self.message.as(gtk.Widget).removeCssClass("error");
        self.message.setText(text);
    }

    fn answer(self: *Greeter) !void {
        self.stage = .waiting;
        try self.respond(std.mem.span(self.password.as(gtk.Editable).getText()));
        self.password.as(gtk.Editable).setText("");
        self.listen();
    }

    fn respond(self: *Greeter, response: ?[]const u8) !void {
        const connection = self.connection orelse return error.NoSocket;
        const message = try greetd.postAuthResponse(self.allocator, response);
        defer message.deinit(self.allocator);
        try connection.send(message.text());
    }

    fn startSession(self: *Greeter) !void {
        const a = self.allocator;
        const connection = self.connection orelse return error.NoSocket;
        const choice = self.sessions_box.getSelected();
        self.starting_session = if (choice < self.sessions.items.len) choice else 0;
        const sess = self.sessions.items[self.starting_session];
        // greetd joins these with spaces for a shell: the line is quoted to stay one word.
        const line = try greetd.shellWord(a, sess.exec);
        defer a.free(line);
        const command = [_][]const u8{ "/bin/sh", "-c", line };
        const env = [_][]const u8{
            if (sess.x11) "DKDE_SESSION_TYPE=x11" else "DKDE_SESSION_TYPE=wayland",
            // greetd puts the session on the terminal; without this its messages are lost.
            "DKDE_SESSION_LOG=1",
        };
        std.log.info("starting the session {s}: {s}", .{ sess.file, sess.exec });
        const start = try greetd.startSession(a, &command, &env);
        defer a.free(start);
        self.stage = .starting;
        try connection.send(start);
    }
};

extern fn g_unix_fd_add(fd: c_int, condition: c_uint, function: *const fn (c_int, c_uint, ?*anyopaque) callconv(.c) c_int, data: ?*anyopaque) c_uint;

/// The first word of an Exec line (after any leading `env VAR=value`).
fn firstCommand(exec: []const u8) []const u8 {
    var words = std.mem.tokenizeScalar(u8, exec, ' ');
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, "env")) continue;
        if (std.mem.indexOfScalar(u8, w, '=') != null) continue;
        return w;
    }
    return "";
}

/// The greeter starts no X server, so an X11 session is offered only when its
/// command brings one up: dkde's own (through startx), or startx and xinit.
fn startsOwnServer(command: []const u8) bool {
    const name = std.fs.path.basename(command);
    for ([_][]const u8{ "dkde-session", "startx", "xinit" }) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    return false;
}

test "only X11 sessions that start their own server are offered" {
    try std.testing.expect(startsOwnServer(firstCommand("dkde-session --x11")));
    try std.testing.expect(startsOwnServer(firstCommand("env A=b /usr/bin/startx /usr/bin/startxfce4")));
    try std.testing.expect(!startsOwnServer(firstCommand("startxfce4")));
    try std.testing.expect(!startsOwnServer(firstCommand("openbox-session")));
}

fn commandExists(a: std.mem.Allocator, cmd: []const u8) bool {
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        const z = a.dupeSentinel(u8, cmd, 0) catch return false;
        defer a.free(z);
        return std.c.access(z.ptr, std.c.X_OK) == 0;
    }
    const path = std.mem.span(glib.getenv("PATH") orelse "/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin");
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |d| {
        const full = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ d, cmd }, 0) catch return false;
        defer a.free(full);
        if (std.c.access(full.ptr, std.c.X_OK) == 0) return true;
    }
    return false;
}

const App = struct {
    allocator: std.mem.Allocator,
    greeter: ?*Greeter = null,
};

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-greeter",
        .summary = "Graphical login screen (run by greetd)",
        .options =
        \\Run by greetd inside a kiosk compositor (see dkde-greeter-session); it
        \\is not meant to be started by hand. No operands, no other options.
        \\It asks greetd to sign the chosen account in and start its session.
        \\
        \\Environment:
        \\  GREETD_SOCK              greetd's socket; set by greetd
        \\  DKDE_GREETER_THEME=FILE  read this theme instead of
        \\                           /etc/dkde/greeter.toml
        \\
        \\Files:
        \\  /etc/dkde/greeter.toml           the look (see greeter.toml(5))
        \\  /var/cache/dkde-greeter/         remembered sessions, shared
        \\                                   backgrounds and pictures
        \\  /usr/share/wayland-sessions, /usr/share/xsessions
        \\                                   the sessions offered (*.desktop)
        \\
        \\Exit: 0 when the screen closes after a sign-in; 2 on an unknown option.
        \\Manual: man dkde-greeter
        ,
    });
    common.perf.init();
    var debug_allocator: common.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var app: App = .{ .allocator = allocator };
    const gtk_app = gtk.Application.new("org.dkde.greeter", .{ .non_unique = true });
    defer gtk_app.as(gobject.Object).unref();
    _ = gio.Application.signals.activate.connect(gtk_app, *App, &Greeter.activate, &app, .{});
    const status = gio.Application.run(gtk_app.as(gio.Application), @intCast(init.args.vector.len), @ptrCast(@constCast(init.args.vector.ptr)));
    if (app.greeter) |g| g.destroy();
    if (status != 0) std.process.exit(@intCast(status));
}

test {
    _ = @import("layouts.zig");
    _ = @import("greetd.zig");
    _ = @import("theme.zig");
    _ = @import("safewrite.zig");
    _ = @import("pictures.zig");
}

/// What a file the greeter wrote itself holds. The account folder is writable by everyone, so anything
/// else there is ignored: a link, a pipe (opening one would block until somebody writes) or a file another
/// account made. Null when there is no such file, or it is larger than `buf`.
fn readOwnFile(buf: []u8, path: []const u8) ?[]const u8 {
    const linux = std.os.linux;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return null;
    const rc = linux.open(z.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .UID = true, .NLINK = true, .SIZE = true }, &st)) != .SUCCESS) return null;
    if (st.mode & 0o170000 != 0o100000 or st.uid != linux.getuid() or st.nlink != 1 or st.size >= buf.len) return null;
    const n = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}

test "a remembered session is read only from a plain file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = "dkde.desktop" });
    try tmp.dir.symLink(io, "plain", "link", .{});
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pipe = try std.fmt.bufPrintSentinel(&path_buf, "{s}/pipe", .{dir}, 0);
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.mknod(pipe.ptr, 0o010644, 0));
    var buf: [64]u8 = undefined;
    var name: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("dkde.desktop", readOwnFile(&buf, try std.fmt.bufPrint(&name, "{s}/plain", .{dir})).?);
    try std.testing.expectEqual(@as(?[]const u8, null), readOwnFile(&buf, pipe));
    try std.testing.expectEqual(@as(?[]const u8, null), readOwnFile(&buf, try std.fmt.bufPrint(&name, "{s}/link", .{dir})));
    try std.testing.expectEqual(@as(?[]const u8, null), readOwnFile(&buf, try std.fmt.bufPrint(&name, "{s}/none", .{dir})));
}

test "text is cut at a character boundary" {
    // "é" is two bytes: a cut in the middle of it must drop the whole character.
    try std.testing.expectEqualStrings("ab", Greeter.cut("abé", 3));
    try std.testing.expectEqualStrings("abé", Greeter.cut("abé", 4));
    try std.testing.expectEqualStrings("abc", Greeter.cut("abc", 10));
    try std.testing.expectEqualStrings("ab", Greeter.cut("ab\xff\xfe", 4));
}
