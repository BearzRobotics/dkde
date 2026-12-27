// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-store, shown as "Software": find, install and remove apps. The sources are providers (backend.zig):
//! apk, apt and Flatpak (docs/appstore.md); a port to another system adds its own to
//! `providers`. Each provider whose tool is installed is read, one command after another, off the main
//! thread; Install and Remove run the provider's command as root (the password dialog and the reason a
//! command failed are the ones the other dkde tools use).
//!
//! `~/.config/dkde/store.toml` can name repositories, for a system whose own list is not the one to use:
//!     [apk]
//!     repositories = ["http://host:8080/x86_64/Packages.adb"]
//!     require-signed-catalog = true     (refuse a catalog.json that has no catalog.json.sig by a key in /etc/apk/keys)
//! `DKDE_STORE_SELECT=id` and `DKDE_STORE_ACTION=1` select an app and press its button (for tests).
//! `DKDE_STORE_OUTPUT=1` starts maximized with the output shown (for tests).
//! `DKDE_STORE_SEARCH=text` starts with that typed in the search box (for tests).
//! `DKDE_STORE_FIRMWARE=1` opens the Firmware page, `DKDE_STORE_FIRMWARE_UPDATE=1` asks about its first update.
//! `DKDE_STORE_SAMPLE=1` shows a made-up list (to look at the window without any package tool).

const std = @import("std");
const cli = @import("cli");
const common = @import("common");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

const appstream = @import("appstream.zig");
const backend = @import("backend.zig");
const apk = @import("apk.zig");
const apt = @import("apt.zig");
const firmware = @import("firmware.zig");
const flatpak = @import("flatpak.zig");
const pages = @import("pages.zig");
const log = std.log.scoped(.store);

/// Every source this program knows. A provider whose tool is missing is skipped at run time.
const providers = [_]*const backend.Provider{ &apk.provider, &apt.provider, &flatpak.provider };

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

/// Rows are made this many at a time: thousands at once made every keystroke in the search box slow.
const page_rows = 150;

/// The sidebar's rows: Home, the categories, Installed and Updates.
const Nav = union(enum) { home, view: backend.View, firmware };
const nav_len = 1 + @typeInfo(backend.Category).@"enum".field_names.len + 3;

fn navIcon(nav: Nav) [:0]const u8 {
    return switch (nav) {
        .home => "go-home-symbolic",
        .firmware => "application-x-firmware-symbolic",
        .view => |v| switch (v) {
            .installed => "emblem-ok-symbolic",
            .updates => "software-update-available-symbolic",
            .category => |c| switch (c) {
                .all => "view-app-grid-symbolic",
                .internet => "web-browser-symbolic",
                .office => "x-office-document-symbolic",
                .graphics => "applications-graphics-symbolic",
                .media => "applications-multimedia-symbolic",
                .games => "applications-games-symbolic",
                .development => "applications-engineering-symbolic",
                .system => "applications-system-symbolic",
                .utilities => "applications-utilities-symbolic",
                .other => "view-more-symbolic",
            },
        },
    };
}

/// What is running now (one change at a time), for the message when it ends.
const Changing = struct {
    store: *Store,
    /// Outlives the store: a callback asks it whether the store is still there.
    guard: *common.proc.Guard(Store),
    action: backend.Action,
    name: [:0]u8,
    id: []u8,
    source: backend.Source,
    /// A change that runs without root: its process, so it can be cancelled.
    process: ?*gio.Subprocess = null,
    cancelled: bool = false,

    fn destroy(self: *Changing) void {
        const a = self.store.allocator;
        if (self.process) |p| p.as(gobject.Object).unref();
        a.free(self.name);
        a.free(self.id);
        a.destroy(self);
    }
};

/// The appstream data read on a thread of its own, on its way back to the window.
const Reading = struct {
    guard: *common.proc.Guard(Store),
    path: [:0]u8,
    catalog: ?appstream.Catalog = null,

    fn run(self: *Reading) void {
        const a = std.heap.c_allocator;
        const xml = common.fsio.readFile(a, self.path, 256 << 20) catch null;
        if (xml) |text| {
            defer a.free(text);
            self.catalog = appstream.parse(a, text) catch null;
        }
        _ = glib.idleAdd(deliver, self);
    }

    fn deliver(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Reading = @ptrCast(@alignCast(data.?));
        const a = std.heap.c_allocator;
        if (!self.guard.dead) {
            if (self.catalog) |c| self.guard.page.useCatalog(c);
        } else if (self.catalog) |*c| c.deinit();
        self.guard.release();
        a.free(self.path);
        a.destroy(self);
        return 0;
    }
};

pub const Store = struct {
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
    /// A change is running (the buttons that start one are off meanwhile).
    busy: bool = false,
    /// The window is gone; a command that was still running only frees what is left.
    closed: bool = false,
    /// The change that is running.
    changing: ?*Changing = null,
    /// Update all: the next provider to look at (providers.len: not running).
    upgrade_from: usize = providers.len,
    selected: ?usize = null,
    catalog: ?appstream.Catalog = null,
    catalog_wanted: bool = true,
    everything: *gtk.CheckButton,
    /// Free and non-free / only free / hide non-free: the repository's verdict. The choice is kept in store.toml.
    freedom: *gtk.DropDown,
    sidebar: *gtk.ListBox,
    search: *gtk.SearchEntry,
    list: *gtk.ListBox,
    detail: *gtk.Box,
    detail_scroll: *gtk.ScrolledWindow,
    /// The search box and the list, hidden on the Firmware page.
    middle: *gtk.Box = undefined,
    firmware: firmware.State = .{},
    firmware_on: bool = false,
    status: *gtk.Label,
    /// The strip along the bottom while something is being installed or removed.
    activity: *gtk.Box,
    activity_label: *gtk.Label,
    activity_bar: *gtk.ProgressBar,
    cancel: *gtk.Button,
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
    /// Indices into `apps` that the view lists; the first `rows` of them have rows.
    shown: []usize = &.{},
    rows: usize = 0,
    nav: [nav_len]Nav = undefined,
    nav_counts: [nav_len]?*gtk.Label = @splat(null),
    /// The app to show once the click that asked for it is over, and the idle source that will.
    later_index: usize = 0,
    later_source: c_uint = 0,
    nav_source: c_uint = 0,
    nav_want: backend.View = .installed,
    /// A removal preview is being worked out: a second Remove would get the first one's answer.
    preview_pending: bool = false,

    pub fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*Store {
        const self = try allocator.create(Store);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = gtk.ApplicationWindow.new(app),
            .builder = backend.Builder.init(allocator),
            .guard = undefined,
            .everything = gtk.CheckButton.newWithLabel(common.tr("Show libraries and tools")),
            .freedom = gtk.DropDown.newFromStrings(@ptrCast(&freedom_names)),
            .sidebar = gtk.ListBox.new(),
            .search = gtk.SearchEntry.new(),
            .list = gtk.ListBox.new(),
            .detail = gtk.Box.new(.vertical, 12),
            .detail_scroll = gtk.ScrolledWindow.new(),
            .status = gtk.Label.new(""),
            .activity = gtk.Box.new(.horizontal, 10),
            .activity_label = gtk.Label.new(""),
            .activity_bar = gtk.ProgressBar.new(),
            .cancel = gtk.Button.newWithLabel(common.tr("Cancel")),
            .log_view = gtk.TextView.new(),
            .log_scroll = gtk.ScrolledWindow.new(),
        };
        self.guard = common.proc.Guard(Store).create(self);
        const window = self.window.as(gtk.Window);
        window.setTitle(common.tr("Software"));
        // The desktop's stylesheet is written for windows of this class.
        self.window.as(gtk.Widget).addCssClass("dkde");
        window.setDefaultSize(1100, 700);
        _ = gtk.Window.signals.close_request.connect(window, *Store, &onClose, self, .{});
        _ = gtk.Widget.signals.destroy.connect(self.window, *Store, &onDestroy, self, .{});

        // Sidebar: Home, the categories, then Installed and Updates.
        var n: usize = 0;
        self.addNav(&n, .home, common.tr("Home"));
        for (std.enums.values(backend.Category)) |c| {
            self.addNav(&n, .{ .view = .{ .category = c } }, c.label());
        }
        self.addNav(&n, .{ .view = .installed }, common.tr("Installed"));
        self.addNav(&n, .{ .view = .updates }, common.tr("Updates"));
        if (firmware.available()) self.addNav(&n, .firmware, common.tr("Firmware"));
        self.sidebar.as(gtk.Widget).addCssClass("navigation-sidebar");
        _ = gtk.ListBox.signals.row_activated.connect(self.sidebar, *Store, &onNavAgain, self, .{});
        _ = gtk.ListBox.signals.row_selected.connect(self.sidebar, *Store, &onView, self, .{});
        const side_scroll = gtk.ScrolledWindow.new();
        side_scroll.setChild(self.sidebar.as(gtk.Widget));
        side_scroll.setPolicy(.never, .automatic);
        side_scroll.as(gtk.Widget).setSizeRequest(180, -1);
        side_scroll.as(gtk.Widget).addCssClass("dkde-sidebar");

        // The middle: search above the list.
        const search = self.search.as(gtk.Widget);
        search.setMarginTop(8);
        search.setMarginBottom(8);
        search.setMarginStart(8);
        search.setMarginEnd(8);
        self.search.setPlaceholderText(common.tr("Search apps"));
        self.search.setKeyCaptureWidget(self.window.as(gtk.Widget));
        _ = gtk.SearchEntry.signals.search_changed.connect(self.search, *Store, &onSearch, self, .{});
        const list_scroll = gtk.ScrolledWindow.new();
        list_scroll.setChild(self.list.as(gtk.Widget));
        list_scroll.setPolicy(.never, .automatic);
        list_scroll.as(gtk.Widget).setVexpand(1);
        _ = gtk.ScrolledWindow.signals.edge_reached.connect(list_scroll, *Store, &onListEnd, self, .{});
        _ = gtk.ListBox.signals.row_selected.connect(self.list, *Store, &onApp, self, .{});
        self.list.as(gtk.Widget).addCssClass("dkde-app-list");
        const placeholder = gtk.Label.new(common.tr("Nothing here matches."));
        placeholder.as(gtk.Widget).addCssClass("dim-label");
        placeholder.as(gtk.Widget).setMarginTop(24);
        self.list.setPlaceholder(placeholder.as(gtk.Widget));
        self.status.as(gtk.Widget).addCssClass("dim-label");
        self.status.setEllipsize(.end);
        self.status.setXalign(0);
        self.status.as(gtk.Widget).setHexpand(1);
        const output = gtk.ToggleButton.newWithLabel(common.tr("Output"));
        output.as(gtk.Widget).setTooltipText(common.tr("Show what the package commands printed"));
        output.as(gtk.Widget).addCssClass("flat");
        _ = gtk.ToggleButton.signals.toggled.connect(output, *Store, &onOutput, self, .{});
        _ = gtk.CheckButton.signals.toggled.connect(self.everything, *Store, &onEverything, self, .{});
        self.filter.freedom = savedFreedom(allocator);
        self.freedom.setSelected(@intFromEnum(self.filter.freedom));
        self.freedom.as(gtk.Widget).setTooltipText(common.tr("Which apps to list by whether the repository marks them as free software"));
        self.freedom.as(gtk.Widget).setMarginStart(10);
        self.freedom.as(gtk.Widget).setMarginEnd(10);
        _ = gobject.Object.signals.notify.connect(self.freedom, *Store, &onFreedom, self, .{ .detail = "selected" });
        const foot = gtk.Box.new(.horizontal, 8);
        foot.as(gtk.Widget).addCssClass("dkde-store-foot");
        foot.append(self.status.as(gtk.Widget));
        foot.append(output.as(gtk.Widget));
        const middle = gtk.Box.new(.vertical, 0);
        self.middle = middle;
        middle.append(search);
        middle.append(list_scroll.as(gtk.Widget));
        self.everything.as(gtk.Widget).setMarginStart(10);
        middle.append(self.everything.as(gtk.Widget));
        middle.append(self.freedom.as(gtk.Widget));
        middle.append(foot.as(gtk.Widget));
        middle.as(gtk.Widget).setSizeRequest(260, -1);

        // The right: Home, or the chosen app.
        const detail = self.detail.as(gtk.Widget);
        detail.setMarginTop(20);
        detail.setMarginBottom(20);
        detail.setMarginStart(24);
        detail.setMarginEnd(24);
        detail.setHexpand(1);
        self.detail_scroll.setPolicy(.never, .automatic);
        // A scroll bar that stays in view: without it nothing says there is more below.
        self.detail_scroll.setOverlayScrolling(0);
        self.detail_scroll.setChild(detail);
        self.detail_scroll.as(gtk.Widget).addCssClass("dkde-content");
        self.detail_scroll.as(gtk.Widget).setHexpand(1);

        const inner = gtk.Paned.new(.horizontal);
        inner.setStartChild(middle.as(gtk.Widget));
        inner.setEndChild(self.detail_scroll.as(gtk.Widget));
        inner.setResizeStartChild(0);
        inner.setShrinkStartChild(0);
        const outer = gtk.Paned.new(.horizontal);
        outer.setStartChild(side_scroll.as(gtk.Widget));
        outer.setEndChild(inner.as(gtk.Widget));
        outer.setResizeStartChild(0);
        outer.as(gtk.Widget).setVexpand(1);

        // Under everything: what is being done, and the output of the commands (the Output button).
        self.log_view.setEditable(0);
        self.log_view.setCursorVisible(0);
        self.log_view.setMonospace(1);
        self.log_view.setWrapMode(.word_char);
        self.log_scroll.setChild(self.log_view.as(gtk.Widget));
        self.log_scroll.as(gtk.Widget).setSizeRequest(-1, 170);
        self.log_scroll.as(gtk.Widget).setVisible(0);
        self.activity.as(gtk.Widget).addCssClass("dkde-statusbar");
        self.activity.as(gtk.Widget).addCssClass("dkde-store-activity");
        self.activity_label.setEllipsize(.end);
        self.activity_label.setXalign(0);
        self.activity_bar.as(gtk.Widget).setHexpand(1);
        self.activity_bar.as(gtk.Widget).setValign(.center);
        _ = gtk.Button.signals.clicked.connect(self.cancel, *Store, &onCancel, self, .{});
        self.activity.append(self.activity_label.as(gtk.Widget));
        self.activity.append(self.activity_bar.as(gtk.Widget));
        self.activity.append(self.cancel.as(gtk.Widget));
        self.activity.as(gtk.Widget).setVisible(0);
        const whole = gtk.Box.new(.vertical, 0);
        whole.append(outer.as(gtk.Widget));
        whole.append(self.activity.as(gtk.Widget));
        whole.append(self.log_scroll.as(gtk.Widget));
        window.setChild(whole.as(gtk.Widget));

        if (glib.getenv("DKDE_STORE_OUTPUT") != null) {
            output.setActive(1);
            window.maximize();
        }

        self.sidebar.selectRow(self.sidebar.getRowAtIndex(0));
        // For tests without a keyboard: DKDE_STORE_SEARCH=text starts with that in the search box (after Home
        // is selected, which empties it).
        if (glib.getenv("DKDE_STORE_SEARCH")) |text| self.search.as(gtk.Editable).setText(text);
        self.startLoad();
        self.showNothing();
        if (glib.getenv("DKDE_STORE_FIRMWARE") != null and firmware.available()) self.sidebar.selectRow(self.sidebar.getRowAtIndex(@intCast(n - 1)));
        return self;
    }

    pub fn present(self: *Store) void {
        self.window.as(gtk.Window).present();
    }

    /// Closing while a change runs would end the program and cut the package tool off in the middle of it:
    /// the window is put away instead, and the program ends when the change does.
    fn onClose(window: *gtk.Window, self: *Store) callconv(.c) c_int {
        if (!self.busy) return 0;
        window.as(gtk.Widget).setVisible(0);
        common.notify.send(common.tr("Software is still working"), common.tr("The change goes on. You are told when it ends."), "system-software-install");
        return 1;
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *Store) callconv(.c) void {
        // Only the timers: the widgets are gone already, and touching one crashes.
        if (self.pulse != 0) _ = glib.Source.remove(self.pulse);
        self.pulse = 0;
        if (self.later_source != 0) _ = glib.Source.remove(self.later_source);
        if (self.nav_source != 0) _ = glib.Source.remove(self.nav_source);
        self.closed = true;
        self.guard.kill();
        // An install may still be running with its callback pointing here: free once none waits.
        common.elevate.whenIdle(freeStore, self);
    }

    fn freeStore(data: *anyopaque) void {
        const self: *Store = @ptrCast(@alignCast(data));
        if (self.job) |j| j.deinit(self.allocator);
        // A process still running keeps its record (the program is ending).
        if (self.changing) |c| if (c.process == null) c.destroy();
        self.log_scratch.deinit(self.allocator);
        self.allocator.free(self.remove_id);
        self.builder.deinit();
        self.firmware.deinit();
        if (self.catalog) |*c| c.deinit();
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
        if (std.mem.eql(u8, provider, "apk")) apk.require_signed_catalog = cfg.getBool("apk", "require-signed-catalog", false);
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
        if (ok) {
            step.parse(&job.builder, out);
        } else {
            if (step.on_fail) |f| f();
            if (!step.optional) job.note(common.proc.lastError());
        }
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
            text = common.tr("No package manager found. Software needs apk, apt or Flatpak.");
        } else if (job.problem_len > 0) {
            text = std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ common.tr("Could not read the whole list"), job.problem[0..job.problem_len] }, 0) catch "";
        }
        self.useList(&job.builder, text);
        job.builder = backend.Builder.init(self.allocator); // moved out: nothing left in the job's
        const used_flatpak = job.used_a_provider and flatpak.provider.available();
        job.deinit(self.allocator);
        if (repeat) return self.startLoad();
        if (!used_flatpak) return;
        if (flatpak.hasAppstream()) self.readCatalog() else self.fetchAppstream();
    }

    /// Once per run: Flatpak's descriptions and icons come from appstream data that nothing has downloaded yet
    /// on a fresh system. Fetch it (flatpak asks polkit if it needs to), then read the lists again.
    fn fetchAppstream(self: *Store) void {
        if (self.appstream_tried) return;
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

    /// Reads the appstream data, once, off the main thread.
    fn readCatalog(self: *Store) void {
        if (!self.catalog_wanted) return;
        self.catalog_wanted = false;
        var buf: [300]u8 = undefined;
        const path = flatpak.appstreamXml(&buf) orelse return;
        const a = std.heap.c_allocator;
        const reading = a.create(Reading) catch return;
        reading.* = .{ .guard = self.guard, .path = a.dupeSentinel(u8, path, 0) catch {
            a.destroy(reading);
            return;
        } };
        self.guard.hold();
        const thread = std.Thread.spawn(.{}, Reading.run, .{reading}) catch {
            self.guard.release();
            a.free(reading.path);
            a.destroy(reading);
            return;
        };
        thread.detach();
    }

    fn useCatalog(self: *Store, catalog: appstream.Catalog) void {
        self.catalog = catalog;
        self.addFacts();
        // Categories may have changed with it.
        self.redraw();
    }

    /// Adds what the appstream data says to the Flatpak apps of the list. The strings stay the catalog's,
    /// which lives as long as the window.
    fn addFacts(self: *Store) void {
        const catalog = if (self.catalog) |*c| c else return;
        for (self.builder.apps.items) |*a| {
            if (a.source != .flatpak) continue;
            const info = catalog.get(a.id) orelse continue;
            if (info.description.len > 0) a.description = info.description;
            a.developer = info.developer;
            a.license = info.license;
            a.homepage = info.homepage;
            a.screenshot = info.screenshot;
            if (info.category) |c| a.category = c;
        }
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
        self.addFacts();
        self.problem_text = backend.copyZ(&self.problem_store, problem);
        defer self.testHooks();
        var per_source = std.mem.zeroes([8]usize);
        var listed: usize = 0;
        for (self.apps) |a| {
            per_source[@intFromEnum(a.source)] += 1;
            if (a.is_app) listed += 1;
        }
        for (providers) |p| log.debug("{s}: {d} packages", .{ p.name, per_source[@intFromEnum(p.source)] });
        log.debug("{d} listed as apps of {d}", .{ listed, self.apps.len });
        self.refill();
        if (kept) |k| self.choose(k.source, k.id);
    }

    /// Draws the list and the page again for the same list of apps.
    fn redraw(self: *Store) void {
        const kept = self.selected;
        self.refill();
        if (kept) |i| if (i < self.apps.len) self.choose(self.apps[i].source, self.apps[i].id);
    }

    fn indexOf(self: *const Store, source: backend.Source, id: []const u8) ?usize {
        for (self.apps, 0..) |a, i| if (a.source == source and std.mem.eql(u8, a.id, id)) return i;
        return null;
    }

    /// Shows the app's page again, and marks its row when the view lists it.
    fn choose(self: *Store, source: backend.Source, id: []const u8) void {
        const index = self.indexOf(source, id) orelse return;
        self.show(index);
    }

    /// Selects the app's row (making rows up to it) or, when the view does not list it, shows its page.
    fn show(self: *Store, index: usize) void {
        for (self.shown, 0..) |i, at| if (i == index) {
            while (self.rows <= at) self.addRows();
            const r = self.list.getRowAtIndex(@intCast(at));
            // Selecting a row that is selected already tells no one.
            if (self.list.getSelectedRow() != r) return self.list.selectRow(r);
            break;
        };
        if (std.mem.indexOfScalar(usize, self.shown, index) == null) self.list.unselectAll();
        self.selected = index;
        self.showApp(index);
    }

    /// Shows the app's page once the click that asked for it is over (see pages.zig).
    pub fn showLater(self: *Store, index: usize) void {
        self.later_index = index;
        if (self.later_source == 0) self.later_source = glib.idleAdd(onLater, self);
    }

    fn onLater(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Store = @ptrCast(@alignCast(data.?));
        self.later_source = 0;
        if (self.later_index < self.apps.len) self.show(self.later_index);
        return 0;
    }

    /// Picks the sidebar row for a category (by its number), Installed or Updates, once the click that asked
    /// is over: showing it removes the button that was clicked.
    fn showNav(self: *Store, want: backend.View) void {
        self.nav_want = want;
        if (self.nav_source == 0) self.nav_source = glib.idleAdd(onNav, self);
    }

    fn onNav(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Store = @ptrCast(@alignCast(data.?));
        self.nav_source = 0;
        self.selectNav(self.nav_want);
        return 0;
    }

    fn selectNav(self: *Store, want: backend.View) void {
        for (self.nav, 0..) |n, i| if (n == .view and std.meta.eql(n.view, want)) {
            self.sidebar.selectRow(self.sidebar.getRowAtIndex(@intCast(i)));
            return;
        };
    }

    pub fn showCategory(self: *Store, number: usize) void {
        if (number >= @typeInfo(backend.Category).@"enum".field_names.len) return;
        self.showNav(.{ .category = @enumFromInt(number) });
    }

    pub fn showUpdates(self: *Store) void {
        self.showNav(.updates);
    }

    /// For tests without a mouse: DKDE_STORE_SELECT=id selects the first listed app whose id contains it, and
    /// DKDE_STORE_ACTION=1 then presses its Install/Remove button. Once, after the first list.
    fn testHooks(self: *Store) void {
        if (self.hooks_done) return;
        self.hooks_done = true;
        const want = glib.getenv("DKDE_STORE_SELECT") orelse return;
        const needle = std.mem.span(want);
        for (self.shown) |i| {
            if (std.mem.indexOf(u8, self.apps[i].id, needle) == null) continue;
            self.show(i);
            if (glib.getenv("DKDE_STORE_ACTION") != null) self.act(i, if (self.apps[i].installed) .remove else .install);
            return;
        }
        log.warn("DKDE_STORE_SELECT: nothing listed matches {s}", .{needle});
    }

    fn addNav(self: *Store, n: *usize, nav: Nav, text: [:0]const u8) void {
        const box = gtk.Box.new(.horizontal, 10);
        box.as(gtk.Widget).addCssClass("dkde-store-nav");
        box.append(gtk.Image.newFromIconName(navIcon(nav)).as(gtk.Widget));
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.setEllipsize(.end);
        label.as(gtk.Widget).setHexpand(1);
        box.append(label.as(gtk.Widget));
        if (nav == .view and nav.view != .category) {
            const count = gtk.Label.new("");
            count.as(gtk.Widget).addCssClass("dkde-badge");
            count.as(gtk.Widget).setVisible(0);
            box.append(count.as(gtk.Widget));
            self.nav_counts[n.*] = count;
        }
        self.sidebar.append(box.as(gtk.Widget));
        self.nav[n.*] = nav;
        n.* += 1;
    }

    fn chosenNav(self: *Store, row: *gtk.ListBoxRow) ?Nav {
        const i: usize = @intCast(row.getIndex());
        return if (i < nav_len) self.nav[i] else null;
    }

    fn onView(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Store) callconv(.c) void {
        const nav = self.chosenNav(row orelse return) orelse return;
        self.firmware_on = nav == .firmware;
        self.middle.as(gtk.Widget).setVisible(@intFromBool(!self.firmware_on));
        switch (nav) {
            .home => {
                self.filter.view = .{ .category = .all };
                self.selected = null;
                self.search.as(gtk.Editable).setText("");
                self.filter.query = "";
            },
            .firmware => {
                self.selected = null;
                self.list.unselectAll();
                self.showNothing();
                if (!self.firmware.loaded) firmware.load(self);
                return;
            },
            .view => |v| {
                self.filter.view = v;
                self.selected = null;
            },
        }
        self.refill();
    }

    /// Home, clicked while it is the chosen row, leaves an app's page.
    fn onNavAgain(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Store) callconv(.c) void {
        const nav = self.chosenNav(row) orelse return;
        if (nav != .home or self.selected == null) return;
        self.selected = null;
        self.list.unselectAll();
        self.showNothing();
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

    const freedom_names = [_]?[*:0]const u8{ "Free and non-free", "Only free software", "Hide non-free software", null };

    fn savedFreedom(allocator: std.mem.Allocator) backend.FreedomFilter {
        var cfg = common.Config.load(allocator, "store.toml") catch return .all;
        defer cfg.deinit();
        const text = cfg.getString(allocator, "view", "freedom", "all") catch return .all;
        defer allocator.free(text);
        return backend.FreedomFilter.parse(text);
    }

    fn onFreedom(dropdown: *gtk.DropDown, _: *gobject.ParamSpec, self: *Store) callconv(.c) void {
        const i = dropdown.getSelected();
        const all = std.enums.values(backend.FreedomFilter);
        if (i >= all.len) return;
        self.filter.freedom = all[i];
        self.refill();
        var cfg = common.Config.load(self.allocator, "store.toml") catch return;
        defer cfg.deinit();
        cfg.setString("view", "freedom", @tagName(all[i])) catch {};
    }

    fn onEverything(button: *gtk.CheckButton, self: *Store) callconv(.c) void {
        self.filter.everything = button.getActive() != 0;
        self.refill();
    }

    fn onSearch(entry: *gtk.SearchEntry, self: *Store) callconv(.c) void {
        self.filter.query = std.mem.trim(u8, backend.copyZ(&self.query_store, std.mem.span(entry.as(gtk.Editable).getText())), " ");
        self.refill();
    }

    fn refill(self: *Store) void {
        while (self.list.getRowAtIndex(0)) |r| self.list.remove(r.as(gtk.Widget));
        self.allocator.free(self.shown);
        self.shown = backend.select(self.allocator, self.apps, self.filter) catch &.{};
        self.rows = 0;
        self.addRows();
        for (self.nav, self.nav_counts) |nav, label| if (label) |l| {
            const n = backend.count(self.apps, nav.view);
            var b: [24]u8 = undefined;
            l.setText(backend.fitPrintZ(&b, "{d}", .{n}));
            l.as(gtk.Widget).setVisible(@intFromBool(n > 0));
        };
        var buf: [512]u8 = undefined;
        const text = if (self.job != null)
            common.tr("Reading the package lists…")
        else if (self.problem_text.len > 0)
            std.fmt.bufPrintSentinel(&buf, "{d} apps. {s}", .{ self.shown.len, self.problem_text }, 0) catch ""
        else
            std.fmt.bufPrintSentinel(&buf, "{d} apps", .{self.shown.len}, 0) catch "";
        self.status.setText(text);
        self.status.as(gtk.Widget).setTooltipText(if (self.problem_text.len > 0) text.ptr else null);
        if (self.selected) |i| if (i < self.apps.len) return;
        self.showNothing();
    }

    fn addRows(self: *Store) void {
        const end = @min(self.shown.len, self.rows + page_rows);
        for (self.shown[self.rows..end]) |i| self.list.append(pages.row(self.apps[i]));
        self.rows = end;
    }

    fn onListEnd(_: *gtk.ScrolledWindow, edge: gtk.PositionType, self: *Store) callconv(.c) void {
        if (edge == .bottom and self.rows < self.shown.len) self.addRows();
    }

    fn onApp(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Store) callconv(.c) void {
        // Rows taken away (a new search) leave the page as it is.
        const r = row orelse return;
        const i: usize = @intCast(r.getIndex());
        if (i >= self.shown.len) return;
        self.selected = self.shown[i];
        self.showApp(self.shown[i]);
    }

    fn clearDetail(self: *Store) void {
        common.widgets.clear(self.detail);
    }

    fn showNothing(self: *Store) void {
        self.clearDetail();
        self.detail_scroll.getVadjustment().setValue(0);
        if (self.firmware_on) return firmware.page(self, self.detail);
        pages.home(self, self.detail);
    }

    /// Draws the Firmware page again, if it is the one on show.
    pub fn redrawFirmware(self: *Store) void {
        if (self.closed or !self.firmware_on) return;
        const at = self.detail_scroll.getVadjustment().getValue();
        self.clearDetail();
        firmware.page(self, self.detail);
        self.detail_scroll.getVadjustment().setValue(at);
    }

    /// A firmware update starts: nothing else is changed, and the program stays until it ends.
    pub fn beginFirmware(self: *Store, what: [:0]const u8) void {
        self.busy = true;
        if (self.window.as(gtk.Window).getApplication()) |app| app.as(gio.Application).hold();
        self.showActivity(what);
        self.cancel.as(gtk.Widget).setVisible(0);
        self.redrawFirmware();
    }

    pub fn endFirmware(self: *Store, ok: bool, result: [:0]const u8, output: []const u8) void {
        const window = self.window.as(gtk.Window);
        const application = window.getApplication();
        defer if (application) |app| app.as(gio.Application).release();
        self.busy = false;
        if (self.closed) return;
        self.logText(output);
        if (!ok) self.logText(common.proc.lastError());
        self.showActivity(null);
        self.showResult(result);
        if (window.as(gtk.Widget).getVisible() == 0) {
            common.notify.send(common.tr("Software"), result, "system-software-install");
            window.destroy();
            return;
        }
        if (!ok) common.dialogs.showError(window, result, common.proc.lastErrorDetail());
        firmware.load(self);
        self.redrawFirmware();
    }

    fn showApp(self: *Store, index: usize) void {
        self.clearDetail();
        self.detail_scroll.getVadjustment().setValue(0);
        pages.detail(self, self.detail, index);
    }

    /// Puts the picture at `url` into `picture`: from the cache, else fetched from Flathub first.
    pub fn showScreenshot(self: *Store, picture: *gtk.Picture, path: [:0]const u8, url: []const u8) void {
        if (glib.fileTest(path.ptr, .{ .is_regular = true }) != 0) return picture.setFilename(path.ptr);
        // Only Flathub's media server, whatever the data says (appstream.zig checks too).
        if (!std.mem.startsWith(u8, url, appstream.screenshot_prefix)) return;
        const dir = std.fs.path.dirname(path) orelse return;
        var buf: [500]u8 = undefined;
        const dirz = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch return;
        _ = glib.mkdirWithParents(dirz.ptr, 0o700);
        common.proc.run(Store, self.guard, &.{ "sh", "-c", "curl -fsSL --proto =https --max-time 30 --max-filesize 5000000 -o \"$1.$$\" \"$2\" && mv -f \"$1.$$\" \"$1\" || rm -f \"$1.$$\"", "sh", path, url }, onScreenshot);
    }

    fn onScreenshot(self: *Store, ok: bool, _: []const u8) void {
        if (!ok) return;
        // Draw the page again if it is still an app's: its picture is in the cache now.
        const index = self.selected orelse return;
        if (index >= self.apps.len or self.apps[index].screenshot.len == 0) return;
        var buf: [500]u8 = undefined;
        const path = pages.screenshotPath(&buf, self.apps[index].screenshot) orelse return;
        if (glib.fileTest(path.ptr, .{ .is_regular = true }) == 0) return;
        const at = self.detail_scroll.getVadjustment().getValue();
        self.showApp(index);
        self.detail_scroll.getVadjustment().setValue(at);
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
        self.cancel.as(gtk.Widget).setVisible(0);
        self.activity.as(gtk.Widget).setVisible(1);
    }

    fn onPulse(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Store = @ptrCast(@alignCast(data.?));
        self.activity_bar.pulse();
        return 1;
    }

    fn providerOf(source: backend.Source) ?*const backend.Provider {
        for (providers) |p| if (p.source == source) return p;
        return null;
    }

    /// Install, update or remove the app at `index`. Removing asks first.
    pub fn act(self: *Store, index: usize, action: backend.Action) void {
        if (self.busy or index >= self.apps.len) return;
        const app = self.apps[index];
        var name_buf: [200]u8 = undefined;
        const name = shownName(&name_buf, app);
        if (action == .remove) {
            if (self.preview_pending) return;
            // Removing takes along what depends on it (a package manager removes the programs that need it): ask.
            const id = self.allocator.dupe(u8, app.id) catch return;
            self.allocator.free(self.remove_id);
            self.remove_id = id;
            self.remove_source = app.source;
            const p = providerOf(app.source) orelse return;
            if (p.removal_preview) |preview| {
                var arena: std.heap.ArenaAllocator = .init(self.allocator);
                defer arena.deinit();
                const argv = preview(arena.allocator(), app.id) catch return;
                self.logCommand(argv);
                self.preview_pending = true;
                common.proc.run(Store, self.guard, argv, onPreview);
                return;
            }
            self.askRemove(name, common.tr("Programs that need it may be removed with it. You are asked for the administrator password next."));
            return;
        }
        self.startChange(app.source, action, app.id, name);
    }

    /// The name, with the package's own name for apk: the catalog that gives names is not signed, so what is
    /// really changed must be visible.
    fn shownName(buf: []u8, app: backend.App) []const u8 {
        if (app.source != .apk or std.mem.eql(u8, app.name, app.id)) return app.name;
        return std.fmt.bufPrint(buf, "{s} ({s})", .{ app.name, app.id }) catch app.id;
    }

    fn askRemove(self: *Store, name: []const u8, detail: [:0]const u8) void {
        var buf: [256]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&buf, "{s} {s}?", .{ common.tr("Remove"), name }, 0) catch common.tr("Remove this?");
        common.dialogs.choose(self.window.as(gtk.Window), title, detail, &.{ common.tr("Cancel"), common.tr("Remove") }, 0, Store, onRemoveAnswer, self);
    }

    /// The question names the packages the removal takes (the first 20, and how many more).
    fn onPreview(self: *Store, ok: bool, out: []const u8) void {
        self.preview_pending = false;
        if (self.busy) return;
        const index = backend.installedIndex(self.apps, self.remove_source, self.remove_id) orelse return;
        if (!ok) return common.dialogs.showError(self.window.as(gtk.Window), common.tr("Could not work out what would be removed"), common.proc.lastErrorDetail());
        var buf: [1000]u8 = undefined;
        self.askRemove(self.apps[index].name, backend.removedText(&buf, out));
    }

    fn onRemoveAnswer(self: *Store, answer: c_int) void {
        if (answer != 1 or self.busy) return;
        // The list may have been read again while the question was up: only the app it named is removed.
        const index = backend.installedIndex(self.apps, self.remove_source, self.remove_id) orelse return;
        const app = self.apps[index];
        var name_buf: [200]u8 = undefined;
        self.startChange(app.source, .remove, app.id, shownName(&name_buf, app));
        self.showApp(index);
    }

    pub fn updateAll(self: *Store) void {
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
        const owned_name = self.allocator.dupeSentinel(u8, name, 0) catch return;
        const owned_id = self.allocator.dupe(u8, id) catch return self.allocator.free(owned_name);
        const changing = self.allocator.create(Changing) catch {
            self.allocator.free(owned_name);
            self.allocator.free(owned_id);
            return;
        };
        changing.* = .{ .store = self, .guard = self.guard, .action = action, .source = source, .name = owned_name, .id = owned_id };
        self.changing = changing;
        self.busy = true;
        // The program stays until the change has ended, even with its window put away.
        if (self.window.as(gtk.Window).getApplication()) |app| app.as(gio.Application).hold();
        var buf: [300]u8 = undefined;
        const verb = switch (action) {
            .install => common.tr("Installing"),
            .remove => common.tr("Removing"),
            .upgrade, .upgrade_all => common.tr("Updating"),
        };
        self.showActivity(std.fmt.bufPrintSentinel(&buf, "{s} {s}…", .{ verb, name }, 0) catch "");
        // A command run as root cannot be stopped safely from here.
        self.cancel.as(gtk.Widget).setVisible(@intFromBool(!change.needs_root));
        self.cancel.as(gtk.Widget).setSensitive(1);
        self.logCommand(change.argv);
        if (change.needs_root) {
            var reason_buf: [300]u8 = undefined;
            const reason = std.fmt.bufPrint(&reason_buf, "{s} {s}", .{ switch (action) {
                .install => "Install",
                .remove => "Remove",
                .upgrade, .upgrade_all => "Update",
            }, name }) catch "Change software";
            common.elevate.runCapture(self.window.as(gtk.Window), reason, change.argv, Changing, onChanged, changing);
        } else {
            // No root: the tool asks for what it needs itself (flatpak, through polkit: so never --noninteractive,
            // which makes flatpak refuse instead of asking the agent).
            self.runCancellable(changing, change.argv);
        }
    }

    /// Runs `argv` keeping hold of the process, so Cancel can stop it.
    fn runCancellable(self: *Store, changing: *Changing, argv: []const []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const z = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return finishChange(changing, .failed, "out of memory");
        for (argv, z) |word, *slot| slot.* = (a.dupeSentinel(u8, word, 0) catch return finishChange(changing, .failed, "out of memory")).ptr;
        var err: ?*glib.Error = null;
        const process = gio.Subprocess.newv(@ptrCast(z.ptr), .{ .stdout_pipe = true, .stderr_merge = true }, &err) orelse {
            finishChange(changing, .failed, if (err) |e| std.mem.span(e.f_message orelse "could not start") else "could not start");
            if (err) |e| e.free();
            return;
        };
        changing.process = process;
        // Held for the callback: the window may be gone by then.
        self.guard.hold();
        process.communicateAsync(null, null, onPlainDone, changing);
    }

    fn onPlainDone(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const changing: *Changing = @ptrCast(@alignCast(data.?));
        const guard = changing.guard;
        const process = changing.process.?;
        var out: ?*glib.Bytes = null;
        var err: ?*glib.Error = null;
        const finished = process.communicateFinish(result, @ptrCast(&out), null, &err) != 0;
        if (err) |e| e.free();
        defer if (out) |b| b.unref();
        if (guard.dead) return guard.release();
        guard.release();
        const self = changing.store;
        var text: []const u8 = "";
        if (out) |b| {
            var len: usize = 0;
            if (b.getData(&len)) |p| text = @as([*]const u8, @ptrCast(p))[0..len];
        }
        const ok = finished and process.getIfExited() != 0 and process.getExitStatus() == 0;
        self.logText(text);
        var reason: [600]u8 = undefined;
        const why = common.proc.reasonDetail(&reason, text) orelse "";
        finishChange(changing, if (changing.cancelled) .cancelled else if (ok) .ok else .failed, why);
    }

    fn onCancel(button: *gtk.Button, self: *Store) callconv(.c) void {
        const changing = self.changing orelse return;
        const process = changing.process orelse return;
        changing.cancelled = true;
        button.as(gtk.Widget).setSensitive(0);
        process.sendSignal(2); // SIGINT: what Ctrl+C sends
    }

    fn onChanged(changing: *Changing, outcome: common.elevate.Outcome, message: []const u8) void {
        finishChange(changing, outcome, message);
    }

    fn finishChange(changing: *Changing, outcome: common.elevate.Outcome, message: []const u8) void {
        const self = changing.store;
        // With the window gone the store is being freed, which frees `changing` too.
        if (self.closed) return;
        const name = changing.name;
        const action = changing.action;
        const window = self.window.as(gtk.Window);
        const application = window.getApplication();
        defer if (application) |app| app.as(gio.Application).release();
        // With root the command's own output comes on success; on failure, why.
        if (message.len > 0) self.logText(message);
        if (outcome == .cancelled) self.logText("(cancelled)");
        self.changing = null;
        defer changing.destroy();
        self.busy = false;
        self.showActivity(null);
        var text_buf: [300]u8 = undefined;
        var result: ?[:0]const u8 = null;
        switch (outcome) {
            .cancelled => self.upgrade_from = providers.len,
            .failed => self.upgrade_from = providers.len,
            .ok => {
                // apk ends well also when it keeps a package because others need it.
                const kept = action == .remove and changing.source == .apk and std.mem.indexOf(u8, message, "not removed due to") != null;
                // The page says so at once; reading the lists again takes a while.
                if (kept) {} else if (self.indexOf(changing.source, changing.id)) |i| {
                    self.builder.apps.items[i].installed = action != .remove;
                    self.builder.apps.items[i].update_available = false;
                }
                result = std.fmt.bufPrintSentinel(&text_buf, "{s}: {s}", .{ name, switch (action) {
                    .install => common.tr("installed"),
                    .remove => if (kept) common.tr("not removed: other packages still need it") else common.tr("removed"),
                    .upgrade => common.tr("updated"),
                    .upgrade_all => common.tr("done"),
                } }, 0) catch common.tr("Done");
                self.showResult(result.?);
            },
        }
        var what_buf: [600]u8 = undefined;
        const what = std.fmt.bufPrintSentinel(&what_buf, "{s} {s}", .{ switch (action) {
            .install => common.tr("Could not install"),
            .remove => common.tr("Could not remove"),
            .upgrade, .upgrade_all => common.tr("Could not update"),
        }, name }, 0) catch common.tr("The change failed");
        if (action == .upgrade_all and outcome == .ok and self.upgrade_from < providers.len) {
            self.nextUpgrade();
            if (self.busy) return;
        }
        // Its window was put away: say how it went, and end.
        if (window.as(gtk.Widget).getVisible() == 0) {
            if (result) |r| common.notify.send(common.tr("Software"), r, "system-software-install") else if (outcome == .failed) common.notify.send(what, "", "dialog-error");
            window.destroy();
            return;
        }
        if (outcome == .failed) {
            var detail_buf: [600]u8 = undefined;
            common.dialogs.showError(window, what, common.proc.reasonDetail(&detail_buf, message));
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
        \\  apt       the same on Debian and Ubuntu
        \\  flatpak   Flathub; changes are authorised through polkit
        \\
        \\In the window: Home, categories, Installed and Updates in the sidebar,
        \\search (every word must match name, summary or ID), "Show libraries and tools"
        \\for libraries and tools, Output for the commands' messages.
        \\Firmware (when fwupdmgr is installed) lists and installs updates.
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
    _ = @import("licenses.zig");
    _ = @import("apk.zig");
    _ = @import("apt.zig");
    _ = @import("firmware.zig");
    _ = @import("flatpak.zig");
    _ = @import("appstream.zig");
    _ = @import("pages.zig");
}
