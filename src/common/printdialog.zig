// SPDX-License-Identifier: GPL-2.0-or-later
//! DKDE's own Print window, in place of the one `gtk.PrintOperation` shows for `.print_dialog`
//! (the same reason as `filepicker.zig`: a stock GTK dialog looks out of place).
//!
//! GTK still lays the pages out and sends them to the printer; this window only chooses the settings:
//! printer (or "Print to File"), copies, pages, paper, orientation, two-sided, colour. The caller
//! builds its `gtk.PrintOperation` in the answer, hands it the settings and runs it without a dialog:
//!
//!     printdialog.show(.{ .parent = window, .n_pages = 3 }, Data, onAnswer, data);
//!     fn onAnswer(data: *Data, answer: ?printdialog.Answer) void {
//!         const a = answer orelse return;              // cancelled
//!         const op = gtk.PrintOperation.new();
//!         _ = a.run(op, window, &err);                 // settings applied, no GTK dialog
//!     }
//!
//! `answer.settings` and `answer.page_setup` are borrowed for the call; reference them to keep them
//! (the PDF viewer keeps its settings between prints). The printer list is read in the background
//! (`gtk_enumerate_printers`), so the window opens at once and printers appear as they are found.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");
const core = @import("core");
const dialogs = @import("dialogs.zig");
const filepicker = @import("filepicker.zig");

const tr = core.tr;
const a = std.heap.c_allocator;

pub const Answer = struct {
    settings: *gtk.PrintSettings,
    page_setup: *gtk.PageSetup,
    /// Set when the job goes to a PDF file instead of a printer: the path of that file (borrowed).
    export_path: ?[:0]const u8 = null,
    /// `Options.page_setup` was on: the paper and orientation chosen are to be used.
    use_page_setup: bool = true,

    /// Hands the choices to `op` and runs it: to the printer, or into the PDF file, without any GTK
    /// dialog. (Run as a printer job, "Print to File" never finishes: GTK waits for a printer.)
    pub fn run(self: Answer, op: *gtk.PrintOperation, parent: ?*gtk.Window, err: *?*glib.Error) gtk.PrintOperationResult {
        op.setPrintSettings(self.settings);
        if (self.use_page_setup) op.setDefaultPageSetup(self.page_setup);
        if (self.export_path) |path| {
            op.setExportFilename(path.ptr);
            return op.run(.@"export", parent, err);
        }
        return op.run(.print, parent, err);
    }
};

pub const Options = struct {
    parent: ?*gtk.Window = null,
    title: ?[:0]const u8 = null,
    /// Pages in the document when known: the page range is checked against it.
    n_pages: ?c_int = null,
    /// Earlier choices (its printer is preselected, its copies and so on filled in); not changed.
    settings: ?*gtk.PrintSettings = null,
    /// Show paper size and orientation. Off for callers that set each page's own size.
    page_setup: bool = true,
    /// A name for the file when printing to a file.
    file_name: [:0]const u8 = "document.pdf",
};

pub fn show(
    options: Options,
    comptime Data: type,
    callback: *const fn (*Data, ?Answer) void,
    data: *Data,
) void {
    const dlg = Dialog.create(options, @ptrCast(callback), data) orelse {
        callback(data, null);
        return;
    };
    dlg.window.present();
}

const Callback = *const fn (*anyopaque, ?Answer) void;
const file_printer = "Print to File";

const papers = [_]struct { label: [:0]const u8, name: [:0]const u8 }{
    .{ .label = "A4", .name = "iso_a4" },
    .{ .label = "Letter", .name = "na_letter" },
    .{ .label = "Legal", .name = "na_legal" },
    .{ .label = "A3", .name = "iso_a3" },
    .{ .label = "A5", .name = "iso_a5" },
};

const Dialog = struct {
    window: *gtk.Window,
    callback: Callback,
    data: *anyopaque,
    options: Options,
    answered: bool = false,
    /// A copy of `options.file_name`, which the caller only lends.
    file_name_copy: ?[:0]u8 = null,
    /// The open "Save as PDF" question, so it is told when this window goes first.
    file_ctx: ?*FileCtx = null,
    printer_names: std.ArrayList([:0]u8) = .empty,
    printer_labels: *gtk.StringList,
    printer: *gtk.DropDown,
    status: *gtk.Label,
    copies: *gtk.SpinButton,
    collate: *gtk.CheckButton,
    pages_mode: *gtk.DropDown,
    range: *gtk.Entry,
    paper: *gtk.DropDown,
    orientation: *gtk.DropDown,
    duplex: *gtk.DropDown,
    colour: *gtk.DropDown,
    print_button: *gtk.Button,
    /// The printer to preselect, once it turns up in the list.
    wanted: ?[:0]u8 = null,
    have_default: bool = false,
    /// Set when the window goes: the background list must not touch it afterwards.
    gone: bool = false,
    /// Shared with the printer enumeration, which can outlive the window.
    feed: *Feed,

    /// Shared by the window and the background printer list, which end in either order: the one that ends
    /// last frees it (`done`: the list has finished; `dialog` null: the window is gone).
    const Feed = struct { dialog: ?*Dialog, done: bool = false };

    fn create(o: Options, callback: Callback, data: *anyopaque) ?*Dialog {
        const self = a.create(Dialog) catch return null;
        const feed = a.create(Feed) catch {
            a.destroy(self);
            return null;
        };
        feed.* = .{ .dialog = self };
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde");
        window.as(gtk.Widget).addCssClass("dkde-print");
        window.setModal(1);
        window.setResizable(0);
        window.setTitle(if (o.title) |t| t.ptr else tr("Print"));
        if (o.parent) |p| window.setTransientFor(p);
        dialogs.closeOnEscape(window);

        const names = gtk.StringList.new(null);
        self.* = .{
            .window = window,
            .callback = callback,
            .data = data,
            .options = o,
            .file_name_copy = a.dupeSentinel(u8, o.file_name, 0) catch null,
            .printer_labels = names,
            .printer = gtk.DropDown.new(names.as(gio.ListModel), null),
            .status = gtk.Label.new(""),
            .copies = gtk.SpinButton.newWithRange(1, 999, 1),
            .collate = gtk.CheckButton.newWithLabel(tr("Collate")),
            .pages_mode = dropdown(&.{ tr("All pages"), tr("Pages:") }),
            .range = gtk.Entry.new(),
            .paper = gtk.DropDown.new(null, null),
            .orientation = dropdown(&.{ tr("Portrait"), tr("Landscape") }),
            .duplex = dropdown(&.{ tr("One-sided"), tr("Two-sided (long edge)"), tr("Two-sided (short edge)") }),
            .colour = dropdown(&.{ tr("Colour"), tr("Black and white") }),
            .print_button = gtk.Button.newWithLabel(tr("Print")),
            .feed = feed,
        };
        if (o.settings) |s| {
            if (s.getPrinter()) |name| self.wanted = a.dupeSentinel(u8, std.mem.span(name), 0) catch null;
        }
        self.layout();
        self.restore();

        _ = gtk.Window.signals.close_request.connect(window, *Dialog, &onClose, self, .{});
        _ = gtk.Widget.signals.destroy.connect(window.as(gtk.Widget), *Dialog, &onDestroy, self, .{});
        // Printers arrive in the background (the call may wait for CUPS).
        gtk.enumeratePrinters(&onPrinter, feed, &onEnumerated, 0);
        return self;
    }

    fn dropdown(labels: []const [:0]const u8) *gtk.DropDown {
        const list = gtk.StringList.new(null);
        for (labels) |l| list.append(l.ptr);
        return gtk.DropDown.new(list.as(gio.ListModel), null);
    }

    fn row(grid: *gtk.Grid, n: c_int, label: [:0]const u8, widget: *gtk.Widget) void {
        const l = gtk.Label.new(label.ptr);
        l.setXalign(0);
        grid.attach(l.as(gtk.Widget), 0, n, 1, 1);
        grid.attach(widget, 1, n, 1, 1);
    }

    fn layout(self: *Dialog) void {
        const box = gtk.Box.new(.vertical, 12);
        inline for (.{ "setMarginTop", "setMarginBottom", "setMarginStart", "setMarginEnd" }) |m| @field(gtk.Widget, m)(box.as(gtk.Widget), 18);
        self.window.setChild(box.as(gtk.Widget));

        const grid = gtk.Grid.new();
        grid.setRowSpacing(8);
        grid.setColumnSpacing(12);
        box.append(grid.as(gtk.Widget));
        var n: c_int = 0;

        self.printer.as(gtk.Widget).setHexpand(1);
        self.printer.as(gtk.Widget).setSizeRequest(300, -1);
        _ = gobject.Object.signals.notify.connect(self.printer.as(gobject.Object), *Dialog, &onPrinterChanged, self, .{ .detail = "selected" });
        row(grid, n, tr("Printer"), self.printer.as(gtk.Widget));
        n += 1;
        self.status.setXalign(0);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        grid.attach(self.status.as(gtk.Widget), 1, n, 1, 1);
        n += 1;

        const copies = gtk.Box.new(.horizontal, 12);
        copies.append(self.copies.as(gtk.Widget));
        copies.append(self.collate.as(gtk.Widget));
        row(grid, n, tr("Copies"), copies.as(gtk.Widget));
        n += 1;

        const pages = gtk.Box.new(.horizontal, 8);
        _ = gobject.Object.signals.notify.connect(self.pages_mode.as(gobject.Object), *Dialog, &onPagesMode, self, .{ .detail = "selected" });
        self.range.setPlaceholderText("1-3, 5");
        self.range.as(gtk.Widget).setSensitive(0);
        self.range.as(gtk.Widget).setHexpand(1);
        pages.append(self.pages_mode.as(gtk.Widget));
        pages.append(self.range.as(gtk.Widget));
        row(grid, n, tr("Pages"), pages.as(gtk.Widget));
        n += 1;

        if (self.options.page_setup) {
            const names = gtk.StringList.new(null);
            for (papers) |p| names.append(p.label.ptr);
            self.paper.setModel(names.as(gio.ListModel));
            row(grid, n, tr("Paper"), self.paper.as(gtk.Widget));
            n += 1;
            row(grid, n, tr("Orientation"), self.orientation.as(gtk.Widget));
            n += 1;
        }
        row(grid, n, tr("Sides"), self.duplex.as(gtk.Widget));
        n += 1;
        row(grid, n, tr("Colour"), self.colour.as(gtk.Widget));

        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.as(gtk.Widget).setHalign(.end);
        buttons.as(gtk.Widget).setMarginTop(6);
        const cancel = gtk.Button.newWithLabel(tr("Cancel"));
        _ = gtk.Button.signals.clicked.connect(cancel, *Dialog, &onCancel, self, .{});
        self.print_button.as(gtk.Widget).addCssClass("suggested-action");
        self.print_button.as(gtk.Widget).setSensitive(0);
        _ = gtk.Button.signals.clicked.connect(self.print_button, *Dialog, &onPrint, self, .{});
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(self.print_button.as(gtk.Widget));
        box.append(buttons.as(gtk.Widget));
        self.window.setDefaultWidget(self.print_button.as(gtk.Widget));
    }

    /// Fills the controls from earlier settings.
    fn restore(self: *Dialog) void {
        const s = self.options.settings orelse return;
        self.copies.setValue(@floatFromInt(@max(s.getNCopies(), 1)));
        self.collate.setActive(@intFromBool(s.getCollate() != 0));
        self.duplex.setSelected(switch (s.getDuplex()) {
            .horizontal => 1,
            .vertical => 2,
            else => 0,
        });
        self.colour.setSelected(if (s.getUseColor() != 0) 0 else 1);
        self.orientation.setSelected(if (s.getOrientation() == .landscape or s.getOrientation() == .reverse_landscape) 1 else 0);
    }

    // ---- printers ------------------------------------------------------------------------------

    fn onPrinter(printer: *gtk.Printer, data: ?*anyopaque) callconv(.c) c_int {
        const feed: *Feed = @ptrCast(@alignCast(data.?));
        const self = feed.dialog orelse return 1;
        const name = printer.getName();
        const owned = a.dupeSentinel(u8, std.mem.span(name), 0) catch return 0;
        self.printer_names.append(a, owned) catch {
            a.free(owned);
            return 0;
        };
        // GTK returns NULL for a printer without a description (the file printer).
        const desc_ptr: ?[*:0]const u8 = @ptrCast(printer.getDescription());
        const desc: []const u8 = if (desc_ptr) |d| std.mem.span(d) else "";
        var buf: [256]u8 = undefined;
        const label = std.fmt.bufPrintSentinel(&buf, "{s}", .{if (desc.len > 0 and !std.mem.eql(u8, desc, std.mem.span(name))) desc else std.mem.span(name)}, 0) catch owned;
        self.printer_labels.append(label.ptr);
        // Which one is chosen: the one used last time, else the system's default, else the first.
        const index: c_uint = @intCast(self.printer_names.items.len - 1);
        const was = self.wanted != null and std.mem.eql(u8, self.wanted.?, std.mem.span(name));
        if (was or (printer.isDefault() != 0 and self.wanted == null and !self.have_default) or index == 0) {
            if (printer.isDefault() != 0) self.have_default = true;
            if (was or index == 0 or self.have_default) self.printer.setSelected(index);
        }
        // Enter prints (a drop-down would take the key to open its list); a button can only be focused once it can be used.
        if (self.print_button.as(gtk.Widget).getSensitive() == 0) {
            self.print_button.as(gtk.Widget).setSensitive(1);
            _ = self.print_button.as(gtk.Widget).grabFocus();
        }
        return 0;
    }

    fn onEnumerated(data: ?*anyopaque) callconv(.c) void {
        const feed: *Feed = @ptrCast(@alignCast(data.?));
        if (feed.dialog) |d| {
            feed.done = true;
            d.updateStatus();
        } else a.destroy(feed);
    }

    fn onPrinterChanged(_: *gobject.Object, _: *gobject.ParamSpec, self: *Dialog) callconv(.c) void {
        self.updateStatus();
    }

    fn updateStatus(self: *Dialog) void {
        const i = self.printer.getSelected();
        if (i >= self.printer_names.items.len) {
            self.status.setText(if (self.printer_names.items.len == 0) tr("Looking for printers…") else "");
            return;
        }
        self.status.setText(if (std.mem.eql(u8, self.printer_names.items[i], file_printer)) tr("Saves a PDF file.") else "");
    }

    fn onPagesMode(_: *gobject.Object, _: *gobject.ParamSpec, self: *Dialog) callconv(.c) void {
        self.range.as(gtk.Widget).setSensitive(@intFromBool(self.pages_mode.getSelected() == 1));
    }

    // ---- answering -------------------------------------------------------------------------------

    fn onCancel(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        self.window.close();
    }

    fn onClose(_: *gtk.Window, self: *Dialog) callconv(.c) c_int {
        self.answer(null);
        return 0;
    }

    fn answer(self: *Dialog, result: ?Answer) void {
        if (self.answered) return;
        self.answered = true;
        self.callback(self.data, result);
    }

    fn onDestroy(_: *gtk.Widget, self: *Dialog) callconv(.c) void {
        self.answer(null);
        if (self.file_ctx) |c| c.dialog = null;
        if (self.feed.done) a.destroy(self.feed) else self.feed.dialog = null;
        for (self.printer_names.items) |n| a.free(n);
        self.printer_names.deinit(a);
        if (self.wanted) |w| a.free(w);
        if (self.file_name_copy) |n| a.free(n);
        a.destroy(self);
    }

    fn onPrint(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        const i = self.printer.getSelected();
        if (i >= self.printer_names.items.len) return;
        const settings = gtk.PrintSettings.new();
        defer settings.as(gobject.Object).unref();
        settings.setPrinter(self.printer_names.items[i].ptr);
        settings.setNCopies(@intFromFloat(self.copies.getValue()));
        settings.setCollate(self.collate.getActive());
        settings.setDuplex(switch (self.duplex.getSelected()) {
            1 => .horizontal,
            2 => .vertical,
            else => .simplex,
        });
        settings.setUseColor(@intFromBool(self.colour.getSelected() == 0));

        // Pages.
        var ranges: [32]gtk.PageRange = undefined;
        var n_ranges: usize = 0;
        if (self.pages_mode.getSelected() == 1) {
            const text = std.mem.span(self.range.as(gtk.Editable).getText());
            n_ranges = parseRanges(text, self.options.n_pages, &ranges) orelse {
                self.status.setText(tr("The pages are not understood. Use for example 1-3, 5."));
                return;
            };
            settings.setPageRanges(&ranges, @intCast(n_ranges));
            settings.setPrintPages(.ranges);
        } else settings.setPrintPages(.all);

        const setup = gtk.PageSetup.new();
        defer setup.as(gobject.Object).unref();
        if (self.options.page_setup) {
            const paper = papers[@min(self.paper.getSelected(), papers.len - 1)];
            const size = gtk.PaperSize.new(paper.name.ptr);
            defer size.free();
            setup.setPaperSize(size);
            setup.setOrientation(if (self.orientation.getSelected() == 1) .landscape else .portrait);
            settings.setOrientation(if (self.orientation.getSelected() == 1) .landscape else .portrait);
        }

        if (std.mem.eql(u8, self.printer_names.items[i], file_printer)) {
            // The PDF file is chosen now; the job runs after.
            const ctx = a.create(FileCtx) catch return;
            if (self.file_ctx) |old| old.dialog = null;
            self.file_ctx = ctx;
            ctx.* = .{ .dialog = self, .settings = @ptrCast(settings.as(gobject.Object).ref()), .setup = @ptrCast(setup.as(gobject.Object).ref()) };
            filepicker.show(.{ .kind = .save, .parent = self.window, .title = tr("Save as PDF"), .initial_name = self.file_name_copy orelse "document.pdf" }, FileCtx, onFileChosen, ctx);
            return;
        }
        self.finish(.{ .settings = settings, .page_setup = setup, .use_page_setup = self.options.page_setup });
    }

    const FileCtx = struct { dialog: ?*Dialog, settings: *gtk.PrintSettings, setup: *gtk.PageSetup };

    fn onFileChosen(ctx: *FileCtx, files: []const *gio.File) void {
        defer {
            ctx.settings.as(gobject.Object).unref();
            ctx.setup.as(gobject.Object).unref();
            a.destroy(ctx);
        }
        const dialog = ctx.dialog orelse return; // the Print window went away while this was open
        if (dialog.file_ctx == ctx) dialog.file_ctx = null;
        if (files.len == 0) return;
        const path = files[0].getPath() orelse {
            dialogs.showError(dialog.window, tr("Cannot save the file"), tr("Choose a place on this computer, or in a folder mounted on it."));
            return;
        };
        defer glib.free(path);
        const owned = a.dupeSentinel(u8, std.mem.span(path), 0) catch return;
        defer a.free(owned);
        dialog.finish(.{ .settings = ctx.settings, .page_setup = ctx.setup, .export_path = owned, .use_page_setup = dialog.options.page_setup });
    }

    fn finish(self: *Dialog, result: Answer) void {
        self.answer(result);
        self.window.destroy();
    }
};

/// "1-3, 5" -> zero-based inclusive ranges (GTK's `PageRange`). Null when it is not understood, or a page
/// is 0 or beyond `n_pages`. At most `out.len` ranges.
pub fn parseRanges(text: []const u8, n_pages: ?c_int, out: []gtk.PageRange) ?usize {
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " ");
        if (part.len == 0) continue;
        var lo: c_int = undefined;
        var hi: c_int = undefined;
        if (std.mem.indexOfScalar(u8, part, '-')) |dash| {
            lo = std.fmt.parseInt(c_int, std.mem.trim(u8, part[0..dash], " "), 10) catch return null;
            hi = std.fmt.parseInt(c_int, std.mem.trim(u8, part[dash + 1 ..], " "), 10) catch return null;
        } else {
            lo = std.fmt.parseInt(c_int, part, 10) catch return null;
            hi = lo;
        }
        if (lo < 1 or hi < lo) return null;
        if (n_pages) |n| if (hi > n) return null;
        if (count == out.len) return null;
        out[count] = .{ .f_start = lo - 1, .f_end = hi - 1 };
        count += 1;
    }
    return if (count == 0) null else count;
}

test "page ranges" {
    var r: [4]gtk.PageRange = undefined;
    try std.testing.expectEqual(@as(?usize, 2), parseRanges("1-3, 5", null, &r));
    try std.testing.expectEqual(@as(c_int, 0), r[0].f_start);
    try std.testing.expectEqual(@as(c_int, 2), r[0].f_end);
    try std.testing.expectEqual(@as(c_int, 4), r[1].f_start);
    try std.testing.expectEqual(@as(c_int, 4), r[1].f_end);
    try std.testing.expectEqual(@as(?usize, null), parseRanges("0", null, &r));
    try std.testing.expectEqual(@as(?usize, null), parseRanges("3-1", null, &r));
    try std.testing.expectEqual(@as(?usize, null), parseRanges("2-9", 5, &r));
    try std.testing.expectEqual(@as(?usize, null), parseRanges("a", null, &r));
    try std.testing.expectEqual(@as(?usize, null), parseRanges("", null, &r));
}
