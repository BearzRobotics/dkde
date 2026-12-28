// SPDX-License-Identifier: GPL-2.0-or-later
//! Sends a desktop notification through the session bus
//! (org.freedesktop.Notifications), for apps that need to tell the user
//! something later: a timer ending, an alarm. Without a bus or a notification
//! daemon it does nothing and says so in the log.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

pub fn send(summary: [:0]const u8, body: [:0]const u8, icon: [:0]const u8) void {
    sendTimed(summary, body, icon, -1);
}

/// `timeout_ms`: -1 for the server's default, 0 to stay until dismissed.
pub fn sendTimed(summary: [:0]const u8, body: [:0]const u8, icon: [:0]const u8, timeout_ms: i32) void {
    _ = deliver(summary, body, icon, timeout_ms, false, .{});
}

/// For what must be seen even under Do Not Disturb: the battery about to run out, a screen left unlocked.
pub fn sendCritical(summary: [:0]const u8, body: [:0]const u8, icon: [:0]const u8) void {
    _ = deliver(summary, body, icon, 0, false, .{ .urgency = 2 });
}

/// Like `sendTimed`, but waits for the notification daemon's answer (up to two seconds) and says
/// whether it took the notification; for a command line tool whose caller wants to know.
pub fn sendChecked(summary: [:0]const u8, body: [:0]const u8, icon: [:0]const u8, timeout_ms: i32) bool {
    return deliver(summary, body, icon, timeout_ms, true, .{});
}

/// What a command line sender may add: the program name the daemon shows and
/// filters on, and the urgency (0 low, 1 normal, 2 critical).
pub const Extra = struct {
    app: [:0]const u8 = "dkde",
    urgency: ?u8 = null,
};

pub fn sendCheckedWith(summary: [:0]const u8, body: [:0]const u8, icon: [:0]const u8, timeout_ms: i32, extra: Extra) bool {
    return deliver(summary, body, icon, timeout_ms, true, extra);
}

fn deliver(summary: [:0]const u8, body: [:0]const u8, icon: [:0]const u8, timeout_ms: i32, wait: bool, extra: Extra) bool {
    var err: ?*glib.Error = null;
    const connection = gio.busGetSync(.session, null, &err) orelse {
        if (err) |e| {
            std.log.warn("no session bus for a notification: {s}", .{e.f_message orelse "unknown error"});
            e.free();
        }
        return false;
    };
    // busGetSync gives a new reference to the shared connection each time; a call in flight holds its own.
    defer connection.as(gobject.Object).unref();
    const no_actions = [_]?[*:0]const u8{};
    // Text from a calendar feed, a drive's label or the command line may not be
    // UTF-8, and GLib then makes no value at all: the tuple below crashed the
    // sender, which for reminders is the panel.
    const clean = [_][*:0]u8{ glib.utf8MakeValid(icon, -1), glib.utf8MakeValid(summary, -1), glib.utf8MakeValid(body, -1), glib.utf8MakeValid(extra.app, -1) };
    defer for (clean) |text| glib.free(text);
    var args = [_]*glib.Variant{
        glib.Variant.newString(clean[3]),
        glib.Variant.newUint32(0),
        glib.Variant.newString(clean[0]),
        glib.Variant.newString(clean[1]),
        glib.Variant.newString(clean[2]),
        glib.Variant.newStrv(&no_actions, 0),
        hints(extra.urgency),
        glib.Variant.newInt32(timeout_ms),
    };
    if (wait) {
        var call_err: ?*glib.Error = null;
        const reply = connection.callSync(
            "org.freedesktop.Notifications",
            "/org/freedesktop/Notifications",
            "org.freedesktop.Notifications",
            "Notify",
            glib.Variant.newTuple(&args, args.len),
            null,
            .{},
            2000,
            null,
            &call_err,
        ) orelse {
            if (call_err) |e| {
                std.log.warn("the notification was not delivered: {s}", .{e.f_message orelse "unknown error"});
                e.free();
            }
            return false;
        };
        reply.unref();
        return true;
    }
    connection.call(
        "org.freedesktop.Notifications",
        "/org/freedesktop/Notifications",
        "org.freedesktop.Notifications",
        "Notify",
        glib.Variant.newTuple(&args, args.len),
        null,
        .{},
        2000,
        null,
        null,
        null,
    );
    return true;
}

/// The `a{sv}` hints: empty, or with the urgency byte.
fn hints(urgency: ?u8) *glib.Variant {
    const element_type = glib.VariantType.new("{sv}");
    defer element_type.free();
    const u = urgency orelse return glib.Variant.newArray(element_type, null, 0);
    var entry = [_]*glib.Variant{glib.Variant.newDictEntry(glib.Variant.newString("urgency"), glib.Variant.newVariant(glib.Variant.newByte(@min(u, 2))))};
    return glib.Variant.newArray(element_type, &entry, 1);
}
