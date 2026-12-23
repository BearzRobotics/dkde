// SPDX-License-Identifier: GPL-2.0-or-later
//! Desktop notifications (SPEC.md 5.1): the panel owns
//! `org.freedesktop.Notifications` on the session bus, when there is one,
//! and shows each notification as a toast in the top-right corner. It speaks
//! the Desktop Notifications Specification 1.2 through GIO's GDBus.
//! Supported: summary, body (markup is reduced to plain text), icon,
//! replacing a notification, expiry, closing by click, action buttons
//! (`ActionInvoked`), Do Not Disturb, muted programs, a history, and the
//! corner and time the toasts use (`[notifications]` in panel.toml).

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");

const common = @import("common");

const surface = @import("surface.zig");
const log = @import("notifylog.zig");

const bus_name = "org.freedesktop.Notifications";
const object_path = "/org/freedesktop/Notifications";

const introspection =
    \\<node>
    \\  <interface name="org.freedesktop.Notifications">
    \\    <method name="GetCapabilities"><arg direction="out" name="capabilities" type="as"/></method>
    \\    <method name="Notify">
    \\      <arg direction="in" name="app_name" type="s"/>
    \\      <arg direction="in" name="replaces_id" type="u"/>
    \\      <arg direction="in" name="app_icon" type="s"/>
    \\      <arg direction="in" name="summary" type="s"/>
    \\      <arg direction="in" name="body" type="s"/>
    \\      <arg direction="in" name="actions" type="as"/>
    \\      <arg direction="in" name="hints" type="a{sv}"/>
    \\      <arg direction="in" name="expire_timeout" type="i"/>
    \\      <arg direction="out" name="id" type="u"/>
    \\    </method>
    \\    <method name="CloseNotification"><arg direction="in" name="id" type="u"/></method>
    \\    <method name="GetServerInformation">
    \\      <arg direction="out" name="name" type="s"/>
    \\      <arg direction="out" name="vendor" type="s"/>
    \\      <arg direction="out" name="version" type="s"/>
    \\      <arg direction="out" name="spec_version" type="s"/>
    \\    </method>
    \\    <signal name="ActionInvoked">
    \\      <arg name="id" type="u"/>
    \\      <arg name="action_key" type="s"/>
    \\    </signal>
    \\    <signal name="NotificationClosed">
    \\      <arg name="id" type="u"/>
    \\      <arg name="reason" type="u"/>
    \\    </signal>
    \\  </interface>
    \\</node>
;

const default_timeout_ms = 6000;
const max_visible = 5;

/// Why a notification closed, as the specification numbers them.
const Reason = enum(u32) { expired = 1, dismissed = 2, closed = 3 };

const Toast = struct {
    owner: *Notifications,
    id: u32,
    widget: *gtk.Box,
    icon: *gtk.Image,
    summary: *gtk.Label,
    body: *gtk.Label,
    /// The buttons a program offered; emptied and refilled when it replaces the notice.
    buttons: *gtk.Box,
    timer: c_uint = 0,
    /// Clicking the notice itself invokes the program's "default" action.
    has_default: bool = false,
    bindings: std.ArrayList(*ActionButton) = .empty,
};

/// A button of a toast, with what it reports back.
const ActionButton = struct { toast: *Toast, key: [:0]u8 };

pub const Notifications = struct {
    allocator: std.mem.Allocator,
    owner_id: c_uint = 0,
    connection: ?*gio.DBusConnection = null,
    window: ?*gtk.Window = null,
    stack: ?*gtk.Box = null,
    toasts: std.ArrayList(*Toast) = .empty,
    next_id: u32 = 1,
    config: ?*common.Config = null,
    history: log.History,
    /// The corner the window is anchored to now.
    corner: log.Corner = .top_right,
    /// The notification centre (history list), when open.
    centre: ?*gtk.Window = null,
    centre_list: ?*gtk.Box = null,
    centre_dnd: ?*gtk.Switch = null,

    /// Starts owning the name. With no session bus, GIO reports the name as
    /// lost and nothing else happens.
    pub fn create(allocator: std.mem.Allocator, config: ?*common.Config) ?*Notifications {
        if (glib.getenv("DBUS_SESSION_BUS_ADDRESS") == null) {
            std.log.info("no session bus: notifications are off", .{});
            return null;
        }
        const self = allocator.create(Notifications) catch return null;
        self.* = .{ .allocator = allocator, .config = config, .history = log.History.init(allocator) };
        self.owner_id = gio.busOwnName(.session, bus_name, .{}, onBusAcquired, onNameAcquired, onNameLost, self, null);
        return self;
    }

    pub fn destroy(self: *Notifications) void {
        if (self.owner_id != 0) gio.busUnownName(self.owner_id);
        for (self.toasts.items) |t| {
            if (t.timer != 0) _ = glib.Source.remove(t.timer);
            freeBindings(t);
            self.allocator.destroy(t);
        }
        self.toasts.deinit(self.allocator);
        self.history.deinit();
        if (self.centre) |c| c.destroy();
        if (self.window) |w| w.destroy();
        self.allocator.destroy(self);
    }

    // ---- the bus ----------------------------------------------------------------

    fn onBusAcquired(connection: *gio.DBusConnection, _: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        const self: *Notifications = @ptrCast(@alignCast(data.?));
        self.connection = connection;
        var err: ?*glib.Error = null;
        const node = gio.DBusNodeInfo.newForXml(introspection, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        const iface = node.lookupInterface(bus_name) orelse return;
        const vtable = struct {
            var table: gio.DBusInterfaceVTable = .{
                .f_method_call = onMethodCall,
                .f_get_property = null,
                .f_set_property = null,
                .f_padding = undefined,
            };
        };
        if (connection.registerObject(object_path, iface, &vtable.table, self, noopFree, &err) == 0) {
            if (err) |e| {
                std.log.warn("cannot register notifications: {s}", .{e.f_message orelse "unknown error"});
                e.free();
            }
        }
    }

    fn noopFree(_: ?*anyopaque) callconv(.c) void {}

    fn onNameAcquired(_: *gio.DBusConnection, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
        std.log.info("notifications: ready", .{});
    }

    fn onNameLost(_: *gio.DBusConnection, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
        std.log.info("notifications: another daemon owns the name, or there is no bus", .{});
    }

    fn onMethodCall(
        _: *gio.DBusConnection,
        _: ?[*:0]const u8,
        _: [*:0]const u8,
        _: ?[*:0]const u8,
        method: [*:0]const u8,
        parameters: *glib.Variant,
        invocation: *gio.DBusMethodInvocation,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Notifications = @ptrCast(@alignCast(data.?));
        const name = std.mem.span(method);
        if (std.mem.eql(u8, name, "GetCapabilities")) {
            const caps = [_]?[*:0]const u8{ "body", "icon-static", "actions", "persistence" };
            const list = glib.Variant.newStrv(&caps, caps.len);
            var children = [_]*glib.Variant{list};
            invocation.returnValue(glib.Variant.newTuple(&children, 1));
        } else if (std.mem.eql(u8, name, "GetServerInformation")) {
            var children = [_]*glib.Variant{
                glib.Variant.newString("dkde-panel"),
                glib.Variant.newString("dkde"),
                glib.Variant.newString("0.1"),
                glib.Variant.newString("1.2"),
            };
            invocation.returnValue(glib.Variant.newTuple(&children, 4));
        } else if (std.mem.eql(u8, name, "CloseNotification")) {
            const arg = parameters.getChildValue(0);
            defer arg.unref();
            self.closeById(arg.getUint32(), .closed);
            invocation.returnValue(glib.Variant.newTuple(&[_]*glib.Variant{}, 0));
        } else if (std.mem.eql(u8, name, "Notify")) {
            const id = self.notify(parameters);
            var children = [_]*glib.Variant{glib.Variant.newUint32(id)};
            invocation.returnValue(glib.Variant.newTuple(&children, 1));
        } else {
            invocation.returnErrorLiteral(glib.quarkFromString("dkde-notifications"), 0, "unknown method");
        }
    }

    /// The binding says this cannot answer "no such key"; it can.
    extern fn g_variant_lookup_value(dictionary: *glib.Variant, key: [*:0]const u8, expected_type: ?*anyopaque) ?*glib.Variant;

    fn critical(parameters: *glib.Variant) bool {
        const hints = parameters.getChildValue(6);
        defer hints.unref();
        const urgency = g_variant_lookup_value(hints, "urgency", null) orelse return false;
        defer urgency.unref();
        if (!std.mem.eql(u8, std.mem.span(urgency.getTypeString()), "y")) return false;
        return urgency.getByte() == 2;
    }

    fn string(parameters: *glib.Variant, index: usize) [:0]u8 {
        const child = parameters.getChildValue(index);
        defer child.unref();
        return std.heap.c_allocator.dupeSentinel(u8, std.mem.span(child.getString(null)), 0) catch @panic("OOM");
    }

    // ---- toasts ---------------------------------------------------------------------

    fn notify(self: *Notifications, parameters: *glib.Variant) u32 {
        const a = std.heap.c_allocator;
        const icon = string(parameters, 2);
        defer a.free(icon);
        const summary = string(parameters, 3);
        defer a.free(summary);
        const body = string(parameters, 4);
        defer a.free(body);
        const replaces = blk: {
            const c = parameters.getChildValue(1);
            defer c.unref();
            break :blk c.getUint32();
        };
        var timeout = blk: {
            const c = parameters.getChildValue(7);
            defer c.unref();
            break :blk c.getInt32();
        };
        const urgent = critical(parameters);
        // An urgent message that leaves the time to the server stays.
        if (timeout < 0 and urgent) timeout = 0;
        const app = string(parameters, 0);
        defer a.free(app);

        // A program can send any amount of text. Laying it out would hold up
        // the whole panel, and showing it could cover the screen.
        const title = shortened(a, summary, summary_limit) catch return 0;
        defer a.free(title);
        var body_end = @min(body.len, 4 * body_limit.bytes);
        while (body_end > 0 and body_end < body.len and body[body_end] & 0xc0 == 0x80) body_end -= 1;
        const text = plainText(a, body[0..body_end]) catch return 0;
        defer a.free(text);
        const plain = shortened(a, text, body_limit) catch return 0;
        defer a.free(plain);

        // The actions, copied out of the message.
        var flat: std.ArrayList([]const u8) = .empty;
        defer {
            for (flat.items) |f| a.free(f);
            flat.deinit(a);
        }
        {
            const list = parameters.getChildValue(5);
            defer list.unref();
            const count = @min(list.nChildren(), 2 * (log.max_actions + 1));
            var i: usize = 0;
            while (i < count) : (i += 1) {
                const item = list.getChildValue(i);
                defer item.unref();
                const copy = a.dupe(u8, std.mem.span(item.getString(null))) catch break;
                flat.append(a, copy) catch {
                    a.free(copy);
                    break;
                };
            }
        }

        // Everything is kept; the rules only decide whether it pops up.
        const now: i64 = @divFloor(glib.getRealTime(), std.time.us_per_s);
        const id_for_history = if (replaces != 0) replaces else self.next_id;
        self.history.add(id_for_history, app, title, plain, icon, now) catch {};
        if (self.centre != null) self.fillCentre();
        if (self.centre != null) self.fillCentre();
        const loaded = self.loadRules();
        defer self.freeRules(loaded);
        if (log.decide(loaded.rules, app, urgent) == .quiet) {
            // Nothing is shown, but the id must still be unique.
            if (replaces == 0) self.next_id = if (self.next_id +% 1 == 0) 1 else self.next_id +% 1;
            return id_for_history;
        }

        self.ensureWindow();
        var toast: ?*Toast = null;
        if (replaces != 0) for (self.toasts.items) |t| if (t.id == replaces) {
            toast = t;
        };
        if (toast == null) {
            toast = self.addToast() orelse return 0;
        }
        const t = toast.?;
        self.setActions(t, flat.items);
        if (t.timer != 0) {
            _ = glib.Source.remove(t.timer);
            t.timer = 0;
        }
        setIcon(t.icon, icon);
        t.summary.setText(title);
        t.body.setText(plain);
        t.body.as(gtk.Widget).setVisible(@intFromBool(plain.len > 0));

        // -1: the server's default (the user's setting); 0: never expires.
        const ms: c_uint = if (timeout < 0) self.defaultMs() else @intCast(timeout);
        if (ms > 0) t.timer = glib.timeoutAdd(ms, onExpire, t);
        self.window.?.as(gtk.Widget).setVisible(1);
        return t.id;
    }

    fn ensureWindow(self: *Notifications) void {
        const corner = self.wantedCorner();
        if (self.window) |old| {
            // A new corner applies once the toasts on the screen are gone.
            if (corner == self.corner or self.toasts.items.len > 0) return;
            old.destroy();
            self.window = null;
            self.stack = null;
        }
        self.corner = corner;
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde-toasts");
        surface.setup(window, .{
            .name_space = "dkde-notifications",
            .layer = .overlay,
            .anchors = switch (corner) {
                .top_right => &.{ .top, .right },
                .top_left => &.{ .top, .left },
                .bottom_right => &.{ .bottom, .right },
                .bottom_left => &.{ .bottom, .left },
            },
            .exclusive_zone = 0,
        });
        const stack = gtk.Box.new(.vertical, 8);
        stack.as(gtk.Widget).setMarginTop(16);
        stack.as(gtk.Widget).setMarginEnd(16);
        stack.as(gtk.Widget).setMarginBottom(8);
        stack.as(gtk.Widget).setMarginStart(8);
        window.setChild(stack.as(gtk.Widget));
        self.window = window;
        self.stack = stack;
    }

    fn addToast(self: *Notifications) ?*Toast {
        // The oldest goes when the stack is full.
        // A notice that stays until it is dismissed (a critical one) outlives the ones that time out: the oldest of those goes.
        if (self.toasts.items.len >= max_visible) {
            var victim: usize = 0;
            for (self.toasts.items, 0..) |t, i| if (t.timer != 0) {
                victim = i;
                break;
            };
            self.closeById(self.toasts.items[victim].id, .expired);
        }

        const t = self.allocator.create(Toast) catch return null;
        const box = gtk.Box.new(.horizontal, 12);
        box.as(gtk.Widget).addCssClass("dkde-toast");
        box.as(gtk.Widget).setSizeRequest(340, -1);
        const icon = gtk.Image.new();
        icon.setPixelSize(40);
        icon.as(gtk.Widget).setValign(.start);
        const texts = gtk.Box.new(.vertical, 2);
        texts.as(gtk.Widget).setHexpand(1);
        const summary = gtk.Label.new("");
        summary.setXalign(0);
        summary.setWrap(1);
        summary.setWrapMode(.word_char);
        summary.setMaxWidthChars(44);
        summary.setLines(summary_limit.lines);
        summary.setEllipsize(.end);
        summary.as(gtk.Widget).addCssClass("heading");
        const body = gtk.Label.new("");
        body.setXalign(0);
        body.setWrap(1);
        body.setWrapMode(.word_char);
        body.setMaxWidthChars(44);
        body.setLines(body_limit.lines);
        body.setEllipsize(.end);
        const buttons = gtk.Box.new(.horizontal, 6);
        buttons.as(gtk.Widget).setMarginTop(4);
        buttons.as(gtk.Widget).setVisible(0);
        texts.append(summary.as(gtk.Widget));
        texts.append(body.as(gtk.Widget));
        texts.append(buttons.as(gtk.Widget));
        box.append(icon.as(gtk.Widget));
        box.append(texts.as(gtk.Widget));

        t.* = .{ .owner = self, .id = self.next_id, .widget = box, .icon = icon, .summary = summary, .body = body, .buttons = buttons };
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;

        const click = gtk.GestureClick.new();
        _ = gtk.GestureClick.signals.pressed.connect(click, *Toast, &onToastClick, t, .{});
        box.as(gtk.Widget).addController(click.as(gtk.EventController));
        self.stack.?.append(box.as(gtk.Widget));
        self.toasts.append(self.allocator, t) catch {
            self.allocator.destroy(t);
            return null;
        };
        return t;
    }

    /// A picture a program named by path: shown only if it is a plain file of a sane size. Any program on the
    /// session bus can send a path, and a pipe, a device or a huge picture would stop the whole panel while
    /// GTK opens or decodes it.
    fn setFileIcon(image: *gtk.Image, path: []const u8) void {
        const st = std.Io.Dir.cwd().statFile(common.fsio.io(), path, .{}) catch return image.setFromIconName("dialog-information");
        if (st.kind != .file or st.size > 4 * 1024 * 1024) return image.setFromIconName("dialog-information");
        var buf: [4096:0]u8 = undefined;
        if (path.len >= buf.len) return image.setFromIconName("dialog-information");
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        image.setFromFile(&buf);
    }

    fn setIcon(image: *gtk.Image, icon: []const u8) void {
        if (icon.len == 0) return image.setFromIconName("dialog-information");
        const z = std.heap.c_allocator.dupeSentinel(u8, icon, 0) catch return;
        defer std.heap.c_allocator.free(z);
        if (std.mem.startsWith(u8, z, "file://")) {
            // An address, with its escapes: "%20" is a space in the name.
            const path = glib.filenameFromUri(z, null, null) orelse return image.setFromIconName("dialog-information");
            defer glib.free(path);
            return setFileIcon(image, std.mem.span(path));
        }
        if (z.len > 0 and z[0] == '/') setFileIcon(image, z) else image.setFromIconName(z);
    }

    fn onToastClick(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, t: *Toast) callconv(.c) void {
        // A press on one of the program's buttons is that button's click, not the notice's.
        if (t.widget.as(gtk.Widget).pick(x, y, .{})) |hit| {
            if (hit == t.buttons.as(gtk.Widget) or hit.isAncestor(t.buttons.as(gtk.Widget)) != 0) return;
        }
        const owner = t.owner;
        const id = t.id;
        if (t.has_default) owner.emitAction(id, "default");
        owner.closeById(id, .dismissed);
    }

    /// Replaces the buttons of a toast with the ones the program offers now.
    fn setActions(self: *Notifications, t: *Toast, flat: []const []const u8) void {
        _ = self;
        while (t.buttons.as(gtk.Widget).getFirstChild()) |child| t.buttons.remove(child);
        freeBindings(t);
        var out: [log.max_actions]log.Action = undefined;
        const list = log.parseActions(flat, &out);
        t.has_default = log.hasDefault(flat);
        t.buttons.as(gtk.Widget).setVisible(@intFromBool(list.len > 0));
        for (list) |action| {
            const label = std.heap.c_allocator.dupeSentinel(u8, action.label, 0) catch continue;
            defer std.heap.c_allocator.free(label);
            const key = std.heap.c_allocator.dupeSentinel(u8, action.key, 0) catch continue;
            const data = std.heap.c_allocator.create(ActionButton) catch {
                std.heap.c_allocator.free(key);
                continue;
            };
            data.* = .{ .toast = t, .key = key };
            const button = gtk.Button.newWithLabel(label);
            button.as(gtk.Widget).addCssClass("dkde-toast-action");
            _ = gtk.Button.signals.clicked.connect(button, *ActionButton, &onActionClicked, data, .{});
            t.bindings.append(std.heap.c_allocator, data) catch {};
            t.buttons.append(button.as(gtk.Widget));
        }
    }

    fn onActionClicked(_: *gtk.Button, data: *ActionButton) callconv(.c) void {
        const t = data.toast;
        const owner = t.owner;
        const id = t.id;
        owner.emitAction(id, data.key);
        owner.closeById(id, .dismissed);
    }

    /// The data behind a toast's buttons; call when the buttons go.
    fn freeBindings(t: *Toast) void {
        for (t.bindings.items) |d| {
            std.heap.c_allocator.free(d.key);
            std.heap.c_allocator.destroy(d);
        }
        t.bindings.deinit(std.heap.c_allocator);
        t.bindings = .empty;
    }

    fn emitAction(self: *Notifications, id: u32, key: [:0]const u8) void {
        const connection = self.connection orelse return;
        var children = [_]*glib.Variant{ glib.Variant.newUint32(id), glib.Variant.newString(key) };
        _ = connection.emitSignal(null, object_path, bus_name, "ActionInvoked", glib.Variant.newTuple(&children, 2), null);
    }

    // ---- Do Not Disturb and the centre -----------------------------------------------

    pub fn dnd(self: *Notifications) bool {
        const config = self.config orelse return false;
        return config.getBool("notifications", "dnd", false);
    }

    pub fn setDnd(self: *Notifications, on: bool) void {
        const config = self.config orelse return;
        config.setBool("notifications", "dnd", on) catch |err|
            std.log.warn("Do Not Disturb not saved: {s}", .{@errorName(err)});
        if (self.centre_dnd) |sw| if ((sw.getActive() != 0) != on) sw.setActive(@intFromBool(on));
    }

    /// Opens the centre, or closes it when it is open.
    pub fn toggleCentre(self: *Notifications) void {
        if (self.centre) |c| {
            c.destroy();
            self.centre = null;
            self.centre_list = null;
            self.centre_dnd = null;
            return;
        }
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde-centre-window");
        const corner = self.wantedCorner();
        surface.setup(window, .{
            .name_space = "dkde-notification-centre",
            .layer = .overlay,
            .anchors = switch (corner) {
                .top_right => &.{ .top, .right },
                .top_left => &.{ .top, .left },
                .bottom_right => &.{ .bottom, .right },
                .bottom_left => &.{ .bottom, .left },
            },
            .exclusive_zone = 0,
            .keyboard_mode = .on_demand,
        });
        const outer = gtk.Box.new(.vertical, 8);
        outer.as(gtk.Widget).addCssClass("dkde-centre");
        outer.as(gtk.Widget).setSizeRequest(380, -1);
        outer.as(gtk.Widget).setMarginTop(16);
        outer.as(gtk.Widget).setMarginBottom(16);
        outer.as(gtk.Widget).setMarginStart(16);
        outer.as(gtk.Widget).setMarginEnd(16);

        const head = gtk.Box.new(.horizontal, 8);
        const title = gtk.Label.new(common.tr("Notifications"));
        title.as(gtk.Widget).addCssClass("title-4");
        title.as(gtk.Widget).setHexpand(1);
        title.setXalign(0);
        const dnd_label = gtk.Label.new(common.tr("Do Not Disturb"));
        const sw = gtk.Switch.new();
        sw.setActive(@intFromBool(self.dnd()));
        sw.as(gtk.Widget).setValign(.center);
        _ = gtk.Switch.signals.state_set.connect(sw, *Notifications, &onCentreDnd, self, .{});
        const clear = gtk.Button.newWithLabel(common.tr("Clear all"));
        _ = gtk.Button.signals.clicked.connect(clear, *Notifications, &onCentreClear, self, .{});
        head.append(title.as(gtk.Widget));
        head.append(dnd_label.as(gtk.Widget));
        head.append(sw.as(gtk.Widget));
        head.append(clear.as(gtk.Widget));
        outer.append(head.as(gtk.Widget));

        const list = gtk.Box.new(.vertical, 6);
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.setMaxContentHeight(480);
        scroll.setPropagateNaturalHeight(1);
        scroll.setChild(list.as(gtk.Widget));
        outer.append(scroll.as(gtk.Widget));

        window.setChild(outer.as(gtk.Widget));
        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Notifications, &onCentreKey, self, .{});
        window.as(gtk.Widget).addController(keys.as(gtk.EventController));
        self.centre = window;
        self.centre_list = list;
        self.centre_dnd = sw;
        self.fillCentre();
        window.as(gtk.Widget).setVisible(1);
    }

    fn onCentreKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *Notifications) callconv(.c) c_int {
        if (keyval != gdk.KEY_Escape) return 0;
        self.toggleCentre();
        return 1;
    }

    fn onCentreDnd(_: *gtk.Switch, state: c_int, self: *Notifications) callconv(.c) c_int {
        if ((self.dnd()) != (state != 0)) self.setDnd(state != 0);
        return 0;
    }

    fn onCentreClear(_: *gtk.Button, self: *Notifications) callconv(.c) void {
        self.history.clear();
        self.fillCentre();
    }

    fn onCentreRemove(button: *gtk.Button, self: *Notifications) callconv(.c) void {
        const id: u32 = @intCast(@intFromPtr(gobject.Object.getData(button.as(gobject.Object), "dkde-id")));
        self.history.removeId(id);
        self.fillCentre();
    }

    fn fillCentre(self: *Notifications) void {
        const list = self.centre_list orelse return;
        while (list.as(gtk.Widget).getFirstChild()) |child| list.remove(child);
        if (self.history.items.items.len == 0) {
            const empty = gtk.Label.new(common.tr("No notifications"));
            empty.as(gtk.Widget).addCssClass("dim-label");
            empty.as(gtk.Widget).setMarginTop(24);
            empty.as(gtk.Widget).setMarginBottom(24);
            list.append(empty.as(gtk.Widget));
            return;
        }
        const now: i64 = @divFloor(glib.getRealTime(), std.time.us_per_s);
        const a = std.heap.c_allocator;
        for (self.history.items.items) |r| {
            const row = gtk.Box.new(.horizontal, 10);
            row.as(gtk.Widget).addCssClass("dkde-toast");
            const icon = gtk.Image.new();
            icon.setPixelSize(32);
            icon.as(gtk.Widget).setValign(.start);
            setIcon(icon, r.icon);
            const texts = gtk.Box.new(.vertical, 2);
            texts.as(gtk.Widget).setHexpand(1);
            var age_buf: [32]u8 = undefined;
            const age = log.ageText(&age_buf, now, r.time);
            const head_text = std.fmt.allocPrintSentinel(a, "{s}{s}{s}", .{ r.app, if (r.app.len > 0) " - " else "", age }, 0) catch continue;
            defer a.free(head_text);
            const head = gtk.Label.new(head_text);
            head.setXalign(0);
            head.as(gtk.Widget).addCssClass("dim-label");
            const sum_z = a.dupeSentinel(u8, r.summary, 0) catch continue;
            defer a.free(sum_z);
            const sum = gtk.Label.new(sum_z);
            sum.setXalign(0);
            sum.setWrap(1);
            sum.setMaxWidthChars(38);
            sum.as(gtk.Widget).addCssClass("heading");
            texts.append(head.as(gtk.Widget));
            texts.append(sum.as(gtk.Widget));
            if (r.body.len > 0) {
                const body_z = a.dupeSentinel(u8, r.body, 0) catch continue;
                defer a.free(body_z);
                const body = gtk.Label.new(body_z);
                body.setXalign(0);
                body.setWrap(1);
                body.setMaxWidthChars(38);
                body.setLines(4);
                body.setEllipsize(.end);
                texts.append(body.as(gtk.Widget));
            }
            const close = gtk.Button.newFromIconName("window-close-symbolic");
            close.as(gtk.Button).setHasFrame(0);
            close.as(gtk.Widget).setValign(.start);
            gobject.Object.setData(close.as(gobject.Object), "dkde-id", @ptrFromInt(r.id));
            _ = gtk.Button.signals.clicked.connect(close, *Notifications, &onCentreRemove, self, .{});
            row.append(icon.as(gtk.Widget));
            row.append(texts.as(gtk.Widget));
            row.append(close.as(gtk.Widget));
            list.append(row.as(gtk.Widget));
        }
    }

    const LoadedRules = struct { rules: log.Rules, list: ?[][]u8 };

    /// The rules from the config, read each time so a change in Settings applies at once.
    fn loadRules(self: *Notifications) LoadedRules {
        const config = self.config orelse return .{ .rules = .{}, .list = null };
        const list = config.getStringList(self.allocator, "notifications", "muted") catch null;
        return .{
            .rules = .{
                .dnd = config.getBool("notifications", "dnd", false),
                .muted = if (list) |l| @as([]const []const u8, @ptrCast(l)) else &.{},
                .critical_breaks_dnd = config.getBool("notifications", "critical-through-dnd", true),
            },
            .list = list,
        };
    }

    fn freeRules(self: *Notifications, loaded: LoadedRules) void {
        if (loaded.list) |l| common.config.freeStringList(self.allocator, l);
    }

    fn defaultMs(self: *Notifications) c_uint {
        const config = self.config orelse return default_timeout_ms;
        return log.timeoutMs(config.getInt("notifications", "timeout", default_timeout_ms / 1000), default_timeout_ms);
    }

    fn wantedCorner(self: *Notifications) log.Corner {
        const config = self.config orelse return .top_right;
        const text = config.getString(self.allocator, "notifications", "position", "top-right") catch return .top_right;
        defer self.allocator.free(text);
        return log.Corner.parse(text);
    }

    fn onExpire(data: ?*anyopaque) callconv(.c) c_int {
        const t: *Toast = @ptrCast(@alignCast(data.?));
        t.timer = 0;
        t.owner.closeById(t.id, .expired);
        return 0;
    }

    fn closeById(self: *Notifications, id: u32, reason: Reason) void {
        for (self.toasts.items, 0..) |t, i| {
            if (t.id != id) continue;
            if (t.timer != 0) _ = glib.Source.remove(t.timer);
            self.stack.?.remove(t.widget.as(gtk.Widget));
            freeBindings(t);
            _ = self.toasts.orderedRemove(i);
            self.allocator.destroy(t);
            if (self.toasts.items.len == 0) self.window.?.as(gtk.Widget).setVisible(0);
            self.emitClosed(id, reason);
            return;
        }
    }

    fn emitClosed(self: *Notifications, id: u32, reason: Reason) void {
        const connection = self.connection orelse return;
        var children = [_]*glib.Variant{ glib.Variant.newUint32(id), glib.Variant.newUint32(@backingInt(reason)) };
        _ = connection.emitSignal(null, object_path, bus_name, "NotificationClosed", glib.Variant.newTuple(&children, 2), null);
    }
};

const Limit = struct { bytes: usize, lines: u31 };
const summary_limit: Limit = .{ .bytes = 200, .lines = 2 };
const body_limit: Limit = .{ .bytes = 1000, .lines = 8 };

/// `text` cut to the limit, between characters, with "…" where it was cut.
fn shortened(allocator: std.mem.Allocator, text: []const u8, limit: Limit) ![:0]u8 {
    var end = @min(text.len, limit.bytes);
    var lines: usize = 1;
    for (text[0..end], 0..) |c, i| {
        if (c != '\n') continue;
        if (lines == limit.lines) {
            end = i;
            break;
        }
        lines += 1;
    }
    if (end == text.len) return allocator.dupeSentinel(u8, text, 0);
    // Not through the middle of a character.
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.concatWithSentinel(allocator, u8, &.{ text[0..end], "\u{2026}" }, 0);
}

test "a notification's text is cut to what fits, between characters" {
    const a = std.testing.allocator;
    const short = try shortened(a, "Hello", summary_limit);
    defer a.free(short);
    try std.testing.expectEqualStrings("Hello", short);
    const long = try shortened(a, "ab\u{e9}cd", .{ .bytes = 3, .lines = 1 });
    defer a.free(long);
    try std.testing.expectEqualStrings("ab\u{2026}", long);
    const tall = try shortened(a, "1\n2\n3\n4", .{ .bytes = 100, .lines = 2 });
    defer a.free(tall);
    try std.testing.expectEqualStrings("1\n2\u{2026}", tall);
}

/// Drops the markup tags notifications may use and decodes entities. A "<"
/// that starts no such tag is part of the text: "5 < 6".
fn plainText(allocator: std.mem.Allocator, markup: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < markup.len) {
        const c = markup[i];
        if (c == '<') {
            if (tagEnd(markup[i..])) |len| {
                // <br> and <br/> are line breaks; the others just go.
                if (std.mem.startsWith(u8, markup[i..], "<br")) try out.append(allocator, '\n');
                i += len;
                continue;
            }
        } else if (c == '&') {
            if (entity(markup[i..])) |e| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(e.code, &buf) catch 0;
                if (n > 0) {
                    try out.appendSlice(allocator, buf[0..n]);
                    i += e.len;
                    continue;
                }
            }
        }
        try out.append(allocator, c);
        i += 1;
    }
    return out.toOwnedSliceSentinel(allocator, 0);
}

/// The length of the known tag `text` starts with, or null.
fn tagEnd(text: []const u8) ?usize {
    var at: usize = 1;
    if (at < text.len and text[at] == '/') at += 1;
    const names = [_][]const u8{ "img", "br", "b", "i", "u", "a" };
    const name_len = for (names) |name| {
        if (!std.mem.startsWith(u8, text[at..], name)) continue;
        const after = at + name.len;
        if (after < text.len and (text[after] == '>' or text[after] == '/' or text[after] == ' ')) break name.len;
    } else return null;
    const end = std.mem.indexOfScalarPos(u8, text, at + name_len, '>') orelse return null;
    // Another "<" first: this one opened no tag.
    if (std.mem.indexOfScalar(u8, text[at + name_len .. end], '<') != null) return null;
    return end + 1;
}

const Entity = struct { code: u21, len: usize };

fn entity(text: []const u8) ?Entity {
    const named = [_]struct { []const u8, u21 }{ .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&quot;", '"' }, .{ "&apos;", '\'' } };
    for (named) |n| if (std.mem.startsWith(u8, text, n[0])) return .{ .code = n[1], .len = n[0].len };
    if (text.len < 4 or text[1] != '#') return null;
    const hex = text[2] == 'x' or text[2] == 'X';
    const start: usize = if (hex) 3 else 2;
    const end = std.mem.indexOfScalarPos(u8, text[0..@min(text.len, 12)], start, ';') orelse return null;
    const code = std.fmt.parseInt(u21, text[start..end], if (hex) 16 else 10) catch return null;
    // A null would cut the text short.
    return if (code == 0) null else .{ .code = code, .len = end + 1 };
}

test "text that only looks like markup stays, and numbered characters are read" {
    const a = std.testing.allocator;
    const t = try plainText(a, "5 < 6 apples &#233; &#x41; <b>x</b> <blink> a<b &#0; <a href=\"u\">link</a>");
    defer a.free(t);
    try std.testing.expectEqualStrings("5 < 6 apples é A x <blink> a<b &#0; link", t);
}

test "markup is reduced to text" {
    const a = std.testing.allocator;
    const t = try plainText(a, "<b>Hi</b> &amp; bye<br/>x &lt;y&gt;");
    defer a.free(t);
    try std.testing.expectEqualStrings("Hi & bye\nx <y>", t);
}
