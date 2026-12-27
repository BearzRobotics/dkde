// SPDX-License-Identifier: GPL-2.0-or-later
//! DKDE's own font window. It stands in for `gtk.FontDialog`, `gtk.FontButton` and `gtk.FontChooser`,
//! which draw GTK's stock chooser and look out of place next to the rest of the desktop (see
//! `filepicker.zig` for the same reasoning about files).
//!
//!     fontpicker.show(.{ .parent = window, .initial = "Monospace 11" }, Data, onChosen, data);
//!     fn onChosen(data: *Data, description: ?[:0]const u8) void { ... }
//!
//! `onChosen` runs once. `description` is a Pango font description ("Noto Sans Bold Italic 11.5"),
//! or null when the window was cancelled or closed; it is borrowed for the call. Options' strings
//! are copied, so they may be freed when `show` returns.
//!
//! `button` makes a flat button showing the current font that opens the window and reports a choice.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gio = @import("gio2");
const gtk = @import("gtk4");
const pango = @import("pango1");
const dialogs = @import("dialogs.zig");
const core = @import("core");

const tr = core.tr;
const a = std.heap.c_allocator;

pub const Options = struct {
    parent: ?*gtk.Window = null,
    title: ?[:0]const u8 = null,
    /// A Pango font description that is selected at first.
    initial: ?[:0]const u8 = null,
    /// Offer only fixed-width families.
    monospace_only: bool = false,
};

pub fn show(
    options: Options,
    comptime Data: type,
    callback: *const fn (*Data, ?[:0]const u8) void,
    data: *Data,
) void {
    const p = Picker.create(options, @ptrCast(callback), data) orelse {
        callback(data, null);
        return;
    };
    p.window.present();
}

/// A flat button labelled with the current font (the description as given); clicking it opens the
/// picker, and a choice relabels the button and calls `callback`. The button keeps its own copy of the
/// description and frees it with itself.
pub fn button(
    initial: ?[:0]const u8,
    monospace_only: bool,
    comptime Data: type,
    callback: *const fn (*Data, [:0]const u8) void,
    data: *Data,
) *gtk.Button {
    const b = gtk.Button.newWithLabel(if (initial) |i| i.ptr else tr("Choose a font…"));
    const ctx = a.create(ButtonCtx) catch return b;
    ctx.* = .{
        .button = b,
        .current = if (initial) |i| (a.dupeSentinel(u8, i, 0) catch null) else null,
        .monospace_only = monospace_only,
        .callback = @ptrCast(callback),
        .data = data,
    };
    _ = gtk.Button.signals.clicked.connect(b, *ButtonCtx, &onButtonClicked, ctx, .{});
    _ = gtk.Widget.signals.destroy.connect(b.as(gtk.Widget), *ButtonCtx, &onButtonDestroy, ctx, .{});
    return b;
}

const ButtonCtx = struct {
    button: *gtk.Button,
    current: ?[:0]u8,
    monospace_only: bool,
    callback: *const fn (*anyopaque, [:0]const u8) void,
    data: *anyopaque,
    /// The picker is open: its answer will arrive with this pointer, so the context outlives the button.
    open: bool = false,
    /// False once the button is gone.
    alive: bool = true,
};

fn onButtonClicked(b: *gtk.Button, ctx: *ButtonCtx) callconv(.c) void {
    const root = b.as(gtk.Widget).getRoot();
    const parent: ?*gtk.Window = if (root) |r| @ptrCast(@alignCast(r)) else null;
    if (ctx.open) return;
    ctx.open = true;
    show(.{ .parent = parent, .initial = ctx.current, .monospace_only = ctx.monospace_only }, ButtonCtx, onButtonChosen, ctx);
}

fn onButtonChosen(ctx: *ButtonCtx, description: ?[:0]const u8) void {
    ctx.open = false;
    // The button may have gone with its parent before the answer.
    if (!ctx.alive) {
        a.destroy(ctx);
        return;
    }
    const chosen = description orelse return;
    const copy = a.dupeSentinel(u8, chosen, 0) catch return;
    if (ctx.current) |old| a.free(old);
    ctx.current = copy;
    ctx.button.setLabel(copy.ptr);
    ctx.callback(ctx.data, copy);
}

fn onButtonDestroy(_: *gtk.Widget, ctx: *ButtonCtx) callconv(.c) void {
    ctx.alive = false;
    if (ctx.current) |c| a.free(c);
    ctx.current = null;
    // With the picker open the answer still comes to `ctx`, which is then freed there.
    if (!ctx.open) a.destroy(ctx);
}

const Callback = *const fn (*anyopaque, ?[:0]const u8) void;

const sample = "The quick brown fox jumps over the lazy dog 0123456789";

const Picker = struct {
    window: *gtk.Window,
    callback: Callback,
    data: *anyopaque,
    list: *gtk.ListView,
    /// The families as strings, then filtered by the search text, then the selection: one chain
    /// owned by the list view (the constructors take over the references they are given).
    model: *gtk.StringList,
    shown: *gtk.FilterListModel,
    selection: *gtk.SingleSelection,
    search: *gtk.SearchEntry,
    size: *gtk.SpinButton,
    bold: *gtk.CheckButton,
    italic: *gtk.CheckButton,
    preview: *gtk.Label,
    accept: *gtk.Button,
    /// Family names, sorted; row i of the list is `names[i]`. Owned.
    names: std.ArrayList([:0]u8) = .empty,
    /// The search text, lower-cased (owned), for the row filter.
    query: []u8 = &.{},
    /// What the initial description said, so an untouched weight or style is handed back as it was.
    weight: pango.Weight = .normal,
    style: pango.Style = .normal,
    was_bold: bool = false,
    was_italic: bool = false,
    answered: bool = false,
    /// The window is gone: the model chain may still call back for a moment, and gets nothing.
    dead: bool = false,

    fn create(o: Options, callback: Callback, data: *anyopaque) ?*Picker {
        const self = a.create(Picker) catch return null;
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde");
        window.as(gtk.Widget).addCssClass("dkde-font-picker");
        window.setModal(1);
        window.setDefaultSize(460, 560);
        window.setTitle(if (o.title) |t| t.ptr else tr("Choose a Font"));
        if (o.parent) |parent| window.setTransientFor(parent);
        dialogs.closeOnEscape(window);

        self.* = .{
            .window = window,
            .callback = callback,
            .data = data,
            .list = undefined,
            .model = gtk.StringList.new(null),
            .shown = undefined,
            .selection = undefined,
            .search = gtk.SearchEntry.new(),
            .size = gtk.SpinButton.newWithRange(4, 96, 0.5),
            .bold = gtk.CheckButton.newWithLabel(tr("Bold")),
            .italic = gtk.CheckButton.newWithLabel(tr("Italic")),
            .preview = gtk.Label.new(null),
            .accept = gtk.Button.newWithLabel(tr("Select")),
        };

        self.loadFamilies(o.monospace_only);

        // What the call site holds now: family, size and style.
        var family: []const u8 = "";
        var points: f64 = 11;
        if (o.initial) |text| {
            const desc = pango.FontDescription.fromString(text.ptr);
            defer desc.free();
            if (desc.getFamily()) |f| family = a.dupe(u8, std.mem.span(f)) catch "";
            const size = desc.getSize();
            if (size > 0) {
                points = @as(f64, @floatFromInt(size)) / pango.SCALE;
                // A size in pixels ("Mono 14px") is shown in points, 96 dpi.
                if (desc.getSizeIsAbsolute() != 0) points *= 0.75;
            }
            self.weight = desc.getWeight();
            self.style = desc.getStyle();
            self.was_bold = @backingInt(self.weight) >= @backingInt(pango.Weight.semibold);
            self.was_italic = self.style != .normal;
        }
        defer if (family.len > 0) a.free(@constCast(family));

        self.size.setDigits(1);
        self.size.setIncrements(0.5, 1);
        self.size.setValue(std.math.clamp(points, 4, 96));
        self.bold.setActive(@intFromBool(self.was_bold));
        self.italic.setActive(@intFromBool(self.was_italic));

        buildLayout(self);
        self.fillList(family);
        self.updatePreview();
        return self;
    }

    /// Reads the families from the window's own Pango context, sorted without regard to case.
    fn loadFamilies(self: *Picker, monospace_only: bool) void {
        const context = self.window.as(gtk.Widget).getPangoContext();
        var families: [*]*pango.FontFamily = undefined;
        var n: c_int = 0;
        context.listFamilies(&families, &n);
        defer glib.free(@ptrCast(families));
        var i: usize = 0;
        while (i < @as(usize, @intCast(n))) : (i += 1) {
            const family = families[i];
            if (monospace_only and family.isMonospace() == 0) continue;
            const name = a.dupeSentinel(u8, std.mem.span(family.getName()), 0) catch continue;
            self.names.append(a, name) catch a.free(name);
        }
        std.mem.sort([:0]u8, self.names.items, {}, lessName);
    }

    fn lessName(_: void, x: [:0]u8, y: [:0]u8) bool {
        return std.ascii.lessThanIgnoreCase(x, y);
    }

    fn buildLayout(self: *Picker) void {
        const root = gtk.Box.new(.vertical, 8);
        margins(root.as(gtk.Widget), 10);
        self.window.setChild(root.as(gtk.Widget));

        self.search.as(gtk.Widget).setHexpand(1);
        _ = gtk.SearchEntry.signals.search_changed.connect(self.search, *Picker, &onSearch, self, .{});
        _ = gtk.SearchEntry.signals.activate.connect(self.search, *Picker, &onAcceptEntry, self, .{});
        root.append(self.search.as(gtk.Widget));

        const filter = gtk.CustomFilter.new(&filterRow, self, null);
        self.shown = gtk.FilterListModel.new(self.model.as(gio.ListModel), filter.as(gtk.Filter));
        self.selection = gtk.SingleSelection.new(self.shown.as(gio.ListModel));
        self.selection.setAutoselect(0);
        self.selection.setCanUnselect(1);
        // Rows are made only for what is on screen: a few hundred families would otherwise
        // take seconds to build.
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *Picker, &onSetup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *Picker, &onBind, self, .{});
        self.list = gtk.ListView.new(self.selection.as(gtk.SelectionModel), factory.as(gtk.ListItemFactory));
        self.list.setSingleClickActivate(0);
        _ = gtk.SelectionModel.signals.selection_changed.connect(self.selection.as(gtk.SelectionModel), *Picker, &onSelectionChanged, self, .{});
        _ = gtk.ListView.signals.activate.connect(self.list, *Picker, &onRowActivated, self, .{});
        const scroller = gtk.ScrolledWindow.new();
        scroller.as(gtk.Widget).setVexpand(1);
        scroller.as(gtk.Widget).addCssClass("frame");
        scroller.setChild(self.list.as(gtk.Widget));
        root.append(scroller.as(gtk.Widget));

        const row = gtk.Box.new(.horizontal, 10);
        const size_label = gtk.Label.new(tr("Size"));
        row.append(size_label.as(gtk.Widget));
        row.append(self.size.as(gtk.Widget));
        row.append(self.bold.as(gtk.Widget));
        row.append(self.italic.as(gtk.Widget));
        _ = gtk.SpinButton.signals.value_changed.connect(self.size, *Picker, &onStyleChanged, self, .{});
        _ = gtk.CheckButton.signals.toggled.connect(self.bold, *Picker, &onStyleToggled, self, .{});
        _ = gtk.CheckButton.signals.toggled.connect(self.italic, *Picker, &onStyleToggled, self, .{});
        root.append(row.as(gtk.Widget));

        // The preview has a fixed height so that a tall font does not make the window jump.
        self.preview.setXalign(0);
        self.preview.setWrap(1);
        self.preview.setLines(2);
        self.preview.setEllipsize(.end);
        self.preview.as(gtk.Widget).setSizeRequest(-1, 70);
        self.preview.as(gtk.Widget).addCssClass("dkde-font-preview");
        root.append(self.preview.as(gtk.Widget));

        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(tr("Cancel"));
        _ = gtk.Button.signals.clicked.connect(cancel, *Picker, &onCancel, self, .{});
        self.accept.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(self.accept, *Picker, &onAccept, self, .{});
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(self.accept.as(gtk.Widget));
        root.append(buttons.as(gtk.Widget));
        self.window.setDefaultWidget(self.accept.as(gtk.Widget));

        _ = gtk.Window.signals.close_request.connect(self.window, *Picker, &onCloseRequest, self, .{});
        _ = gtk.Widget.signals.destroy.connect(self.window.as(gtk.Widget), *Picker, &onDestroy, self, .{});
    }

    fn margins(w: *gtk.Widget, px: c_int) void {
        w.setMarginTop(px);
        w.setMarginBottom(px);
        w.setMarginStart(px);
        w.setMarginEnd(px);
    }

    /// Puts the families in the list and selects `current` when it is one of them.
    fn fillList(self: *Picker, current: []const u8) void {
        var found: ?c_uint = null;
        for (self.names.items, 0..) |name, index| {
            self.model.append(name.ptr);
            if (found == null and current.len > 0 and std.ascii.eqlIgnoreCase(name, current)) found = @intCast(index);
        }
        if (found) |position| {
            _ = self.selection.setSelected(position);
            self.list.scrollTo(position, .{ .focus = true, .select = true }, null);
        }
    }

    fn onSetup(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, _: *Picker) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const label = gtk.Label.new(null);
        label.setXalign(0);
        label.as(gtk.Widget).setMarginTop(3);
        label.as(gtk.Widget).setMarginBottom(3);
        label.as(gtk.Widget).setMarginStart(8);
        item.setChild(label.as(gtk.Widget));
    }

    /// Each row is drawn in its own family.
    fn onBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, _: *Picker) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const object: *gtk.StringObject = @ptrCast(item.getItem() orelse return);
        const label: *gtk.Label = @ptrCast(item.getChild().?);
        const name = std.mem.span(object.getString());
        const escaped = glib.markupEscapeText(name.ptr, @intCast(name.len));
        defer glib.free(escaped);
        const markup = std.fmt.allocPrintSentinel(a, "<span font_family=\"{s}\" size=\"large\">{s}</span>", .{ escaped, escaped }, 0) catch return;
        defer a.free(markup);
        label.setMarkup(markup.ptr);
    }

    /// The family selected now (borrowed from the model), or null.
    fn selectedName(self: *Picker) ?[:0]const u8 {
        const object: *gtk.StringObject = @ptrCast(self.selection.getSelectedItem() orelse return null);
        return std.mem.span(object.getString());
    }

    /// A description of what is chosen now (owned; free with `glib.free`), or null with no family.
    fn description(self: *Picker) ?*pango.FontDescription {
        const name = self.selectedName() orelse return null;
        const desc = pango.FontDescription.new();
        desc.setFamily(name.ptr);
        const points = self.size.getValue();
        desc.setSize(@intFromFloat(@round(points * pango.SCALE)));
        const bold = self.bold.getActive() != 0;
        const italic = self.italic.getActive() != 0;
        // A weight or style the person did not touch (Light, Oblique) comes back as it was.
        desc.setWeight(if (bold == self.was_bold) self.weight else if (bold) .bold else .normal);
        desc.setStyle(if (italic == self.was_italic) self.style else if (italic) .italic else .normal);
        return desc;
    }

    fn updatePreview(self: *Picker) void {
        const desc = self.description() orelse {
            self.preview.setText(sample);
            self.accept.as(gtk.Widget).setSensitive(0);
            return;
        };
        defer desc.free();
        self.accept.as(gtk.Widget).setSensitive(1);
        const text = desc.toString();
        defer glib.free(text);
        const span = std.mem.span(text);
        const escaped = glib.markupEscapeText(span.ptr, @intCast(span.len));
        defer glib.free(escaped);
        const markup = std.fmt.allocPrintSentinel(a, "<span font_desc=\"{s}\">{s}</span>", .{ escaped, sample }, 0) catch return;
        defer a.free(markup);
        self.preview.setMarkup(markup.ptr);
    }

    // ---- signals -----------------------------------------------------------------------------

    fn onSearch(entry: *gtk.SearchEntry, self: *Picker) callconv(.c) void {
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        const lower = std.ascii.allocLowerString(a, text) catch return;
        a.free(self.query);
        self.query = lower;
        if (self.shown.getFilter()) |f| f.changed(.different);
    }

    fn filterRow(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Picker = @ptrCast(@alignCast(data.?));
        if (self.dead or self.query.len == 0) return 1;
        const object: *gtk.StringObject = @ptrCast(item);
        return @intFromBool(std.ascii.findIgnoreCase(std.mem.span(object.getString()), self.query) != null);
    }

    fn onSelectionChanged(_: *gtk.SelectionModel, _: c_uint, _: c_uint, self: *Picker) callconv(.c) void {
        if (self.dead) return;
        self.updatePreview();
    }

    fn onRowActivated(_: *gtk.ListView, _: c_uint, self: *Picker) callconv(.c) void {
        self.choose();
    }

    fn onStyleChanged(_: *gtk.SpinButton, self: *Picker) callconv(.c) void {
        self.updatePreview();
    }

    fn onStyleToggled(_: *gtk.CheckButton, self: *Picker) callconv(.c) void {
        self.updatePreview();
    }

    fn onAcceptEntry(_: *gtk.SearchEntry, self: *Picker) callconv(.c) void {
        self.choose();
    }

    fn onAccept(_: *gtk.Button, self: *Picker) callconv(.c) void {
        self.choose();
    }

    fn onCancel(_: *gtk.Button, self: *Picker) callconv(.c) void {
        self.window.close();
    }

    fn onCloseRequest(_: *gtk.Window, self: *Picker) callconv(.c) c_int {
        self.answer(null);
        return 0;
    }

    /// Answers with what is chosen (nothing happens without a family) and closes.
    fn choose(self: *Picker) void {
        const desc = self.description() orelse return;
        defer desc.free();
        const text = desc.toString();
        defer glib.free(text);
        self.answer(std.mem.span(text));
        self.window.destroy();
    }

    fn answer(self: *Picker, text: ?[:0]const u8) void {
        if (self.answered) return;
        self.answered = true;
        self.callback(self.data, text);
    }

    fn onDestroy(_: *gtk.Widget, self: *Picker) callconv(.c) void {
        self.answer(null);
        // The widgets and the model chain are taken apart after this handler and may still call back: they get
        // nothing (`dead`), and the struct is freed once that is over.
        self.dead = true;
        _ = glib.idleAdd(freeIdle, self);
    }

    fn freeIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Picker = @ptrCast(@alignCast(data.?));
        for (self.names.items) |n| a.free(n);
        self.names.deinit(a);
        a.free(self.query);
        a.destroy(self);
        return 0;
    }
};
