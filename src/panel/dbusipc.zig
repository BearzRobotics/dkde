// SPDX-License-Identifier: GPL-2.0-or-later
//! The panel's commands on the session bus: `org.dkde.Panel` at `/org/dkde/Panel`, method
//! `Command(s) -> s` (the same words and replies as the socket in ipc.zig: "toggle-menu", "volume-up",
//! "reload", ... and "ok" or an error text). `dkde-panel msg` asks here first and falls back to the socket
//! when there is no bus, so the Start-menu and volume keys work without one (spec 12.5).

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const log = std.log.scoped(.dbus_ipc);

pub const bus_name = "org.dkde.Panel";
pub const object_path = "/org/dkde/Panel";

pub const Handler = *const fn (data: *anyopaque, command: []const u8) []const u8;

const introspection =
    \\<node>
    \\  <interface name="org.dkde.Panel">
    \\    <method name="Command">
    \\      <arg direction="in" name="command" type="s"/>
    \\      <arg direction="out" name="reply" type="s"/>
    \\    </method>
    \\  </interface>
    \\</node>
;

var handler: ?Handler = null;
var handler_data: ?*anyopaque = null;

/// Takes the name on the session bus. Without a bus (no address in the environment) nothing happens:
/// GIO would otherwise try to start one.
pub fn start(h: Handler, data: *anyopaque) void {
    if (glib.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return;
    handler = h;
    handler_data = data;
    _ = gio.busOwnName(.session, bus_name, .{ .do_not_queue = true }, onBusAcquired, null, onNameLost, null, null);
}

fn noopFree(_: ?*anyopaque) callconv(.c) void {}

fn onNameLost(_: ?*gio.DBusConnection, _: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    // Another panel has the name, or the bus is gone: the socket still answers.
    log.info("{s} not owned", .{bus_name});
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
            log.warn("cannot register {s}: {s}", .{ bus_name, e.f_message orelse "unknown" });
            e.free();
        }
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
    if (!std.mem.eql(u8, std.mem.span(method), "Command")) {
        invocation.returnErrorLiteral(glib.quarkFromString("dkde-panel"), 0, "unknown method");
        return;
    }
    const run = handler orelse {
        invocation.returnErrorLiteral(glib.quarkFromString("dkde-panel"), 1, "not ready");
        return;
    };
    const arg = parameters.getChildValue(0);
    defer arg.unref();
    var length: usize = 0;
    const text = arg.getString(&length);
    const reply = run(handler_data.?, std.mem.span(text));
    var buf: [256]u8 = undefined;
    const z: [:0]const u8 = std.fmt.bufPrintSentinel(&buf, "{s}", .{reply}, 0) catch "error: reply too long";
    const children = [_]*glib.Variant{glib.Variant.newString(z.ptr)};
    invocation.returnValue(glib.Variant.newTuple(&children, 1));
}

pub const Answer = union(enum) {
    /// The panel's reply, owned by the caller.
    reply: []u8,
    /// No bus, or no panel with the name on it: the caller tries the socket.
    unavailable,
    /// The panel got the command but did not answer (or the call failed in some other way). Not tried again
    /// by the socket: the command may have run, and a second `toggle-menu` would undo the first.
    failed,
};

/// Asks a running panel over the bus.
pub fn ask(allocator: std.mem.Allocator, command: []const u8) Answer {
    if (glib.getenv("DBUS_SESSION_BUS_ADDRESS") == null) return .unavailable;
    // A D-Bus string is UTF-8: GLib makes no value of anything else, and the tuple below would hold a null.
    // The socket takes any bytes, so that is where the command goes instead.
    if (!std.unicode.utf8ValidateSlice(command)) return .unavailable;
    var buf: [128]u8 = undefined;
    const commandz = std.fmt.bufPrintSentinel(&buf, "{s}", .{command}, 0) catch return .unavailable;
    var err: ?*glib.Error = null;
    const bus = gio.busGetSync(.session, null, &err) orelse {
        if (err) |e| e.free();
        return .unavailable;
    };
    defer bus.as(gobject.Object).unref();
    const children = [_]*glib.Variant{glib.Variant.newString(commandz.ptr)};
    const result = bus.callSync(bus_name, object_path, bus_name, "Command", glib.Variant.newTuple(&children, 1), null, .{}, 3000, null, &err) orelse {
        const e = err orelse return .unavailable;
        defer e.free();
        const absent = e.matches(gio.DBusError.quark(), @intFromEnum(gio.DBusError.service_unknown)) != 0 or
            e.matches(gio.DBusError.quark(), @intFromEnum(gio.DBusError.name_has_no_owner)) != 0;
        if (absent) return .unavailable;
        log.warn("the panel did not answer over the bus: {s}", .{e.f_message orelse "no reason given"});
        return .failed;
    };
    defer result.unref();
    const child = result.getChildValue(0);
    defer child.unref();
    var length: usize = 0;
    const text = child.getString(&length);
    return .{ .reply = allocator.dupe(u8, std.mem.span(text)) catch return .failed };
}
