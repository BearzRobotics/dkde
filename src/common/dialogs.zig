// SPDX-License-Identifier: GPL-2.0-or-later
//! Error and confirmation dialogs shared by every component (SPEC.md 4.2).
//! Errors are shown only here, at the UI boundary (SPEC.md 6.4).

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");

/// What a message window needs to answer once and clean up.
const Ask = struct {
    window: *gtk.Window,
    cancel_index: c_int,
    /// null for a plain notice.
    callback: ?*const fn (*anyopaque, c_int) void,
    data: ?*anyopaque,
    /// Frees `data` when the window is dropped without calling back (its parent went first); null when the
    /// caller owns `data` some other way.
    release: ?*const fn (*anyopaque) void = null,
    answered: bool = false,
    /// The window this one is transient for, while it exists: when it is destroyed first, the caller's data may be
    /// gone with it, so this window no longer calls back (a context the callback would have freed leaks instead).
    parent: ?*gtk.Window = null,
    parent_handler: c_ulong = 0,
};

/// Builds the message window (DKDE's own: GTK's stock AlertDialog looks out of place, see
/// `filepicker.zig`): `message` in bold, `detail` under it, `buttons` in a row on the right. Enter
/// presses `default_index`, Escape and the window's close button answer `cancel_index`.
fn present(
    parent: ?*gtk.Window,
    message: [:0]const u8,
    detail: ?[:0]const u8,
    buttons: []const [*:0]const u8,
    cancel_index: c_int,
    default_index: c_int,
    callback: ?*const fn (*anyopaque, c_int) void,
    data: ?*anyopaque,
    release: ?*const fn (*anyopaque) void,
) void {
    const a = std.heap.c_allocator;
    const ask = a.create(Ask) catch {
        // No memory for a window: the answer is the safe one.
        if (callback) |cb| cb(data.?, cancel_index);
        return;
    };
    const window = gtk.Window.new();
    ask.* = .{ .window = window, .cancel_index = cancel_index, .callback = callback, .data = data, .release = release };
    window.as(gtk.Widget).addCssClass("dkde");
    window.as(gtk.Widget).addCssClass("dkde-message");
    window.setModal(1);
    window.setResizable(0);
    window.setDefaultSize(420, -1);
    window.setTitle(message.ptr);
    if (parent) |p| {
        window.setTransientFor(p);
        if (callback != null) {
            ask.parent = p;
            ask.parent_handler = gtk.Widget.signals.destroy.connect(p.as(gtk.Widget), *Ask, &onParentDestroy, ask, .{});
        }
    }

    const box = gtk.Box.new(.vertical, 12);
    box.as(gtk.Widget).setMarginTop(18);
    box.as(gtk.Widget).setMarginBottom(14);
    box.as(gtk.Widget).setMarginStart(20);
    box.as(gtk.Widget).setMarginEnd(20);
    window.setChild(box.as(gtk.Widget));

    const title = gtk.Label.new(message.ptr);
    title.setXalign(0);
    title.setWrap(1);
    title.setMaxWidthChars(48);
    title.setSelectable(1);
    title.as(gtk.Widget).addCssClass("title-4");
    box.append(title.as(gtk.Widget));
    if (detail) |d| {
        const text = gtk.Label.new(d.ptr);
        text.setXalign(0);
        text.setWrap(1);
        text.setMaxWidthChars(56);
        text.setSelectable(1);
        box.append(text.as(gtk.Widget));
    }

    const row = gtk.Box.new(.horizontal, 8);
    row.as(gtk.Widget).setHalign(.end);
    row.as(gtk.Widget).setMarginTop(6);
    box.append(row.as(gtk.Widget));
    var focus: ?*gtk.Button = null;
    for (buttons, 0..) |label, i| {
        const button = gtk.Button.newWithLabel(label);
        const index: c_int = @intCast(i);
        const click = a.create(Click) catch continue;
        click.* = .{ .ask = ask, .index = index };
        _ = gtk.Button.signals.clicked.connect(button, *Click, &onClick, click, .{});
        _ = gtk.Widget.signals.destroy.connect(button.as(gtk.Widget), *Click, &onClickDestroy, click, .{});
        row.append(button.as(gtk.Widget));
        if (index == default_index) focus = button;
    }
    if (focus) |b| {
        window.setDefaultWidget(b.as(gtk.Widget));
        _ = b.as(gtk.Widget).grabFocus();
    }

    _ = gtk.Window.signals.close_request.connect(window, *Ask, &onClose, ask, .{});
    _ = gtk.Widget.signals.destroy.connect(window.as(gtk.Widget), *Ask, &onAskDestroy, ask, .{});
    closeOnEscape(window);
    window.present();
}

const Click = struct { ask: *Ask, index: c_int };

fn answer(ask: *Ask, index: c_int) void {
    if (ask.answered) return;
    ask.answered = true;
    if (ask.callback) |cb| cb(ask.data.?, index);
}

fn onClick(_: *gtk.Button, click: *Click) callconv(.c) void {
    const ask = click.ask;
    answer(ask, click.index);
    ask.window.destroy();
}

fn onClickDestroy(_: *gtk.Widget, click: *Click) callconv(.c) void {
    std.heap.c_allocator.destroy(click);
}

/// Closing (Escape, the title bar) answers with the cancel button.
fn onClose(_: *gtk.Window, ask: *Ask) callconv(.c) c_int {
    answer(ask, ask.cancel_index);
    return 0;
}

/// The window this one belongs to is going: nothing may be called back into its owner any more.
fn onParentDestroy(_: *gtk.Widget, ask: *Ask) callconv(.c) void {
    if (!ask.answered and ask.callback != null) {
        if (ask.release) |r| r(ask.data.?);
    }
    ask.callback = null;
    ask.parent = null;
    ask.parent_handler = 0;
}

fn onAskDestroy(_: *gtk.Widget, ask: *Ask) callconv(.c) void {
    answer(ask, ask.cancel_index);
    if (ask.parent) |p| gobject.signalHandlerDisconnect(p.as(gobject.Object), ask.parent_handler);
    std.heap.c_allocator.destroy(ask);
}

/// Shows `message` with an OK button. Both strings are copied by GTK.
pub fn showError(parent: ?*gtk.Window, message: [:0]const u8, detail: ?[:0]const u8) void {
    // What the person saw, so a report can say it too.
    std.log.scoped(.dialog).err("shown: {s}{s}{s}", .{ message, if (detail != null) ": " else "", detail orelse "" });
    present(parent, message, detail, &.{"OK"}, 0, 0, null, null, null);
}

/// Asks the user to pick one of `buttons`; `callback(data, index)` runs with
/// the chosen index, or `cancel_index` when the window was dismissed. Enter does what
/// Escape does, the cancel button: a question about deleting or overwriting
/// must not be answered "yes" by a key pressed out of habit. Where Enter should
/// do something that loses nothing (Save, Apply), use `chooseWithDefault`.
pub fn choose(
    parent: ?*gtk.Window,
    message: [:0]const u8,
    detail: ?[:0]const u8,
    buttons: []const [*:0]const u8,
    cancel_index: c_int,
    comptime Data: type,
    callback: *const fn (*Data, c_int) void,
    data: *Data,
) void {
    chooseWithDefault(parent, message, detail, buttons, cancel_index, cancel_index, Data, callback, data);
}

/// `choose` with `default_index` as the button Enter presses. Never give it one that loses something.
pub fn chooseWithDefault(
    parent: ?*gtk.Window,
    message: [:0]const u8,
    detail: ?[:0]const u8,
    buttons: []const [*:0]const u8,
    cancel_index: c_int,
    default_index: c_int,
    comptime Data: type,
    callback: *const fn (*Data, c_int) void,
    data: *Data,
) void {
    present(parent, message, detail, buttons, cancel_index, default_index, @ptrCast(callback), data, null);
}

/// `chooseWithDefault` for a `data` that the callback frees: when the parent window is destroyed first the callback
/// never runs, and `release` frees it instead. (Also when no window could be built: then the callback runs, as ever.)
pub fn chooseOwned(
    parent: ?*gtk.Window,
    message: [:0]const u8,
    detail: ?[:0]const u8,
    buttons: []const [*:0]const u8,
    cancel_index: c_int,
    default_index: c_int,
    comptime Data: type,
    callback: *const fn (*Data, c_int) void,
    data: *Data,
    release: *const fn (*Data) void,
) void {
    present(parent, message, detail, buttons, cancel_index, default_index, @ptrCast(callback), data, @ptrCast(release));
}

/// Makes Escape close a dialog window (GTK windows do not do this by themselves).
/// A popup or entry inside that uses Escape itself still gets it first.
pub fn closeOnEscape(window: anytype) void {
    const win = window.as(gtk.Window);
    const keys = gtk.EventControllerKey.new();
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *gtk.Window, &onEscape, win, .{});
    win.as(gtk.Widget).addController(keys.as(gtk.EventController));
}

fn onEscape(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, win: *gtk.Window) callconv(.c) c_int {
    if (keyval != gdk.KEY_Escape) return 0;
    win.close();
    return 1;
}
