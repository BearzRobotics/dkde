// SPDX-License-Identifier: GPL-2.0-or-later
//! The suspends dkde does not start (the lid, the power key, another program):
//! with logind or elogind, a "delay" inhibitor holds the suspend back while
//! the screen is locked, when `[power] lock-before-sleep` is on. Without
//! logind there is nothing to listen to.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const core = @import("core");

const log = std.log.scoped(.sleepwatch);

const bus_name = "org.freedesktop.login1";
const object_path = "/org/freedesktop/login1";
const interface = "org.freedesktop.login1.Manager";

extern fn close(fd: c_int) c_int;

pub const SleepWatch = struct {
    allocator: std.mem.Allocator,
    config: *core.Config,
    bus: *gio.DBusConnection,
    /// logind waits for this to be closed before it suspends.
    delay: c_int = -1,

    /// Starts listening. Does nothing, quietly, without a system bus.
    pub fn start(self: *SleepWatch, allocator: std.mem.Allocator, config: *core.Config) bool {
        var err: ?*glib.Error = null;
        const bus = gio.busGetSync(.system, null, &err) orelse {
            if (err) |e| {
                log.info("no system bus, so only dkde's own sleeps lock the screen: {s}", .{e.f_message orelse "unknown error"});
                e.free();
            }
            return false;
        };
        self.* = .{ .allocator = allocator, .config = config, .bus = bus };
        _ = bus.signalSubscribe(bus_name, interface, "PrepareForSleep", object_path, null, .{}, onPrepareForSleep, self, null);
        self.hold();
        return true;
    }

    fn hold(self: *SleepWatch) void {
        if (self.delay >= 0) return;
        var args = [_]*glib.Variant{
            glib.Variant.newString("sleep"),
            glib.Variant.newString("dkde"),
            glib.Variant.newString("Lock the screen before sleeping"),
            glib.Variant.newString("delay"),
        };
        // Null when the reply carries no descriptor: GIO then leaves it unset.
        var fds: ?*gio.UnixFDList = null;
        var err: ?*glib.Error = null;
        const reply = self.bus.callWithUnixFdListSync(bus_name, object_path, interface, "Inhibit", glib.Variant.newTuple(&args, args.len), null, .{}, 3000, null, @ptrCast(&fds), null, &err) orelse {
            if (err) |e| {
                log.warn("logind did not delay suspends, so the screen may lock only after waking: {s}", .{e.f_message orelse "unknown error"});
                e.free();
            }
            return;
        };
        defer reply.unref();
        const list = fds orelse return log.warn("logind sent no descriptor to delay a suspend with", .{});
        defer list.unref();
        // The reply holds an index into the list; there is one descriptor.
        const fd = list.get(0, null);
        if (fd < 0) return log.warn("logind sent no descriptor to delay a suspend with", .{});
        self.delay = fd;
    }

    fn release(self: *SleepWatch) void {
        if (self.delay < 0) return;
        _ = close(self.delay);
        self.delay = -1;
    }

    fn onPrepareForSleep(
        _: *gio.DBusConnection,
        _: ?[*:0]const u8,
        _: [*:0]const u8,
        _: [*:0]const u8,
        _: [*:0]const u8,
        parameters: *glib.Variant,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *SleepWatch = @ptrCast(@alignCast(data.?));
        const child = parameters.getChildValue(0);
        defer child.unref();
        if (child.getBoolean() == 0) {
            log.info("awake again", .{});
            return self.hold();
        }
        if (!self.config.getBool("power", "lock-before-sleep", true)) return self.release();
        log.info("the system is about to sleep: locking first", .{});
        const command = core.screenlock.lockCommand(self.allocator, self.config);
        defer if (command) |c| self.allocator.free(c);
        core.screenlock.lock(self.allocator, command, core.screenlock.default_settle_ms, self, onLocked);
    }

    fn onLocked(context: ?*anyopaque, outcome: core.screenlock.Outcome) void {
        const self: *SleepWatch = @ptrCast(@alignCast(context.?));
        // This suspend cannot be refused: the delay only gave the time to lock.
        core.screenlock.tellAfterSleep(outcome);
        self.release();
    }
};
