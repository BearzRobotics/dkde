// SPDX-License-Identifier: GPL-2.0-or-later
//! The file operations indicator (SPEC.md 5.4), Nautilus-style: a button in
//! the header that appears while files are being copied or moved, drawn as
//! a pie of the overall progress. It opens a list of the operations, each
//! with what it is doing, how far it is, the time left and a cancel button.
//! Several operations can run at once.

const std = @import("std");
const cairo = @import("cairo1");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const common = @import("common");

const ops = @import("ops.zig");
const pure = @import("pure.zig");
const undo = @import("undo.zig");

const allocator = std.heap.c_allocator;

/// A finished operation stays in the list this long, then goes.
const linger_ms = 4000;
/// An operation still running after this long opens the list once.
const reveal_ms = 1500;

/// The callback waiting for the main loop. One window has one indicator, so one is enough.
var idle_call: ?*const fn (data: *anyopaque) void = null;

pub const Indicator = struct {
    parent: *gtk.Window,
    button: *gtk.MenuButton,
    pie: *gtk.DrawingArea,
    popover: *gtk.Popover,
    list: *gtk.Box,
    entries: std.ArrayList(*Entry) = .empty,
    /// Called when a move has ended, however it ended, with what was to be moved.
    when_moved: ?struct { data: *anyopaque, call: *const fn (data: *anyopaque, sources: []const *gio.File) void } = null,
    /// Called with what a copy or move did, once it ended with nothing failed, skipped or cancelled, so it
    /// can be undone. The callee owns the entry.
    when_done: ?struct { data: *anyopaque, call: *const fn (data: *anyopaque, entry: undo.Entry) void } = null,
    /// Called (once) when the last running operation has ended.
    when_idle: ?struct { data: *anyopaque, call: *const fn (data: *anyopaque) void } = null,

    /// How many operations are still copying or moving.
    pub fn running(self: *const Indicator) usize {
        var n: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.job != null) n += 1;
        }
        return n;
    }

    pub fn cancelAll(self: *Indicator) void {
        for (self.entries.items) |entry| {
            if (entry.job) |job| job.cancel();
        }
    }

    pub fn create(parent: *gtk.Window) *Indicator {
        const self = allocator.create(Indicator) catch @panic("out of memory");
        self.* = .{
            .parent = parent,
            .button = gtk.MenuButton.new(),
            .pie = gtk.DrawingArea.new(),
            .popover = gtk.Popover.new(),
            .list = gtk.Box.new(.vertical, 12),
        };
        self.pie.setContentWidth(16);
        self.pie.setContentHeight(16);
        self.pie.setDrawFunc(onDraw, self, null);
        self.button.setChild(self.pie.as(gtk.Widget));
        self.button.as(gtk.Widget).addCssClass("flat");
        self.button.as(gtk.Widget).setTooltipText(common.tr("File operations"));
        self.button.as(gtk.Widget).setVisible(0);

        common.widgets.margins(self.list.as(gtk.Widget), 8);
        self.list.as(gtk.Widget).setSizeRequest(340, -1);
        self.popover.setChild(self.list.as(gtk.Widget));
        self.button.setPopover(self.popover);
        return self;
    }

    pub fn widget(self: *Indicator) *gtk.Widget {
        return self.button.as(gtk.Widget);
    }

    /// The window is closing: stop the operations it started (a copy left
    /// running would be cut off when the program exits) and free everything.
    pub fn destroy(self: *Indicator) void {
        for (self.entries.items) |entry| {
            if (entry.job) |job| {
                job.detach();
                job.cancel();
            }
            if (entry.linger != 0) _ = glib.Source.remove(entry.linger);
            if (entry.reveal != 0) _ = glib.Source.remove(entry.reveal);
            entry.dropSources();
            allocator.free(entry.dest_name);
            allocator.destroy(entry);
        }
        self.entries.deinit(allocator);
        allocator.destroy(self);
    }

    /// Starts copying or moving `sources` into `dest` and shows it.
    pub fn start(self: *Indicator, mode: ops.Mode, sources: []const *gio.File, dest: *gio.File) void {
        // Worked out before the job starts: a move on one drive is done at once, inside `Job.start`.
        const plan = planUndo(mode, sources, dest);
        const entry = Entry.create(self, mode, dest) orelse {
            if (plan) |p| p.deinit(allocator);
            return;
        };
        entry.plan = plan;
        self.entries.append(allocator, entry) catch {
            entry.free();
            return;
        };
        self.list.append(entry.row.as(gtk.Widget));
        self.button.as(gtk.Widget).setVisible(1);

        entry.job = ops.Job.start(allocator, mode, sources, dest, self.parent, .{
            .data = entry,
            .progress = Entry.onProgress,
            .finished = Entry.onFinished,
        }) catch |err| {
            common.dialogs.showError(self.parent, common.tr("Cannot start the operation"), @errorName(err));
            self.remove(entry);
            return;
        };
        if (mode == .move) for (sources) |source| {
            entry.sources.append(allocator, source) catch break;
            _ = source.as(gobject.Object).ref();
        };
        entry.reveal = glib.timeoutAdd(reveal_ms, Entry.onReveal, entry);
        entry.update();
    }

    fn remove(self: *Indicator, entry: *Entry) void {
        for (self.entries.items, 0..) |e, i| if (e == entry) {
            _ = self.entries.orderedRemove(i);
            break;
        };
        self.list.remove(entry.row.as(gtk.Widget));
        entry.free();
        if (self.entries.items.len == 0) {
            self.popover.popdown();
            self.button.as(gtk.Widget).setVisible(0);
        }
        self.pie.as(gtk.Widget).queueDraw();
    }

    /// Overall progress of the operations still running, 0..1.
    fn fraction(self: *Indicator) f64 {
        var done: f64 = 0;
        var total: f64 = 0;
        for (self.entries.items) |e| {
            if (e.job == null) continue;
            done += e.fraction;
            total += 1;
        }
        return if (total == 0) 1 else done / total;
    }

    fn onDraw(area: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Indicator = @ptrCast(@alignCast(data.?));
        var fg: gdk.RGBA = undefined;
        area.as(gtk.Widget).getColor(&fg);
        const w: f64 = @floatFromInt(width);
        const h: f64 = @floatFromInt(height);
        const r = @min(w, h) / 2 - 1;
        const cx = w / 2;
        const cy = h / 2;
        // The whole circle, faint; the part done, solid.
        cr.setSourceRgba(fg.f_red, fg.f_green, fg.f_blue, 0.25);
        cr.arc(cx, cy, r, 0, 2 * std.math.pi);
        cr.fill();
        const f = self.fraction();
        if (f <= 0) return;
        cr.setSourceRgba(fg.f_red, fg.f_green, fg.f_blue, fg.f_alpha);
        cr.moveTo(cx, cy);
        const top = -std.math.pi / 2.0;
        cr.arc(cx, cy, r, top, top + f * 2 * std.math.pi);
        cr.closePath();
        cr.fill();
    }
};

/// What undoing a copy or move of `sources` into `dest` would do: each item's new place is its name in
/// `dest`. Only when that is certain: everything is on this computer, no name is taken in `dest` or used
/// twice (a taken name would be replaced or renamed, and the undo would not match), and nothing is
/// pasted into the folder it came from. Otherwise null.
fn planUndo(mode: ops.Mode, sources: []const *gio.File, dest: *gio.File) ?undo.Entry {
    if (sources.len == 0 or sources.len > 500) return null;
    const dest_path = dest.getPath() orelse return null;
    defer glib.free(dest_path);
    const dir = std.mem.trimEnd(u8, std.mem.span(dest_path), "/");
    const pairs = allocator.alloc(undo.Pair, sources.len) catch return null;
    var made: usize = 0;
    const ok = blk: {
        for (sources) |src| {
            const from_c = src.getPath() orelse break :blk false;
            defer glib.free(from_c);
            const from = std.mem.span(from_c);
            const base = std.fs.path.basename(from);
            if (base.len == 0) break :blk false;
            const to = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, base }) catch break :blk false;
            const own = allocator.dupe(u8, from) catch {
                allocator.free(to);
                break :blk false;
            };
            pairs[made] = .{ .from = own, .to = to };
            made += 1;
            const to_z = allocator.dupeSentinel(u8, to, 0) catch break :blk false;
            defer allocator.free(to_z);
            if (glib.fileTest(to_z, .{ .exists = true }) != 0 or glib.fileTest(to_z, .{ .is_symlink = true }) != 0) break :blk false;
            if (std.mem.eql(u8, from, to)) break :blk false;
            for (pairs[0 .. made - 1]) |earlier| if (std.mem.eql(u8, earlier.to, to)) break :blk false;
        }
        break :blk true;
    };
    if (!ok) {
        for (pairs[0..made]) |p| {
            allocator.free(p.from);
            allocator.free(p.to);
        }
        allocator.free(pairs);
        return null;
    }
    return .{ .kind = if (mode == .copy) .copy else .move, .pairs = pairs };
}

const Entry = struct {
    indicator: *Indicator,
    mode: ops.Mode,
    job: ?*ops.Job = null,
    /// What undoing the job would do, when that is certain (see `planUndo`).
    plan: ?undo.Entry = null,
    /// A move's sources (a reference to each), for `when_moved`.
    sources: std.ArrayList(*gio.File) = .empty,
    dest_name: [:0]u8,
    fraction: f64 = 0,
    linger: c_uint = 0,
    reveal: c_uint = 0,

    row: *gtk.Box,
    title: *gtk.Label,
    detail: *gtk.Label,
    bar: *gtk.ProgressBar,
    cancel: *gtk.Button,

    fn create(indicator: *Indicator, mode: ops.Mode, dest: *gio.File) ?*Entry {
        const self = allocator.create(Entry) catch return null;
        // A server is not asked on the window's thread: its own basename stands in.
        const info = if (dest.isNative() != 0) dest.queryInfo("standard::display-name", .{}, null, null) else null;
        defer if (info) |i| i.as(gobject.Object).unref();
        const base = if (info == null) dest.getBasename() else null;
        defer if (base) |b| glib.free(b);
        const name: []const u8 = if (info) |i| std.mem.span(i.getDisplayName()) else if (base) |b| std.mem.span(b) else "folder";
        self.* = .{
            .indicator = indicator,
            .mode = mode,
            .dest_name = allocator.dupeSentinel(u8, name, 0) catch {
                allocator.destroy(self);
                return null;
            },
            .row = gtk.Box.new(.horizontal, 8),
            .title = gtk.Label.new(null),
            .detail = gtk.Label.new(null),
            .bar = gtk.ProgressBar.new(),
            .cancel = gtk.Button.newFromIconName("process-stop-symbolic"),
        };
        const text = gtk.Box.new(.vertical, 4);
        text.as(gtk.Widget).setHexpand(1);
        self.title.setXalign(0);
        self.title.setEllipsize(.middle);
        self.detail.setXalign(0);
        self.detail.as(gtk.Widget).addCssClass("dim-label");
        self.detail.as(gtk.Widget).addCssClass("caption");
        text.append(self.title.as(gtk.Widget));
        text.append(self.bar.as(gtk.Widget));
        text.append(self.detail.as(gtk.Widget));
        self.cancel.as(gtk.Widget).addCssClass("flat");
        self.cancel.as(gtk.Widget).setValign(.center);
        self.cancel.as(gtk.Widget).setTooltipText(common.tr("Cancel"));
        _ = gtk.Button.signals.clicked.connect(self.cancel, *Entry, &onCancel, self, .{});
        self.row.append(text.as(gtk.Widget));
        self.row.append(self.cancel.as(gtk.Widget));
        return self;
    }

    fn dropSources(self: *Entry) void {
        for (self.sources.items) |source| source.as(gobject.Object).unref();
        self.sources.clearAndFree(allocator);
    }

    fn free(self: *Entry) void {
        self.dropSources();
        if (self.plan) |p| p.deinit(allocator);
        if (self.linger != 0) _ = glib.Source.remove(self.linger);
        if (self.reveal != 0) _ = glib.Source.remove(self.reveal);
        allocator.free(self.dest_name);
        allocator.destroy(self);
    }

    fn onProgress(data: *anyopaque, job: *ops.Job) void {
        const self: *Entry = @ptrCast(@alignCast(data));
        _ = job;
        self.update();
    }

    /// Shows where the job is.
    fn update(self: *Entry) void {
        const job = self.job orelse return;
        const s = job.status();
        const verb = if (s.mode == .copy) "Copying" else "Moving";
        var title_buf: [512]u8 = undefined;
        var detail_buf: [256]u8 = undefined;

        if (s.phase == .counting) {
            self.title.setText(std.fmt.bufPrintSentinel(&title_buf, "Preparing to {s} to \u{201C}{s}\u{201D}", .{
                if (s.mode == .copy) "copy" else "move", self.dest_name,
            }, 0) catch "");
            var size_buf: [64]u8 = undefined;
            self.detail.setText(std.fmt.bufPrintSentinel(&detail_buf, "{d} files, {s} so far", .{
                s.files_total, pure.formatSize(&size_buf, s.bytes_total),
            }, 0) catch "");
            self.bar.pulse();
            return;
        }

        if (s.files_total > 0) {
            self.title.setText(std.fmt.bufPrintSentinel(&title_buf, "{s} {d} {s} to \u{201C}{s}\u{201D}", .{
                verb, s.files_total, if (s.files_total == 1) "file" else "files", self.dest_name,
            }, 0) catch "");
        } else {
            self.title.setText(std.fmt.bufPrintSentinel(&title_buf, "{s} to \u{201C}{s}\u{201D}", .{ verb, self.dest_name }, 0) catch "");
        }

        if (s.bytes_total > 0) {
            self.fraction = @min(1.0, @as(f64, @floatFromInt(s.bytes_done)) / @as(f64, @floatFromInt(s.bytes_total)));
        } else if (s.files_total > 0) {
            self.fraction = @min(1.0, @as(f64, @floatFromInt(s.files_done)) / @as(f64, @floatFromInt(s.files_total)));
        }

        if (s.bytes_total > 0) {
            var done_buf: [64]u8 = undefined;
            var total_buf: [64]u8 = undefined;
            var left_buf: [64]u8 = undefined;
            const left = timeLeft(&left_buf, s);
            self.detail.setText(std.fmt.bufPrintSentinel(&detail_buf, "{s} of {s}{s}{s}", .{
                pure.formatSize(&done_buf, s.bytes_done), pure.formatSize(&total_buf, s.bytes_total),
                if (left.len > 0) " \u{2014} " else "",   left,
            }, 0) catch "");
            self.bar.setFraction(self.fraction);
        } else if (s.files_total > 0) {
            self.detail.setText(std.fmt.bufPrintSentinel(&detail_buf, "{d} of {d} files", .{ s.files_done, s.files_total }, 0) catch "");
            self.bar.setFraction(self.fraction);
        } else {
            // A remote source: not counted first, so no total.
            self.detail.setText(std.fmt.bufPrintSentinel(&detail_buf, "{d} files done", .{s.files_done}, 0) catch "");
            self.bar.pulse();
        }
        self.indicator.pie.as(gtk.Widget).queueDraw();
    }

    /// "2 minutes left", once the rate has settled (after 2 s); else "".
    fn timeLeft(buf: []u8, s: ops.Status) []const u8 {
        if (s.elapsed_us < 2_000_000 or s.bytes_done == 0 or s.bytes_done >= s.bytes_total) return "";
        const rate = @as(f64, @floatFromInt(s.bytes_done)) / (@as(f64, @floatFromInt(s.elapsed_us)) / 1e6);
        const seconds: u64 = @intFromFloat(@as(f64, @floatFromInt(s.bytes_total - s.bytes_done)) / rate);
        return pure.formatTimeLeft(buf, seconds);
    }

    fn onFinished(data: *anyopaque, cancelled: bool, final: ops.Status) void {
        const self: *Entry = @ptrCast(@alignCast(data));
        self.job = null;
        if (self.reveal != 0) _ = glib.Source.remove(self.reveal);
        self.reveal = 0;
        if (self.sources.items.len > 0) {
            if (self.indicator.when_moved) |moved| moved.call(moved.data, self.sources.items);
            self.dropSources();
        }
        if (self.plan) |plan| {
            self.plan = null;
            if (final.mode == .move and final.by_copy) {
                // Not undoable (another drive). An entry with nothing in it says to forget the earlier
                // ones too, so that Ctrl+Z does not take back something older than what was just done.
                plan.deinit(allocator);
                if (self.indicator.when_done) |done| done.call(done.data, .{ .kind = .move, .pairs = &.{} });
            } else if (!cancelled and final.failed == 0 and final.skipped == 0) {
                if (self.indicator.when_done) |done| done.call(done.data, plan) else plan.deinit(allocator);
            } else plan.deinit(allocator);
        } else if (!cancelled and final.files_done > 0) {
            // No plan (a name was taken, so something may have been replaced, or it is not on this computer):
            // the older entries may name files that are now different, so the journal is cleared too.
            if (self.indicator.when_done) |done| done.call(done.data, .{ .kind = .move, .pairs = &.{} });
        }
        var title_buf: [512]u8 = undefined;
        const verb = if (final.mode == .copy) "Copied" else "Moved";
        if (cancelled) {
            self.title.setText(common.tr("Cancelled"));
        } else {
            self.title.setText(std.fmt.bufPrintSentinel(&title_buf, "{s} {d} {s} to \u{201C}{s}\u{201D}", .{
                verb, final.files_done, if (final.files_done == 1) "file" else "files", self.dest_name,
            }, 0) catch "");
            self.bar.setFraction(1);
        }
        var left_buf: [128]u8 = undefined;
        self.detail.setText(if (final.failed > 0 and final.skipped > 0)
            std.fmt.bufPrintSentinel(&left_buf, "{d} failed, {d} skipped", .{ final.failed, final.skipped }, 0) catch ""
        else if (final.failed > 0)
            std.fmt.bufPrintSentinel(&left_buf, "{d} failed", .{final.failed}, 0) catch ""
        else if (final.skipped > 0)
            std.fmt.bufPrintSentinel(&left_buf, "{d} skipped", .{final.skipped}, 0) catch ""
        else
            "");
        self.cancel.as(gtk.Widget).setVisible(0);
        self.indicator.pie.as(gtk.Widget).queueDraw();
        self.linger = glib.timeoutAdd(linger_ms, onLinger, self);
        if (self.indicator.running() == 0) if (self.indicator.when_idle) |idle| {
            self.indicator.when_idle = null;
            // From the main loop: the caller is still inside the job that has just ended.
            _ = glib.idleAdd(onIdleReached, @ptrCast(@constCast(idle.data)));
            idle_call = idle.call;
        };
    }

    fn onIdleReached(data: ?*anyopaque) callconv(.c) c_int {
        if (idle_call) |call| call(data.?);
        return 0;
    }

    fn onLinger(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Entry = @ptrCast(@alignCast(data.?));
        self.linger = 0;
        self.indicator.remove(self);
        return 0;
    }

    /// A long operation opens the list once, so it is not missed.
    fn onReveal(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Entry = @ptrCast(@alignCast(data.?));
        self.reveal = 0;
        if (self.job != null and self.indicator.button.as(gtk.Widget).getMapped() != 0) self.indicator.popover.popup();
        return 0;
    }

    fn onCancel(_: *gtk.Button, self: *Entry) callconv(.c) void {
        if (self.job) |job| job.cancel();
    }
};
