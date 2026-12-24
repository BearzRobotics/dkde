// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-help: the help viewer. It shows DKDE's own documents (Markdown in
//! share/dkde/help) and the system's manual pages (man(7) and mdoc(7), found
//! through MANPATH) in one window, with a search box. Finding, reading and
//! parsing pages is the dkman library's; markdown is md-zig's, roff is
//! gtroff-zig's. No network is used (DKDE-050).

const std = @import("std");
const cli = @import("cli");
const glib = @import("glib2");
const gio = @import("gio2");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const pango = @import("pango1");
const common = @import("common");

const index = @import("index.zig");
const render = @import("render.zig");
const find_mod = @import("find.zig");
const work = @import("work.zig");

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

/// The one help window, for the list rows' right-click handlers.
var help_instance: ?*Help = null;

const Help = struct {
    allocator: std.mem.Allocator,
    /// Owns the entry list and the manual directory names.
    arena: std.heap.ArenaAllocator,
    /// The groups, replaced each time the list is grouped again.
    group_arena: std.heap.ArenaAllocator,
    entries: []index.Entry = &.{},
    dirs: []const []const u8 = &.{},
    window: *gtk.ApplicationWindow,
    search: *gtk.SearchEntry,
    /// How the list is grouped, and the groups (in the arena).
    browse: *gtk.DropDown,
    grouping: index.Grouping = .topic,
    groups: []index.Group = &.{},
    list: *gtk.ListView,
    selection: ?*gtk.SingleSelection = null,
    tabs: *gtk.Notebook,
    /// Ctrl+F: the bar over the pages.
    find: *find_mod.Bar = undefined,
    tag_table: *gtk.TextTagTable,
    /// One per notebook page, in page order (tabs are not reorderable).
    pages: std.ArrayList(Page) = .empty,
    /// The page list being read, and every page still loading.
    index_job: ?*work.IndexJob = null,
    page_jobs: std.ArrayList(*work.PageJob) = .empty,
    /// help.toml: the user's own folders. Null when it cannot be read.
    cfg: ?common.config.Config = null,
    /// The "Folders" button and the box inside its popover.
    folder_menu: *gtk.MenuButton = undefined,
    folder_box: *gtk.Box = undefined,
    /// The operands are opened once, not again when the list is re-read.
    opened: bool = false,

    pub fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*Help {
        const self = try allocator.create(Help);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .arena = .init(allocator),
            .group_arena = .init(allocator),
            .window = gtk.ApplicationWindow.new(app),
            .search = gtk.SearchEntry.new(),
            .browse = undefined,
            .list = gtk.ListView.new(null, null),
            .tabs = gtk.Notebook.new(),
            .tag_table = gtk.TextTagTable.new(),
        };
        errdefer self.arena.deinit();
        errdefer self.group_arena.deinit();
        self.cfg = common.config.Config.load(allocator, "help.toml") catch |err| blk: {
            std.log.warn("cannot read help.toml: {s}", .{@errorName(err)});
            break :blk null;
        };

        const window = self.window.as(gtk.Window);
        window.setTitle(common.tr("Help"));
        window.setDefaultSize(960, 640);
        self.window.as(gtk.Widget).addCssClass("dkde");
        _ = common.header.create(window, "help-browser", true);

        self.search.setPlaceholderText(common.tr("Search help"));
        inline for (.{ "setMarginStart", "setMarginEnd", "setMarginTop", "setMarginBottom" }) |m| @field(gtk.Widget, m)(self.search.as(gtk.Widget), 8);
        // How to browse: by topic, section, folder or letter.
        var names: [5:null]?[*:0]const u8 = .{ index.Grouping.topic.label(), index.Grouping.section.label(), index.Grouping.folder.label(), index.Grouping.letter.label(), null };
        self.browse = gtk.DropDown.newFromStrings(@ptrCast(&names));
        self.browse.as(gtk.Widget).setTooltipText(common.tr("How the list is arranged"));
        inline for (.{ "setMarginStart", "setMarginEnd", "setMarginBottom" }) |m| @field(gtk.Widget, m)(self.browse.as(gtk.Widget), 8);
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *Help, &onItemSetup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *Help, &onItemBind, self, .{});
        self.list.setFactory(factory.as(gtk.ListItemFactory));
        factory.as(gobject.Object).unref();
        self.list.as(gtk.Widget).addCssClass("navigation-sidebar");
        const list_scroller = gtk.ScrolledWindow.new();
        // Never sideways: rows ellipsize, and a horizontal bar that comes and goes as
        // rows are bound and recycled changes the height the list is laid out in,
        // which made the scroll position keep moving.
        list_scroller.setPolicy(.never, .automatic);
        list_scroller.setChild(self.list.as(gtk.Widget));
        list_scroller.as(gtk.Widget).setVexpand(1);
        const side = gtk.Box.new(.vertical, 0);
        side.append(self.search.as(gtk.Widget));
        side.append(self.browse.as(gtk.Widget));
        self.folder_box = gtk.Box.new(.vertical, 4);
        const popover = gtk.Popover.new();
        popover.setChild(self.folder_box.as(gtk.Widget));
        self.folder_menu = gtk.MenuButton.new();
        self.folder_menu.setLabel(common.tr("Folders"));
        self.folder_menu.setPopover(popover);
        self.folder_menu.as(gtk.Widget).setTooltipText(common.tr("Your own folders of manual pages and documents"));
        inline for (.{ "setMarginStart", "setMarginEnd", "setMarginBottom" }) |m| @field(gtk.Widget, m)(self.folder_menu.as(gtk.Widget), 8);
        side.append(self.folder_menu.as(gtk.Widget));
        self.listFolders();
        const colour = gtk.CheckButton.newWithLabel(common.tr("Colour code blocks"));
        const coloured = if (self.cfg) |*c| c.getBool("view", "highlight", true) else true;
        colour.setActive(@intFromBool(coloured));
        inline for (.{ "setMarginStart", "setMarginEnd", "setMarginBottom" }) |f| @field(gtk.Widget, f)(colour.as(gtk.Widget), 8);
        _ = gtk.CheckButton.signals.toggled.connect(colour, *Help, &onColourToggled, self, .{});
        side.append(colour.as(gtk.Widget));
        side.append(list_scroller.as(gtk.Widget));

        addTags(self.tag_table);
        setColours(self.tag_table, coloured);
        self.tabs.setScrollable(1);
        self.tabs.as(gtk.Widget).setHexpand(1);
        _ = gtk.Widget.signals.destroy.connect(self.window, *Help, &onDestroy, self, .{});
        _ = self.newTab();
        _ = gtk.Notebook.signals.switch_page.connect(self.tabs, *Help, &onSwitchPage, self, .{});

        // The "+" button beside the tabs; Ctrl+T and Ctrl+W do the same.
        const add = gtk.Button.newFromIconName("tab-new-symbolic");
        add.setHasFrame(0);
        add.as(gtk.Widget).setTooltipText(common.tr("New tab (Ctrl+T)"));
        _ = gtk.Button.signals.clicked.connect(add, *Help, &onNewTab, self, .{});
        self.tabs.setActionWidget(add.as(gtk.Widget), .end);
        const keys = gtk.ShortcutController.new();
        addShortcut(keys, "<Control>t", keyNewTab, self);
        addShortcut(keys, "<Control>w", keyCloseTab, self);
        addShortcut(keys, "<Control>f", keyFind, self);
        addShortcut(keys, "F3", keyFindNext, self);
        addShortcut(keys, "<Shift>F3", keyFindPrev, self);
        window.as(gtk.Widget).addController(keys.as(gtk.EventController));

        const paned = gtk.Paned.new(.horizontal);
        paned.setStartChild(side.as(gtk.Widget));
        self.find = find_mod.Bar.create(self, &findChanged, &findStep, &findClose);
        const right = gtk.Box.new(.vertical, 0);
        right.append(self.find.widget());
        right.append(self.tabs.as(gtk.Widget));
        self.tabs.as(gtk.Widget).setVexpand(1);
        paned.setEndChild(right.as(gtk.Widget));
        paned.setPosition(270);
        paned.setShrinkStartChild(0);
        window.setChild(paned.as(gtk.Widget));

        help_instance = self;
        _ = gtk.ListView.signals.activate.connect(self.list, *Help, &onListActivate, self, .{});
        _ = gobject.Object.signals.notify.connect(self.browse, *Help, &onBrowse, self, .{ .detail = "selected" });
        _ = gtk.SearchEntry.signals.search_changed.connect(self.search, *Help, &onSearch, self, .{});
        _ = gtk.SearchEntry.signals.activate.connect(self.search, *Help, &onActivate, self, .{});

        self.loadIndex();
        return self;
    }

    pub fn present(self: *Help) void {
        self.window.as(gtk.Window).present();
        _ = self.search.as(gtk.Widget).grabFocus();
    }

    const Page = struct {
        /// The page being loaded into this tab, when one still is.
        loading: ?*work.PageJob = null,
        scroller: *gtk.ScrolledWindow,
        view: *gtk.TextView,
        label: *gtk.Label,
        /// The data of the tab's close button. It is owned here, not by the
        /// button: GTK does not destroy a notebook's tab labels with the window.
        close: *CloseCtx,
    };

    const CloseCtx = struct { help: *Help, scroller: *gtk.ScrolledWindow };

    /// Adds an empty tab, makes it current and returns its view.
    fn newTab(self: *Help) *gtk.TextView {
        const buffer = gtk.TextBuffer.new(self.tag_table);
        const view = gtk.TextView.newWithBuffer(buffer);
        // The view keeps it; it goes when the tab does.
        buffer.as(gobject.Object).unref();
        view.setEditable(0);
        view.setCursorVisible(0);
        view.setWrapMode(.word);
        view.setLeftMargin(20);
        view.setRightMargin(20);
        view.setTopMargin(12);
        view.setBottomMargin(12);
        view.setPixelsBelowLines(2);
        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(view.as(gtk.Widget));

        const label = gtk.Label.new(common.tr("Help"));
        label.setEllipsize(.end);
        label.setMaxWidthChars(24);
        const close = gtk.Button.newFromIconName("window-close-symbolic");
        close.setHasFrame(0);
        close.as(gtk.Widget).setTooltipText(common.tr("Close tab (Ctrl+W)"));
        const head = gtk.Box.new(.horizontal, 4);
        head.append(label.as(gtk.Widget));
        head.append(close.as(gtk.Widget));

        const ctx = self.allocator.create(CloseCtx) catch return view;
        ctx.* = .{ .help = self, .scroller = scroller };
        self.pages.append(self.allocator, .{ .scroller = scroller, .view = view, .label = label, .close = ctx }) catch {
            self.allocator.destroy(ctx);
            return view;
        };
        const n = self.tabs.appendPage(scroller.as(gtk.Widget), head.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(close, *CloseCtx, &onCloseTab, ctx, .{});
        self.tabs.setCurrentPage(n);
        self.updateTabBar();
        return view;
    }

    fn currentIndex(self: *Help) usize {
        const n = self.tabs.getCurrentPage();
        return if (n < 0) 0 else @intCast(n);
    }

    fn currentView(self: *Help) *gtk.TextView {
        return self.pages.items[@min(self.currentIndex(), self.pages.items.len - 1)].view;
    }

    fn setTabTitle(self: *Help, text: [:0]const u8) void {
        self.pages.items[@min(self.currentIndex(), self.pages.items.len - 1)].label.setText(text);
    }

    /// A lone tab needs no tab bar.
    fn updateTabBar(self: *Help) void {
        self.tabs.setShowTabs(@intFromBool(self.pages.items.len > 1));
    }

    fn closeTab(self: *Help, scroller: *gtk.ScrolledWindow) void {
        // The last tab is emptied rather than closed: the window always has one.
        if (self.pages.items.len == 1) {
            self.message("");
            self.setTabTitle(common.tr("Help"));
            return;
        }
        for (self.pages.items, 0..) |pg, i| {
            if (pg.scroller != scroller) continue;
            self.forgetLoading(pg.view);
            const gone = self.pages.orderedRemove(i);
            self.tabs.removePage(@intCast(i));
            // This runs from the close button's own handler; nothing touches the data afterwards.
            self.allocator.destroy(gone.close);
            break;
        }
        self.updateTabBar();
    }

    fn onCloseTab(_: *gtk.Button, ctx: *CloseCtx) callconv(.c) void {
        ctx.help.closeTab(ctx.scroller);
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *Help) callconv(.c) void {
        if (help_instance == self) help_instance = null;
        // Jobs borrow the page list: they are waited for before it goes. The
        // widgets are gone, so nothing is shown.
        if (self.index_job) |job| {
            job.job.abandoned = true;
            job.job.finishNow();
        }
        while (self.page_jobs.items.len > 0) {
            const job = self.page_jobs.items[0];
            job.job.abandoned = true;
            job.job.finishNow();
        }
        self.page_jobs.deinit(self.allocator);
        for (self.pages.items) |pg| self.allocator.destroy(pg.close);
        self.pages.deinit(self.allocator);
        self.arena.deinit();
        self.group_arena.deinit();
        if (self.cfg) |*cfg| cfg.deinit();
        self.allocator.destroy(self);
    }

    fn onNewTab(_: *gtk.Button, self: *Help) callconv(.c) void {
        _ = self.newTab();
    }

    fn keyNewTab(_: *gtk.Widget, _: ?*glib.Variant, self: *Help) callconv(.c) c_int {
        _ = self.newTab();
        return 1;
    }

    fn keyCloseTab(_: *gtk.Widget, _: ?*glib.Variant, self: *Help) callconv(.c) c_int {
        self.closeTab(self.pages.items[@min(self.currentIndex(), self.pages.items.len - 1)].scroller);
        return 1;
    }

    fn keyFind(_: *gtk.Widget, _: ?*glib.Variant, self: *Help) callconv(.c) c_int {
        self.find.open();
        self.findRefresh(self.currentView(), false);
        return 1;
    }

    fn keyFindNext(_: *gtk.Widget, _: ?*glib.Variant, self: *Help) callconv(.c) c_int {
        if (!self.find.visible()) self.find.open();
        findStep(self, true);
        return 1;
    }

    fn keyFindPrev(_: *gtk.Widget, _: ?*glib.Variant, self: *Help) callconv(.c) c_int {
        if (!self.find.visible()) self.find.open();
        findStep(self, false);
        return 1;
    }

    /// Marks the matches in `view` again (the text or the page changed); `go` also moves to the first at or after the cursor.
    fn findRefresh(self: *Help, view_opt: ?*gtk.TextView, go: bool) void {
        const view = view_opt orelse return;
        if (!self.find.visible()) return;
        const q = self.find.query();
        if (go and q.len > 0) {
            // Typing more of the same word stays on the match it began.
            const buffer = view.getBuffer();
            var a: gtk.TextIter = undefined;
            var b: gtk.TextIter = undefined;
            _ = buffer.getSelectionBounds(&a, &b);
            buffer.placeCursor(&a);
            const r = find_mod.step(view, q, true);
            self.find.setCount(r[0], r[1], r[2]);
            return;
        }
        const r = find_mod.markAll(view, q);
        self.find.setCount(0, r[0], r[1]);
    }

    fn findChanged(ctx: *anyopaque) void {
        const self: *Help = @ptrCast(@alignCast(ctx));
        self.findRefresh(self.currentView(), true);
    }

    fn findStep(ctx: *anyopaque, forward: bool) void {
        const self: *Help = @ptrCast(@alignCast(ctx));
        const view = self.currentView();
        const r = find_mod.step(view, self.find.query(), forward);
        self.find.setCount(r[0], r[1], r[2]);
    }

    fn findClose(ctx: *anyopaque) void {
        const self: *Help = @ptrCast(@alignCast(ctx));
        self.find.hide();
        for (self.pages.items) |pg| _ = find_mod.markAll(pg.view, "");
        _ = self.currentView().as(gtk.Widget).grabFocus();
    }

    /// Switching tabs keeps the window title in step with the page shown.
    fn onSwitchPage(_: *gtk.Notebook, _: *gtk.Widget, n: c_uint, self: *Help) callconv(.c) void {
        if (n >= self.pages.items.len) return;
        if (self.find.visible()) {
            for (self.pages.items, 0..) |pg, i| {
                if (i != n) _ = find_mod.markAll(pg.view, "");
            }
            self.findRefresh(self.pages.items[n].view, false);
        }
        const text = std.mem.span(self.pages.items[n].label.getText());
        self.setWindowTitle(text);
    }

    // ---- the list ---------------------------------------------------------------------------
    //
    // A ListView over a TreeListModel: each item is a GtkStringObject, "g<n>"
    // for group n or "e<n>" for entry n. While searching, the matches are
    // listed without groups.

    const Item = union(enum) { group: usize, entry: usize };

    fn itemOf(obj: *gobject.Object) ?Item {
        const so: *gtk.StringObject = @ptrCast(@alignCast(obj));
        const text = std.mem.span(so.getString());
        if (text.len < 2) return null;
        const n = std.fmt.parseInt(usize, text[1..], 10) catch return null;
        return if (text[0] == 'g') .{ .group = n } else .{ .entry = n };
    }

    /// The children of a group (entries have none).
    fn childrenOf(obj: *gobject.Object, data: ?*anyopaque) callconv(.c) ?*gio.ListModel {
        const self: *Help = @ptrCast(@alignCast(data.?));
        const item = itemOf(obj) orelse return null;
        if (item != .group or item.group >= self.groups.len) return null;
        return self.stringList(.entry, self.groups[item.group].members);
    }

    fn stringList(self: *Help, comptime kind: std.meta.Tag(Item), ids: anytype) *gio.ListModel {
        const list = gtk.StringList.new(null);
        var buf: [24]u8 = undefined;
        for (ids, 0..) |id, i| {
            const n: usize = if (kind == .group) i else id;
            const text = std.fmt.bufPrintSentinel(&buf, "{c}{d}", .{ @as(u8, if (kind == .group) 'g' else 'e'), n }, 0) catch continue;
            list.append(text);
        }
        _ = self;
        return list.as(gio.ListModel);
    }

    /// Shows `root` (groups or matches) in the list.
    fn setRoot(self: *Help, root: *gio.ListModel) void {
        const tree = gtk.TreeListModel.new(root, 0, 0, childrenOf, self, null);
        const sel = gtk.SingleSelection.new(tree.as(gio.ListModel));
        sel.setAutoselect(0);
        sel.setCanUnselect(1);
        _ = gtk.SelectionModel.signals.selection_changed.connect(sel.as(gtk.SelectionModel), *Help, &onSelection, self, .{});
        self.list.setModel(sel.as(gtk.SelectionModel));
        sel.as(gobject.Object).unref();
        self.selection = sel;
    }

    fn showGroups(self: *Help) void {
        _ = self.group_arena.reset(.retain_capacity);
        self.groups = index.group(self.group_arena.allocator(), self.entries, self.grouping) catch &.{};
        self.setRoot(self.stringList(.group, self.groups));
    }

    fn onItemSetup(_: *gtk.SignalListItemFactory, obj: *gobject.Object, _: *Help) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(@alignCast(obj));
        const expander = gtk.TreeExpander.new();
        const label = gtk.Label.new("");
        label.setXalign(0);
        label.setEllipsize(.end);
        label.setSingleLineMode(1);
        expander.setChild(label.as(gtk.Widget));
        item.setChild(expander.as(gtk.Widget));
        // Right-click: open here or in a new tab.
        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(click, *gtk.TreeExpander, &onRowRightClick, expander, .{});
        expander.as(gtk.Widget).addController(click.as(gtk.EventController));
    }

    const RowAction = struct { help: *Help, entry: usize, popover: *gtk.Popover, new_tab: bool };

    fn onRowActionClicked(_: *gtk.Button, ctx: *RowAction) callconv(.c) void {
        ctx.popover.popdown();
        if (ctx.entry >= ctx.help.entries.len) return;
        if (ctx.new_tab) _ = ctx.help.newTab();
        ctx.help.openEntry(ctx.entry);
    }

    fn onRowActionDestroy(_: *gtk.Button, ctx: *RowAction) callconv(.c) void {
        std.heap.c_allocator.destroy(ctx);
    }

    fn unparentIdle(data: ?*anyopaque) callconv(.c) c_int {
        const popover: *gtk.Popover = @ptrCast(@alignCast(data.?));
        popover.as(gtk.Widget).unparent();
        return 0;
    }

    fn onPopoverClosed(popover: *gtk.Popover, _: *Help) callconv(.c) void {
        // Unparenting inside the signal can crash GTK: do it when idle.
        _ = glib.idleAdd(unparentIdle, popover);
    }

    fn onRowRightClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, expander: *gtk.TreeExpander) callconv(.c) void {
        _ = gesture;
        const self = help_instance orelse return;
        const row = expander.getListRow() orelse return;
        const obj = row.getItem() orelse return;
        defer obj.unref();
        const what = itemOf(obj) orelse return;
        if (what != .entry or what.entry >= self.entries.len) return;
        const popover = gtk.Popover.new();
        popover.setHasArrow(0);
        popover.as(gtk.Widget).setParent(expander.as(gtk.Widget));
        const rect: gdk.Rectangle = .{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = 1, .f_height = 1 };
        popover.setPointingTo(&rect);
        _ = gtk.Popover.signals.closed.connect(popover, *Help, &onPopoverClosed, self, .{});
        const box = gtk.Box.new(.vertical, 0);
        inline for (.{ .{ "Open", false }, .{ "Open in new tab", true } }) |entry| {
            const button = gtk.Button.newWithLabel(common.tr(entry[0]));
            button.setHasFrame(0);
            if (button.getChild()) |child| {
                const l: *gtk.Label = @ptrCast(child);
                l.setXalign(0);
            }
            if (std.heap.c_allocator.create(RowAction)) |ctx| {
                ctx.* = .{ .help = self, .entry = what.entry, .popover = popover, .new_tab = entry[1] };
                _ = gtk.Button.signals.clicked.connect(button, *RowAction, &onRowActionClicked, ctx, .{});
                _ = gtk.Widget.signals.destroy.connect(button, *RowAction, &onRowActionDestroy, ctx, .{});
            } else |_| {}
            box.append(button.as(gtk.Widget));
        }
        popover.setChild(box.as(gtk.Widget));
        popover.popup();
    }

    fn onItemBind(_: *gtk.SignalListItemFactory, obj: *gobject.Object, self: *Help) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(@alignCast(obj));
        const row: *gtk.TreeListRow = @ptrCast(@alignCast(item.getItem() orelse return));
        const expander: *gtk.TreeExpander = @ptrCast(@alignCast(item.getChild() orelse return));
        expander.setListRow(row);
        const label: *gtk.Label = @ptrCast(@alignCast(expander.getChild() orelse return));
        const obj_item = row.getItem() orelse return;
        defer obj_item.unref();
        const what = itemOf(obj_item) orelse return;
        var buf: [300]u8 = undefined;
        switch (what) {
            .group => |g| {
                if (g >= self.groups.len) return;
                const grp = self.groups[g];
                const title = displayable(self.allocator, grp.title) catch return;
                defer self.allocator.free(title);
                label.setText(std.fmt.bufPrintSentinel(&buf, "{s}  ({d})", .{ title[utf8Tail(title, 200)..], grp.members.len }, 0) catch "");
                label.as(gtk.Widget).addCssClass("heading");
            },
            .entry => |e| {
                if (e >= self.entries.len) return;
                var lb: [160]u8 = undefined;
                const name = displayable(self.allocator, self.entries[e].label(&lb)) catch return;
                defer self.allocator.free(name);
                label.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{name[utf8Tail(name, 290)..]}, 0) catch "");
                label.as(gtk.Widget).removeCssClass("heading");
            },
        }
    }

    fn rowAt(self: *Help, position: c_uint) ?*gtk.TreeListRow {
        const sel = self.selection orelse return null;
        const model = sel.getModel() orelse return null;
        const obj = model.getItem(position) orelse return null;
        return @ptrCast(@alignCast(obj));
    }

    /// A click: a page shows in the current tab; a group opens or closes.
    fn onSelection(sel: *gtk.SelectionModel, _: c_uint, _: c_uint, self: *Help) callconv(.c) void {
        const single: *gtk.SingleSelection = @ptrCast(@alignCast(sel));
        const obj = single.getSelectedItem() orelse return;
        const row: *gtk.TreeListRow = @ptrCast(@alignCast(obj));
        const obj_item = row.getItem() orelse return;
        defer obj_item.unref();
        const what = itemOf(obj_item) orelse return;
        switch (what) {
            .entry => |e| if (e < self.entries.len) self.openEntry(e),
            .group => {
                row.setExpanded(@intFromBool(row.getExpanded() == 0));
                _ = single.as(gtk.SelectionModel).unselectAll();
            },
        }
    }

    /// Double-click or Enter on a page opens it in a new tab.
    fn onListActivate(_: *gtk.ListView, position: c_uint, self: *Help) callconv(.c) void {
        const row = self.rowAt(position) orelse return;
        defer row.as(gobject.Object).unref();
        const obj = row.getItem() orelse return;
        defer obj.unref();
        const what = itemOf(obj) orelse return;
        if (what != .entry or what.entry >= self.entries.len) return;
        _ = self.newTab();
        self.openEntry(what.entry);
    }

    fn onBrowse(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *Help) callconv(.c) void {
        self.grouping = switch (dd.getSelected()) {
            1 => .section,
            2 => .folder,
            3 => .letter,
            else => .topic,
        };
        if (std.mem.span(self.search.as(gtk.Editable).getText()).len == 0) self.showGroups();
    }

    fn openEntry(self: *Help, i: usize) void {
        var buf: [160]u8 = undefined;
        const label = self.entries[i].label(&buf);
        self.setWindowTitle(label);
        self.setTabName(label);
        self.show(self.entries[i].path);
    }

    /// How long the window waits before it shows that something is loading.
    const quick_ms = 150;

    /// Takes effect on every open page at once: the tags are shared. Saved in help.toml.
    fn onColourToggled(button: *gtk.CheckButton, self: *Help) callconv(.c) void {
        const on = button.getActive() != 0;
        setColours(self.tag_table, on);
        const cfg = if (self.cfg) |*c| c else return;
        cfg.setBool("view", "highlight", on) catch |err| std.log.warn("cannot save help.toml: {s}", .{@errorName(err)});
    }

    // ---- the user's folders -------------------------------------------------------------------

    /// The folders as help.toml has them (the caller frees with `freeStringList`).
    fn writtenFolders(self: *Help) [][]u8 {
        const cfg = if (self.cfg) |*c| c else return &.{};
        return (cfg.getStringList(self.allocator, "search", "folders") catch null) orelse &.{};
    }

    fn listFolders(self: *Help) void {
        while (self.folder_box.as(gtk.Widget).getFirstChild()) |child| self.folder_box.remove(child);
        const written = self.writtenFolders();
        defer if (written.len > 0) common.config.freeStringList(self.allocator, written);
        for (written, 0..) |folder, i| {
            const row = gtk.Box.new(.horizontal, 8);
            const shown = displayable(self.allocator, folder) catch continue;
            defer self.allocator.free(shown);
            const label = gtk.Label.new(shown.ptr);
            label.setXalign(0);
            label.setEllipsize(.middle);
            label.setMaxWidthChars(48);
            label.as(gtk.Widget).setHexpand(1);
            row.append(label.as(gtk.Widget));
            const remove = gtk.Button.newFromIconName("list-remove-symbolic");
            remove.setHasFrame(0);
            remove.as(gtk.Widget).setTooltipText(common.tr("Stop searching this folder"));
            var buf: [16]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&buf, "{d}", .{i}, 0) catch continue;
            remove.as(gtk.Widget).setName(name.ptr);
            _ = gtk.Button.signals.clicked.connect(remove, *Help, &onRemoveFolder, self, .{});
            row.append(remove.as(gtk.Widget));
            self.folder_box.append(row.as(gtk.Widget));
        }
        const add = gtk.Button.newWithLabel(common.tr("Add Folder\u{2026}"));
        _ = gtk.Button.signals.clicked.connect(add, *Help, &onAddFolder, self, .{});
        self.folder_box.append(add.as(gtk.Widget));
    }

    /// Saves the list without `drop`, plus `add`, and reads everything again.
    fn changeFolders(self: *Help, drop: ?usize, add: ?[]const u8) void {
        const written = self.writtenFolders();
        defer if (written.len > 0) common.config.freeStringList(self.allocator, written);
        var next: std.ArrayList([]const u8) = .empty;
        defer next.deinit(self.allocator);
        for (written, 0..) |folder, i| {
            if (drop == i) continue;
            if (add) |a| if (std.mem.eql(u8, a, folder)) return;
            next.append(self.allocator, folder) catch return;
        }
        if (add) |a| next.append(self.allocator, a) catch return;
        const cfg = if (self.cfg) |*c| c else return;
        cfg.setStringList("search", "folders", next.items) catch |err| {
            std.log.warn("cannot save help.toml: {s}", .{@errorName(err)});
            return;
        };
        self.listFolders();
        self.loadIndex();
    }

    /// The button's own row goes, so that waits until the click is over.
    const Removal = struct { help: *Help, index: usize };

    fn onRemoveFolder(button: *gtk.Button, self: *Help) callconv(.c) void {
        const n = std.fmt.parseInt(usize, std.mem.span(button.as(gtk.Widget).getName()), 10) catch return;
        const removal = std.heap.c_allocator.create(Removal) catch return;
        removal.* = .{ .help = self, .index = n };
        self.folder_menu.popdown();
        _ = glib.idleAdd(&removeLater, removal);
    }

    fn removeLater(data: ?*anyopaque) callconv(.c) c_int {
        const removal: *Removal = @ptrCast(@alignCast(data.?));
        const self = removal.help;
        defer std.heap.c_allocator.destroy(removal);
        // The window may have closed in between.
        if (help_instance == self) self.changeFolders(removal.index, null);
        return 0;
    }

    fn onAddFolder(_: *gtk.Button, self: *Help) callconv(.c) void {
        self.folder_menu.popdown();
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Add a folder to search"));
        dialog.selectFolder(self.window.as(gtk.Window), null, onFolderChosen, self);
    }

    fn onFolderChosen(source: ?*gobject.Object, result: *gio.AsyncResult, raw: ?*anyopaque) callconv(.c) void {
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const file = dialog.selectFolderFinish(result, &err) orelse {
            if (err) |e| e.free(); // cancelled
            return;
        };
        defer file.as(gobject.Object).unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const self: *Help = @ptrCast(@alignCast(raw.?));
        if (help_instance != self) return;
        const chosen = std.mem.span(path);
        // The settings file holds text.
        if (!std.unicode.utf8ValidateSlice(chosen)) return;
        // Inside the home folder it is kept as `~/…`: shorter, and it survives a renamed home.
        const home: []const u8 = if (glib.getenv("HOME")) |h| std.mem.span(h) else "";
        if (home.len > 1 and std.mem.startsWith(u8, chosen, home) and chosen.len > home.len and chosen[home.len] == '/') {
            const short = std.mem.concat(self.allocator, u8, &.{ "~", chosen[home.len..] }) catch return;
            defer self.allocator.free(short);
            return self.changeFolders(null, short);
        }
        self.changeFolders(null, chosen);
    }

    fn loadIndex(self: *Help) void {
        // A list still being read is for the old folders.
        if (self.index_job) |old| {
            old.job.abandoned = true;
            old.job.finishNow();
        }
        const job = work.IndexJob.create(self, onIndexRead) catch return;
        const a = job.arena.allocator();
        // Copied: the thread must not read the environment while it may change.
        if (glib.getenv("MANPATH")) |m| job.manpath = a.dupe(u8, std.mem.span(m)) catch null;
        job.help_dir = helpDir(a);
        const home: ?[]const u8 = if (glib.getenv("HOME")) |h| std.mem.span(h) else null;
        const written = self.writtenFolders();
        defer if (written.len > 0) common.config.freeStringList(self.allocator, written);
        var folders: std.ArrayList(index.Folder) = .empty;
        for (written) |w| {
            const folder = (index.expandFolder(a, w, home) catch null) orelse continue;
            folders.append(a, .{
                .path = a.dupe(u8, folder) catch continue,
                .title = a.dupe(u8, std.mem.trim(u8, w, " \t")) catch continue,
            }) catch continue;
        }
        job.folders = folders.items;
        self.index_job = job;
        if (job.job.start(quick_ms) == .running and !self.opened) self.message("Reading the list of pages\u{2026}");
    }

    fn onIndexRead(base: *common.background.Job) void {
        const job: *work.IndexJob = @fieldParentPtr("job", base);
        defer job.destroy();
        const self: *Help = @ptrCast(@alignCast(job.owner));
        self.index_job = null;
        if (base.abandoned) return;
        // Pages still loading borrow the old folder list, and the rows point into the old entries.
        while (self.page_jobs.items.len > 0) self.page_jobs.items[0].job.finishNow();
        self.list.setModel(null);
        self.selection = null;
        self.arena.deinit();
        self.arena = job.arena;
        job.taken = true;
        self.dirs = job.dirs;
        self.entries = job.entries;
        // A re-read leaves the page being read where it is.
        if (!self.opened) self.message("");
        // Something may have been typed to search for while the list was read.
        if (std.mem.trim(u8, std.mem.span(self.search.as(gtk.Editable).getText()), " ").len > 0) onSearch(self.search, self) else self.showGroups();
        if (self.opened) return;
        self.opened = true;
        self.openOperands();
    }

    fn selectRow(self: *Help, i: usize) void {
        if (i < self.entries.len) self.openEntry(i);
    }

    /// Operands: `NAME`, `SECTION NAME` or a file path, as man(1) takes them.
    fn openOperands(self: *Help) void {
        var args = common.runapp.args;
        // `--` ends the options; what follows is a name even if it starts with a dash.
        if (args.len > 0 and std.mem.eql(u8, std.mem.span(args[0]), "--")) args = args[1..];
        if (args.len == 0) {
            if (self.entries.len > 0) self.selectRow(0);
            return;
        }
        const first = std.mem.span(args[0]);
        // As man(1): only something with a slash in it is a file. A file in the
        // working folder must not stand in for a page of the same name.
        if (std.mem.indexOfScalar(u8, first, '/') != null) {
            const base = std.fs.path.basename(first);
            self.setWindowTitle(base);
            self.setTabName(base);
            self.show(first);
            return;
        }
        const name = if (args.len > 1) std.mem.span(args[1]) else first;
        const section: ?[]const u8 = if (args.len > 1) first else null;
        for (self.entries, 0..) |e, i| {
            if (!std.mem.eql(u8, e.name, name)) continue;
            if (section) |s| if (!std.mem.startsWith(u8, e.section, s)) continue;
            self.selectRow(i);
            return;
        }
        self.message("No help found for that name.");
    }

    /// The window's title for `what` (GTK keeps a copy).
    fn setWindowTitle(self: *Help, what: []const u8) void {
        var buf: [320]u8 = undefined;
        const shown = what[0..utf8Prefix(what, 240)];
        self.window.as(gtk.Window).setTitle(std.fmt.bufPrintSentinel(&buf, "{s} - Help", .{shown}, 0) catch "Help");
    }

    fn setTabName(self: *Help, what: []const u8) void {
        var buf: [256]u8 = undefined;
        self.setTabTitle(std.fmt.bufPrintSentinel(&buf, "{s}", .{what[0..utf8Prefix(what, 240)]}, 0) catch "Help");
    }

    fn message(self: *Help, text: [:0]const u8) void {
        const view = self.currentView();
        self.forgetLoading(view);
        view.getBuffer().setText(text, @intCast(text.len));
    }

    fn pageOf(self: *Help, view: *gtk.TextView) ?*Page {
        for (self.pages.items) |*page| if (page.view == view) return page;
        return null;
    }

    /// Whatever the tab was waiting for is no longer wanted in it.
    fn forgetLoading(self: *Help, view: *gtk.TextView) void {
        const page = self.pageOf(view) orelse return;
        if (page.loading) |job| job.job.abandoned = true;
        page.loading = null;
    }

    /// Pages being read and laid out at the same time, at most: a key held down over big pages must not start
    /// a job for each one passed.
    const max_page_jobs = 4;

    fn show(self: *Help, path: []const u8) void {
        const view = self.currentView();
        self.forgetLoading(view);
        if (self.page_jobs.items.len >= max_page_jobs) {
            view.getBuffer().setText(common.tr("Still loading other pages. Choose this page again in a moment."), -1);
            return;
        }
        const job = work.PageJob.create(self, view, onPageLoaded, path, self.dirs) catch return;
        self.page_jobs.append(self.allocator, job) catch return job.destroy();
        _ = view.as(gobject.Object).ref();
        if (self.pageOf(view)) |page| page.loading = job;
        if (job.job.start(quick_ms) == .running) {
            job.quick = false;
            view.getBuffer().setText("Loading\u{2026}", -1);
        }
    }

    fn onPageLoaded(base: *common.background.Job) void {
        const job: *work.PageJob = @fieldParentPtr("job", base);
        defer job.destroy();
        const self: *Help = @ptrCast(@alignCast(job.owner));
        const view: *gtk.TextView = @ptrCast(@alignCast(job.view));
        defer view.as(gobject.Object).unref();
        for (self.page_jobs.items, 0..) |other, i| if (other == job) {
            _ = self.page_jobs.swapRemove(i);
            break;
        };
        if (base.abandoned) return;
        // The tab may have closed, or asked for another page since.
        const page = self.pageOf(view) orelse return;
        if (page.loading != job) return;
        page.loading = null;
        self.showLoaded(view, job);
    }

    fn showLoaded(self: *Help, view: *gtk.TextView, job: *work.PageJob) void {
        const buffer = view.getBuffer();
        const rendered = job.result catch |err| {
            std.log.warn("cannot show {s}: {s}", .{ job.path, @errorName(err) });
            const why: [:0]const u8 = switch (err) {
                error.PageTooLarge => common.tr("it is too large (over 2 MB as a file or 8 MB expanded)"),
                error.FileNotFound => common.tr("the file is gone"),
                error.AccessDenied => common.tr("it cannot be read (no permission)"),
                error.BadCompression => common.tr("it is damaged or compressed in a way that is not supported"),
                error.OutOfMemory => common.tr("there is not enough memory"),
                else => common.tr("it could not be read (not a regular file, or a read error)"),
            };
            var buf: [512:0]u8 = undefined;
            const shown = displayable(self.allocator, job.path) catch return;
            defer self.allocator.free(shown);
            const text = std.fmt.bufPrintSentinel(&buf, "{s} {s}: {s}.", .{ common.tr("Cannot show"), shown[0..utf8Prefix(shown, 300)], why }, 0) catch common.tr("Cannot show this page.");
            return buffer.setText(text, @intCast(text.len));
        };
        const text = displayable(self.allocator, rendered.text) catch return;
        defer self.allocator.free(text);
        buffer.setText(text, @intCast(text.len));
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        for (rendered.spans) |s| {
            buffer.getIterAtOffset(&start, @intCast(s.start));
            buffer.getIterAtOffset(&end, @intCast(s.end));
            buffer.applyTagByName(@tagName(s.style), &start, &end);
        }
        // Back to the top of the new page.
        buffer.getStartIter(&start);
        _ = view.scrollToIter(&start, 0, 0, 0, 0);
        if (self.find.visible() and self.currentView() == view) self.findRefresh(view, false);
    }

    /// Typing lists the matches without groups; an empty box shows the groups again.
    fn onSearch(entry: *gtk.SearchEntry, self: *Help) callconv(.c) void {
        const query = std.mem.trim(u8, std.mem.span(entry.as(gtk.Editable).getText()), " ");
        if (query.len == 0) return self.showGroups();
        const hits = index.filter(self.allocator, self.entries, query) catch return;
        defer self.allocator.free(hits);
        self.setRoot(self.stringList(.entry, hits));
    }

    /// Enter in the search box opens the first match.
    fn onActivate(entry: *gtk.SearchEntry, self: *Help) callconv(.c) void {
        const query = std.mem.span(entry.as(gtk.Editable).getText());
        const hits = index.filter(self.allocator, self.entries, query) catch return;
        defer self.allocator.free(hits);
        if (hits.len > 0) self.selectRow(hits[0]);
    }
};

/// `text` as GTK takes it: valid UTF-8 with no zero bytes. GtkTextBuffer
/// refuses anything else, and the page would be blank.
fn displayable(a: std.mem.Allocator, text: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (len > 0 and i + len <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..len]) and text[i] != 0) {
            try out.appendSlice(a, text[i..][0..len]);
            i += len;
        } else {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
        }
    }
    return out.toOwnedSliceSentinel(a, 0);
}

/// Where to start in `text` so that at most `max` bytes are left, not inside a character.
fn utf8Tail(text: []const u8, max: usize) usize {
    if (text.len <= max) return 0;
    var i = text.len - max;
    while (i < text.len and text[i] & 0xC0 == 0x80) i += 1;
    return i;
}

/// How much of `text` to keep within `max` bytes without cutting a character.
fn utf8Prefix(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return end;
}

test "any file's bytes can be shown" {
    const a = std.testing.allocator;
    const got = try displayable(a, "caf\xe9 \x00 caf\xc3\xa9 \xed\xa0\x80 end\xc3");
    defer a.free(got);
    try std.testing.expectEqualStrings("caf\u{FFFD} \u{FFFD} café \u{FFFD}\u{FFFD}\u{FFFD} end\u{FFFD}", got);
    try std.testing.expectEqual(@as(usize, 3), utf8Prefix("caf\xc3\xa9", 4));
}

const dkman = @import("dkman");

/// DKDE's documents: $DKDE_HELP_DIR (used from the source tree), otherwise
/// share/dkde/help in the first data directory that has it.
fn helpDir(allocator: std.mem.Allocator) ?[]const u8 {
    if (glib.getenv("DKDE_HELP_DIR")) |d| return std.mem.span(d);
    const found = common.paths.systemDataFile(allocator, "help") catch return null;
    return if (found) |f| f else null;
}

const KeyHandler = fn (*gtk.Widget, ?*glib.Variant, *Help) callconv(.c) c_int;

/// `handler` is the function itself, so that `&handler` is its address. (Taken
/// as `anytype` and handed a pointer, GTK was given the address of that pointer
/// and jumped into it: Ctrl+T and Ctrl+W ended the program.)
fn addShortcut(keys: *gtk.ShortcutController, comptime accel: [:0]const u8, comptime handler: KeyHandler, help: *Help) void {
    const trigger = gtk.ShortcutTrigger.parseString(accel) orelse return;
    const action = gtk.CallbackAction.new(@ptrCast(&handler), help, null);
    keys.addShortcut(gtk.Shortcut.new(trigger, action.as(gtk.ShortcutAction)));
}

fn addTags(table: *gtk.TextTagTable) void {
    // Margins in pixels from the window's edge (the view's own is 20, where headings stay). First, so that
    // the deeper margins of code, quotes and tables win over it.
    addTag(table, "body", .{.{ "left-margin", @as(c_int, 70) }});
    addTag(table, "h1", .{ .{ "weight", @as(c_int, 700) }, .{ "scale", @as(f64, 1.6) }, .{ "pixels-below-lines", @as(c_int, 6) } });
    addTag(table, "h2", .{ .{ "weight", @as(c_int, 700) }, .{ "scale", @as(f64, 1.35) } });
    addTag(table, "h3", .{ .{ "weight", @as(c_int, 700) }, .{ "scale", @as(f64, 1.15) } });
    addTag(table, "bold", .{.{ "weight", @as(c_int, 700) }});
    addTag(table, "italic", .{.{ "style", pango.Style.italic }});
    addTag(table, "code", .{.{ "family", @as([*:0]const u8, "monospace") }});
    addTag(table, "code_block", .{ .{ "family", @as([*:0]const u8, "monospace") }, .{ "left-margin", @as(c_int, 90) } });
    // Mid-tones, legible on a light and on a dark theme.
    addTag(table, "syn_keyword", .{ .{ "foreground", @as([*:0]const u8, "#b25cc2") }, .{ "weight", @as(c_int, 600) } });
    addTag(table, "syn_string", .{.{ "foreground", @as([*:0]const u8, "#3f9a5a") }});
    addTag(table, "syn_comment", .{ .{ "foreground", @as([*:0]const u8, "#7f8a96") }, .{ "style", pango.Style.italic } });
    addTag(table, "syn_number", .{.{ "foreground", @as([*:0]const u8, "#d08235") }});
    addTag(table, "quote", .{.{ "left-margin", @as(c_int, 110) }});
    addTag(table, "link", .{ .{ "foreground", @as([*:0]const u8, "#2a6ebb") }, .{ "underline", pango.Underline.single } });
    addTag(table, "strike", .{.{ "strikethrough", true }});
    addTag(table, "term", .{.{ "weight", @as(c_int, 700) }});
    // Columns line up only in a fixed-width font.
    // Not wrapped either: a wide table scrolls sideways instead.
    addTag(table, "table", .{ .{ "family", @as([*:0]const u8, "monospace") }, .{ "left-margin", @as(c_int, 70) }, .{ "wrap-mode", gtk.WrapMode.none } });
    // Created last: a later tag wins where tags overlap, and a match shows over every colour.
    addTag(table, "find", .{ .{ "background", @as([*:0]const u8, "#f2d95a") }, .{ "foreground", @as([*:0]const u8, "#1c1c1c") } });
    addTag(table, "find_current", .{ .{ "background", @as([*:0]const u8, "#ff9d3a") }, .{ "foreground", @as([*:0]const u8, "#000000") } });
}

/// Turns the code colours on or off without forgetting what they are.
fn setColours(table: *gtk.TextTagTable, on: bool) void {
    for ([_][*:0]const u8{ "syn_keyword", "syn_string", "syn_comment", "syn_number" }) |name| {
        const tag = table.lookup(name) orelse continue;
        for ([_][*:0]const u8{ "foreground-set", "weight-set", "style-set" }) |prop| {
            var v = gobject.ext.Value.newFrom(on and hasStyle(name, prop));
            defer v.unset();
            tag.as(gobject.Object).setProperty(prop, &v);
        }
    }
}

/// Which of the three each colour tag sets (see addTags).
fn hasStyle(name: [*:0]const u8, prop: [*:0]const u8) bool {
    const n = std.mem.span(name);
    const p = std.mem.span(prop);
    if (std.mem.eql(u8, p, "weight-set")) return std.mem.eql(u8, n, "syn_keyword");
    if (std.mem.eql(u8, p, "style-set")) return std.mem.eql(u8, n, "syn_comment");
    return true;
}

fn addTag(table: *gtk.TextTagTable, comptime name: [:0]const u8, props: anytype) void {
    const tag = gtk.TextTag.new(name);
    inline for (props) |p| {
        var v = gobject.ext.Value.newFrom(p[1]);
        defer v.unset();
        tag.as(gobject.Object).setProperty(p[0], &v);
    }
    _ = table.add(tag);
    tag.as(gobject.Object).unref();
}

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-help",
        .summary = "Help viewer for DKDE documents and manual pages",
        .usage = "[[SECTION] NAME | FILE]",
        .options =
        \\Operands:
        \\  NAME          open the first manual page called NAME
        \\  SECTION NAME  open NAME in that section (prefix: 3 finds 3p)
        \\  FILE          open a file; it must contain a slash (./page.1)
        \\  (none)        open the first page of the list
        \\
        \\Window: search box (names only), four ways to arrange the list,
        \\tabs (Ctrl+T new, Ctrl+W close; double-click opens in a new tab).
        \\Folders: your own folders of manual pages, .md, .txt and .rst
        \\files, kept in ~/.config/dkde/help.toml.
        \\Reads Markdown, man(7) and mdoc(7), also gzip-compressed.
        \\
        \\Environment:
        \\  MANPATH         manual folders (default /usr/share/man ...)
        \\  DKDE_HELP_DIR   folder with DKDE's own .md pages
        \\
        \\Examples:
        \\  dkde-help dkde-calc        dkde-help 5 passwd
        \\  dkde-help ./mytool.1.gz
        \\
        \\Exit: 0 ok, 2 unknown option. Manual: man dkde-help
        ,
    });
    try common.runapp.run("org.dkde.help", Help, init);
}

test {
    _ = @import("work.zig");
    _ = @import("render.zig");
    _ = @import("highlight.zig");
    _ = @import("find.zig");
    _ = @import("index.zig");
}
