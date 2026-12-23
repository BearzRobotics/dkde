// SPDX-License-Identifier: GPL-2.0-or-later
//! The keyboard that types: a zwp_virtual_keyboard_v1 on the seat, with the keymap of the layout on screen.

const std = @import("std");
const wayland = @import("wayland");
const state = @import("state.zig");
const x11 = @import("x11.zig");

const wl = wayland.client.wl;
const zwp = wayland.client.zwp;

extern fn memfd_create(name: [*:0]const u8, flags: c_uint) c_int;
extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern fn close(fd: c_int) c_int;
const Timespec = extern struct { sec: i64, nsec: i64 };
extern fn clock_gettime(clock: c_int, spec: *Timespec) c_int;

const Globals = struct {
    seat: ?*wl.Seat = null,
    keyboards: ?*zwp.VirtualKeyboardManagerV1 = null,
};

fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, globals: *Globals) void {
    switch (event) {
        .global => |g| {
            const name = std.mem.span(g.interface);
            if (std.mem.eql(u8, name, std.mem.span(zwp.VirtualKeyboardManagerV1.interface.name))) {
                globals.keyboards = registry.bind(g.name, zwp.VirtualKeyboardManagerV1, 1) catch null;
            } else if (std.mem.eql(u8, name, std.mem.span(wl.Seat.interface.name))) {
                if (globals.seat == null) globals.seat = registry.bind(g.name, wl.Seat, 1) catch null;
            }
        },
        .global_remove => {},
    }
}

fn now() u32 {
    var spec: Timespec = undefined;
    _ = clock_gettime(1, &spec); // CLOCK_MONOTONIC
    return @truncate(@as(u64, @intCast(spec.sec)) * 1000 + @as(u64, @intCast(spec.nsec)) / 1_000_000);
}

const WaylandKeyboard = struct {
    display: *wl.Display,
    kb: *zwp.VirtualKeyboardV1,

    pub const OpenError = error{ NoCompositor, NoVirtualKeyboard, NoSeat };

    /// Connects (a connection of its own: this only sends) and makes the keyboard.
    pub fn open() OpenError!WaylandKeyboard {
        const display = wl.Display.connect(null) catch return error.NoCompositor;
        const registry = display.getRegistry() catch return error.NoCompositor;
        var globals: Globals = .{};
        registry.setListener(*Globals, registryEvent, &globals);
        if (display.roundtrip() != .SUCCESS) return error.NoCompositor;
        const manager = globals.keyboards orelse return error.NoVirtualKeyboard;
        const seat = globals.seat orelse return error.NoSeat;
        const kb = manager.createVirtualKeyboard(seat) catch return error.NoVirtualKeyboard;
        return .{ .display = display, .kb = kb };
    }

    pub fn close(self: *WaylandKeyboard) void {
        self.kb.destroy();
        _ = self.display.roundtrip();
        self.display.disconnect();
    }

    /// Gives the compositor a keymap (xkb text). Sent again for each layout; the program with the keyboard
    /// focus is handed the new one.
    pub fn setKeymap(self: *WaylandKeyboard, text: []const u8) bool {
        const fd = memfd_create("dkde-osk-keymap", 0);
        if (fd < 0) return false;
        defer _ = close_fd(fd);
        // The protocol wants the text with its end mark.
        var buf: [64 * 1024]u8 = undefined;
        if (text.len + 1 > buf.len) return false;
        @memcpy(buf[0..text.len], text);
        buf[text.len] = 0;
        const total = text.len + 1;
        if (write(fd, &buf, total) != @as(isize, @intCast(total))) return false;
        self.kb.keymap(1, fd, @intCast(total)); // 1 is xkb_v1
        _ = self.display.roundtrip();
        return true;
    }

    pub fn send(self: *WaylandKeyboard, events: []const state.Event) void {
        for (events) |e| switch (e) {
            .mods => |m| self.kb.modifiers(m, 0, 0, 0),
            .down => |k| self.kb.key(now(), k, 1),
            .up => |k| self.kb.key(now(), k, 0),
        };
        _ = self.display.roundtrip();
    }
};

fn close_fd(fd: c_int) c_int {
    return close(fd);
}

/// What types: the virtual keyboard of the compositor on Wayland, XTEST on X11.
pub const Keyboard = union(enum) {
    wayland: WaylandKeyboard,
    x11: x11.Typer,

    pub const OpenError = error{ NoCompositor, NoVirtualKeyboard, NoSeat, NoDisplay, NoXTest, NoSpareKey };

    pub fn open() OpenError!Keyboard {
        if (x11.active()) return .{ .x11 = try x11.Typer.open() };
        return .{ .wayland = try WaylandKeyboard.open() };
    }

    pub fn close(self: *Keyboard) void {
        switch (self.*) {
            .wayland => |*k| k.close(),
            .x11 => |*k| k.close(),
        }
    }

    pub fn setKeymap(self: *Keyboard, text: []const u8) bool {
        return switch (self.*) {
            .wayland => |*k| k.setKeymap(text),
            .x11 => |*k| k.setKeymap(text),
        };
    }

    pub fn send(self: *Keyboard, events: []const state.Event) void {
        switch (self.*) {
            .wayland => |*k| k.send(events),
            .x11 => |*k| k.send(events),
        }
    }
};
