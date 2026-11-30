// SPDX-License-Identifier: GPL-2.0-or-later
//! "Take Ownership…" for a drive whose top folder cannot be written to: a new
//! ext4, btrfs or xfs filesystem belongs to root. udisks does it
//! (`Filesystem.TakeOwnership`), and its rules ask for an administrator
//! password, through whatever polkit agent the session runs. Only the top folder
//! changes owner; what is on the drive keeps its owners.
//!
//! The bar appears only where `pure.ownableDrive` allows (never for a part of
//! the system), and only when udisks knows the drive and has the method
//! (udisks 2.10 does; older ones may not).

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const pure = @import("pure.zig");

const log = std.log.scoped(.files);

const bus_name = "org.freedesktop.UDisks2";
const filesystem = "org.freedesktop.UDisks2.Filesystem";
/// Long enough to type a password.
const take_ms = 5 * 60 * 1000;

pub const Bar = struct {
    allocator: std.mem.Allocator,
    window: *gtk.Window,
    box: *gtk.Box,
    label: *gtk.Label,
    button: *gtk.Button,
    /// Cancelled when the window goes: a reply or an answer that comes later
    /// must not touch the bar.
    alive: *gio.Cancellable,
    /// The look-up for the folder now shown; cancelled when another is shown.
    asking: ?*gio.Cancellable = null,
    /// The drive the bar is offering.
    offer: ?Offer = null,

    const Offer = struct {
        folder: [:0]u8,
        device: [:0]u8,
        object: [:0]u8,

        fn clone(self: Offer, a: std.mem.Allocator) !Offer {
            const folder = try a.dupeSentinel(u8, self.folder, 0);
            errdefer a.free(folder);
            const device = try a.dupeSentinel(u8, self.device, 0);
            errdefer a.free(device);
            return .{ .folder = folder, .device = device, .object = try a.dupeSentinel(u8, self.object, 0) };
        }

        fn deinit(self: Offer, a: std.mem.Allocator) void {
            a.free(self.folder);
            a.free(self.device);
            a.free(self.object);
        }
    };

    pub fn create(allocator: std.mem.Allocator, window: *gtk.Window) !*Bar {
        const self = try allocator.create(Bar);
        const box = gtk.Box.new(.horizontal, 12);
        const label = gtk.Label.new("");
        label.setXalign(0);
        label.setWrap(1);
        label.as(gtk.Widget).setHexpand(1);
        const button = gtk.Button.newWithLabel(common.tr("Take Ownership\u{2026}"));
        button.as(gtk.Widget).setValign(.center);
        box.append(label.as(gtk.Widget));
        box.append(button.as(gtk.Widget));
        const widget_ = box.as(gtk.Widget);
        widget_.setMarginStart(8);
        widget_.setMarginEnd(8);
        widget_.setMarginTop(4);
        widget_.setMarginBottom(4);
        widget_.setVisible(0);
        self.* = .{ .allocator = allocator, .window = window, .box = box, .label = label, .button = button, .alive = gio.Cancellable.new() };
        _ = gtk.Button.signals.clicked.connect(button, *Bar, &onClicked, self, .{});
        return self;
    }

    /// The widgets belong to the window; this ends everything that is waiting.
    pub fn destroy(self: *Bar) void {
        self.alive.cancel();
        self.alive.as(gobject.Object).unref();
        self.stopAsking();
        if (self.offer) |offer| offer.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn widget(self: *Bar) *gtk.Widget {
        return self.box.as(gtk.Widget);
    }

    fn stopAsking(self: *Bar) void {
        const asking = self.asking orelse return;
        asking.cancel();
        asking.as(gobject.Object).unref();
        self.asking = null;
    }

    fn hide(self: *Bar) void {
        self.widget().setVisible(0);
        if (self.offer) |offer| offer.deinit(self.allocator);
        self.offer = null;
    }

    /// The window now shows `folder` (null: not a folder on this computer).
    pub fn show(self: *Bar, folder: ?[]const u8) void {
        self.stopAsking();
        self.hide();
        const path = folder orelse return;
        const device = driveAt(self.allocator, path) orelse return;
        defer self.allocator.free(device);
        const path_z = self.allocator.dupeSentinel(u8, path, 0) catch return;
        defer self.allocator.free(path_z);
        if (!cannotWrite(path_z)) return;

        const connection = gio.busGetSync(.system, null, null) orelse return;
        defer connection.as(gobject.Object).unref();
        const request = Request.create(self, path_z, device) orelse return;
        self.asking = gio.Cancellable.new();
        request.stop = @ptrCast(self.asking.?.as(gobject.Object).ref());

        const spec = [_]*glib.Variant{ dictionary(&.{.{ .key = "path", .value = glib.Variant.newString(request.device) }}), dictionary(&.{}) };
        var args = spec;
        const reply_type = glib.VariantType.new("(ao)");
        defer reply_type.free();
        connection.call(bus_name, "/org/freedesktop/UDisks2/Manager", bus_name ++ ".Manager", "ResolveDevice", glib.Variant.newTuple(&args, args.len), reply_type, .{}, 10000, request.stop, onResolved, request);
    }

    /// One look-up on its way: what it is for, and the means to know whether the
    /// answer is still wanted.
    const Request = struct {
        bar: *Bar,
        allocator: std.mem.Allocator,
        folder: [:0]u8,
        device: [:0]u8,
        object: ?[:0]u8 = null,
        stop: *gio.Cancellable = undefined,

        fn create(bar: *Bar, folder: []const u8, device: []const u8) ?*Request {
            const a = bar.allocator;
            // GLib makes no value at all from text that is not UTF-8.
            if (!std.unicode.utf8ValidateSlice(device)) return null;
            const self = a.create(Request) catch return null;
            const folder_z = a.dupeSentinel(u8, folder, 0) catch {
                a.destroy(self);
                return null;
            };
            const device_z = a.dupeSentinel(u8, device, 0) catch {
                a.free(folder_z);
                a.destroy(self);
                return null;
            };
            self.* = .{ .bar = bar, .allocator = a, .folder = folder_z, .device = device_z };
            return self;
        }

        fn destroy(self: *Request) void {
            const a = self.allocator;
            self.stop.as(gobject.Object).unref();
            a.free(self.folder);
            a.free(self.device);
            if (self.object) |o| a.free(o);
            a.destroy(self);
        }
    };

    /// The reply, or null when there is none to act on (and then `request` is gone).
    fn answer(source: ?*gobject.Object, result: *gio.AsyncResult, request: *Request) ?*glib.Variant {
        const connection: *gio.DBusConnection = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const reply = connection.callFinish(result, &err);
        // Another folder is shown, or the window has gone.
        if (request.stop.isCancelled() != 0) {
            if (reply) |r| r.unref();
            if (err) |e| e.free();
            request.destroy();
            return null;
        }
        if (reply) |r| return r;
        // No udisks, or it does not know the drive: nothing to offer.
        if (err) |e| {
            log.debug("udisks: {s}", .{e.f_message orelse "unknown error"});
            e.free();
        }
        request.destroy();
        return null;
    }

    fn onResolved(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const request: *Request = @ptrCast(@alignCast(data.?));
        const reply = answer(source, result, request) orelse return;
        defer reply.unref();
        const list = reply.getChildValue(0);
        defer list.unref();
        if (list.nChildren() == 0) return request.destroy();
        const first = list.getChildValue(0);
        defer first.unref();
        request.object = request.allocator.dupeSentinel(u8, std.mem.span(first.getString(null)), 0) catch return request.destroy();
        const connection: *gio.DBusConnection = @ptrCast(@alignCast(source.?));
        const reply_type = glib.VariantType.new("(s)");
        defer reply_type.free();
        connection.call(bus_name, request.object.?, "org.freedesktop.DBus.Introspectable", "Introspect", null, reply_type, .{}, 10000, request.stop, onDescribed, request);
    }

    fn onDescribed(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const request: *Request = @ptrCast(@alignCast(data.?));
        const reply = answer(source, result, request) orelse return;
        defer reply.unref();
        defer request.destroy();
        const text = reply.getChildValue(0);
        defer text.unref();
        if (std.mem.indexOf(u8, std.mem.span(text.getString(null)), "name=\"TakeOwnership\"") == null) return;
        const self = request.bar;
        const offer: Offer = .{ .folder = request.folder, .device = request.device, .object = request.object.? };
        self.offer = offer.clone(self.allocator) catch return;
        self.label.setText(common.tr("You cannot add files to this drive: its top folder belongs to someone else."));
        self.button.as(gtk.Widget).setVisible(1);
        self.button.as(gtk.Widget).setSensitive(1);
        self.widget().setVisible(1);
    }

    /// A question or a change the user started, for one drive.
    const Take = struct {
        bar: *Bar,
        allocator: std.mem.Allocator,
        offer: Offer,
        alive: *gio.Cancellable,

        fn destroy(self: *Take) void {
            const a = self.allocator;
            self.offer.deinit(a);
            self.alive.as(gobject.Object).unref();
            a.destroy(self);
        }
    };

    fn onClicked(_: *gtk.Button, self: *Bar) callconv(.c) void {
        const offer = self.offer orelse return;
        const take = self.allocator.create(Take) catch return;
        const copy = offer.clone(self.allocator) catch return self.allocator.destroy(take);
        take.* = .{ .bar = self, .allocator = self.allocator, .offer = copy, .alive = @ptrCast(self.alive.as(gobject.Object).ref()) };
        var detail: [600]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&detail, "The top folder of {s} will belong to you, so that you can add files to it. Files and folders already on the drive keep their owners.\n\nYou will be asked for an administrator password.", .{copy.device}, 0) catch return take.destroy();
        common.dialogs.choose(self.window, common.tr("Take ownership of this drive?"), text, &.{ "Cancel", "Take Ownership" }, 0, Take, onAnswer, take);
    }

    fn onAnswer(take: *Take, index: c_int) void {
        if (index != 1 or take.alive.isCancelled() != 0) return take.destroy();
        const self = take.bar;
        // While the question waited, another drive may have come to be mounted there.
        const now = driveAt(take.allocator, take.offer.folder) orelse return take.destroy();
        defer take.allocator.free(now);
        if (!std.mem.eql(u8, now, take.offer.device)) return take.destroy();
        const connection = gio.busGetSync(.system, null, null) orelse return take.destroy();
        defer connection.as(gobject.Object).unref();
        self.button.as(gtk.Widget).setSensitive(0);
        var args = [_]*glib.Variant{dictionary(&.{})};
        log.info("asking udisks to give {s} ({s}) to this user", .{ take.offer.folder, take.offer.device });
        connection.call(bus_name, take.offer.object, filesystem, "TakeOwnership", glib.Variant.newTuple(&args, args.len), null, .{ .allow_interactive_authorization = true }, take_ms, null, onTaken, take);
    }

    fn onTaken(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const take: *Take = @ptrCast(@alignCast(data.?));
        defer take.destroy();
        const connection: *gio.DBusConnection = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const reply = connection.callFinish(result, &err);
        if (reply) |r| r.unref();
        defer if (err) |e| e.free();
        if (take.alive.isCancelled() != 0) return;
        const self = take.bar;
        // The bar may by now be about another drive, or hidden.
        const same = if (self.offer) |offer| std.mem.eql(u8, offer.object, take.offer.object) else false;
        if (same) self.button.as(gtk.Widget).setSensitive(1);
        if (reply != null) {
            log.info("{s} now belongs to this user", .{take.offer.folder});
            if (same) {
                self.label.setText(common.tr("This drive is yours now: you can add files to it."));
                self.button.as(gtk.Widget).setVisible(0);
            }
            return;
        }
        const message = if (err) |e| std.mem.span(e.f_message orelse "unknown error") else "unknown error";
        log.warn("udisks did not give {s} to this user: {s}", .{ take.offer.folder, message });
        // The password question was closed: nothing to report.
        if (std.mem.indexOf(u8, message, "NotAuthorizedDismissed") != null) return;
        // Without D-Bus's own words in front of what udisks said.
        _ = gio.DBusError.stripRemoteError(err.?);
        const said = std.mem.span(err.?.f_message orelse "unknown error");
        var detail: [600]u8 = undefined;
        const shown = std.fmt.bufPrintSentinel(&detail, "{s}", .{said[0..@min(said.len, 500)]}, 0) catch return;
        common.dialogs.showError(self.window, common.tr("Could not take ownership of the drive"), shown);
    }
};

const Entry = struct { key: [*:0]const u8, value: *glib.Variant };

/// An `a{sv}`.
fn dictionary(entries: []const Entry) *glib.Variant {
    var children: [2]*glib.Variant = undefined;
    std.debug.assert(entries.len <= children.len);
    for (entries, 0..) |entry, i| children[i] = glib.Variant.newDictEntry(glib.Variant.newString(entry.key), glib.Variant.newVariant(entry.value));
    const element = glib.VariantType.new("{sv}");
    defer element.free();
    return glib.Variant.newArray(element, if (entries.len == 0) null else @ptrCast(&children), entries.len);
}

/// The device of the drive whose top folder `path` is, if ownership may be
/// offered there. Owned by the caller. Reads the kernel's list only: the folder
/// itself, which may be on a slow disk, is not touched.
fn driveAt(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const info = (common.fsio.readFile(allocator, "/proc/self/mountinfo", 4 << 20) catch return null) orelse return null;
    defer allocator.free(info);
    return pure.ownableDrive(allocator, info, path) catch null;
}

/// Whether this user cannot write to the folder, and someone else owns it.
fn cannotWrite(path: [:0]const u8) bool {
    if (std.c.access(path.ptr, std.c.W_OK) == 0) return false;
    const file = gio.File.newForPath(path.ptr);
    defer file.as(gobject.Object).unref();
    const info = file.queryInfo("unix::uid", .{}, null, null) orelse return false;
    defer info.as(gobject.Object).unref();
    return info.getAttributeUint32("unix::uid") != std.c.getuid();
}

test "the dictionaries udisks is sent" {
    const empty = dictionary(&.{});
    _ = empty.refSink();
    defer empty.unref();
    try std.testing.expectEqualStrings("a{sv}", std.mem.span(empty.getTypeString()));
    try std.testing.expectEqual(@as(usize, 0), empty.nChildren());
    const one = dictionary(&.{.{ .key = "path", .value = glib.Variant.newString("/dev/sdb1") }});
    _ = one.refSink();
    defer one.unref();
    const printed = one.print(0);
    defer glib.free(printed);
    try std.testing.expectEqualStrings("{'path': <'/dev/sdb1'>}", std.mem.span(printed));
}
