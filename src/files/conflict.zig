// SPDX-License-Identifier: GPL-2.0-or-later
//! The question a copy or move asks when the name is taken: what is there and what is coming (size and date), then
//! Replace (a folder: Merge), Keep Both, Rename, Skip or Cancel, and whether to do the same for every clash like it.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");
const common = @import("common");
const pure = @import("pure.zig");

/// What is in the way of what. A remembered answer holds for one of these only.
pub const Clash = enum { file, folder, mismatch };

pub const Action = enum { skip, keep_both, replace, rename, cancel };

pub const Answer = struct {
    action: Action,
    /// Do the same for the clashes of this kind that follow.
    all: bool = false,
    /// For `rename`; only valid during the call.
    name: []const u8 = "",
};

/// Whether `name` can be the new name of a file.
pub fn isName(name: []const u8) bool {
    return name.len > 0 and name.len <= 255 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and
        std.mem.findScalar(u8, name, '/') == null;
}

const Dialog = struct {
    window: *gtk.Window,
    entry: *gtk.Entry,
    every: *gtk.CheckButton,
    rename: *gtk.Button,
    original: [:0]u8,
    data: *anyopaque,
    done: *const fn (*anyopaque, Answer) void,
    answered: bool = false,

    fn answer(self: *Dialog, action: Action) void {
        if (self.answered) return;
        self.answered = true;
        const all = action != .cancel and action != .rename and self.every.getActive() != 0;
        var buf: [256]u8 = undefined;
        const typed = std.mem.span(self.entry.as(gtk.Editable).getText());
        const name = buf[0..@min(typed.len, buf.len)];
        @memcpy(name, typed[0..name.len]);
        const done = self.done;
        const data = self.data;
        self.window.destroy();
        std.heap.c_allocator.free(self.original);
        std.heap.c_allocator.destroy(self);
        done(data, .{ .action = action, .all = all, .name = name });
    }

    fn canRename(self: *Dialog) bool {
        const typed = std.mem.span(self.entry.as(gtk.Editable).getText());
        return self.every.getActive() == 0 and isName(typed) and !std.mem.eql(u8, typed, self.original);
    }

    fn refresh(self: *Dialog) void {
        self.entry.as(gtk.Widget).setSensitive(@intFromBool(self.every.getActive() == 0));
        self.rename.as(gtk.Widget).setSensitive(@intFromBool(self.canRename()));
    }

    fn onChanged(_: *gtk.Entry, self: *Dialog) callconv(.c) void {
        self.refresh();
    }
    fn onToggled(_: *gtk.CheckButton, self: *Dialog) callconv(.c) void {
        self.refresh();
    }
    fn onActivate(_: *gtk.Entry, self: *Dialog) callconv(.c) void {
        if (self.canRename()) self.answer(.rename);
    }
    fn onCancel(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        self.answer(.cancel);
    }
    fn onSkip(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        self.answer(.skip);
    }
    fn onKeepBoth(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        self.answer(.keep_both);
    }
    fn onRename(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        self.answer(.rename);
    }
    fn onReplace(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        self.answer(.replace);
    }
    fn onClose(_: *gtk.Window, self: *Dialog) callconv(.c) c_int {
        self.answer(.cancel);
        return 1;
    }
};

fn label(text: [*:0]const u8, class: ?[*:0]const u8) *gtk.Widget {
    const l = gtk.Label.new(text);
    l.setXalign(0);
    l.setWrap(1);
    l.setMaxWidthChars(56);
    if (class) |c| l.as(gtk.Widget).addCssClass(c);
    return l.as(gtk.Widget);
}

/// One side of the comparison: its icon, what it is, its size (a folder: how much it holds) and when it changed.
/// A file on a server is asked about without waiting for the server (R6-FIL-007): the row is shown at once and filled
/// in when the answer comes. The two widgets are held by a reference of their own until then, so the answer arriving
/// after the dialog closed writes into widgets that are still valid memory (no destroy handler touches them).
fn side(file: *gio.File, title: [*:0]const u8) *gtk.Widget {
    const row = gtk.Box.new(.horizontal, 12);
    const icon = gtk.Image.newFromIconName("text-x-generic");
    icon.setPixelSize(48);
    row.append(icon.as(gtk.Widget));
    const text = gtk.Box.new(.vertical, 2);
    text.append(label(title, "heading"));
    const detail = gtk.Label.new("");
    detail.setXalign(0);
    detail.setWrap(1);
    detail.setMaxWidthChars(56);
    detail.as(gtk.Widget).addCssClass("dim-label");
    text.append(detail.as(gtk.Widget));
    row.append(text.as(gtk.Widget));

    const attributes = "standard::icon,standard::type,standard::size,time::modified";
    if (file.isNative() != 0) {
        const info = file.queryInfo(attributes, .{ .nofollow_symlinks = true }, null, null);
        defer if (info) |i| i.as(gobject.Object).unref();
        describe(file, icon, detail, info);
    } else {
        describe(file, icon, detail, null);
        const ctx = std.heap.c_allocator.create(SideAsk) catch return row.as(gtk.Widget);
        ctx.* = .{
            .file = @ptrCast(file.as(gobject.Object).ref()),
            .icon = @ptrCast(icon.as(gobject.Object).ref()),
            .detail = @ptrCast(detail.as(gobject.Object).ref()),
        };
        file.queryInfoAsync(attributes, .{ .nofollow_symlinks = true }, glib.PRIORITY_DEFAULT, null, onSideInfo, ctx);
    }
    return row.as(gtk.Widget);
}

const SideAsk = struct { file: *gio.File, icon: *gtk.Image, detail: *gtk.Label };

fn onSideInfo(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const ctx: *SideAsk = @ptrCast(@alignCast(data.?));
    defer {
        ctx.file.as(gobject.Object).unref();
        ctx.icon.as(gobject.Object).unref();
        ctx.detail.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(ctx);
    }
    var err: ?*glib.Error = null;
    const info = ctx.file.queryInfoFinish(result, &err);
    if (err) |e| e.free();
    const got = info orelse return;
    defer got.as(gobject.Object).unref();
    describe(ctx.file, ctx.icon, ctx.detail, got);
}

/// Sets the icon and the "size · changed date" line from `info` (null: nothing known yet).
fn describe(file: *gio.File, icon: *gtk.Image, detail: *gtk.Label, info: ?*gio.FileInfo) void {
    if (info) |i| if (i.getIcon()) |gicon| icon.setFromGicon(gicon);
    var size_buf: [64]u8 = undefined;
    var size_text: []const u8 = "";
    var date: ?[*:0]u8 = null;
    defer if (date) |d| glib.free(d);
    if (info) |i| {
        if (i.getFileType() == .directory) {
            var count: u32 = 0;
            // A server's folder is not listed on the window's thread: the question would wait for the server.
            const listable = file.isNative() != 0;
            if (listable) if (file.enumerateChildren("standard::name", .{ .nofollow_symlinks = true }, null, null)) |children| {
                defer children.as(gobject.Object).unref();
                while (count < 10_000) : (count += 1) (children.nextFile(null, null) orelse break).as(gobject.Object).unref();
            };
            if (listable) size_text = std.fmt.bufPrint(&size_buf, "{d} {s}", .{ count, if (count == 1) "item" else "items" }) catch "";
        } else size_text = pure.formatSize(&size_buf, @intCast(@max(i.getSize(), 0)));
        if (i.getModificationDateTime()) |when| {
            defer when.unref();
            if (when.toLocal()) |local| {
                defer local.unref();
                date = local.format("%x %H:%M");
            }
        }
    }
    var buf: [192]u8 = undefined;
    detail.setText(std.fmt.bufPrintSentinel(&buf, "{s}  \u{00B7}  {s} {s}", .{
        size_text, common.tr("changed"), if (date) |d| std.mem.span(d) else "?",
    }, 0) catch "");
}

fn button(box: *gtk.Box, text: [*:0]const u8, self: *Dialog, comptime handler: fn (*gtk.Button, *Dialog) callconv(.c) void) *gtk.Button {
    const b = gtk.Button.newWithLabel(text);
    _ = gtk.Button.signals.clicked.connect(b, *Dialog, &handler, self, .{});
    box.append(b.as(gtk.Widget));
    return b;
}

/// Asks about `source` going to `target`, which is taken. `done` is called exactly once.
pub fn ask(
    parent: ?*gtk.Window,
    source: *gio.File,
    target: *gio.File,
    clash: Clash,
    data: *anyopaque,
    done: *const fn (*anyopaque, Answer) void,
) void {
    const a = std.heap.c_allocator;
    // A file on a server is named by its own name: asking for its display name would wait for the server.
    const info = if (target.isNative() != 0) target.queryInfo("standard::display-name", .{ .nofollow_symlinks = true }, null, null) else null;
    defer if (info) |i| i.as(gobject.Object).unref();
    const base = if (info == null) target.getBasename() else null;
    defer if (base) |bn| glib.free(bn);
    const base_shown = if (base) |bn| glib.filenameDisplayName(bn) else null;
    defer if (base_shown) |bs| glib.free(bs);
    const shown: []const u8 = if (info) |i| std.mem.span(i.getDisplayName()) else if (base_shown) |bs| std.mem.span(bs) else "?";
    const self = a.create(Dialog) catch return done(data, .{ .action = .cancel });
    const original = a.dupeSentinel(u8, shown, 0) catch {
        a.destroy(self);
        return done(data, .{ .action = .cancel });
    };

    const window = gtk.Window.new();
    const title: [*:0]const u8 = switch (clash) {
        .file => common.tr("Replace this file?"),
        .folder => common.tr("Merge these folders?"),
        .mismatch => common.tr("This name is taken"),
    };
    window.setTitle(title);
    window.setModal(1);
    window.setResizable(0);
    if (parent) |p| {
        window.setTransientFor(p);
        window.setApplication(p.getApplication());
    }

    const page = gtk.Box.new(.vertical, 12);
    inline for (.{ "setMarginTop", "setMarginBottom", "setMarginStart", "setMarginEnd" }) |margin| @field(gtk.Widget, margin)(page.as(gtk.Widget), 18);
    var buf: [640]u8 = undefined;
    page.append(label(std.fmt.bufPrintSentinel(&buf, "\u{201C}{s}\u{201D} {s}", .{ shown, common.tr("already exists here.") }, 0) catch title, "title-4"));
    page.append(label(switch (clash) {
        .file => common.tr("Replacing it overwrites what it holds."),
        .folder => common.tr("Merging adds what is new to the folder that is there, and asks before replacing any file."),
        .mismatch => common.tr("One is a folder and the other is not, so neither can replace the other."),
    }, null));
    page.append(side(target, common.tr("Already there")));
    page.append(side(source, common.tr("Being copied or moved")));

    const entry = gtk.Entry.new();
    entry.as(gtk.Editable).setText(original);
    const name_row = gtk.Box.new(.horizontal, 8);
    name_row.append(label(common.tr("Name"), null));
    entry.as(gtk.Widget).setHexpand(1);
    name_row.append(entry.as(gtk.Widget));
    page.append(name_row.as(gtk.Widget));
    const every = gtk.CheckButton.newWithLabel(switch (clash) {
        .file => common.tr("Do this for all files"),
        .folder => common.tr("Do this for all folders"),
        .mismatch => common.tr("Do this for all like this"),
    });
    page.append(every.as(gtk.Widget));

    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).setHalign(.end);
    self.* = .{ .window = window, .entry = entry, .every = every, .rename = undefined, .original = original, .data = data, .done = done };
    const cancel = button(buttons, common.tr("Cancel"), self, Dialog.onCancel);
    _ = button(buttons, common.tr("Skip"), self, Dialog.onSkip);
    _ = button(buttons, common.tr("Keep Both"), self, Dialog.onKeepBoth);
    self.rename = button(buttons, common.tr("Rename"), self, Dialog.onRename);
    if (clash != .mismatch) {
        const replace = button(buttons, if (clash == .folder) common.tr("Merge") else common.tr("Replace"), self, Dialog.onReplace);
        replace.as(gtk.Widget).addCssClass(if (clash == .folder) "suggested-action" else "destructive-action");
    }
    page.append(buttons.as(gtk.Widget));
    window.setChild(page.as(gtk.Widget));

    _ = gtk.Editable.signals.changed.connect(entry.as(gtk.Editable), *Dialog, &onEdited, self, .{});
    _ = gtk.Entry.signals.activate.connect(entry, *Dialog, &Dialog.onActivate, self, .{});
    _ = gtk.CheckButton.signals.toggled.connect(every, *Dialog, &Dialog.onToggled, self, .{});
    _ = gtk.Window.signals.close_request.connect(window, *Dialog, &Dialog.onClose, self, .{});
    common.dialogs.closeOnEscape(window);
    self.refresh();
    window.present();
    // Enter pressed out of habit must not overwrite anything.
    _ = cancel.as(gtk.Widget).grabFocus();
}

fn onEdited(_: *gtk.Editable, self: *Dialog) callconv(.c) void {
    self.refresh();
}

test "a new name is one file name" {
    try std.testing.expect(isName("a.txt"));
    for ([_][]const u8{ "", ".", "..", "a/b" }) |bad| try std.testing.expect(!isName(bad));
}
