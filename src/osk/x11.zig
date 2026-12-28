// SPDX-License-Identifier: GPL-2.0-or-later
//! The X11 side of the on-screen keyboard. The window is a dock along the bottom of the screen that does not take
//! the focus, with a strut so windows keep clear; keys are typed with the XTEST extension. The keyboard's own
//! keymap is not the server's, so each key is sent as its keysym on a spare keycode (as xdotool does): the program
//! gets the character whatever layout the server has.

const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const glib = @import("glib2");
const gdkx11 = @import("gdkx114");
const x = @import("xlibc");
const xkb = @import("xkb.zig");
const state = @import("state.zig");

extern fn usleep(us: c_uint) c_int;

/// Whether GTK is running on X11 (and so this file, not layer-shell and the virtual keyboard, is used).
pub fn active() bool {
    const gdisplay = gdk.Display.getDefault() orelse return false;
    return gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(gdisplay)), gdkx11.X11Display.getGObjectType()) != 0;
}

var shared: ?*x.Display = null;

fn display() ?*x.Display {
    if (shared == null) shared = x.XOpenDisplay(null);
    return shared;
}

/// The root window's _XKB_RULES_NAMES, copied into `buf`; empty when there is none.
pub fn rulesProperty(buf: []u8) []const u8 {
    const d = display() orelse return "";
    const name = x.XInternAtom(d, "_XKB_RULES_NAMES", 1);
    if (name == 0) return "";
    var kind: x.Atom = 0;
    var format: c_int = 0;
    var count: c_ulong = 0;
    var left: c_ulong = 0;
    var data: [*c]u8 = null;
    if (x.XGetWindowProperty(d, x.XDefaultRootWindow(d), name, 0, 256, 0, x.XA_STRING, &kind, &format, &count, &left, &data) != 0 or data == null) return "";
    defer _ = x.XFree(data);
    if (format != 8) return "";
    const n = @min(buf.len, count);
    @memcpy(buf[0..n], data[0..n]);
    return buf[0..n];
}

fn xidOf(window: *gtk.Window) c_ulong {
    const native: *gtk.Native = @ptrCast(window);
    const surf = native.getSurface() orelse return 0;
    if (gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(surf)), gdkx11.X11Surface.getGObjectType()) == 0) return 0;
    return @intCast(gdkx11.X11Surface.getXid(@ptrCast(surf)));
}

// ---- the window ----------------------------------------------------------------------------------------

const Dock = struct {
    window: *gtk.Window,
    reserve: bool,
    xid: c_ulong = 0,
};

/// Set by `setupWindow`; until then no window (`xid` 0) is known, so `setInput` does nothing.
var dock: Dock = .{ .window = undefined, .reserve = false };

fn monitor() gdk.Rectangle {
    var rect: gdk.Rectangle = .{ .f_x = 0, .f_y = 0, .f_width = 1280, .f_height = 720 };
    if (gdk.Display.getDefault()) |d| {
        if (d.getMonitors().getItem(0)) |item| {
            const m: *gdk.Monitor = @ptrCast(@alignCast(item));
            m.getGeometry(&rect);
            gobject.Object.unref(@ptrCast(@alignCast(item)));
        }
    }
    return rect;
}

/// Makes `window` a dock across the bottom of the first monitor. Call before it is shown.
pub fn setupWindow(window: *gtk.Window, reserve: bool) void {
    dock = .{ .window = window, .reserve = reserve };
    const rect = monitor();
    window.setDecorated(0);
    window.setDefaultSize(rect.f_width, 1);
    window.as(gtk.Widget).setSizeRequest(rect.f_width, -1);
    _ = gtk.Widget.signals.realize.connect(window.as(gtk.Widget), *Dock, &onRealize, &dock, .{});
    _ = gtk.Widget.signals.map.connect(window.as(gtk.Widget), *Dock, &onMap, &dock, .{});
}

fn setAtomProperty(d: *x.Display, xid: c_ulong, prop: [*:0]const u8, value: [*:0]const u8) void {
    var a: x.Atom = x.XInternAtom(d, value, 0);
    _ = x.XChangeProperty(d, xid, x.XInternAtom(d, prop, 0), 4, 32, x.PropModeReplace, @ptrCast(&a), 1);
}

fn onRealize(_: *gtk.Widget, self: *Dock) callconv(.c) void {
    const d = display() orelse return;
    self.xid = xidOf(self.window);
    if (self.xid == 0) return;
    // Read by the window manager when the window is shown.
    setAtomProperty(d, self.xid, "_NET_WM_WINDOW_TYPE", "_NET_WM_WINDOW_TYPE_DOCK");
    _ = x.XFlush(d);
}

fn onMap(_: *gtk.Widget, self: *Dock) callconv(.c) void {
    // The height is known once GTK has laid the keys out.
    _ = glib.timeoutAdd(120, place, self);
}

fn place(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Dock = @ptrCast(@alignCast(data.?));
    const d = display() orelse return 0;
    if (self.xid == 0) return 0;
    const rect = monitor();
    const h: c_int = @max(self.window.as(gtk.Widget).getHeight(), 100);
    // Never take the keyboard focus: the keys are for the program that has it.
    var hints = x.XWMHints{ .flags = x.InputHint, .input = 0 };
    _ = x.XSetWMHints(d, self.xid, &hints);
    _ = x.XMoveResizeWindow(d, self.xid, rect.f_x, rect.f_y + rect.f_height - h, @intCast(rect.f_width), @intCast(h));
    var strut: [12]c_ulong = @splat(0);
    if (self.reserve) {
        strut[3] = @intCast(@max(h, 0));
        // A monitor left of the origin has a negative x; the property holds unsigned numbers.
        strut[10] = @intCast(@max(rect.f_x, 0));
        strut[11] = @intCast(@max(rect.f_x + rect.f_width - 1, 0));
    }
    _ = x.XChangeProperty(d, self.xid, x.XInternAtom(d, "_NET_WM_STRUT_PARTIAL", 0), 6, 32, x.PropModeReplace, @ptrCast(&strut), 12);
    _ = x.XChangeProperty(d, self.xid, x.XInternAtom(d, "_NET_WM_STRUT", 0), 6, 32, x.PropModeReplace, @ptrCast(&strut), 4);
    _ = x.XFlush(d);
    return 0;
}

// ---- typing --------------------------------------------------------------------------------------------

pub const Typer = struct {
    dpy: *x.Display,
    keymap: ?xkb.Keymap = null,
    mask: u32 = 0,
    scratch: x.KeyCode,
    mapped: c_ulong = 0,

    pub const OpenError = error{ NoDisplay, NoXTest, NoSpareKey };

    pub fn open() OpenError!Typer {
        const d = display() orelse return error.NoDisplay;
        var ev: c_int = 0;
        var er: c_int = 0;
        var maj: c_int = 0;
        var min: c_int = 0;
        if (x.XTestQueryExtension(d, &ev, &er, &maj, &min) == 0) return error.NoXTest;
        return .{ .dpy = d, .scratch = spareKey(d) orelse return error.NoSpareKey };
    }

    /// A keycode no key uses: its keysyms are all empty.
    fn spareKey(d: *x.Display) ?x.KeyCode {
        var lo: c_int = 0;
        var hi: c_int = 0;
        _ = x.XDisplayKeycodes(d, &lo, &hi);
        var per: c_int = 0;
        const syms = x.XGetKeyboardMapping(d, @intCast(lo), hi - lo + 1, &per) orelse return null;
        defer _ = x.XFree(syms);
        var k: c_int = hi;
        while (k >= lo) : (k -= 1) {
            const row = syms[@intCast((k - lo) * per)..][0..@intCast(per)];
            var empty = true;
            for (row) |s| if (s != 0) {
                empty = false;
            };
            if (empty) return @intCast(k);
        }
        return null;
    }

    pub fn close(self: *Typer) void {
        self.release();
        if (self.keymap) |*k| k.deinit();
        _ = x.XFlush(self.dpy);
    }

    /// Leaves the spare key empty again.
    fn release(self: *Typer) void {
        var none = [2]c_ulong{ 0, 0 };
        _ = x.XChangeKeyboardMapping(self.dpy, self.scratch, 2, &none, 1);
        self.mapped = 0;
    }

    /// Keeps the layout to look the keysyms up in; the server's own keymap is left alone.
    pub fn setKeymap(self: *Typer, text: []const u8) bool {
        var buf: [64 * 1024]u8 = undefined;
        if (text.len + 1 > buf.len) return false;
        const km = xkb.Keymap.fromText(text, &buf) orelse return false;
        if (self.keymap) |*old| old.deinit();
        self.keymap = km;
        return true;
    }

    fn modKey(self: *Typer, sym: c_ulong) x.KeyCode {
        return x.XKeysymToKeycode(self.dpy, sym);
    }

    fn press(self: *Typer, code: x.KeyCode, down: bool) void {
        if (code == 0) return;
        _ = x.XTestFakeKeyEvent(self.dpy, code, @intFromBool(down), 0);
    }

    pub fn send(self: *Typer, events: []const state.Event) void {
        for (events) |e| switch (e) {
            .mods => |m| {
                // Shift, Caps and AltGr are in the keysym; the others are real modifiers for shortcuts.
                const changed = m ^ self.mask;
                if (changed & state.bit(.ctrl) != 0) self.press(self.modKey(x.XK_Control_L), m & state.bit(.ctrl) != 0);
                if (changed & state.bit(.alt) != 0) self.press(self.modKey(x.XK_Alt_L), m & state.bit(.alt) != 0);
                if (changed & state.bit(.super) != 0) self.press(self.modKey(x.XK_Super_L), m & state.bit(.super) != 0);
                self.mask = m;
            },
            .down => |code| self.key(code, true),
            .up => |code| self.key(code, false),
        };
        _ = x.XFlush(self.dpy);
    }

    fn key(self: *Typer, code: u32, down: bool) void {
        const km = if (self.keymap) |*k| k else return;
        if (down) {
            km.setMods(self.mask & (state.bit(.shift) | state.bit(.caps) | state.bit(.altgr)));
            const sym = km.keysym(code);
            if (sym == 0) return;
            if (sym != self.mapped) {
                // Twice: a key with one keysym is read by the X core protocol as a lower-case letter's pair.
                var s = [2]c_ulong{ sym, sym };
                _ = x.XChangeKeyboardMapping(self.dpy, self.scratch, 2, &s, 1);
                _ = x.XSync(self.dpy, 0);
                // The server tells every program of the change; give them a moment, or the first key is lost.
                _ = usleep(15_000);
                self.mapped = sym;
            }
        } else if (self.mapped == 0) return;
        self.press(self.scratch, down);
    }
};

/// Presses the keys of `events` as the server's own keys (`dkde-osk type`): the key named by its place on a US
/// keyboard is X keycode evdev + 8, and the modifiers are pressed keys, so a program sees Control and Shift held
/// as it does for a person. (The keyboard on the screen sends keysyms instead, which loses Shift.) The `.mods`
/// events are the Wayland keyboard's and are not needed here.
pub fn typeRaw(events: []const state.Event) error{ NoDisplay, NoXTest }!void {
    const d = display() orelse return error.NoDisplay;
    var ev: c_int = 0;
    var er: c_int = 0;
    var maj: c_int = 0;
    var min: c_int = 0;
    if (x.XTestQueryExtension(d, &ev, &er, &maj, &min) == 0) return error.NoXTest;
    for (events) |e| switch (e) {
        .mods => {},
        .down => |code| _ = x.XTestFakeKeyEvent(d, @intCast(code + 8), 1, 0),
        .up => |code| _ = x.XTestFakeKeyEvent(d, @intCast(code + 8), 0, 0),
    };
    _ = x.XSync(d, 0);
}

/// While the layout list's search box is open it needs the real keyboard.
pub fn setInput(on: bool) void {
    const d = display() orelse return;
    if (dock.xid == 0) return;
    var hints = x.XWMHints{ .flags = x.InputHint, .input = @intFromBool(on) };
    _ = x.XSetWMHints(d, dock.xid, &hints);
    _ = x.XFlush(d);
}
