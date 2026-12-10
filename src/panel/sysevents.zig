// SPDX-License-Identifier: GPL-2.0-or-later
//! Changes the kernel itself reports, with no program to run and nothing to
//! poll: power, radio switch and backlight events (netlink uevents), and the
//! clock being set, which also happens on waking from sleep (a timerfd).

const std = @import("std");
const glib = @import("glib2");

const log = std.log.scoped(.sysevents);

extern fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern fn bind(fd: c_int, addr: *const SockaddrNl, len: u32) c_int;
extern fn recv(fd: c_int, buf: [*]u8, len: usize, flags: c_int) isize;
extern fn read(fd: c_int, buf: [*]u8, len: usize) isize;
extern fn close(fd: c_int) c_int;
extern fn timerfd_create(clock: c_int, flags: c_int) c_int;
extern fn timerfd_settime(fd: c_int, flags: c_int, new: *const Itimerspec, old: ?*Itimerspec) c_int;
extern fn g_unix_fd_add(fd: c_int, condition: c_int, func: *const fn (c_int, c_int, ?*anyopaque) callconv(.c) c_int, data: ?*anyopaque) c_uint;

const SockaddrNl = extern struct { family: u16 = 16, pad: u16 = 0, pid: u32 = 0, groups: u32 = 0 };
const Timespec = extern struct { sec: i64, nsec: i64 };
const Itimerspec = extern struct { interval: Timespec, value: Timespec };

const nonblock_cloexec = 0o4000 | 0o2000000;

pub const Kind = enum { power, radio, backlight };

/// What a uevent is about: `ACTION@path`, then `KEY=value` strings, each ending in a zero.
pub fn kindOf(message: []const u8) ?Kind {
    var it = std.mem.splitScalar(u8, message, 0);
    while (it.next()) |field| {
        if (std.mem.eql(u8, field, "SUBSYSTEM=power_supply")) return .power;
        if (std.mem.eql(u8, field, "SUBSYSTEM=rfkill")) return .radio;
        if (std.mem.eql(u8, field, "SUBSYSTEM=backlight")) return .backlight;
    }
    return null;
}

/// A source on a file descriptor; `stop` removes it and closes the descriptor.
pub const Watch = struct {
    fd: c_int = -1,
    source: c_uint = 0,
    on: ?*const fn (?*anyopaque, ?Kind) void = null,
    ctx: ?*anyopaque = null,

    /// Kernel events. `self` must stay where it is until `stop`.
    pub fn uevents(self: *Watch, on: *const fn (?*anyopaque, ?Kind) void, ctx: ?*anyopaque) void {
        // AF_NETLINK, SOCK_DGRAM, NETLINK_KOBJECT_UEVENT; group 1 is the kernel's.
        const fd = socket(16, 2 | nonblock_cloexec, 15);
        if (fd < 0) return log.debug("no uevent socket", .{});
        if (bind(fd, &.{ .groups = 1 }, @sizeOf(SockaddrNl)) != 0) {
            _ = close(fd);
            return log.debug("uevent socket not bound", .{});
        }
        self.* = .{ .fd = fd, .on = on, .ctx = ctx };
        self.source = g_unix_fd_add(fd, 1, onUevent, self);
    }

    /// The wall clock was set or jumped: a time change, or waking from sleep.
    pub fn clockSet(self: *Watch, on: *const fn (?*anyopaque, ?Kind) void, ctx: ?*anyopaque) void {
        const fd = timerfd_create(0, nonblock_cloexec);
        if (fd < 0) return;
        self.* = .{ .fd = fd, .on = on, .ctx = ctx };
        if (!arm(fd)) {
            _ = close(fd);
            self.fd = -1;
            return;
        }
        self.source = g_unix_fd_add(fd, 1, onClock, self);
    }

    pub fn stop(self: *Watch) void {
        if (self.source != 0) _ = glib.Source.remove(self.source);
        if (self.fd >= 0) _ = close(self.fd);
        self.* = .{};
    }

    /// A timer for the far future (2096), cancelled when the clock is set.
    fn arm(fd: c_int) bool {
        const far: Itimerspec = .{ .interval = .{ .sec = 0, .nsec = 0 }, .value = .{ .sec = 4_000_000_000, .nsec = 0 } };
        // TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET.
        return timerfd_settime(fd, 1 | 2, &far, null) == 0;
    }

    fn onUevent(fd: c_int, _: c_int, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Watch = @ptrCast(@alignCast(data.?));
        var buf: [4096]u8 = undefined;
        // A bounded number at a time; anything left wakes us again.
        for (0..64) |_| {
            const n = recv(fd, &buf, buf.len, 0);
            if (n <= 0) break;
            if (kindOf(buf[0..@intCast(n)])) |kind| self.on.?(self.ctx, kind);
        }
        return 1;
    }

    fn onClock(fd: c_int, _: c_int, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Watch = @ptrCast(@alignCast(data.?));
        var count: [8]u8 = undefined;
        // Fails with ECANCELED after a jump, which is the news.
        _ = read(fd, &count, count.len);
        _ = arm(fd);
        self.on.?(self.ctx, null);
        return 1;
    }
};

test "which uevents matter" {
    try std.testing.expectEqual(Kind.power, kindOf("change@/devices/x\x00ACTION=change\x00SUBSYSTEM=power_supply\x00").?);
    try std.testing.expectEqual(Kind.radio, kindOf("change@/devices/y\x00SUBSYSTEM=rfkill\x00").?);
    try std.testing.expectEqual(null, kindOf("add@/devices/z\x00SUBSYSTEM=usb\x00"));
}
