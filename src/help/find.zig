// SPDX-License-Identifier: GPL-2.0-or-later
//! Find in the page being read (Ctrl+F): a bar over the page with a search box, "3 of 12", previous and next.
//! Every match is marked in the page and the current one is selected. The bar knows no tabs: the caller says which
//! text view to look in each time.

const std = @import("std");
const common = @import("common");
const gtk = @import("gtk4");
const glib = @import("glib2");
const gobject = @import("gobject2");

const tr = common.tr;

/// The most matches marked on one page; a one-letter search of a long manual page stops here.
pub const max_marks = 5000;

/// How long the box waits after a key before the page is searched: each search walks the whole page.
pub const typing_delay_ms = 150;

pub const Bar = struct {
    box: *gtk.Box,
    entry: *gtk.SearchEntry,
    count: *gtk.Label,
    /// Called when the search text changes, or Enter, Shift+Enter, F3 or the arrows are used.
    ctx: *anyopaque,
    on_change: *const fn (*anyopaque) void,
    on_step: *const fn (*anyopaque, bool) void,
    on_close: *const fn (*anyopaque) void,
    /// The pending search after typing (a GLib source id), or 0.
    timer: c_uint = 0,
    /// The bar's widgets are being destroyed: no timer may call back. The `Bar` itself lives on (it is a few bytes),
    /// so a late call still reads valid memory.
    dead: bool = false,

    pub fn create(
        ctx: *anyopaque,
        on_change: *const fn (*anyopaque) void,
        on_step: *const fn (*anyopaque, bool) void,
        on_close: *const fn (*anyopaque) void,
    ) *Bar {
        const alloc = std.heap.c_allocator;
        const self = alloc.create(Bar) catch @panic("out of memory");
        self.* = .{
            .box = gtk.Box.new(.horizontal, 6),
            .entry = gtk.SearchEntry.new(),
            .count = gtk.Label.new(""),
            .ctx = ctx,
            .on_change = on_change,
            .on_step = on_step,
            .on_close = on_close,
        };
        const box = self.box.as(gtk.Widget);
        common.widgets.margins(box, 6);
        box.addCssClass("toolbar");
        box.setVisible(0);
        self.entry.setPlaceholderText(tr("Find in this page"));
        self.entry.as(gtk.Widget).setHexpand(1);
        self.entry.as(gtk.Widget).setTooltipText(tr("Enter: next match. Shift+Enter: previous. Esc: close."));
        self.count.as(gtk.Widget).addCssClass("dim-label");
        const prev = gtk.Button.newFromIconName("go-up-symbolic");
        prev.as(gtk.Widget).setTooltipText(tr("Previous match (Shift+F3)"));
        const next = gtk.Button.newFromIconName("go-down-symbolic");
        next.as(gtk.Widget).setTooltipText(tr("Next match (F3)"));
        const close = gtk.Button.newFromIconName("window-close-symbolic");
        close.setHasFrame(0);
        close.as(gtk.Widget).setTooltipText(tr("Close (Esc)"));
        self.box.append(self.entry.as(gtk.Widget));
        self.box.append(self.count.as(gtk.Widget));
        self.box.append(prev.as(gtk.Widget));
        self.box.append(next.as(gtk.Widget));
        self.box.append(close.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(self.box.as(gtk.Widget), *Bar, &onBoxDestroy, self, .{});
        _ = gtk.SearchEntry.signals.search_changed.connect(self.entry, *Bar, &onChanged, self, .{});
        _ = gtk.SearchEntry.signals.activate.connect(self.entry, *Bar, &onActivate, self, .{});
        _ = gtk.SearchEntry.signals.stop_search.connect(self.entry, *Bar, &onStop, self, .{});
        _ = gtk.Button.signals.clicked.connect(prev, *Bar, &onPrev, self, .{});
        _ = gtk.Button.signals.clicked.connect(next, *Bar, &onNext, self, .{});
        _ = gtk.Button.signals.clicked.connect(close, *Bar, &onCloseClicked, self, .{});
        // Shift+Enter goes back; the box's own handler would take it for Enter, so it is caught first.
        const keys = gtk.ShortcutController.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        if (gtk.ShortcutTrigger.parseString("<Shift>Return")) |t| {
            const a = gtk.CallbackAction.new(@ptrCast(&shiftEnter), self, null);
            keys.addShortcut(gtk.Shortcut.new(t, a.as(gtk.ShortcutAction)));
        }
        self.entry.as(gtk.Widget).addController(keys.as(gtk.EventController));
        return self;
    }

    pub fn widget(self: *Bar) *gtk.Widget {
        return self.box.as(gtk.Widget);
    }

    pub fn visible(self: *Bar) bool {
        return self.box.as(gtk.Widget).getVisible() != 0;
    }

    /// Shows the bar with the box focused and its text selected, so typing replaces the last search.
    pub fn open(self: *Bar) void {
        self.box.as(gtk.Widget).setVisible(1);
        _ = self.entry.as(gtk.Widget).grabFocus();
        self.entry.as(gtk.Editable).selectRegion(0, -1);
    }

    pub fn hide(self: *Bar) void {
        self.cancelPending();
        self.box.as(gtk.Widget).setVisible(0);
    }

    /// The text to look for ("" for none). Valid until the box changes.
    pub fn query(self: *Bar) []const u8 {
        return std.mem.span(self.entry.as(gtk.Editable).getText());
    }

    pub fn setCount(self: *Bar, current: usize, total: usize, capped: bool) void {
        var buf: [64]u8 = undefined;
        const text = if (self.query().len == 0)
            ""
        else if (total == 0)
            tr("No matches")
        else if (current == 0)
            std.fmt.bufPrintSentinel(&buf, "{d}{s}", .{ total, if (capped) "+" else "" }, 0) catch ""
        else
            std.fmt.bufPrintSentinel(&buf, "{d} / {d}{s}", .{ current, total, if (capped) "+" else "" }, 0) catch "";
        self.count.setText(text.ptr);
    }

    /// Typing only arms the timer (restarting it); the search runs when the person pauses.
    fn onChanged(_: *gtk.SearchEntry, self: *Bar) callconv(.c) void {
        if (self.dead) return;
        self.cancelPending();
        self.timer = glib.timeoutAdd(typing_delay_ms, onTimer, self);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Bar = @ptrCast(@alignCast(data.?));
        self.timer = 0;
        if (self.dead) return 0;
        self.on_change(self.ctx);
        return 0;
    }

    pub fn cancelPending(self: *Bar) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
    }

    /// Only the timer is touched: the children are being destroyed too, and their pointers are not to be used.
    fn onBoxDestroy(_: *gtk.Widget, self: *Bar) callconv(.c) void {
        self.dead = true;
        self.cancelPending();
    }

    /// A step does its own search from the text as it is now, so a search still waiting for the pause is dropped.
    fn step(self: *Bar, forward: bool) void {
        self.cancelPending();
        self.on_step(self.ctx, forward);
    }
    fn onActivate(_: *gtk.SearchEntry, self: *Bar) callconv(.c) void {
        self.step(true);
    }
    fn onStop(_: *gtk.SearchEntry, self: *Bar) callconv(.c) void {
        self.cancelPending();
        self.on_close(self.ctx);
    }
    fn onPrev(_: *gtk.Button, self: *Bar) callconv(.c) void {
        self.step(false);
    }
    fn onNext(_: *gtk.Button, self: *Bar) callconv(.c) void {
        self.step(true);
    }
    fn onCloseClicked(_: *gtk.Button, self: *Bar) callconv(.c) void {
        self.cancelPending();
        self.on_close(self.ctx);
    }
    fn shiftEnter(_: *gtk.Widget, _: ?*glib.Variant, self: *Bar) callconv(.c) c_int {
        self.step(false);
        return 1;
    }
};

/// Marks every match of `needle` in the view's text with the tag "find" (and none other), up to `max_marks`.
/// Returns how many it marked and whether it stopped at the limit.
pub fn markAll(view: *gtk.TextView, needle: []const u8) struct { usize, bool } {
    const buffer = view.getBuffer();
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    buffer.getBounds(&s, &e);
    buffer.removeTagByName("find", &s, &e);
    buffer.removeTagByName("find_current", &s, &e);
    if (needle.len == 0) return .{ 0, false };
    var buf: [512]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{needle}, 0) catch return .{ 0, false };
    var from = s;
    var ms: gtk.TextIter = undefined;
    var me: gtk.TextIter = undefined;
    var n: usize = 0;
    while (from.forwardSearch(z.ptr, .{ .case_insensitive = true }, &ms, &me, null) != 0) {
        buffer.applyTagByName("find", &ms, &me);
        n += 1;
        if (n >= max_marks) return .{ n, true };
        from = me;
    }
    return .{ n, false };
}

/// Selects the match after the selection (before it when `forward` is false), wrapping round, marks it as the current
/// one and scrolls to it. Returns its number (from 1) and the total, or 0 for the number when nothing matches.
pub fn step(view: *gtk.TextView, needle: []const u8, forward: bool) struct { usize, usize, bool } {
    const total = markAll(view, needle);
    if (total[0] == 0) return .{ 0, 0, false };
    const buffer = view.getBuffer();
    var buf: [512]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{needle}, 0) catch return .{ 0, total[0], total[1] };
    var a: gtk.TextIter = undefined;
    var b: gtk.TextIter = undefined;
    _ = buffer.getSelectionBounds(&a, &b);
    var ms: gtk.TextIter = undefined;
    var me: gtk.TextIter = undefined;
    const flags: gtk.TextSearchFlags = .{ .case_insensitive = true };
    if (forward) {
        var from = b;
        if (from.forwardSearch(z.ptr, flags, &ms, &me, null) == 0) {
            buffer.getStartIter(&from);
            if (from.forwardSearch(z.ptr, flags, &ms, &me, null) == 0) return .{ 0, total[0], total[1] };
        }
    } else {
        var from = a;
        if (from.backwardSearch(z.ptr, flags, &ms, &me, null) == 0) {
            buffer.getEndIter(&from);
            if (from.backwardSearch(z.ptr, flags, &ms, &me, null) == 0) return .{ 0, total[0], total[1] };
        }
    }
    buffer.applyTagByName("find_current", &ms, &me);
    buffer.selectRange(&ms, &me);
    _ = view.scrollToIter(&ms, 0.15, 0, 0, 0);
    // Its number: the marked matches up to it.
    var start: gtk.TextIter = undefined;
    buffer.getStartIter(&start);
    var n: usize = 0;
    var p = start;
    var xs: gtk.TextIter = undefined;
    var xe: gtk.TextIter = undefined;
    while (p.forwardSearch(z.ptr, flags, &xs, &xe, null) != 0) {
        n += 1;
        if (xs.getOffset() == ms.getOffset() or n >= max_marks) break;
        p = xe;
    }
    return .{ n, total[0], total[1] };
}
