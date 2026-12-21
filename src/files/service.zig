// SPDX-License-Identifier: GPL-2.0-or-later
//! The file manager's D-Bus service: `org.freedesktop.FileManager1`, which
//! browsers and other programs call for "show in folder" (ShowFolders,
//! ShowItems, ShowItemProperties). `dkde-files --service` owns the name on
//! the session bus and starts a Files window, a process of its own, for each
//! request. It stays in the background until the bus goes away or another
//! file manager takes the name.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const bus_name = "org.freedesktop.FileManager1";
const object_path = "/org/freedesktop/FileManager1";

const introspection =
    \\<node>
    \\  <interface name="org.freedesktop.FileManager1">
    \\    <method name="ShowFolders">
    \\      <arg direction="in" name="URIs" type="as"/>
    \\      <arg direction="in" name="StartupId" type="s"/>
    \\    </method>
    \\    <method name="ShowItems">
    \\      <arg direction="in" name="URIs" type="as"/>
    \\      <arg direction="in" name="StartupId" type="s"/>
    \\    </method>
    \\    <method name="ShowItemProperties">
    \\      <arg direction="in" name="URIs" type="as"/>
    \\      <arg direction="in" name="StartupId" type="s"/>
    \\    </method>
    \\  </interface>
    \\</node>
;

/// A request names at most this many places; more are ignored.
const max_places = 8;

var loop: ?*glib.MainLoop = null;

/// Runs until the name is lost. Returns the exit status.
pub fn run() u8 {
    if (glib.getenv("DBUS_SESSION_BUS_ADDRESS") == null) {
        std.log.err("no session bus: the file manager service cannot start", .{});
        return 1;
    }
    loop = glib.MainLoop.new(null, 0);
    const owner = gio.busOwnName(.session, bus_name, .{ .do_not_queue = true }, onBusAcquired, null, onNameLost, null, null);
    loop.?.run();
    gio.busUnownName(owner);
    loop.?.unref();
    return 0;
}

fn noopFree(_: ?*anyopaque) callconv(.c) void {}

fn onNameLost(_: ?*gio.DBusConnection, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    // Another file manager has the name, or the bus is gone.
    if (loop) |l| l.quit();
}

fn onBusAcquired(connection: *gio.DBusConnection, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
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
    if (connection.registerObject(object_path, iface, &vtable.table, null, noopFree, &err) == 0) {
        if (err) |e| {
            std.log.err("cannot register {s}: {s}", .{ bus_name, e.f_message orelse "unknown" });
            e.free();
        }
        if (loop) |l| l.quit();
    }
}

fn onMethodCall(
    _: *gio.DBusConnection,
    _: ?[*:0]const u8,
    _: [*:0]const u8,
    _: ?[*:0]const u8,
    method: [*:0]const u8,
    parameters: *glib.Variant,
    invocation: *gio.DBusMethodInvocation,
    _: ?*anyopaque,
) callconv(.c) void {
    const name = std.mem.span(method);
    const parent = std.mem.eql(u8, name, "ShowItems") or std.mem.eql(u8, name, "ShowItemProperties");
    if (!parent and !std.mem.eql(u8, name, "ShowFolders")) {
        invocation.returnErrorLiteral(glib.quarkFromString("dkde-files"), 0, "unknown method");
        return;
    }
    const uris = parameters.getChildValue(0);
    defer uris.unref();
    const count = @min(uris.nChildren(), max_places);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const item = uris.getChildValue(i);
        defer item.unref();
        var length: usize = 0;
        const uri = item.getString(&length);
        show(std.mem.span(uri), parent);
    }
    invocation.returnValue(glib.Variant.newTuple(&[_]*glib.Variant{}, 0));
}

/// Whether the file manager chosen as the default (Settings, Default apps) is another program. D-Bus
/// may start this service although it is not the one the person chose; the chosen one is used then.
fn defaultIsOther() bool {
    const app = gio.AppInfo.getDefaultForType("inode/directory", 0) orelse return false;
    defer app.as(gobject.Object).unref();
    const id = app.getId() orelse return false;
    return !std.mem.eql(u8, std.mem.span(id), "dkde-files.desktop");
}

/// Opens a window on `uri`: a folder, or the folder of an item with the item chosen. Another default
/// file manager is given the folder instead.
fn show(uri: []const u8, parent: bool) void {
    var buf: [4096]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{uri}, 0) catch return;
    const file = gio.File.newForUri(text);
    defer file.as(gobject.Object).unref();

    if (defaultIsOther()) {
        var folder = file;
        var owned: ?*gio.File = null;
        defer if (owned) |o| o.as(gobject.Object).unref();
        if (parent) {
            owned = file.getParent();
            folder = owned orelse return;
        }
        const folder_uri = folder.getUri();
        defer glib.free(folder_uri);
        var err: ?*glib.Error = null;
        if (gio.AppInfo.launchDefaultForUri(folder_uri, null, &err) == 0) {
            if (err) |e| {
                std.log.warn("cannot open {s}: {s}", .{ folder_uri, e.f_message orelse "unknown" });
                e.free();
            }
        }
        return;
    }

    const arg = file.getPath() orelse file.getUri();
    defer glib.free(@constCast(arg));
    var argv = [_]?[*:0]const u8{ "dkde-files", arg, null };
    var err: ?*glib.Error = null;
    if (glib.spawnAsync(null, @ptrCast(&argv), null, .{ .search_path = true }, null, null, null, &err) == 0) {
        if (err) |e| {
            std.log.warn("cannot start dkde-files: {s}", .{e.f_message orelse "unknown"});
            e.free();
        }
    }
}
