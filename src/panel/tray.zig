// SPDX-License-Identifier: GPL-2.0-or-later
//! The system tray (SPEC.md 5.1): a StatusNotifierItem host. The panel owns
//! `org.kde.StatusNotifierWatcher` on the session bus (nothing else does in a
//! dkde session), apps register their `StatusNotifierItem`, and each shows as
//! an icon in the bar. Left click activates the item, middle click is its
//! secondary action, right click opens its menu: the app's own
//! `com.canonical.dbusmenu` if it has one (shown flat, submenu entries
//! indented), otherwise the item's `ContextMenu` method.
//!
//! With no session bus there is no tray, and the panel carries on without it.

const std = @import("std");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

const common = @import("common");
const iconfile = @import("iconfile.zig");

/// More icons than a bar could show.
const most_items = 64;

const watcher_name = "org.kde.StatusNotifierWatcher";
const watcher_path = "/StatusNotifierWatcher";
const item_interface = "org.kde.StatusNotifierItem";
const default_item_path = "/StatusNotifierItem";

const introspection =
    \\<node>
    \\  <interface name="org.kde.StatusNotifierWatcher">
    \\    <method name="RegisterStatusNotifierItem"><arg direction="in" name="service" type="s"/></method>
    \\    <method name="RegisterStatusNotifierHost"><arg direction="in" name="service" type="s"/></method>
    \\    <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
    \\    <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
    \\    <property name="ProtocolVersion" type="i" access="read"/>
    \\    <signal name="StatusNotifierItemRegistered"><arg type="s"/></signal>
    \\    <signal name="StatusNotifierItemUnregistered"><arg type="s"/></signal>
    \\    <signal name="StatusNotifierHostRegistered"/>
    \\  </interface>
    \\</node>
;

extern fn g_variant_lookup_value(dict: *glib.Variant, key: [*:0]const u8, expected: ?*const anyopaque) ?*glib.Variant;

const Status = enum { passive, active, attention };

const Item = struct {
    /// It said something changed and has not been read since.
    stale: bool = false,
    key: u64,
    service: [:0]u8,
    path: [:0]u8,
    watch_id: c_uint = 0,
    subscription: c_uint = 0,
    icon_name: ?[:0]u8 = null,
    texture: ?*gdk.Texture = null,
    title: ?[:0]u8 = null,
    status: Status = .active,
    menu_path: ?[:0]u8 = null,
};

pub const Tray = struct {
    refetch_source: c_uint = 0,
    allocator: std.mem.Allocator,
    owner_id: c_uint = 0,
    connection: ?*gio.DBusConnection = null,
    items: std.ArrayList(*Item) = .empty,
    /// One box per bar; every one shows the same icons.
    boxes: std.ArrayList(*gtk.Box) = .empty,
    next_key: u64 = 1,
    /// The item whose menu is open, for sending the chosen entry back.
    menu_key: u64 = 0,
    menu_target_path: ?[:0]u8 = null,

    pub fn create(allocator: std.mem.Allocator) ?*Tray {
        if (glib.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return null;
        const self = allocator.create(Tray) catch return null;
        self.* = .{ .allocator = allocator };
        self.owner_id = gio.busOwnName(.session, watcher_name, .{}, onBusAcquired, onNameAcquired, onNameLost, self, null);
        return self;
    }

    pub fn destroy(self: *Tray) void {
        if (self.owner_id != 0) gio.busUnownName(self.owner_id);
        if (self.refetch_source != 0) _ = glib.Source.remove(self.refetch_source);
        for (self.items.items) |item| self.freeItem(item);
        self.items.deinit(self.allocator);
        self.boxes.deinit(self.allocator);
        if (self.menu_target_path) |p| self.allocator.free(p);
        self.allocator.destroy(self);
    }

    /// Adds a bar's tray box; the icons appear in it at once.
    pub fn addBox(self: *Tray, box: *gtk.Box) void {
        self.boxes.append(self.allocator, box) catch return;
        self.populate(box);
    }

    pub fn removeBox(self: *Tray, box: *gtk.Box) void {
        for (self.boxes.items, 0..) |b, i| {
            if (b == box) {
                _ = self.boxes.orderedRemove(i);
                return;
            }
        }
    }

    // ---- the watcher ----------------------------------------------------------------

    fn onBusAcquired(connection: *gio.DBusConnection, _: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        const self: *Tray = @ptrCast(@alignCast(data.?));
        self.connection = connection;
        var err: ?*glib.Error = null;
        const node = gio.DBusNodeInfo.newForXml(introspection, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        const iface = node.lookupInterface(watcher_name) orelse return;
        const vtable = struct {
            var table: gio.DBusInterfaceVTable = .{
                .f_method_call = onMethodCall,
                .f_get_property = onGetProperty,
                .f_set_property = null,
                .f_padding = undefined,
            };
        };
        if (connection.registerObject(watcher_path, iface, &vtable.table, self, noopFree, &err) == 0) {
            if (err) |e| {
                std.log.warn("cannot register the tray watcher: {s}", .{e.f_message orelse "unknown error"});
                e.free();
            }
        }
    }

    fn noopFree(_: ?*anyopaque) callconv(.c) void {}

    fn onNameAcquired(connection: *gio.DBusConnection, _: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        _ = data;
        // We are the host as soon as we own the watcher.
        _ = connection.emitSignal(null, watcher_path, watcher_name, "StatusNotifierHostRegistered", null, null);
        std.log.info("tray: ready", .{});
    }

    fn onNameLost(_: *gio.DBusConnection, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
        std.log.info("tray: another watcher owns the name, or there is no bus", .{});
    }

    fn onMethodCall(
        _: *gio.DBusConnection,
        sender: ?[*:0]const u8,
        _: [*:0]const u8,
        _: ?[*:0]const u8,
        method: [*:0]const u8,
        parameters: *glib.Variant,
        invocation: *gio.DBusMethodInvocation,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Tray = @ptrCast(@alignCast(data.?));
        const name = std.mem.span(method);
        if (std.mem.eql(u8, name, "RegisterStatusNotifierItem")) {
            const arg = parameters.getChildValue(0);
            defer arg.unref();
            self.register(std.mem.span(arg.getString(null)), if (sender) |s| std.mem.span(s) else "");
        } else if (!std.mem.eql(u8, name, "RegisterStatusNotifierHost")) {
            invocation.returnErrorLiteral(glib.quarkFromString("dkde-tray"), 0, "unknown method");
            return;
        }
        invocation.returnValue(glib.Variant.newTuple(&[_]*glib.Variant{}, 0));
    }

    fn onGetProperty(
        _: *gio.DBusConnection,
        _: ?[*:0]const u8,
        _: [*:0]const u8,
        _: [*:0]const u8,
        property: [*:0]const u8,
        _: **glib.Error,
        data: ?*anyopaque,
    ) callconv(.c) ?*glib.Variant {
        const self: *Tray = @ptrCast(@alignCast(data.?));
        const name = std.mem.span(property);
        if (std.mem.eql(u8, name, "IsStatusNotifierHostRegistered")) return glib.Variant.newBoolean(1);
        if (std.mem.eql(u8, name, "ProtocolVersion")) return glib.Variant.newInt32(0);
        if (std.mem.eql(u8, name, "RegisteredStatusNotifierItems")) {
            const a = std.heap.c_allocator;
            var names: std.ArrayList(?[*:0]const u8) = .empty;
            defer names.deinit(a);
            var strings: std.ArrayList([:0]u8) = .empty;
            defer {
                for (strings.items) |s| a.free(s);
                strings.deinit(a);
            }
            for (self.items.items) |item| {
                const text = std.fmt.allocPrintSentinel(a, "{s}{s}", .{ item.service, item.path }, 0) catch continue;
                strings.append(a, text) catch continue;
                names.append(a, text.ptr) catch continue;
            }
            return glib.Variant.newStrv(names.items.ptr, @intCast(names.items.len));
        }
        return null;
    }

    // ---- items ------------------------------------------------------------------------

    /// `service` is a bus name, optionally followed by the object path; some apps
    /// register only an object path, in which case the sender is the bus name.
    fn register(self: *Tray, service: []const u8, sender: []const u8) void {
        var bus: []const u8 = service;
        var path: []const u8 = default_item_path;
        if (service.len > 0 and service[0] == '/') {
            bus = sender;
            path = service;
        } else if (std.mem.indexOfScalar(u8, service, '/')) |slash| {
            bus = service[0..slash];
            path = service[slash..];
        }
        if (bus.len == 0) return;
        // A unique name (":1.23") is the registrant's own or it is not accepted: a client may not
        // make the panel click on someone else's connection. (A well-known name cannot be checked
        // without a round trip to the bus; those stay as registered.)
        if (bus[0] == ':' and sender.len > 0 and !std.mem.eql(u8, bus, sender)) return;
        // Anything on the session bus can register. A name or path that is none
        // would make an icon that never loads and never goes.
        if (self.items.items.len >= most_items) return;
        var bus_buf: [256]u8 = undefined;
        var path_buf: [256]u8 = undefined;
        const bus_z = std.fmt.bufPrintSentinel(&bus_buf, "{s}", .{bus}, 0) catch return;
        const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return;
        if (gio.dbusIsName(bus_z) == 0 or glib.Variant.isObjectPath(path_z) == 0) return;
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.service, bus) and std.mem.eql(u8, item.path, path)) return;
        }
        const item = self.allocator.create(Item) catch return;
        const service_copy = self.allocator.dupeSentinel(u8, bus, 0) catch {
            self.allocator.destroy(item);
            return;
        };
        const path_copy = self.allocator.dupeSentinel(u8, path, 0) catch {
            self.allocator.free(service_copy);
            self.allocator.destroy(item);
            return;
        };
        item.* = .{ .key = self.next_key, .service = service_copy, .path = path_copy };
        self.items.append(self.allocator, item) catch {
            self.allocator.free(service_copy);
            self.allocator.free(path_copy);
            self.allocator.destroy(item);
            return;
        };
        self.next_key += 1;

        const connection = self.connection orelse return;
        const key_ptr: ?*anyopaque = @ptrFromInt(item.key);
        item.watch_id = gio.busWatchNameOnConnection(connection, item.service, .{}, null, onVanished, self, null);
        _ = key_ptr;
        item.subscription = connection.signalSubscribe(item.service, item_interface, null, item.path, null, .{}, onItemSignal, self, null);
        self.fetch(item);

        var buf: [320]u8 = undefined;
        const full = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ item.service, item.path }, 0) catch return;
        var children = [_]*glib.Variant{glib.Variant.newString(full)};
        _ = connection.emitSignal(null, watcher_path, watcher_name, "StatusNotifierItemRegistered", glib.Variant.newTuple(&children, 1), null);
    }

    fn find(self: *Tray, key: u64) ?*Item {
        for (self.items.items) |item| if (item.key == key) return item;
        return null;
    }

    fn findByService(self: *Tray, service: []const u8, path: []const u8) ?*Item {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.service, service) and std.mem.eql(u8, item.path, path)) return item;
        }
        return null;
    }

    fn freeItem(self: *Tray, item: *Item) void {
        if (self.connection) |c| if (item.subscription != 0) c.signalUnsubscribe(item.subscription);
        if (item.watch_id != 0) gio.busUnwatchName(item.watch_id);
        self.allocator.free(item.service);
        self.allocator.free(item.path);
        if (item.icon_name) |n| self.allocator.free(n);
        if (item.title) |n| self.allocator.free(n);
        if (item.menu_path) |n| self.allocator.free(n);
        if (item.texture) |t| t.as(gobject.Object).unref();
        self.allocator.destroy(item);
    }

    /// The app (or the bus connection that registered) went away.
    fn onVanished(_: *gio.DBusConnection, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        const self: *Tray = @ptrCast(@alignCast(data.?));
        const gone = std.mem.span(name);
        var i: usize = 0;
        var changed = false;
        while (i < self.items.items.len) {
            const item = self.items.items[i];
            if (!std.mem.eql(u8, item.service, gone)) {
                i += 1;
                continue;
            }
            _ = self.items.orderedRemove(i);
            if (self.connection) |c| {
                var buf: [320]u8 = undefined;
                if (std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ item.service, item.path }, 0)) |full| {
                    var children = [_]*glib.Variant{glib.Variant.newString(full)};
                    _ = c.emitSignal(null, watcher_path, watcher_name, "StatusNotifierItemUnregistered", glib.Variant.newTuple(&children, 1), null);
                } else |_| {}
            }
            self.freeItem(item);
            changed = true;
        }
        if (changed) self.rebuildAll();
    }

    /// NewIcon, NewTitle, NewStatus and friends: read the properties again.
    fn onItemSignal(
        _: *gio.DBusConnection,
        sender: ?[*:0]const u8,
        path: [*:0]const u8,
        _: [*:0]const u8,
        _: [*:0]const u8,
        _: *glib.Variant,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Tray = @ptrCast(@alignCast(data.?));
        // The sender of a signal is the unique name; items are keyed by the
        // name they registered, so match on the path and refresh them all.
        _ = sender;
        // An animated icon sends these many times a second: they are gathered
        // and the items read once.
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.path, std.mem.span(path))) item.stale = true;
        }
        if (self.refetch_source == 0) self.refetch_source = glib.timeoutAdd(150, onRefetch, self);
    }

    fn onRefetch(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Tray = @ptrCast(@alignCast(data.?));
        self.refetch_source = 0;
        for (self.items.items) |item| {
            if (!item.stale) continue;
            item.stale = false;
            self.fetch(item);
        }
        return 0;
    }

    // ---- properties -----------------------------------------------------------------------

    const Request = struct { tray: *Tray, key: u64 };

    fn fetch(self: *Tray, item: *Item) void {
        const connection = self.connection orelse return;
        const request = self.allocator.create(Request) catch return;
        request.* = .{ .tray = self, .key = item.key };
        var children = [_]*glib.Variant{glib.Variant.newString(item_interface)};
        const reply_type = glib.VariantType.new("(a{sv})");
        defer reply_type.free();
        connection.call(item.service, item.path, "org.freedesktop.DBus.Properties", "GetAll", glib.Variant.newTuple(&children, 1), reply_type, .{}, 5000, null, onProperties, request);
    }

    fn onProperties(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const request: *Request = @ptrCast(@alignCast(data.?));
        const self = request.tray;
        const key = request.key;
        self.allocator.destroy(request);
        const connection: *gio.DBusConnection = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const reply = connection.callFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer reply.unref();
        const item = self.find(key) orelse return;
        const dict = reply.getChildValue(0);
        defer dict.unref();

        item.status = .active;
        if (stringProp(dict, "Status")) |s| {
            defer glib.free(s.ptr);
            if (std.mem.eql(u8, s, "Passive")) item.status = .passive;
            if (std.mem.eql(u8, s, "NeedsAttention")) item.status = .attention;
        }
        const icon_key: [*:0]const u8 = if (item.status == .attention) "AttentionIconName" else "IconName";
        self.setString(&item.icon_name, stringProp(dict, icon_key));
        if (item.icon_name != null and item.icon_name.?.len == 0 and item.status == .attention) {
            self.setString(&item.icon_name, stringProp(dict, "IconName"));
        }
        self.setString(&item.title, stringProp(dict, "Title"));
        self.setString(&item.menu_path, stringProp(dict, "Menu"));
        // GLib refuses a call to anything else without ever answering it.
        if (item.menu_path) |path| if (glib.Variant.isObjectPath(path.ptr) == 0) {
            self.allocator.free(path);
            item.menu_path = null;
        };
        if (item.texture) |t| t.as(gobject.Object).unref();
        item.texture = null;
        if (item.icon_name == null or item.icon_name.?.len == 0) item.texture = pixmapProp(dict);
        self.rebuildAll();
        // Dev aid: pop the first item's menu without a click, for screenshots.
        if (!debug_menu_shown and glib.getenv("DKDE_DEBUG_TRAY_MENU") != null and item.menu_path != null and self.boxes.items.len > 0) {
            debug_menu_shown = true;
            self.openMenu(item, self.boxes.items[0].as(gtk.Widget), 5, 5);
        }
    }

    var debug_menu_shown = false;

    /// A string (or object path) property as a copy from the glib allocator, so the
    /// caller frees it with `glib.free`; null when absent or of another type.
    fn stringProp(dict: *glib.Variant, key: [*:0]const u8) ?[:0]u8 {
        const value = g_variant_lookup_value(dict, key, null) orelse return null;
        defer value.unref();
        const type_string = std.mem.span(value.getTypeString());
        if (!std.mem.eql(u8, type_string, "s") and !std.mem.eql(u8, type_string, "o")) return null;
        const text = std.mem.span(value.getString(null));
        const copy: [*]u8 = @ptrCast(glib.malloc(text.len + 1) orelse return null);
        @memcpy(copy[0..text.len], text);
        copy[text.len] = 0;
        return copy[0..text.len :0];
    }

    /// Moves a glib-allocated string into an item field.
    fn setString(self: *Tray, field: *?[:0]u8, value: ?[:0]u8) void {
        if (field.*) |old| self.allocator.free(old);
        field.* = null;
        const v = value orelse return;
        defer glib.free(v.ptr);
        field.* = self.allocator.dupeSentinel(u8, v, 0) catch null;
    }

    /// The largest icon an application may send, in pixels each way.
    const max_icon = 1024;

    /// `IconPixmap` is a(iiay): width, height and ARGB32 bytes (network order).
    /// It comes from any program on the session bus: asked for without its
    /// type, a value of another one made GLib abort the panel.
    fn pixmapProp(dict: *glib.Variant) ?*gdk.Texture {
        const wanted = glib.VariantType.new("a(iiay)");
        defer wanted.free();
        const value = g_variant_lookup_value(dict, "IconPixmap", wanted) orelse return null;
        defer value.unref();
        const count = value.nChildren();
        if (count == 0) return null;
        // The largest one up to 64 pixels, else the smallest of the bigger ones;
        // the bar scales it down.
        var best: ?*glib.Variant = null;
        var best_size: i32 = 0;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const entry = value.getChildValue(i);
            const w = entry.getChildValue(0);
            const size = w.getInt32();
            w.unref();
            const better = if (size <= 64) size > best_size or best_size > 64 else best == null or (best_size > 64 and size < best_size);
            if (better) {
                if (best) |b| b.unref();
                best = entry;
                best_size = size;
            } else entry.unref();
        }
        const entry = best orelse return null;
        defer entry.unref();
        const wv = entry.getChildValue(0);
        defer wv.unref();
        const hv = entry.getChildValue(1);
        defer hv.unref();
        const bytes = entry.getChildValue(2);
        defer bytes.unref();
        const width = wv.getInt32();
        const height = hv.getInt32();
        var n: usize = 0;
        const raw: [*]const u8 = @ptrCast(bytes.getFixedArray(&n, 1));
        if (width <= 0 or height <= 0 or width > max_icon or height > max_icon) return null;
        const needed = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
        if (n < needed) return null;
        const gbytes = glib.Bytes.new(raw, needed);
        defer gbytes.unref();
        const texture = gdk.MemoryTexture.new(width, height, .a8r8g8b8, gbytes, @as(usize, @intCast(width)) * 4);
        return @ptrCast(texture);
    }

    // ---- the icons -----------------------------------------------------------------------------

    fn rebuildAll(self: *Tray) void {
        for (self.boxes.items) |box| self.populate(box);
    }

    const holder_class = "dkde-tray-item";

    fn populate(self: *Tray, box: *gtk.Box) void {
        // Only the icons: an open menu is a child of the box too.
        var next = box.as(gtk.Widget).getFirstChild();
        while (next) |child| {
            next = child.getNextSibling();
            if (child.hasCssClass(holder_class) != 0) box.remove(child);
        }
        var shown = false;
        for (self.items.items) |item| {
            if (item.status == .passive) continue;
            const image = gtk.Image.new();
            image.setPixelSize(20);
            if (item.icon_name) |name| {
                if (name.len > 0) {
                    // A path comes from the program (any program on the bus): only a plain file of sane size.
                    if (name[0] == '/') {
                        if (iconfile.safe(name)) image.setFromFile(name) else image.setFromIconName("application-x-executable");
                    } else image.setFromIconName(name);
                }
            }
            if (item.texture) |t| image.setFromPaintable(@ptrCast(t));
            if ((item.icon_name == null or item.icon_name.?.len == 0) and item.texture == null) image.setFromIconName("application-x-executable");

            const holder = gtk.Box.new(.horizontal, 0);
            holder.as(gtk.Widget).addCssClass(holder_class);
            if (item.status == .attention) holder.as(gtk.Widget).addCssClass("attention");
            holder.append(image.as(gtk.Widget));
            if (item.title) |t| holder.as(gtk.Widget).setTooltipText(t);

            const click = gtk.GestureClick.new();
            click.as(gtk.GestureSingle).setButton(0);
            const ctx = self.allocator.create(Click) catch continue;
            ctx.* = .{ .tray = self, .key = item.key };
            _ = gtk.GestureClick.signals.pressed.connect(click, *Click, &onClick, ctx, .{});
            _ = gtk.Widget.signals.destroy.connect(holder, *Click, &onClickDestroy, ctx, .{});
            holder.as(gtk.Widget).addController(click.as(gtk.EventController));
            box.append(holder.as(gtk.Widget));
            shown = true;
        }
        box.as(gtk.Widget).setVisible(@intFromBool(shown));
    }

    const Click = struct { tray: *Tray, key: u64 };

    fn onClickDestroy(_: *gtk.Box, ctx: *Click) callconv(.c) void {
        ctx.tray.allocator.destroy(ctx);
    }

    fn onClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, ctx: *Click) callconv(.c) void {
        const self = ctx.tray;
        const item = self.find(ctx.key) orelse return;
        const connection = self.connection orelse return;
        const button = gesture.as(gtk.GestureSingle).getCurrentButton();
        const widget = gesture.as(gtk.EventController).getWidget() orelse return;
        switch (button) {
            1 => self.invoke(connection, item, "Activate"),
            2 => self.invoke(connection, item, "SecondaryActivate"),
            3 => {
                if (item.menu_path) |menu| if (menu.len > 1) return self.openMenu(item, widget, x, y);
                self.invoke(connection, item, "ContextMenu");
            },
            else => {},
        }
    }

    /// Wayland gives a client no screen coordinates, so zeros go to the app.
    fn invoke(_: *Tray, connection: *gio.DBusConnection, item: *Item, method: [*:0]const u8) void {
        var args = [_]*glib.Variant{ glib.Variant.newInt32(0), glib.Variant.newInt32(0) };
        connection.call(item.service, item.path, item_interface, method, glib.Variant.newTuple(&args, 2), null, .{}, 5000, null, null, null);
    }

    // ---- the app's menu (com.canonical.dbusmenu) -------------------------------------------------

    /// `anchor` is the tray's box, not the clicked icon: any change an
    /// application announces rebuilds the icons while its menu is on the way.
    /// Referenced until the answer comes.
    const MenuRequest = struct { tray: *Tray, key: u64, anchor: *gtk.Widget, x: f64, y: f64 };

    fn openMenu(self: *Tray, item: *Item, widget: *gtk.Widget, x: f64, y: f64) void {
        const connection = self.connection orelse return;
        const menu = item.menu_path orelse return;
        var anchor = widget;
        var at_x = x;
        var at_y = y;
        if (widget.hasCssClass(holder_class) != 0) {
            anchor = widget.getParent() orelse return;
            if (widget.translateCoordinates(anchor, x, y, &at_x, &at_y) == 0) return;
        }
        const request = self.allocator.create(MenuRequest) catch return;
        request.* = .{ .tray = self, .key = item.key, .anchor = anchor, .x = at_x, .y = at_y };
        _ = anchor.as(gobject.Object).ref();
        // Some apps build their menu lazily; ask for it to be ready, then fetch.
        var about = [_]*glib.Variant{glib.Variant.newInt32(0)};
        connection.call(item.service, menu, "com.canonical.dbusmenu", "AboutToShow", glib.Variant.newTuple(&about, 1), null, .{}, 2000, null, null, null);

        var args = [_]*glib.Variant{
            glib.Variant.newInt32(0),
            glib.Variant.newInt32(-1),
            glib.Variant.newStrv(&[_]?[*:0]const u8{}, 0),
        };
        const reply_type = glib.VariantType.new("(u(ia{sv}av))");
        defer reply_type.free();
        connection.call(item.service, menu, "com.canonical.dbusmenu", "GetLayout", glib.Variant.newTuple(&args, 3), reply_type, .{}, 5000, null, onLayout, request);
    }

    const Entry = struct { label: [:0]u8, id: i32, enabled: bool };

    fn onLayout(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const request: *MenuRequest = @ptrCast(@alignCast(data.?));
        const self = request.tray;
        defer {
            request.anchor.as(gobject.Object).unref();
            self.allocator.destroy(request);
        }
        const connection: *gio.DBusConnection = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const reply = connection.callFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer reply.unref();
        const item = self.find(request.key) orelse return;

        var entries: std.ArrayList(Entry) = .empty;
        defer {
            for (entries.items) |e| self.allocator.free(e.label);
            entries.deinit(self.allocator);
        }
        const root = reply.getChildValue(1);
        defer root.unref();
        collect(self.allocator, root, 0, &entries);
        if (entries.items.len == 0) return;

        var items: std.ArrayList(common.contextmenu.Item) = .empty;
        defer items.deinit(self.allocator);
        // The application's ids are signed; the menu carries their bits.
        for (entries.items) |e| items.append(self.allocator, .{ .label = e.label, .id = menuId(e.id), .enabled = e.enabled }) catch return;
        // The taskbar may have been rebuilt meanwhile.
        if (request.anchor.getRoot() == null) return;

        self.menu_key = item.key;
        if (self.menu_target_path) |p| self.allocator.free(p);
        self.menu_target_path = self.allocator.dupeSentinel(u8, item.menu_path orelse return, 0) catch null;
        common.contextmenu.show(request.anchor, request.x, request.y, items.items, Tray, onMenuChosen, self);
    }

    fn menuId(id: i32) usize {
        return @as(u32, @bitCast(id));
    }

    fn appId(id: usize) i32 {
        return @bitCast(@as(u32, @truncate(id)));
    }

    /// More of either is not a menu a person can use.
    const max_menu_depth = 8;
    const max_menu_entries = 500;

    fn isType(value: *glib.Variant, comptime signature: [:0]const u8) bool {
        return std.mem.eql(u8, std.mem.span(value.getTypeString()), signature);
    }

    fn boolProp(dict: *glib.Variant, key: [*:0]const u8, default: bool) bool {
        const wanted = glib.VariantType.new("b");
        defer wanted.free();
        const value = g_variant_lookup_value(dict, key, wanted) orelse return default;
        defer value.unref();
        return value.getBoolean() != 0;
    }

    /// Flattens a dbusmenu layout `(ia{sv}av)` into entries; submenus are
    /// indented under their parent. Separators and hidden entries are skipped.
    /// The reply's type fixes only the outermost node: each child is a variant
    /// that may hold anything.
    fn collect(gpa: std.mem.Allocator, node: *glib.Variant, depth: usize, out: *std.ArrayList(Entry)) void {
        if (!isType(node, "(ia{sv}av)")) return;
        const id_value = node.getChildValue(0);
        defer id_value.unref();
        const props = node.getChildValue(1);
        defer props.unref();
        const children = node.getChildValue(2);
        defer children.unref();

        if (depth > 0) addEntry(gpa, id_value.getInt32(), props, depth, out);
        if (depth >= max_menu_depth) return;
        const count = children.nChildren();
        var i: usize = 0;
        while (i < count and out.items.len < max_menu_entries) : (i += 1) {
            const boxed = children.getChildValue(i);
            defer boxed.unref();
            const child = boxed.getVariant();
            defer child.unref();
            collect(gpa, child, depth + 1, out);
        }
    }

    fn addEntry(gpa: std.mem.Allocator, id: i32, props: *glib.Variant, depth: usize, out: *std.ArrayList(Entry)) void {
        if (!boolProp(props, "visible", true)) return;
        if (stringProp(props, "type")) |t| {
            defer glib.free(t.ptr);
            if (std.mem.eql(u8, t, "separator")) return;
        }
        const raw = stringProp(props, "label") orelse return;
        defer glib.free(raw.ptr);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..(depth -| 1)) |_| text.appendSlice(gpa, "    ") catch return;
        // A single underscore marks the mnemonic and "__" is a literal one.
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '_') {
                if (i + 1 < raw.len and raw[i + 1] == '_') {
                    text.append(gpa, '_') catch return;
                    i += 1;
                }
                continue;
            }
            text.append(gpa, raw[i]) catch return;
        }
        const enabled = boolProp(props, "enabled", true);
        const label = gpa.dupeSentinel(u8, text.items, 0) catch return;
        out.append(gpa, .{ .label = label, .id = id, .enabled = enabled }) catch gpa.free(label);
    }

    fn onMenuChosen(self: *Tray, id: usize) void {
        const connection = self.connection orelse return;
        const item = self.find(self.menu_key) orelse return;
        const path = self.menu_target_path orelse return;
        const zero = glib.Variant.newVariant(glib.Variant.newInt32(0));
        var args = [_]*glib.Variant{
            glib.Variant.newInt32(appId(id)),
            glib.Variant.newString("clicked"),
            zero,
            glib.Variant.newUint32(0),
        };
        connection.call(item.service, path, "com.canonical.dbusmenu", "Event", glib.Variant.newTuple(&args, 4), null, .{}, 5000, null, null, null);
    }
};

fn testVariant(text: [:0]const u8) !*glib.Variant {
    var err: ?*glib.Error = null;
    return glib.Variant.parse(null, text, null, null, &err) orelse {
        if (err) |e| e.free();
        return error.BadTestData;
    };
}

test "icon pixels of the wrong type or size are left out" {
    const cases = [_][:0]const u8{
        "@a{sv} {'IconPixmap': <int32 7>}",
        "@a{sv} {'IconPixmap': <'text'>}",
        "@a{sv} {'IconPixmap': <[1, 2]>}",
        "@a{sv} {'IconPixmap': <@a(iiay) []>}",
        // Sizes that are zero, huge, or more than the bytes sent.
        "@a{sv} {'IconPixmap': <[(0, 0, @ay [])]>}",
        "@a{sv} {'IconPixmap': <[(2147483647, 2147483647, @ay [1])]>}",
        "@a{sv} {'IconPixmap': <[(16, 16, [byte 1, 2, 3, 4])]>}",
    };
    for (cases) |text| {
        const dict = try testVariant(text);
        defer dict.unref();
        try std.testing.expect(Tray.pixmapProp(dict) == null);
    }
}

test "a menu layout with wrong types keeps what is well formed" {
    const gpa = std.testing.allocator;
    const root = try testVariant(
        "@(ia{sv}av) (0, {}, [" ++
            "<(int32 -1, @a{sv} {'label': <'Minus _one'>}, @av [])>," ++
            "<'not a menu entry'>," ++
            "<int32 9>," ++
            "<(int32 5, @a{sv} {'label': <'Five'>, 'visible': <'yes'>, 'enabled': <int32 0>}, @av [])>," ++
            "<(int32 6, @a{sv} {'label': <int32 3>}, @av [])>," ++
            "<(int32 7, @a{sv} {'label': <'Off'>, 'enabled': <false>}, @av [])>," ++
            "<(int32 8, @a{sv} {'label': <'Hidden'>, 'visible': <false>}, @av [])>])",
    );
    defer root.unref();
    var out: std.ArrayList(Tray.Entry) = .empty;
    defer {
        for (out.items) |e| gpa.free(e.label);
        out.deinit(gpa);
    }
    Tray.collect(gpa, root, 0, &out);
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqualStrings("Minus one", out.items[0].label);
    try std.testing.expectEqual(@as(i32, -1), Tray.appId(Tray.menuId(out.items[0].id)));
    // A property of the wrong type counts as absent.
    try std.testing.expectEqualStrings("Five", out.items[1].label);
    try std.testing.expect(out.items[1].enabled);
    try std.testing.expect(!out.items[2].enabled);
}

test "a menu nested without end stops" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const levels = 20;
    for (0..levels) |_| try text.appendSlice(gpa, "(int32 1, @a{sv} {'label': <'x'>}, @av [<");
    try text.appendSlice(gpa, "(int32 1, @a{sv} {}, @av [])");
    for (0..levels) |_| try text.appendSlice(gpa, ">])");
    const z = try gpa.dupeSentinel(u8, text.items, 0);
    defer gpa.free(z);
    const root = try testVariant(z);
    defer root.unref();
    var out: std.ArrayList(Tray.Entry) = .empty;
    defer {
        for (out.items) |e| gpa.free(e.label);
        out.deinit(gpa);
    }
    Tray.collect(gpa, root, 0, &out);
    try std.testing.expectEqual(@as(usize, Tray.max_menu_depth), out.items.len);
}
