// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-store, shown as "Software": find, install and remove apps. The sources are providers (backend.zig):
//! apk is the default, Flatpak comes next (docs/appstore.md); a port to another system adds its own to
//! `providers`. Each provider whose tool is installed is read, one command after another, off the main
//! thread; Install and Remove run the provider's command as root (the password dialog and the reason a
//! command failed are the ones the other dkde tools use).
//!
//! `~/.config/dkde/store.toml` can name repositories, for a system whose own list is not the one to use:
//!     [apk]
//!     repositories = ["http://host:8080/x86_64/Packages.adb"]
//! `DKDE_STORE_SELECT=id` and `DKDE_STORE_ACTION=1` select an app and press its button (for tests).
//! `DKDE_STORE_OUTPUT=1` starts maximized with the output shown (for tests).
//! `DKDE_STORE_SEARCH=text` starts with that typed in the search box (for tests).
//! `DKDE_STORE_SAMPLE=1` shows a made-up list (to look at the window without any package tool).

const std = @import("std");
const cli = @import("cli");
const common = @import("common");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gtk = @import("gtk4");

const backend = @import("backend.zig");
const apk = @import("apk.zig");
const flatpak = @import("flatpak.zig");
const log = std.log.scoped(.store);

/// Every source this program knows. A provider whose tool is missing is skipped at run time.
const providers = [_]*const backend.Provider{ &apk.provider, &flatpak.provider };

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

const Store = struct {
    allocator: std.mem.Allocator,
    window: *gtk.ApplicationWindow,
    /// The app the Remove question is about: its source and its id (owned).
    remove_source: backend.Source = undefined,
    remove_id: []u8 = &.{},
    /// The list on show; it lives in `builder`.
    apps: []const backend.App = &.{},
    builder: backend.Builder,
    guard: *common.proc.Guard(Store),
    job: ?*Job = null,
    /// An install or removal is running (its button is off meanwhile).
    busy: bool = false,
    /// The window is gone; a command that was still running only frees what is left.
    closed: bool = false,
    /// A change that runs without root, waiting for its answer.
    plain: ?*Changing = null,
    /// Update all: the next provider to look at (providers.len: not running).
    upgrade_from: usize = providers.len,
    selected: ?usize = null,
    everything: *gtk.CheckButton,
    sidebar: *gtk.ListBox,
    search: *gtk.SearchEntry,
    list: *gtk.ListBox,
    detail: *gtk.Box,
    status: *gtk.Label,
    /// The strip along the bottom while something is being installed or removed.
    activity: *gtk.Box,
    activity_label: *gtk.Label,
    activity_bar: *gtk.ProgressBar,
    pulse: c_uint = 0,
    /// What the commands did: each command line, what it printed, why it failed. Shown by the Output button.
    log_view: *gtk.TextView,
    log_scroll: *gtk.ScrolledWindow,
    log_scratch: std.ArrayList(u8) = .empty,
    hooks_done: bool = false,
    appstream_tried: bool = false,
    filter: backend.Filter = .{},
    /// Shown after the count when the last load had trouble.
    problem_text: [:0]const u8 = "",
    problem_store: [400]u8 = undefined,
    /// The search words, owned here (GTK's own text is only valid until the next edit).
    query_store: [256]u8 = undefined,
    gate: backend.LoadGate = .{},
    /// Indices into `apps` for the rows of `list`.
    shown: []usize = &.{},
    /// The sidebar's rows, in order, as views.
    views: [views_len]backend.View = undefined,

    const views_len = @typeInfo(backend.Category).@"enum".field_names.len + 2;

    pub fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*Store {
        const self = try allocator.create(Store);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = gtk.ApplicationWindow.new(app),
            .builder = backend.Builder.init(allocator),
            .guard = undefined,
            .everything = gtk.CheckButton.newWithLabel(common.tr("Show everything (libraries and tools too)")),
            .sidebar = gtk.ListBox.new(),
            .search = gtk.SearchEntry.new(),
            .list = gtk.ListBox.new(),
            .detail = gtk.Box.new(.vertical, 8),
            .status = gtk.Label.new(""),
            .activity = gtk.Box.new(.horizontal, 10),
            .activity_label = gtk.Label.new(""),
            .activity_bar = gtk.ProgressBar.new(),
            .log_view = gtk.TextView.new(),
            .log_scroll = gtk.ScrolledWindow.new(),
        };
        self.guard = common.proc.Guard(Store).create(self);
        const window = self.window.as(gtk.Window);
        window.setTitle(common.tr("Software"));
        window.setDefaultSize(1000, 640);
        _ = gtk.Widget.signals.destroy.connect(self.window, *Store, &onDestroy, self, .{});

        // Sidebar: the categories, then Installed and Updates.
        var n: usize = 0;
        for (std.enums.values(backend.Category)) |c| {
            self.addView(&n, .{ .category = c }, c.label());
        }
        self.addView(&n, .installed, "Installed");
        self.addView(&n, .updates, "Updates");
        self.sidebar.as(gtk.Widget).addCssClass("navigation-sidebar");
        _ = gtk.ListBox.signals.row_selected.connect(self.sidebar, *Store, &onView, self, .{});
        const side_scroll = gtk.ScrolledWindow.new();
        side_scroll.setChild(self.sidebar.as(gtk.Widget));
        side_scroll.setPolicy(.never, .automatic);
        side_scroll.as(gtk.Widget).setSizeRequest(172, -1);
        side_scroll.as(gtk.Widget).addCssClass("dkde-sidebar");

        // The middle: search above the list.
        self.search.as(gtk.Widget).setMarginTop(8);
        self.search.as(gtk.Widget).setMarginBottom(8);
        self.search.as(gtk.Widget).setMarginStart(8);
        self.search.as(gtk.Widget).setMarginEnd(8);
        _ = gtk.SearchEntry.signals.search_changed.connect(self.search, *Store, &onSearch, self, .{});
        // For tests without a keyboard: DKDE_STORE_SEARCH=text starts with that in the search box.
        if (glib.getenv("DKDE_STORE_SEARCH")) |text| self.search.as(gtk.Editable).setText(text);
        const list_scroll = gtk.ScrolledWindow.new();
        list_scroll.setChild(self.list.as(gtk.Widget));
        list_scroll.as(gtk.Widget).setVexpand(1);
        _ = gtk.ListBox.signals.row_selected.connect(self.list, *Store, &onApp, self, .{});
        self.status.as(gtk.Widget).addCssClass("dim-label");
        self.status.setEllipsize(.end);
        self.list.as(gtk.Widget).addCssClass("dkde-app-list");
        const middle = gtk.Box.new(.vertical, 0);
        middle.append(self.search.as(gtk.Widget));
        middle.append(list_scroll.as(gtk.Widget));
        middle.append(self.status.as(gtk.Widget));
        middle.as(gtk.Widget).setSizeRequest(320, -1);

        // The right: the chosen app.
        self.detail.as(gtk.Widget).setMarginTop(20);
        self.detail.as(gtk.Widget).setMarginBottom(20);
        self.detail.as(gtk.Widget).setMarginStart(24);
        self.detail.as(gtk.Widget).setMarginEnd(24);
        self.detail.as(gtk.Widget).setHexpand(1);

        const inner = gtk.Paned.new(.horizontal);
        inner.setStartChild(middle.as(gtk.Widget));
        const detail_scroll = gtk.ScrolledWindow.new();
        detail_scroll.setPolicy(.never, .automatic);
        // A scroll bar that stays in view: without it nothing says there is more below.
        detail_scroll.setOverlayScrolling(0);
        detail_scroll.setChild(self.detail.as(gtk.Widget));
        detail_scroll.as(gtk.Widget).addCssClass("dkde-content");
        detail_scroll.as(gtk.Widget).setHexpand(1);
        inner.setEndChild(detail_scroll.as(gtk.Widget));
        inner.setResizeStartChild(0);
        const outer = gtk.Paned.new(.horizontal);
        outer.setStartChild(side_scroll.as(gtk.Widget));
        outer.setEndChild(inner.as(gtk.Widget));
        outer.setResizeStartChild(0);
        outer.as(gtk.Widget).setVexpand(1);
        // Under everything: the output of the commands, shown with the Output button.
        self.log_view.setEditable(0);
        self.log_view.setCursorVisible(0);
        self.log_view.setMonospace(1);
        self.log_view.setWrapMode(.word_char);
        self.log_scroll.setChild(self.log_view.as(gtk.Widget));
        self.log_scroll.as(gtk.Widget).setSizeRequest(-1, 170);
        self.log_scroll.as(gtk.Widget).setVisible(0);
        const whole = gtk.Box.new(.vertical, 0);
        whole.append(outer.as(gtk.Widget));
        self.activity.as(gtk.Widget).addCssClass("dkde-statusbar");
        self.activity_label.setEllipsize(.end);
        self.activity_label.setXalign(0);
        self.activity_bar.as(gtk.Widget).setHexpand(1);
        self.activity_bar.as(gtk.Widget).setValign(.center);
        self.activity.append(self.activity_label.as(gtk.Widget));
        self.activity.append(self.activity_bar.as(gtk.Widget));
        self.activity.as(gtk.Widget).setVisible(0);
        whole.append(self.activity.as(gtk.Widget));
        whole.append(self.log_scroll.as(gtk.Widget));
        window.setChild(whole.as(gtk.Widget));

        _ = gtk.CheckButton.signals.toggled.connect(self.everything, *Store, &onEverything, self, .{});
        self.everything.as(gtk.Widget).setMarginStart(10);
        self.everything.as(gtk.Widget).setMarginBottom(6);
        const output = gtk.ToggleButton.newWithLabel(common.tr("Output"));
        output.as(gtk.Widget).setTooltipText(common.tr("Show what the package commands printed"));
        output.as(gtk.Widget).setMarginEnd(8);
        output.as(gtk.Widget).setMarginBottom(6);
        _ = gtk.ToggleButton.signals.toggled.connect(output, *Store, &onOutput, self, .{});
        if (glib.getenv("DKDE_STORE_OUTPUT") != null) {
            output.setActive(1);
            window.maximize();
        }
        self.everything.as(gtk.Widget).setHexpand(1);
        const bottom = gtk.Box.new(.horizontal, 0);
        bottom.append(self.everything.as(gtk.Widget));
        bottom.append(output.as(gtk.Widget));
        middle.append(bottom.as(gtk.Widget));

        self.sidebar.selectRow(self.sidebar.getRowAtIndex(0));
        self.showNothing();
        self.startLoad();
        return self;
    }

    pub fn present(self: *Store) void {
        self.window.as(gtk.Window).present();
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *Store) callconv(.c) void {
        self.showActivity(null);
        self.closed = true;
        self.guard.kill();
        // An install may still be running with its callback pointing here: free once none waits.
        common.elevate.whenIdle(freeStore, self);
    }

    fn freeStore(data: *anyopaque) void {
        const self: *Store = @ptrCast(@alignCast(data));
        if (self.job) |j| j.deinit(self.allocator);
        if (self.plain) |c| {
            self.allocator.free(c.name);
            self.allocator.free(c.id);
            self.allocator.destroy(c);
        }
        self.log_scratch.deinit(self.allocator);
        self.allocator.free(self.remove_id);
        self.builder.deinit();
        self.allocator.free(self.shown);
        self.allocator.destroy(self);
    }

    // ---- loading the list ---------------------------------------------------------------------------

    /// One reading of every provider's packages: the commands run one after another, each parsed into `builder`.
    const Job = struct {
        arena: std.heap.ArenaAllocator,
        builder: backend.Builder,
        provider: usize = 0,
        steps: ?[]const backend.Step = null,
        step: usize = 0,
        used_a_provider: bool = false,
        problem: [300]u8 = undefined,
        problem_len: usize = 0,

        fn deinit(self: *Job, gpa: std.mem.Allocator) void {
            self.builder.deinit();
            self.arena.deinit();
            gpa.destroy(self);
        }

        fn note(self: *Job, text: []const u8) void {
            if (self.problem_len > 0) return;
            const n = @min(text.len, self.problem.len);
            @memcpy(self.problem[0..n], text[0..n]);
            self.problem_len = n;
        }
    };

    /// The repositories the user named for `provider` in store.toml (none: the system's own).
    fn repositoriesFor(a: std.mem.Allocator, provider: [:0]const u8) []const []const u8 {
        var cfg = common.Config.load(a, "store.toml") catch return &.{};
        defer cfg.deinit();
        const maybe = cfg.getStringList(a, provider, "repositories") catch return &.{};
        const list = maybe orelse return &.{};
        return @ptrCast(list);
    }

    fn startLoad(self: *Store) void {
        // A change made while a read runs must not be lost to that older read: ask again when it ends.
        if (!self.gate.request()) return;
        if (glib.getenv("DKDE_STORE_SAMPLE") != null) {
            var sample = backend.Builder.init(self.allocator);
            for (backend.sample) |a| sample.add(a);
            self.useList(&sample, "");
            _ = self.gate.finished();
            return;
        }
        const job = self.allocator.create(Job) catch {
            _ = self.gate.finished();
            return;
        };
        job.* = .{ .arena = .init(self.allocator), .builder = backend.Builder.init(self.allocator) };
        self.job = job;
        self.status.setText(common.tr("Reading the package lists…"));
        self.nextStep();
    }

    fn nextStep(self: *Store) void {
        const job = self.job orelse return;
        const a = job.arena.allocator();
        while (job.provider < providers.len) {
            const p = providers[job.provider];
            if (job.steps == null) {
                if (!p.available()) {
                    job.provider += 1;
                    continue;
                }
                job.used_a_provider = true;
                job.steps = p.steps(a, repositoriesFor(a, p.name)) catch {
                    job.provider += 1;
                    continue;
                };
                job.step = 0;
            }
            if (job.step < job.steps.?.len) {
                self.logCommand(job.steps.?[job.step].argv);
                common.proc.run(Store, self.guard, job.steps.?[job.step].argv, onStep);
                return;
            }
            p.finish(&job.builder);
            job.provider += 1;
            job.steps = null;
        }
        self.finishLoad();
    }

    fn onStep(self: *Store, ok: bool, out: []const u8) void {
        const job = self.job orelse return;
        const step = job.steps.?[job.step];
        var note_buf: [200]u8 = undefined;
        if (ok) {
            self.logText(std.fmt.bufPrint(&note_buf, "  ({d} bytes read)", .{out.len}) catch "");
        } else {
            self.logText(std.fmt.bufPrint(&note_buf, "  failed{s}: {s}", .{ if (step.optional) " (optional)" else "", common.proc.lastError() }) catch "  failed");
        }
        if (ok) step.parse(&job.builder, out) else if (!step.optional) job.note(common.proc.lastError());
        job.step += 1;
        self.nextStep();
    }

    fn finishLoad(self: *Store) void {
        const job = self.job orelse return;
        self.job = null;
        const repeat = self.gate.finished();
        var text: [:0]const u8 = "";
        var buf: [400]u8 = undefined;
        if (!job.used_a_provider) {
            text = common.tr("No package manager found. Software needs apk (or another source added to it).");
        } else if (job.problem_len > 0) {
            text = std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ common.tr("Could not read the whole list"), job.problem[0..job.problem_len] }, 0) catch "";
        }
        self.useList(&job.builder, text);
        job.builder = backend.Builder.init(self.allocator); // moved out: nothing left in the job's
        const used_flatpak = job.used_a_provider and flatpak.provider.available();
        job.deinit(self.allocator);
        if (repeat) return self.startLoad();
        if (used_flatpak) self.fetchAppstream();
    }

    /// Once per run: Flatpak's descriptions and icons come from appstream data that nothing has downloaded yet
    /// on a fresh system. Fetch it (flatpak asks polkit if it needs to), then read the lists again.
    fn fetchAppstream(self: *Store) void {
        if (self.appstream_tried or flatpak.hasAppstream()) return;
        self.appstream_tried = true;
        self.status.setText(common.tr("Fetching app descriptions and icons from Flathub…"));
        self.logCommand(&.{ "flatpak", "update", "--appstream" });
        common.proc.run(Store, self.guard, &.{ "flatpak", "update", "--appstream" }, onAppstream);
    }

    fn onAppstream(self: *Store, ok: bool, out: []const u8) void {
        self.logText(out);
        if (!ok) {
            self.logText(common.proc.lastError());
            self.refill(); // puts the count back in the status line
            return;
        }
        self.startLoad();
    }

    /// Puts the list `next` in the window (taking what it owns) and shows `problem` after the count.
    fn useList(self: *Store, next: *backend.Builder, problem: [:0]const u8) void {
        // The app being looked at stays chosen when the lists are read again (as after installing it).
        var kept_buf: [256]u8 = undefined;
        var kept: ?struct { source: backend.Source, id: []const u8 } = null;
        if (self.selected) |i| if (i < self.apps.len and self.apps[i].id.len <= kept_buf.len) {
            @memcpy(kept_buf[0..self.apps[i].id.len], self.apps[i].id);
            kept = .{ .source = self.apps[i].source, .id = kept_buf[0..self.apps[i].id.len] };
        };
        self.selected = null;
        self.builder.deinit();
        self.builder = next.*;
        self.apps = self.builder.apps.items;
        self.problem_text = backend.copyZ(&self.problem_store, problem);
        defer self.testHooks();
        var per_source = std.mem.zeroes([8]usize);
        var shown: usize = 0;
        for (self.apps) |a| {
            per_source[@intFromEnum(a.source)] += 1;
            if (a.is_app) shown += 1;
        }
        for (providers) |p| log.debug("{s}: {d} packages", .{ p.name, per_source[@intFromEnum(p.source)] });
        log.debug("{d} listed as apps of {d}", .{ shown, self.apps.len });
        self.refill();
        if (kept) |k| self.choose(k.source, k.id);
    }

    fn indexOf(self: *const Store, source: backend.Source, id: []const u8) ?usize {
        for (self.apps, 0..) |a, i| if (a.source == source and std.mem.eql(u8, a.id, id)) return i;
        return null;
    }

    /// Shows the app's page again, and marks its row when the view lists it.
    fn choose(self: *Store, source: backend.Source, id: []const u8) void {
        const index = self.indexOf(source, id) orelse return;
        for (self.shown, 0..) |i, row| if (i == index) {
            return self.list.selectRow(self.list.getRowAtIndex(@intCast(row)));
        };
        self.selected = index;
        self.showApp(index);
    }

    /// For tests without a mouse: DKDE_STORE_SELECT=id selects the first listed app whose id contains it, and
    /// DKDE_STORE_ACTION=1 then presses its Install/Remove button. Once, after the first list.
    fn testHooks(self: *Store) void {
        if (self.hooks_done) return;
        self.hooks_done = true;
        const want = glib.getenv("DKDE_STORE_SELECT") orelse return;
        const needle = std.mem.span(want);
        for (self.shown, 0..) |i, row_index| {
            if (std.mem.indexOf(u8, self.apps[i].id, needle) == null) continue;
            self.list.selectRow(self.list.getRowAtIndex(@intCast(row_index)));
            if (glib.getenv("DKDE_STORE_ACTION") != null) self.onActionIndex(i);
            return;
        }
        log.warn("DKDE_STORE_SELECT: nothing listed matches {s}", .{needle});
    }

    fn addView(self: *Store, n: *usize, view: backend.View, text: [:0]const u8) void {
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.as(gtk.Widget).setMarginTop(6);
        label.as(gtk.Widget).setMarginBottom(6);
        label.as(gtk.Widget).setMarginStart(8);
        self.sidebar.append(label.as(gtk.Widget));
        self.views[n.*] = view;
        n.* += 1;
    }

    fn onView(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Store) callconv(.c) void {
        const r = row orelse return;
        const i: usize = @intCast(r.getIndex());
        if (i >= views_len) return;
        self.filter.view = self.views[i];
        self.refill();
    }

    fn onOutput(button: *gtk.ToggleButton, self: *Store) callconv(.c) void {
        self.log_scroll.as(gtk.Widget).setVisible(button.getActive());
    }

    /// Adds `text` (and a newline) to the output; long output keeps its first and last parts.
    fn logText(self: *Store, text: []const u8) void {
        if (self.closed) return;
        const buffer = self.log_view.getBuffer();
        const keep = 12000;
        var it: gtk.TextIter = undefined;
        if (text.len > 2 * keep) {
            buffer.getEndIter(&it);
            buffer.insert(&it, @ptrCast(self.logZ(text[0..keep])), -1);
            buffer.getEndIter(&it);
            buffer.insert(&it, "\n… (output shortened) …\n", -1);
            buffer.getEndIter(&it);
            buffer.insert(&it, @ptrCast(self.logZ(text[text.len - keep ..])), -1);
        } else {
            buffer.getEndIter(&it);
            buffer.insert(&it, @ptrCast(self.logZ(text)), -1);
        }
        buffer.getEndIter(&it);
        buffer.insert(&it, "\n", -1);
        buffer.getEndIter(&it);
        const mark = buffer.createMark(null, &it, 0);
        self.log_view.scrollToMark(mark, 0, 0, 0, 0);
        buffer.deleteMark(mark);
    }

    /// `text` as a C string in a scratch buffer owned by the store (valid until the next call).
    fn logZ(self: *Store, text: []const u8) [*:0]const u8 {
        self.log_scratch.clearRetainingCapacity();
        // GTK needs valid UTF-8: replace what is not.
        if (!std.unicode.utf8ValidateSlice(text)) {
            for (text) |c| self.log_scratch.append(self.allocator, if (c < 0x80) c else '?') catch break;
            self.log_scratch.append(self.allocator, 0) catch {};
            return @ptrCast(self.log_scratch.items.ptr);
        }
        self.log_scratch.appendSlice(self.allocator, text) catch {};
        self.log_scratch.append(self.allocator, 0) catch {};
        return @ptrCast(self.log_scratch.items.ptr);
    }

    fn logCommand(self: *Store, argv: []const []const u8) void {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        line.appendSlice(self.allocator, "$") catch return;
        for (argv) |word| {
            line.append(self.allocator, ' ') catch return;
            line.appendSlice(self.allocator, word) catch return;
        }
        self.logText(line.items);
    }

    fn onEverything(button: *gtk.CheckButton, self: *Store) callconv(.c) void {
        self.filter.everything = button.getActive() != 0;
        self.refill();
    }

    fn onSearch(entry: *gtk.SearchEntry, self: *Store) callconv(.c) void {
        self.filter.query = std.mem.trim(u8, backend.copyZ(&self.query_store, std.mem.span(entry.as(gtk.Editable).getText())), " ");
        self.refill();
    }

    /// Other icon themes to look in when the one in use has no icon by that name (Fluent has far fewer app
    /// icons than Papirus or Breeze). Made once; a theme that is not installed simply finds nothing.
    var fallback_themes: [3]?*gtk.IconTheme = .{ null, null, null };
    var fallback_made = false;
    const fallback_names = [_][:0]const u8{ "Papirus", "breeze", "hicolor" };

    fn fallbacks() []const ?*gtk.IconTheme {
        if (!fallback_made) {
            fallback_made = true;
            for (fallback_names, 0..) |n, i| {
                const theme = gtk.IconTheme.new();
                theme.setThemeName(n.ptr);
                fallback_themes[i] = theme;
            }
        }
        return &fallback_themes;
    }

    /// An image for `icon` (a theme icon name): from the theme in use, else from another installed theme,
    /// else a generic one.
    fn iconFor(app: backend.App, size: c_int) *gtk.Image {
        // A Flatpak app has an icon file in the remote's appstream data even before it is installed.
        if (app.source == .flatpak) {
            var path_buf: [400]u8 = undefined;
            if (flatpak.iconFile(&path_buf, app.id, size)) |path| {
                const image = gtk.Image.newFromFile(path.ptr);
                image.setPixelSize(size);
                return image;
            }
        }
        return iconNamed(app.icon, size);
    }

    fn iconNamed(icon: []const u8, size: c_int) *gtk.Image {
        var buf: [200]u8 = undefined;
        const fallback: [:0]const u8 = "application-x-executable";
        var name: [:0]const u8 = fallback;
        if (icon.len > 0) if (std.fmt.bufPrintSentinel(&buf, "{s}", .{icon}, 0)) |z| {
            if (gdk.Display.getDefault()) |d| {
                if (gtk.IconTheme.getForDisplay(d).hasIcon(z.ptr) != 0) {
                    name = z;
                } else for (fallbacks()) |maybe| {
                    const theme = maybe orelse continue;
                    if (theme.hasIcon(z.ptr) == 0) continue;
                    const paintable = theme.lookupIcon(z.ptr, null, size, 1, .none, .{});
                    const image = gtk.Image.newFromPaintable(paintable.as(gdk.Paintable));
                    image.setPixelSize(size);
                    return image;
                }
            }
        } else |_| {};
        const image = gtk.Image.newFromIconName(name.ptr);
        image.setPixelSize(size);
        return image;
    }

    fn refill(self: *Store) void {
        while (self.list.as(gtk.Widget).getFirstChild()) |child| self.list.remove(child);
        self.allocator.free(self.shown);
        self.shown = backend.select(self.allocator, self.apps, self.filter) catch &.{};
        for (self.shown) |i| {
            const a = self.apps[i];
            const outer = gtk.Box.new(.horizontal, 10);
            outer.as(gtk.Widget).setMarginTop(6);
            outer.as(gtk.Widget).setMarginBottom(6);
            outer.as(gtk.Widget).setMarginStart(10);
            outer.append(iconFor(a, 32).as(gtk.Widget));
            const row = gtk.Box.new(.vertical, 2);
            row.as(gtk.Widget).setHexpand(1);
            outer.append(row.as(gtk.Widget));
            var nb: [160]u8 = undefined;
            const title = backend.fitPrintZ(&nb, "{s}", .{a.name});
            const name = gtk.Label.new(title);
            name.setXalign(0);
            name.setEllipsize(.end);
            name.as(gtk.Widget).addCssClass("heading");
            var sb: [200]u8 = undefined;
            const sub = backend.fitPrintZ(&sb, "{s}", .{a.summary});
            const summary = gtk.Label.new(sub);
            summary.setXalign(0);
            summary.setEllipsize(.end);
            summary.as(gtk.Widget).addCssClass("dim-label");
            row.append(name.as(gtk.Widget));
            row.append(summary.as(gtk.Widget));
            var bb: [64]u8 = undefined;
            const badge = gtk.Label.new(if (a.installed) common.tr("Installed") else backend.fitPrintZ(&bb, "{s}", .{a.source.label()}));
            badge.as(gtk.Widget).addCssClass("dkde-badge");
            badge.as(gtk.Widget).setValign(.start);
            badge.as(gtk.Widget).setMarginEnd(6);
            outer.append(badge.as(gtk.Widget));
            self.list.append(outer.as(gtk.Widget));
        }
        var buf: [512]u8 = undefined;
        const text = if (self.job != null)
            common.tr("Reading the package lists…")
        else if (self.problem_text.len > 0)
            std.fmt.bufPrintSentinel(&buf, "{d} apps. {s}", .{ self.shown.len, self.problem_text }, 0) catch ""
        else
            std.fmt.bufPrintSentinel(&buf, "{d} apps", .{self.shown.len}, 0) catch "";
        self.status.setText(text);
        self.showNothing();
    }

    fn onApp(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Store) callconv(.c) void {
        const r = row orelse return self.showNothing();
        const i: usize = @intCast(r.getIndex());
        if (i >= self.shown.len) return;
        self.selected = self.shown[i];
        self.showApp(self.shown[i]);
    }

    fn clearDetail(self: *Store) void {
        while (self.detail.as(gtk.Widget).getFirstChild()) |child| self.detail.remove(child);
    }

    fn showNothing(self: *Store) void {
        self.clearDetail();
        const updates = backend.count(self.apps, .updates);
        if (self.filter.view == .updates and updates > 0) {
            var b: [96]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&b, "{s} ({d})", .{ common.tr("Update all"), updates }, 0) catch common.tr("Update all");
            const button = gtk.Button.newWithLabel(text);
            button.as(gtk.Widget).setHalign(.start);
            button.as(gtk.Widget).setMarginTop(12);
            button.as(gtk.Widget).setMarginStart(12);
            button.as(gtk.Widget).setSensitive(@intFromBool(!self.busy));
            _ = gtk.Button.signals.clicked.connect(button, *Store, &onUpdateAll, self, .{});
            self.detail.append(button.as(gtk.Widget));
        }
        self.showFeatured();
    }

    /// Well-known apps, offered when no app is chosen. Only those the sources have are shown.
    const featured = [_][]const u8{ "firefox", "thunderbird", "libreoffice", "gimp", "inkscape", "vlc", "blender", "kdenlive", "obs studio" };

    fn showFeatured(self: *Store) void {
        const grid = gtk.FlowBox.new();
        grid.setSelectionMode(.none);
        grid.setHomogeneous(1);
        grid.setMaxChildrenPerLine(3);
        grid.setMinChildrenPerLine(1);
        grid.setColumnSpacing(8);
        grid.setRowSpacing(8);
        var found: usize = 0;
        for (featured) |want| {
            const index = for (self.apps, 0..) |a, i| {
                if (a.is_app and (std.ascii.eqlIgnoreCase(a.name, want) or std.ascii.eqlIgnoreCase(a.id, want) or
                    (std.mem.eql(u8, want, "firefox") and std.ascii.eqlIgnoreCase(a.name, "Firefox Web Browser")))) break i;
            } else continue;
            const a = self.apps[index];
            const card = gtk.Box.new(.horizontal, 8);
            card.append(iconFor(a, 32).as(gtk.Widget));
            const words = gtk.Box.new(.vertical, 2);
            var nb: [160]u8 = undefined;
            const name = gtk.Label.new(backend.fitPrintZ(&nb, "{s}", .{a.name}));
            name.setXalign(0);
            name.setEllipsize(.end);
            name.as(gtk.Widget).addCssClass("heading");
            var sb: [200]u8 = undefined;
            const summary = gtk.Label.new(backend.fitPrintZ(&sb, "{s}", .{a.summary}));
            summary.setXalign(0);
            summary.setEllipsize(.end);
            summary.setMaxWidthChars(18);
            summary.as(gtk.Widget).addCssClass("dim-label");
            words.append(name.as(gtk.Widget));
            words.append(summary.as(gtk.Widget));
            card.append(words.as(gtk.Widget));
            const button = gtk.Button.new();
            button.setChild(card.as(gtk.Widget));
            button.as(gtk.Widget).addCssClass("dkde-card");
            // The app's place in the list, kept as the button's name.
            var ib: [24]u8 = undefined;
            button.as(gtk.Widget).setName(backend.fitPrintZ(&ib, "{d}", .{index}));
            _ = gtk.Button.signals.clicked.connect(button, *Store, &onFeatured, self, .{});
            grid.insert(button.as(gtk.Widget), -1);
            found += 1;
        }
        if (found == 0) {
            const hint = self.addLine(common.tr("Choose an app to see its details."), "dim-label");
            hint.as(gtk.Widget).setVexpand(1);
            hint.setXalign(0.5);
            return;
        }
        _ = self.addLine(common.tr("Featured apps"), "title-3");
        self.detail.append(grid.as(gtk.Widget));
    }

    fn onFeatured(button: *gtk.Button, self: *Store) callconv(.c) void {
        const index = std.fmt.parseInt(usize, std.mem.span(button.as(gtk.Widget).getName()), 10) catch return;
        if (index >= self.apps.len) return;
        self.list.unselectAll();
        self.selected = index;
        self.showApp(index);
    }

    fn addLine(self: *Store, text: [:0]const u8, class: ?[:0]const u8) *gtk.Label {
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.setWrap(1);
        label.setSelectable(1);
        if (class) |c| label.as(gtk.Widget).addCssClass(c);
        self.detail.append(label.as(gtk.Widget));
        return label;
    }

    fn showApp(self: *Store, index: usize) void {
        self.clearDetail();
        const a = self.apps[index];
        var buf: [512]u8 = undefined;

        const head = gtk.Box.new(.horizontal, 12);
        const big = iconFor(a, 48);
        big.as(gtk.Widget).setValign(.start);
        head.append(big.as(gtk.Widget));
        const words = gtk.Box.new(.vertical, 2);
        words.as(gtk.Widget).setHexpand(1);
        const name = gtk.Label.new(backend.fitPrintZ(&buf, "{s}", .{a.name}));
        name.setXalign(0);
        name.setWrap(1);
        name.as(gtk.Widget).addCssClass("title-2");
        words.append(name.as(gtk.Widget));
        const from = gtk.Label.new(if (a.version.len > 0)
            backend.fitPrintZ(&buf, "{s} · {s} {s}", .{ a.source.label(), common.tr("Version"), a.version })
        else
            backend.fitPrintZ(&buf, "{s}", .{a.source.label()}));
        from.setXalign(0);
        from.setEllipsize(.end);
        from.as(gtk.Widget).addCssClass("dim-label");
        words.append(from.as(gtk.Widget));
        head.append(words.as(gtk.Widget));
        const button = gtk.Button.newWithLabel(if (a.installed) common.tr("Remove") else common.tr("Install"));
        button.as(gtk.Widget).addCssClass(if (a.installed) "destructive-action" else "suggested-action");
        button.as(gtk.Widget).setValign(.start);
        button.as(gtk.Widget).setSensitive(@intFromBool(!self.busy));
        _ = gtk.Button.signals.clicked.connect(button, *Store, &onAction, self, .{});
        head.append(button.as(gtk.Widget));
        self.detail.append(head.as(gtk.Widget));

        const facts = gtk.Box.new(.horizontal, 8);
        facts.setHomogeneous(1);
        var count: usize = 0;
        if (a.license.len > 0) {
            addFact(facts, common.tr("License"), backend.fitPrintZ(&buf, "{s}", .{a.license}));
            count += 1;
        }
        if (a.size_kb > 0) {
            addFact(facts, common.tr("Size"), backend.fitPrintZ(&buf, "{d} MB", .{a.size_kb / 1000}));
            count += 1;
        }
        if (count > 0) {
            addFact(facts, common.tr("Source"), backend.fitPrintZ(&buf, "{s}", .{a.source.label()}));
            self.detail.append(facts.as(gtk.Widget));
        }

        _ = self.addLine(common.tr("About"), "heading");
        _ = self.addLine(backend.fitPrintZ(&buf, "{s}", .{a.summary}), null);
        var long: [4096]u8 = undefined;
        if (a.description.len > 0 and !std.mem.eql(u8, a.description, a.summary))
            _ = self.addLine(backend.fitPrintZ(&long, "{s}", .{a.description}), "dim-label");

        if (backend.alsoOn(self.apps, index)) |other| {
            const o = backend.fitPrintZ(&buf, "{s}: {s}", .{ common.tr("Also available from"), self.apps[other].source.label() });
            _ = self.addLine(o, "dim-label");
            var bb: [200]u8 = undefined;
            const go = gtk.Button.newWithLabel(backend.fitPrintZ(&bb, "{s} {s}", .{ common.tr("Show in"), self.apps[other].source.label() }));
            go.as(gtk.Widget).setHalign(.start);
            _ = gtk.Button.signals.clicked.connect(go, *Store, &onShowOther, self, .{});
            self.detail.append(go.as(gtk.Widget));
        }
    }

    fn addFact(row: *gtk.Box, key: [:0]const u8, value: [:0]const u8) void {
        const card = gtk.Box.new(.vertical, 2);
        card.as(gtk.Widget).addCssClass("dkde-card");
        const k = gtk.Label.new(key);
        k.setXalign(0);
        k.as(gtk.Widget).addCssClass("dim-label");
        const v = gtk.Label.new(value);
        v.setXalign(0);
        v.setEllipsize(.end);
        v.setMaxWidthChars(14);
        v.as(gtk.Widget).setTooltipText(value);
        card.append(k.as(gtk.Widget));
        card.append(v.as(gtk.Widget));
        row.append(card.as(gtk.Widget));
    }

    fn showActivity(self: *Store, text: ?[:0]const u8) void {
        if (self.pulse != 0) _ = glib.Source.remove(self.pulse);
        self.pulse = 0;
        if (self.closed) return;
        self.activity.as(gtk.Widget).setVisible(@intFromBool(text != null));
        const t = text orelse return;
        self.activity_label.setText(t);
        self.activity_bar.as(gtk.Widget).setVisible(1);
        // The package tools report no usable percentage: the bar only says that work goes on.
        self.pulse = glib.timeoutAdd(120, onPulse, self);
    }

    /// How the last change ended, left in the bar until the next one starts.
    fn showResult(self: *Store, text: [:0]const u8) void {
        if (self.closed) return;
        self.activity_label.setText(text);
        self.activity_bar.as(gtk.Widget).setVisible(0);
        self.activity.as(gtk.Widget).setVisible(1);
    }

    fn onPulse(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Store = @ptrCast(@alignCast(data.?));
        self.activity_bar.pulse();
        return 1;
    }

    /// "Show in <other source>": selects the same app's entry from the other source (when the current view lists
    /// it), or at least shows its page.
    fn onShowOther(_: *gtk.Button, self: *Store) callconv(.c) void {
        const index = self.selected orelse return;
        const other = backend.alsoOn(self.apps, index) orelse return;
        for (self.shown, 0..) |i, row| if (i == other) {
            self.list.selectRow(self.list.getRowAtIndex(@intCast(row)));
            return;
        };
        self.selected = other;
        self.showApp(other);
    }

    fn providerOf(source: backend.Source) ?*const backend.Provider {
        for (providers) |p| if (p.source == source) return p;
        return null;
    }

    /// What is running now (one change at a time), for the message when it ends.
    const Changing = struct { store: *Store, action: backend.Action, name: [:0]u8, id: []u8, source: backend.Source };

    fn onAction(button: *gtk.Button, self: *Store) callconv(.c) void {
        const index = self.selected orelse return;
        self.onActionIndex(index);
        // Greyed out where it is: building the page again here would destroy the button while GTK is still
        // handling its click, which crashed the program.
        if (self.busy) button.as(gtk.Widget).setSensitive(0);
    }

    fn onActionIndex(self: *Store, index: usize) void {
        if (self.busy or index >= self.apps.len) return;
        const app = self.apps[index];
        if (app.installed) {
            // Removing takes along what depends on it (a package manager removes the programs that need it): ask.
            const id = self.allocator.dupe(u8, app.id) catch return;
            self.allocator.free(self.remove_id);
            self.remove_id = id;
            self.remove_source = app.source;
            var buf: [256]u8 = undefined;
            const title = std.fmt.bufPrintSentinel(&buf, "{s} {s}?", .{ common.tr("Remove"), app.name }, 0) catch common.tr("Remove this?");
            common.dialogs.choose(self.window.as(gtk.Window), title, common.tr("Programs that need it may be removed with it. You are asked for the administrator password next."), &.{ common.tr("Cancel"), common.tr("Remove") }, 0, Store, onRemoveAnswer, self);
            return;
        }
        self.startChange(app.source, .install, app.id, app.name);
    }

    fn onRemoveAnswer(self: *Store, answer: c_int) void {
        if (answer != 1 or self.busy) return;
        // The list may have been read again while the question was up: only the app it named is removed.
        const index = backend.installedIndex(self.apps, self.remove_source, self.remove_id) orelse return;
        const app = self.apps[index];
        self.startChange(app.source, .remove, app.id, app.name);
        self.showApp(index);
    }

    fn onUpdateAll(_: *gtk.Button, self: *Store) callconv(.c) void {
        if (self.busy) return;
        self.upgrade_from = 0;
        self.nextUpgrade();
    }

    /// Update all: each source that has something to update, one after another (a failure or a cancel stops).
    fn nextUpgrade(self: *Store) void {
        while (self.upgrade_from < providers.len) {
            const p = providers[self.upgrade_from];
            self.upgrade_from += 1;
            for (self.apps) |a| if (a.source == p.source and a.update_available) {
                return self.startChange(p.source, .upgrade_all, "", common.tr("all updates"));
            };
        }
        self.upgrade_from = providers.len;
    }

    fn startChange(self: *Store, source: backend.Source, action: backend.Action, id: []const u8, name: []const u8) void {
        const p = providerOf(source) orelse return;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const change = p.change(a, repositoriesFor(a, p.name), action, id) catch return;
        const changing = self.allocator.create(Changing) catch return;
        const owned_name = self.allocator.dupeSentinel(u8, name, 0) catch {
            self.allocator.destroy(changing);
            return;
        };
        const owned_id = self.allocator.dupe(u8, id) catch {
            self.allocator.free(owned_name);
            self.allocator.destroy(changing);
            return;
        };
        changing.* = .{ .store = self, .action = action, .source = source, .name = owned_name, .id = owned_id };
        self.busy = true;
        var buf: [300]u8 = undefined;
        const verb = switch (action) {
            .install => common.tr("Installing"),
            .remove => common.tr("Removing"),
            .upgrade_all => common.tr("Updating"),
        };
        self.showActivity(std.fmt.bufPrintSentinel(&buf, "{s} {s}…", .{ verb, name }, 0) catch "");
        self.logCommand(change.argv);
        if (change.needs_root) {
            var reason_buf: [300]u8 = undefined;
            const reason = std.fmt.bufPrint(&reason_buf, "{s} {s}", .{ switch (action) {
                .install => "Install",
                .remove => "Remove",
                .upgrade_all => "Update",
            }, name }) catch "Change software";
            common.elevate.runCapture(self.window.as(gtk.Window), reason, change.argv, Changing, onChanged, changing);
        } else {
            // No root: the tool asks for what it needs itself (flatpak, through polkit: so never --noninteractive,
        // which makes flatpak refuse instead of asking the agent).
            self.plain = changing;
            common.proc.run(Store, self.guard, change.argv, onPlainDone);
        }
    }

    fn onPlainDone(self: *Store, ok: bool, out: []const u8) void {
        const changing = self.plain orelse return;
        self.logText(out);
        self.plain = null;
        finishChange(changing, if (ok) .ok else .failed, common.proc.lastError());
    }

    fn onChanged(changing: *Changing, outcome: common.elevate.Outcome, message: []const u8) void {
        finishChange(changing, outcome, message);
    }

    fn finishChange(changing: *Changing, outcome: common.elevate.Outcome, message: []const u8) void {
        const self = changing.store;
        const name = changing.name;
        const action = changing.action;
        // With root the command's own output comes on success; on failure, why.
        if (!self.closed and message.len > 0) self.logText(message);
        if (!self.closed and outcome == .cancelled) self.logText("(cancelled)");
        defer {
            self.allocator.free(name);
            self.allocator.free(changing.id);
            self.allocator.destroy(changing);
        }
        if (self.closed) return;
        self.busy = false;
        self.showActivity(null);
        switch (outcome) {
            .cancelled => self.upgrade_from = providers.len,
            .failed => {
                self.upgrade_from = providers.len;
                var buf: [600]u8 = undefined;
                const what = std.fmt.bufPrintSentinel(&buf, "{s} {s}", .{ switch (action) {
                    .install => common.tr("Could not install"),
                    .remove => common.tr("Could not remove"),
                    .upgrade_all => common.tr("Could not update"),
                }, name }, 0) catch common.tr("The change failed");
                var detail_buf: [600]u8 = undefined;
                common.dialogs.showError(self.window.as(gtk.Window), what, common.proc.reasonDetail(&detail_buf, message));
            },
            .ok => {
                // The page says so at once; reading the lists again takes a while.
                if (self.indexOf(changing.source, changing.id)) |i| self.builder.apps.items[i].installed = action == .install;
                var buf: [300]u8 = undefined;
                self.showResult(std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ name, switch (action) {
                    .install => common.tr("installed"),
                    .remove => common.tr("removed"),
                    .upgrade_all => common.tr("done"),
                } }, 0) catch common.tr("Done"));
            },
        }
        if (outcome == .ok and action == .upgrade_all and self.upgrade_from < providers.len) {
            self.nextUpgrade();
            if (self.busy) return;
        }
        // What the system now has: read the lists again (also after a failure or a cancel, which changes nothing).
        self.startLoad();
        if (self.selected) |i| if (i < self.apps.len) self.showApp(i);
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-store",
        .summary = "Software: find, install and remove apps",
        .options =
        \\Takes no operands. Sources (used when their tool is installed):
        \\  apk       system packages; Install/Remove/Update ask for your
        \\            password (sudo)
        \\  flatpak   Flathub; changes are authorised through polkit
        \\
        \\In the window: categories, Installed and Updates in the sidebar,
        \\search (every word must match name, summary or ID), "Show everything"
        \\for libraries and tools, Output for the commands' messages.
        \\
        \\Files: ~/.config/dkde/store.toml (optional)
        \\  [apk]     repositories = ["http://host/x86_64/Packages.adb"]
        \\  [flatpak] repositories = ["flathub"]    (first entry only)
        \\Environment: DKDE_STORE_SAMPLE=1 shows made-up apps (a look at the
        \\window; do not press Install), DKDE_LOG=debug logs commands.
        \\
        \\Exit: 0 ok, 2 unknown option. Manual: man dkde-store
        ,
    });
    try common.runapp.run("org.dkde.store", Store, init);
}

test {
    _ = @import("backend.zig");
    _ = @import("apk.zig");
    _ = @import("flatpak.zig");
}
