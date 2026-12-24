// SPDX-License-Identifier: GPL-2.0-or-later
//! Settings > Printers, one page: a card for each printer (name, status, what it reports, jobs waiting),
//! then the printers found on the network and on USB, each added with one click, and why there is none
//! when there is none. A window for one printer holds its details, options and queue. Everything goes through CUPS' command-line
//! tools (see printerparse.zig); changes that need the administrator go through `common.elevate`,
//! the user's own choices (default printer, print options) do not.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const c_locale = @import("hardware.zig").c_locale;
const hw = @import("hardware.zig");
const hwp = @import("hwpages.zig");
const pp = @import("printerparse.zig");
const win = @import("window.zig");

const gpa = std.heap.c_allocator;

fn dupeZ(a: std.mem.Allocator, text: []const u8) [:0]u8 {
    return a.dupeSentinel(u8, text, 0) catch @panic("out of memory");
}

fn stateText(s: pp.State) [:0]const u8 {
    return switch (s) {
        .idle => common.tr("Ready"),
        .printing => common.tr("Printing"),
        .paused => common.tr("Paused"),
    };
}

/// A window of the page's own kind: transient to Settings, closed with Escape.
fn newWindow(parent: *gtk.Window, title: [:0]const u8, width: c_int, height: c_int) *gtk.Window {
    const window = gtk.Window.new();
    window.setTitle(title);
    window.setTransientFor(parent);
    window.setDefaultSize(width, height);
    window.as(gtk.Widget).addCssClass("dkde");
    common.dialogs.closeOnEscape(window);
    return window;
}

fn scrolled(child: *gtk.Widget) *gtk.ScrolledWindow {
    const sw = gtk.ScrolledWindow.new();
    sw.setPolicy(.never, .automatic);
    sw.as(gtk.Widget).setVexpand(1);
    sw.setChild(child);
    return sw;
}

fn padded(box: *gtk.Box) void {
    const w = box.as(gtk.Widget);
    w.setMarginTop(16);
    w.setMarginBottom(16);
    w.setMarginStart(16);
    w.setMarginEnd(16);
}

fn entryText(editable: *gtk.Entry) []const u8 {
    return std.mem.span(editable.as(gtk.Editable).getText());
}

// ============================================================================================
// The page: one card for each printer
// ============================================================================================

pub const PrintersPage = struct {
    window: *win.SettingsWindow,
    guard: *hw.Guard(PrintersPage) = undefined,
    list: *gtk.Box,
    status: *gtk.Label,
    arena: std.heap.ArenaAllocator,
    long_out: ?[]u8 = null,
    default_out: ?[]u8 = null,
    timer: c_uint = 0,
    mapped: bool = false,
    /// What each printer reported about itself (`ipptool -tv`), by queue name: ink levels, make and
    /// model, whether it is shared. Names and text are owned here.
    ink: std.StringHashMapUnmanaged([]u8) = .empty,
    /// The queues of the last listing and their descriptions, for the probe that goes through them.
    probe_names: std.ArrayList([]u8) = .empty,
    probe_descriptions: std.ArrayList([]u8) = .empty,
    probe_index: usize = 0,
    probing: bool = false,
    /// Counts the listings of queues; `probe_listing` is the one the running probe goes through.
    listing: u32 = 0,
    probe_listing: u32 = 0,
    probe_queue_out: ?[]u8 = null,
    probe_direct_uri: ?[]u8 = null,
    found_out: ?[]u8 = null,
    jobs_out: ?[]u8 = null,
    share_switch: *gtk.Switch = undefined,
    share_updating: bool = false,
    share_on: bool = false,
    ink_timer: c_uint = 0,

    // ---- finding printers to add ----
    /// The page is gone; a command run as administrator may still point here.
    closed: bool = false,
    found_box: *gtk.Box = undefined,
    search_status: *gtk.Label = undefined,
    spinner: *gtk.Spinner = undefined,
    again: *gtk.Button = undefined,
    address: *gtk.Entry = undefined,
    /// Commands of the running search still to answer.
    searching: u8 = 0,
    searched: bool = false,
    net_out: ?[]u8 = null,
    local_out: ?[]u8 = null,
    queues_out: ?[]u8 = null,
    /// `lpinfo` said no: only the administrator may look at USB here.
    local_refused: bool = false,
    scheduler_down: bool = false,
    search_arena: std.heap.ArenaAllocator,
    /// The printer being added, for the driver question if adding fails.
    adding_uri: ?[]u8 = null,
    adding_title: ?[]u8 = null,
    adding_name: ?[]u8 = null,
    /// One printer is added at a time: the two slots above belong to it.
    adding: bool = false,

    pub fn build(window: *win.SettingsWindow) *gtk.Box {
        const page = win.SettingsWindow.newPage(common.tr("Printers"));
        if (!hw.hasProgram("lpstat")) {
            _ = hwp.note(page, common.tr("Printer settings need CUPS. Install the package cups (and cups-client) and start cupsd."));
            return page;
        }
        const self = gpa.create(PrintersPage) catch @panic("OOM");
        self.* = .{
            .window = window,
            .list = gtk.Box.new(.vertical, 8),
            .status = gtk.Label.new(""),
            .arena = std.heap.ArenaAllocator.init(gpa),
            .search_arena = std.heap.ArenaAllocator.init(gpa),
            .found_box = gtk.Box.new(.vertical, 8),
            .search_status = gtk.Label.new(""),
            .spinner = gtk.Spinner.new(),
            .again = undefined,
            .address = gtk.Entry.new(),
        };
        self.guard = hw.Guard(PrintersPage).create(self);
        for ([_]*gtk.Label{ self.status, self.search_status }) |l| {
            l.setXalign(0);
            l.setWrap(1);
            l.as(gtk.Widget).addCssClass("dim-label");
        }

        win.SettingsWindow.addSection(page, common.tr("Your printers"));
        page.append(self.status.as(gtk.Widget));
        page.append(self.list.as(gtk.Widget));

        win.SettingsWindow.addSection(page, common.tr("Add a printer"));
        const bar = gtk.Box.new(.horizontal, 8);
        self.search_status.as(gtk.Widget).setHexpand(1);
        self.again = hwp.button(PrintersPage, self, common.tr("Search again"), onRefresh, "", "");
        bar.append(self.spinner.as(gtk.Widget));
        bar.append(self.search_status.as(gtk.Widget));
        bar.append(self.again.as(gtk.Widget));
        page.append(bar.as(gtk.Widget));
        page.append(self.found_box.as(gtk.Widget));

        const by_address = gtk.Box.new(.horizontal, 8);
        self.address.setPlaceholderText(common.tr("192.168.1.20 or ipp://\u{2026}"));
        self.address.as(gtk.Editable).setWidthChars(26);
        _ = gtk.Entry.signals.activate.connect(self.address, *PrintersPage, &onAddressActivated, self, .{});
        by_address.append(self.address.as(gtk.Widget));
        by_address.append(hwp.button(PrintersPage, self, common.tr("Add"), onAddAddress, "", "").as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Add by address"), common.tr("For a network printer that is not listed. Its own screen or your router shows the address."), by_address.as(gtk.Widget));

        win.SettingsWindow.addSection(page, common.tr("Sharing"));
        self.share_switch = gtk.Switch.new();
        self.share_switch.as(gtk.Widget).setValign(.center);
        common.elevate.gate(self.share_switch.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(self.share_switch, *PrintersPage, &onShareToggled, self, .{ .detail = "active" });
        win.SettingsWindow.addRowDesc(page, common.tr("Share printers on this network"), common.tr("Other computers can then print to the printers you choose to share. Your firewall must allow port 631."), self.share_switch.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *PrintersPage, &onDestroy, self, .{});
        _ = gtk.Widget.signals.map.connect(page, *PrintersPage, &onMap, self, .{});
        _ = gtk.Widget.signals.unmap.connect(page, *PrintersPage, &onUnmap, self, .{});
        return page;
    }

    fn onDestroy(_: *gtk.Box, self: *PrintersPage) callconv(.c) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        if (self.ink_timer != 0) _ = glib.Source.remove(self.ink_timer);
        self.guard.kill();
        self.closed = true;
        common.elevate.whenIdle(freeSelf, self);
    }

    fn freeSelf(data: *anyopaque) void {
        const self: *PrintersPage = @ptrCast(@alignCast(data));
        for ([_]?[]u8{ self.net_out, self.local_out, self.queues_out, self.adding_uri, self.adding_title, self.adding_name }) |o| if (o) |m| gpa.free(m);
        self.search_arena.deinit();
        if (self.long_out) |o| gpa.free(o);
        if (self.default_out) |o| gpa.free(o);
        if (self.jobs_out) |o| gpa.free(o);
        if (self.found_out) |o| gpa.free(o);
        if (self.probe_queue_out) |o| gpa.free(o);
        if (self.probe_direct_uri) |o| gpa.free(o);
        var it = self.ink.iterator();
        while (it.next()) |e| {
            gpa.free(e.key_ptr.*);
            gpa.free(e.value_ptr.*);
        }
        self.ink.deinit(gpa);
        self.clearProbeNames();
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn clearProbeNames(self: *PrintersPage) void {
        for (self.probe_names.items) |n| gpa.free(n);
        for (self.probe_descriptions.items) |n| gpa.free(n);
        self.probe_names.deinit(gpa);
        self.probe_descriptions.deinit(gpa);
        self.probe_names = .empty;
        self.probe_descriptions = .empty;
    }

    fn onMap(_: *gtk.Box, self: *PrintersPage) callconv(.c) void {
        self.mapped = true;
        self.refresh();
        // Jobs finish and printers run out of paper while the page is open.
        if (self.timer == 0) self.timer = glib.timeoutAddSeconds(6, onTimer, self);
        // Ink levels change slowly, and each look at a printer costs a few seconds.
        if (self.ink_timer == 0) self.ink_timer = glib.timeoutAddSeconds(60, onInkTimer, self);
        self.readSharing();
        if (!self.searched) self.search();
    }

    fn onUnmap(_: *gtk.Box, self: *PrintersPage) callconv(.c) void {
        self.mapped = false;
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
        if (self.ink_timer != 0) _ = glib.Source.remove(self.ink_timer);
        self.ink_timer = 0;
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *PrintersPage = @ptrCast(@alignCast(data.?));
        if (!self.mapped) {
            self.timer = 0;
            return 0;
        }
        self.refresh();
        return 1;
    }

    fn onInkTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *PrintersPage = @ptrCast(@alignCast(data.?));
        if (!self.mapped) {
            self.ink_timer = 0;
            return 0;
        }
        self.startProbe();
        return 1;
    }

    fn onRefresh(self: *PrintersPage, _: []const u8, _: []const u8) void {
        self.search();
        self.refresh();
        self.startProbe();
        self.readSharing();
    }

    // ---- sharing, for the whole computer ----

    fn readSharing(self: *PrintersPage) void {
        if (!hw.hasProgram("cupsctl")) return;
        hw.run(PrintersPage, self.guard, &.{"cupsctl"}, onSharing);
    }

    fn onSharing(self: *PrintersPage, ok: bool, out: []const u8) void {
        if (!ok) return;
        self.share_on = pp.sharingOn(out);
        self.share_updating = true;
        self.share_switch.setActive(@intFromBool(self.share_on));
        self.share_updating = false;
    }

    fn onShareToggled(sw: *gtk.Switch, _: *gobject.ParamSpec, self: *PrintersPage) callconv(.c) void {
        if (self.share_updating) return;
        const on = sw.getActive() != 0;
        if (on == self.share_on) return;
        common.elevate.run(self.window.window.as(gtk.Window), if (on) common.tr("Share printers on this network.") else common.tr("Stop sharing printers."), &.{ "cupsctl", if (on) "--share-printers" else "--no-share-printers" }, "", PrintersPage, onShareDone, self);
    }

    fn onShareDone(self: *PrintersPage, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) return;
        if (outcome == .failed) hwp.showError(self.window.window.as(gtk.Window), common.tr("Sharing could not be changed"), message);
        // Back to what the server says, whatever happened.
        self.readSharing();
        self.startProbe();
    }

    // ---- what each printer says about itself: ink, model, sharing ----

    /// Looks at every printer in turn: its queue first (CUPS asks the printer), and for a USB printer
    /// that the queue knows nothing more about, the printer's own address found on the network
    /// (ipp-usb makes one), where its ink levels are.
    pub fn startProbe(self: *PrintersPage) void {
        if (self.probing or self.probe_names.items.len == 0) return;
        self.probing = true;
        self.probe_index = 0;
        self.probe_listing = self.listing;
        if (hw.hasProgram("ippfind") and hw.hasProgram("ipptool")) {
            hw.run(PrintersPage, self.guard, &.{ "ippfind", "-T", "3", "_ipp._tcp", "_ipps._tcp", "--exec", "echo", "{service_name}|{service_uri}|{txt_ty}", ";" }, onProbeFound);
        } else self.probing = false;
    }

    /// Whether the queues changed under the running probe: its answer and its place in the list are then
    /// about another list, so it starts again.
    fn probeOutdated(self: *PrintersPage) bool {
        if (self.probe_listing == self.listing) return false;
        self.probing = false;
        self.startProbe();
        return true;
    }

    fn onProbeFound(self: *PrintersPage, _: bool, out: []const u8) void {
        if (self.probeOutdated()) return;
        if (self.found_out) |o| gpa.free(o);
        self.found_out = gpa.dupe(u8, out) catch null;
        self.probeNext();
    }

    fn probeNext(self: *PrintersPage) void {
        while (self.probe_index < self.probe_names.items.len) {
            const name = self.probe_names.items[self.probe_index];
            // The name goes into an address: only what CUPS itself allows in a queue name.
            var safe = name.len > 0;
            for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') {
                safe = false;
            };
            if (!safe) {
                self.probe_index += 1;
                continue;
            }
            var uri_buf: [200]u8 = undefined;
            const uri = std.fmt.bufPrint(&uri_buf, "ipp://localhost/printers/{s}", .{name}) catch {
                self.probe_index += 1;
                continue;
            };
            hw.run(PrintersPage, self.guard, &.{ "ipptool", "-tv", uri, "get-printer-attributes.test" }, onProbeQueue);
            return;
        }
        self.probing = false;
        self.renderCards();
    }

    fn onProbeQueue(self: *PrintersPage, _: bool, out: []const u8) void {
        if (self.probeOutdated()) return;
        if (self.probe_queue_out) |o| gpa.free(o);
        self.probe_queue_out = gpa.dupe(u8, out) catch null;
        const markers_known = pp.ippValue(out, "marker-levels") != null;
        if (!markers_known and self.probe_index < self.probe_descriptions.items.len) {
            const a = self.arena.allocator();
            const found = pp.parseFound(a, self.found_out orelse "") catch &.{};
            const description = self.probe_descriptions.items[self.probe_index];
            for (found) |f| if (std.mem.eql(u8, f.name, description)) {
                if (self.probe_direct_uri) |o| gpa.free(o);
                self.probe_direct_uri = gpa.dupe(u8, f.uri) catch null;
                hw.run(PrintersPage, self.guard, &.{ "ipptool", "-tv", f.uri, "get-printer-attributes.test" }, onProbeDirect);
                return;
            };
        }
        if (self.probe_direct_uri) |o| gpa.free(o);
        self.probe_direct_uri = null;
        self.keepProbe("");
    }

    fn onProbeDirect(self: *PrintersPage, _: bool, out: []const u8) void {
        if (self.probeOutdated()) return;
        self.keepProbe(out);
    }

    /// Stores the queue's answer and, when there is one, the printer's own after it.
    fn keepProbe(self: *PrintersPage, direct: []const u8) void {
        const name = self.probe_names.items[self.probe_index];
        const queue = self.probe_queue_out orelse "";
        // The printer's own address goes between the two answers, for what is asked of it directly.
        const uri = if (direct.len > 0) (self.probe_direct_uri orelse "") else "";
        const joined = std.fmt.allocPrint(gpa, "{s}\n#direct-uri={s}\n{s}", .{ queue, uri, direct }) catch null;
        if (joined) |text| {
            if (self.ink.fetchRemove(name)) |old| {
                gpa.free(old.key);
                gpa.free(old.value);
            }
            const key = gpa.dupe(u8, name) catch {
                gpa.free(text);
                self.probe_index += 1;
                return self.probeNext();
            };
            self.ink.put(gpa, key, text) catch {
                gpa.free(key);
                gpa.free(text);
            };
        }
        self.probe_index += 1;
        self.probeNext();
    }

    /// What `name` reported about itself, or "".
    pub fn aboutPrinter(self: *const PrintersPage, name: []const u8) []const u8 {
        return self.ink.get(name) orelse "";
    }

    pub fn refresh(self: *PrintersPage) void {
        hw.run(PrintersPage, self.guard, &(c_locale ++ [_][]const u8{ "lpstat", "-l", "-p" }), onList);
    }

    fn onList(self: *PrintersPage, ok: bool, out: []const u8) void {
        if (self.long_out) |o| gpa.free(o);
        self.long_out = if (ok) gpa.dupe(u8, out) catch null else null;
        hw.run(PrintersPage, self.guard, &(c_locale ++ [_][]const u8{ "lpstat", "-d" }), onDefault);
    }

    fn onDefault(self: *PrintersPage, _: bool, out: []const u8) void {
        if (self.default_out) |o| gpa.free(o);
        self.default_out = gpa.dupe(u8, out) catch null;
        hw.run(PrintersPage, self.guard, &(c_locale ++ [_][]const u8{ "lpstat", "-W", "not-completed", "-o" }), onJobs);
    }

    fn onJobs(self: *PrintersPage, _: bool, out: []const u8) void {
        if (self.jobs_out) |o| gpa.free(o);
        self.jobs_out = gpa.dupe(u8, out) catch null;
        self.renderCards();
        // The first time, and when printers came or went: ask each what it says about itself.
        self.noteQueues();
    }

    /// Keeps the queue names for the probe; starts it when the set changed or nothing is known yet.
    fn noteQueues(self: *PrintersPage) void {
        const a = self.arena.allocator();
        const printers = pp.parsePrinters(a, self.long_out orelse "") catch return;
        var same = printers.len == self.probe_names.items.len;
        if (same) for (printers, 0..) |p, i| {
            if (!std.mem.eql(u8, p.name, self.probe_names.items[i])) same = false;
        };
        if (same) return;
        self.listing +%= 1;
        self.clearProbeNames();
        for (printers) |p| {
            self.probe_names.append(gpa, gpa.dupe(u8, p.name) catch continue) catch {};
            self.probe_descriptions.append(gpa, gpa.dupe(u8, p.description) catch continue) catch {};
        }
        self.startProbe();
    }

    fn renderCards(self: *PrintersPage) void {
        const out = self.jobs_out orelse "";
        hwp.clear(self.list);
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const printers = pp.parsePrinters(a, self.long_out orelse "") catch &.{};
        if (printers.len == 0) {
            self.status.setText(common.tr("No printers are set up yet."));
            self.status.as(gtk.Widget).setVisible(1);
            return;
        }
        self.status.setText("");
        self.status.as(gtk.Widget).setVisible(0);
        const jobs = pp.parseJobs(a, out) catch &.{};
        const default_name = pp.parseDefault(self.default_out orelse "");
        for (printers) |p| {
            var waiting: usize = 0;
            for (jobs) |j| if (belongsTo(j.id, p.name)) {
                waiting += 1;
            };
            const is_default = default_name != null and std.mem.eql(u8, default_name.?, p.name);
            self.card(a, p, is_default, waiting);
        }
    }

    fn card(self: *PrintersPage, a: std.mem.Allocator, p: pp.Printer, is_default: bool, waiting: usize) void {
        const row = gtk.Box.new(.horizontal, 12);
        row.as(gtk.Widget).addCssClass("dkde-setting-row");
        const icon = gtk.Image.newFromIconName("printer-symbolic");
        icon.setPixelSize(32);
        row.append(icon.as(gtk.Widget));

        const texts = gtk.Box.new(.vertical, 2);
        texts.as(gtk.Widget).setHexpand(1);
        const title = if (p.description.len > 0) p.description else p.name;
        const name = gtk.Label.new(dupeZ(a, title).ptr);
        name.setXalign(0);
        name.setEllipsize(.end);
        name.as(gtk.Widget).addCssClass("heading");
        texts.append(name.as(gtk.Widget));

        var line: std.ArrayList(u8) = .empty;
        line.appendSlice(a, stateText(p.state)) catch {};
        if (waiting > 0) line.print(a, ", {d} {s}", .{ waiting, if (waiting == 1) "job waiting" else "jobs waiting" }) catch {};
        if (p.location.len > 0) line.print(a, " \u{2014} {s}", .{p.location}) catch {};
        if (is_default) line.appendSlice(a, " \u{2014} default") catch {};
        const sub = gtk.Label.new(dupeZ(a, line.items).ptr);
        sub.setXalign(0);
        sub.setEllipsize(.end);
        sub.as(gtk.Widget).addCssClass("dim-label");
        texts.append(sub.as(gtk.Widget));

        // What the printer reports, in words: toner, paper, a jam.
        var alerts = std.mem.tokenizeAny(u8, p.alerts, ", ");
        var said: std.ArrayList(u8) = .empty;
        while (alerts.next()) |code| {
            if (said.items.len > 0) said.appendSlice(a, ", ") catch {};
            said.appendSlice(a, pp.alertText(code)) catch {};
        }
        if (p.state == .paused and said.items.len == 0 and p.reason.len > 0) said.appendSlice(a, p.reason) catch {};
        const markers = pp.parseMarkers(a, self.aboutPrinter(p.name)) catch &.{};
        for (markers) |m| if (pp.isLow(m)) {
            if (said.items.len > 0) said.appendSlice(a, ", ") catch {};
            said.print(a, "{s} is low ({d}%)", .{ if (m.name.len > 0) m.name else "Ink", m.level }) catch {};
        };
        if (said.items.len > 0) {
            const alert = gtk.Label.new(dupeZ(a, said.items).ptr);
            alert.setXalign(0);
            alert.setWrap(1);
            alert.as(gtk.Widget).addCssClass("error");
            texts.append(alert.as(gtk.Widget));
        }
        if (inkBars(a, markers, 70)) |bars| texts.append(bars.as(gtk.Widget));
        row.append(texts.as(gtk.Widget));

        const buttons = gtk.Box.new(.horizontal, 6);
        buttons.as(gtk.Widget).setValign(.center);
        if (!is_default) buttons.append(hwp.button(PrintersPage, self, common.tr("Make default"), onMakeDefault, p.name, "").as(gtk.Widget));
        buttons.append(hwp.button(PrintersPage, self, common.tr("Test page"), onTest, p.name, "").as(gtk.Widget));
        buttons.append(hwp.button(PrintersPage, self, common.tr("Queue"), onQueue, p.name, "").as(gtk.Widget));
        buttons.append(hwp.button(PrintersPage, self, common.tr("Settings\u{2026}"), onSettings, p.name, "").as(gtk.Widget));
        row.append(buttons.as(gtk.Widget));
        self.list.append(row.as(gtk.Widget));
    }

    fn onMakeDefault(self: *PrintersPage, name: []const u8, _: []const u8) void {
        hw.run(PrintersPage, self.guard, &.{ "lpoptions", "-d", name }, onDone);
    }

    fn onTest(self: *PrintersPage, name: []const u8, _: []const u8) void {
        const path = testPagePath() orelse return;
        defer gpa.free(path);
        hw.run(PrintersPage, self.guard, &.{ "lp", "-d", name, path }, onDone);
    }

    fn onDone(self: *PrintersPage, ok: bool, _: []const u8) void {
        if (!ok) hwp.showError(self.window.window.as(gtk.Window), common.tr("That did not work"), common.proc.lastError());
        self.refresh();
    }

    fn onSettings(self: *PrintersPage, name: []const u8, _: []const u8) void {
        PrinterWindow.open(self, name, 0);
    }

    fn onQueue(self: *PrintersPage, name: []const u8, _: []const u8) void {
        PrinterWindow.open(self, name, 2);
    }

    // ---- finding printers and adding them ----

    fn keep(slot: *?[]u8, text: []const u8) void {
        if (slot.*) |o| gpa.free(o);
        slot.* = gpa.dupe(u8, text) catch null;
    }

    /// Looks on the network, on USB and at what is set up already, all at once.
    fn search(self: *PrintersPage) void {
        if (self.searching > 0) return;
        self.searched = true;
        const network = hw.hasProgram("ippfind");
        const local = hw.hasProgram("lpinfo");
        self.searching = 2 + @as(u8, @intFromBool(network)) + @intFromBool(local);
        self.again.as(gtk.Widget).setSensitive(0);
        self.spinner.start();
        self.spinner.as(gtk.Widget).setVisible(1);
        self.search_status.setText(common.tr("Looking for printers on the network and USB\u{2026}"));
        hw.run(PrintersPage, self.guard, &(c_locale ++ [_][]const u8{ "lpstat", "-r" }), onScheduler);
        hw.run(PrintersPage, self.guard, &(c_locale ++ [_][]const u8{ "lpstat", "-v" }), onQueues);
        if (network) hw.run(PrintersPage, self.guard, &.{ "ippfind", "-T", "4", "_ipp._tcp", "_ipps._tcp", "--exec", "echo", "{service_name}|{service_uri}|{txt_ty}", ";" }, onNetwork);
        if (local) hw.run(PrintersPage, self.guard, &.{ "lpinfo", "--include-schemes", "usb,hp", "-v" }, onLocal);
    }

    fn onScheduler(self: *PrintersPage, ok: bool, out: []const u8) void {
        self.scheduler_down = !ok or std.mem.indexOf(u8, out, "not running") != null;
        self.answered();
    }

    fn onQueues(self: *PrintersPage, _: bool, out: []const u8) void {
        keep(&self.queues_out, out);
        self.answered();
    }

    fn onNetwork(self: *PrintersPage, _: bool, out: []const u8) void {
        keep(&self.net_out, out);
        self.answered();
    }

    fn onLocal(self: *PrintersPage, ok: bool, out: []const u8) void {
        self.local_refused = !ok;
        keep(&self.local_out, out);
        self.answered();
    }

    fn answered(self: *PrintersPage) void {
        self.searching -= 1;
        if (self.searching > 0) return;
        self.spinner.stop();
        self.spinner.as(gtk.Widget).setVisible(0);
        self.again.as(gtk.Widget).setSensitive(1);
        self.showFound();
    }

    fn advice(self: *PrintersPage, text: []const u8) void {
        _ = hwp.note(self.found_box, dupeZ(self.search_arena.allocator(), text));
    }

    fn showFound(self: *PrintersPage) void {
        hwp.clear(self.found_box);
        _ = self.search_arena.reset(.retain_capacity);
        const a = self.search_arena.allocator();
        const net = pp.parseFound(a, self.net_out orelse "") catch &.{};
        const local = pp.parseDevices(a, self.local_out orelse "") catch &.{};
        const found = pp.candidates(a, net, local, self.queues_out orelse "") catch &.{};
        for (found) |f| self.foundRow(f);
        const plugged = usbPrinters(a);
        var usb_listed = false;
        for (net) |f| usb_listed = usb_listed or std.mem.indexOf(u8, f.name, "(USB)") != null;
        usb_listed = usb_listed or local.len > 0;

        self.search_status.setText(if (found.len > 0) common.tr("Ready to add:") else common.tr("No new printers found."));
        if (self.scheduler_down) self.advice(common.tr("The printing service (CUPS) is not running, so no printer can be added. Start the cups service, then search again."));
        if (!hw.hasProgram("ippfind")) self.advice(common.tr("Network printers cannot be searched for: install the cups-ipp-utils package."));
        // Say what this computer sees on USB: the difference between a cable and a driver.
        if (plugged.len > 0 and !usb_listed) {
            for (plugged) |name| self.advice(std.fmt.allocPrint(a, "{s} is plugged in by USB, but CUPS offers no way to reach it. Install ipp-usb (or hplip for HP), then unplug it and plug it in again.", .{name}) catch continue);
        } else if (found.len == 0 and plugged.len == 0) {
            self.advice(common.tr("USB: this computer does not detect a printer. Check that it is switched on, try another cable (the usual cause) and a port directly on the computer."));
            self.advice(common.tr("Network or Wi\u{2011}Fi: the printer must be on the same network as this computer, and a firewall must allow discovery (mDNS, port 5353)."));
        }
        if (self.local_refused) self.found_box.append(hwp.button(PrintersPage, self, common.tr("Look for USB printers as administrator"), onUsb, "", "").as(gtk.Widget));
    }

    fn onUsb(self: *PrintersPage, _: []const u8, _: []const u8) void {
        common.elevate.runCapture(self.window.window.as(gtk.Window), common.tr("Look for printers connected to this computer."), &.{ "lpinfo", "--include-schemes", "usb,hp", "-v" }, PrintersPage, onUsbFound, self);
    }

    fn onUsbFound(self: *PrintersPage, outcome: common.elevate.Outcome, out: []const u8) void {
        if (self.closed or outcome != .ok) return;
        self.local_refused = false;
        keep(&self.local_out, out);
        self.showFound();
    }

    fn foundRow(self: *PrintersPage, f: pp.Candidate) void {
        const a = self.search_arena.allocator();
        const r = gtk.Box.new(.horizontal, 12);
        r.as(gtk.Widget).addCssClass("dkde-setting-row");
        const icon = gtk.Image.newFromIconName("printer-symbolic");
        icon.setPixelSize(32);
        r.append(icon.as(gtk.Widget));
        const texts = gtk.Box.new(.vertical, 2);
        texts.as(gtk.Widget).setHexpand(1);
        const n = gtk.Label.new(dupeZ(a, f.name).ptr);
        n.setXalign(0);
        n.setEllipsize(.end);
        n.as(gtk.Widget).addCssClass("heading");
        texts.append(n.as(gtk.Widget));
        const d = gtk.Label.new(if (f.usb) common.tr("Connected by USB") else common.tr("On your network"));
        d.setXalign(0);
        d.as(gtk.Widget).addCssClass("dim-label");
        texts.append(d.as(gtk.Widget));
        r.append(texts.as(gtk.Widget));
        r.as(gtk.Widget).setTooltipText(dupeZ(a, f.uri).ptr);
        const driver = hwp.button(PrintersPage, self, common.tr("Choose driver\u{2026}"), onPickDriver, f.uri, f.name);
        driver.as(gtk.Widget).addCssClass("flat");
        driver.as(gtk.Widget).setValign(.center);
        r.append(driver.as(gtk.Widget));
        const add_button = hwp.button(PrintersPage, self, common.tr("Add"), onAddFound, f.uri, f.name);
        add_button.as(gtk.Widget).addCssClass("suggested-action");
        add_button.as(gtk.Widget).setValign(.center);
        r.append(add_button.as(gtk.Widget));
        self.found_box.append(r.as(gtk.Widget));
    }

    fn onPickDriver(self: *PrintersPage, uri: []const u8, title: []const u8) void {
        DriverWindow.open(self, title, uri, title, self.window.window.as(gtk.Window));
    }

    fn onAddFound(self: *PrintersPage, uri: []const u8, title: []const u8) void {
        self.add(uri, title);
    }

    fn onAddressActivated(_: *gtk.Entry, self: *PrintersPage) callconv(.c) void {
        self.onAddAddress("", "");
    }

    fn onAddAddress(self: *PrintersPage, _: []const u8, _: []const u8) void {
        var buf: [300]u8 = undefined;
        const typed = entryText(self.address);
        if (std.mem.trim(u8, typed, " ").len == 0) return;
        const uri = pp.addressUri(&buf, typed) orelse return hwp.showError(self.window.window.as(gtk.Window), common.tr("That is not a printer address"), "Type an IP address, a host name, or an address such as ipp://host/ipp/print.");
        // The host names it: ipp://host/ipp/print -> host.
        const after = if (std.mem.indexOf(u8, uri, "://")) |i| uri[i + 3 ..] else uri;
        self.add(uri, after[0 .. std.mem.indexOfAny(u8, after, "/:?") orelse after.len]);
    }

    /// "everywhere" is driverless IPP, which most printers made in the last decade speak.
    fn add(self: *PrintersPage, uri: []const u8, title: []const u8) void {
        if (self.adding) return hwp.showError(self.window.window.as(gtk.Window), common.tr("A printer is being added"), "Wait until it is done, then add the next one.");
        self.adding = true;
        keep(&self.adding_uri, uri);
        keep(&self.adding_title, title);
        var name_buf: [64]u8 = undefined;
        const name = pp.freeQueueName(&name_buf, title, self.probe_names.items);
        keep(&self.adding_name, name);
        common.elevate.run(self.window.window.as(gtk.Window), common.tr("Add a printer."), &.{ "lpadmin", "-p", name, "-E", "-v", uri, "-m", "everywhere", "-D", title }, "", PrintersPage, onAdded, self);
    }

    fn onAdded(self: *PrintersPage, outcome: common.elevate.Outcome, message: []const u8) void {
        self.adding = false;
        if (self.closed) return;
        const window = self.window.window.as(gtk.Window);
        if (outcome == .failed) {
            hwp.showError(window, common.tr("The printer needs a driver"), message);
            const title = self.adding_title orelse return;
            DriverWindow.open(self, title, self.adding_uri orelse return, title, window);
            return;
        }
        if (outcome != .ok) return;
        // Taken from now, also before the list of queues has been read again.
        if (self.adding_name) |n| {
            const name = gpa.dupe(u8, n) catch null;
            const description = gpa.dupe(u8, "") catch null;
            if (name != null and description != null) {
                self.probe_names.append(gpa, name.?) catch gpa.free(name.?);
                self.probe_descriptions.append(gpa, description.?) catch gpa.free(description.?);
            }
        }
        self.address.as(gtk.Editable).setText("");
        self.refresh();
        self.search();
    }
};

/// The names of the USB devices that say they are printers (interface class 7), driver or not.
fn usbPrinters(a: std.mem.Allocator) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const root = "/sys/bus/usb/devices";
    var err: ?*glib.Error = null;
    const dir = glib.Dir.open(root, 0, &err) orelse {
        if (err) |e| e.free();
        return &.{};
    };
    defer dir.close();
    var seen: std.ArrayList([]const u8) = .empty;
    while (true) {
        const z = @as(?[*:0]const u8, dir.readName()) orelse break;
        // An interface is "bus-port:config.interface"; its device is what comes before the colon.
        const entry = std.mem.span(z);
        const colon = std.mem.indexOfScalar(u8, entry, ':') orelse continue;
        const class_path = std.fmt.allocPrintSentinel(a, "{s}/{s}/bInterfaceClass", .{ root, entry }, 0) catch continue;
        const class = (common.fsio.readFile(a, class_path, 16) catch continue) orelse continue;
        if (!std.mem.startsWith(u8, class, "07")) continue;
        const device = entry[0..colon];
        var known = false;
        for (seen.items) |d| known = known or std.mem.eql(u8, d, device);
        if (known) continue;
        seen.append(a, a.dupe(u8, device) catch continue) catch {};
        const product_path = std.fmt.allocPrintSentinel(a, "{s}/{s}/product", .{ root, device }, 0) catch continue;
        const product = (common.fsio.readFile(a, product_path, 200) catch null) orelse null;
        out.append(a, if (product) |p| std.mem.trim(u8, p, " \n") else "A printer") catch {};
    }
    return out.items;
}

fn testPagePath() ?[:0]u8 {
    const cache = std.mem.span(glib.getUserCacheDir());
    const path = std.fmt.allocPrintSentinel(gpa, "{s}/dkde-test-page.txt", .{cache}, 0) catch return null;
    _ = glib.mkdirWithParents(cache, 0o755);
    if (common.fsio.tryWrite(path, "dkde printer test page\n\nIf you can read this, the printer works.\n\nABCDEFGHIJKLMNOPQRSTUVWXYZ\nabcdefghijklmnopqrstuvwxyz\n0123456789\n")) return path;
    gpa.free(path);
    return null;
}


/// A small bar for each ink or toner the printer reported, coloured like it. Null when it said none.
fn inkBars(a: std.mem.Allocator, markers: []const pp.Marker, width: c_int) ?*gtk.Box {
    var any = false;
    for (markers) |m| if (m.level >= 0) {
        any = true;
    };
    if (!any) return null;
    const box = gtk.Box.new(.horizontal, 8);
    box.as(gtk.Widget).setMarginTop(4);
    for (markers) |m| {
        if (m.level < 0) continue;
        const bar = gtk.LevelBar.new();
        bar.setMinValue(0);
        bar.setMaxValue(100);
        bar.setValue(@floatFromInt(m.level));
        bar.as(gtk.Widget).setSizeRequest(width, 8);
        bar.as(gtk.Widget).setValign(.center);
        bar.as(gtk.Widget).addCssClass("dkde-ink");
        bar.as(gtk.Widget).addCssClass(dupeZ(a, pp.inkClass(m)));
        const tip = std.fmt.allocPrintSentinel(a, "{s}: {d}%", .{ if (m.name.len > 0) m.name else "Ink", m.level }, 0) catch continue;
        bar.as(gtk.Widget).setTooltipText(tip);
        box.append(bar.as(gtk.Widget));
    }
    return box;
}

/// The ink and toner as rows of name, bar and percentage, for the details window.
fn fillInk(box: *gtk.Box, a: std.mem.Allocator, markers: []const pp.Marker) void {
    hwp.clear(box);
    var any = false;
    for (markers) |m| {
        const row = gtk.Box.new(.horizontal, 10);
        const name = gtk.Label.new(dupeZ(a, if (m.name.len > 0) m.name else "Ink").ptr);
        name.setXalign(0);
        name.as(gtk.Widget).setHexpand(1);
        name.setEllipsize(.end);
        row.append(name.as(gtk.Widget));
        if (m.level < 0) {
            const unknown = gtk.Label.new(common.tr("Level not reported"));
            unknown.as(gtk.Widget).addCssClass("dim-label");
            row.append(unknown.as(gtk.Widget));
        } else {
            const bar = gtk.LevelBar.new();
            bar.setMinValue(0);
            bar.setMaxValue(100);
            bar.setValue(@floatFromInt(m.level));
            bar.as(gtk.Widget).setSizeRequest(140, 10);
            bar.as(gtk.Widget).setValign(.center);
            bar.as(gtk.Widget).addCssClass("dkde-ink");
            bar.as(gtk.Widget).addCssClass(dupeZ(a, pp.inkClass(m)));
            row.append(bar.as(gtk.Widget));
            const pct = gtk.Label.new(std.fmt.allocPrintSentinel(a, "{d}%", .{m.level}, 0) catch "");
            pct.as(gtk.Widget).addCssClass("dkde-numeric");
            if (pp.isLow(m)) pct.as(gtk.Widget).addCssClass("error");
            row.append(pct.as(gtk.Widget));
        }
        box.append(row.as(gtk.Widget));
        any = true;
    }
    if (!any) {
        const none = gtk.Label.new(common.tr("This printer does not report ink or toner levels."));
        none.setXalign(0);
        none.as(gtk.Widget).addCssClass("dim-label");
        box.append(none.as(gtk.Widget));
    }
}

/// A job id is "NAME-NUMBER".
fn belongsTo(job_id: []const u8, printer: []const u8) bool {
    const dash = std.mem.lastIndexOfScalar(u8, job_id, '-') orelse return false;
    return std.mem.eql(u8, job_id[0..dash], printer);
}

// ============================================================================================
// One printer: details, options, queue
// ============================================================================================

const PrinterWindow = struct {
    page: *PrintersPage,
    /// The page's guard, asked before `page` is used: Settings' Revert frees the page while a window is open.
    page_guard: *hw.Guard(PrintersPage) = undefined,
    /// The window is gone; an administrator command that was running only frees what is left.
    closed: bool = false,
    guard: *hw.Guard(PrinterWindow) = undefined,
    window: *gtk.Window,
    name: [:0]u8,
    notebook: *gtk.Notebook,
    description: *gtk.Entry,
    location: *gtk.Entry,
    state: *gtk.Label,
    address: *gtk.Label,
    pause: *gtk.Button,
    paused: bool = false,
    ink_box: *gtk.Box,
    driver: *gtk.Label,
    share_switch: *gtk.Switch,
    share_updating: bool = false,
    share_note: *gtk.Label,
    paper_box: *gtk.Box,
    maint_box: *gtk.Box,
    maint_key: ?[]u8 = null,
    maint_status: *gtk.Label,
    options_box: *gtk.Box,
    jobs_box: *gtk.Box,
    jobs_status: *gtk.Label,
    arena: std.heap.ArenaAllocator,
    timer: c_uint = 0,
    long_out: ?[]u8 = null,

    fn open(page: *PrintersPage, name: []const u8, tab: c_int) void {
        const self = gpa.create(PrinterWindow) catch return;
        const title = std.fmt.allocPrintSentinel(gpa, "{s}", .{name}, 0) catch {
            gpa.destroy(self);
            return;
        };
        defer gpa.free(title);
        const window = newWindow(page.window.window.as(gtk.Window), title, 560, 520);
        self.* = .{
            .page = page,
            .window = window,
            .name = gpa.dupeSentinel(u8, name, 0) catch {
                gpa.destroy(self);
                return;
            },
            .notebook = gtk.Notebook.new(),
            .description = gtk.Entry.new(),
            .location = gtk.Entry.new(),
            .state = gtk.Label.new(""),
            .address = gtk.Label.new(""),
            .pause = gtk.Button.newWithLabel(common.tr("Pause")),
            .ink_box = gtk.Box.new(.vertical, 6),
            .driver = gtk.Label.new(""),
            .share_switch = gtk.Switch.new(),
            .share_note = gtk.Label.new(""),
            .paper_box = gtk.Box.new(.vertical, 6),
            .maint_box = gtk.Box.new(.vertical, 8),
            .maint_status = gtk.Label.new(""),
            .options_box = gtk.Box.new(.vertical, 6),
            .jobs_box = gtk.Box.new(.vertical, 6),
            .jobs_status = gtk.Label.new(""),
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        self.guard = hw.Guard(PrinterWindow).create(self);
        self.page_guard = page.guard;
        page.guard.hold();

        _ = self.notebook.appendPage(scrolled(self.generalTab().as(gtk.Widget)).as(gtk.Widget), gtk.Label.new(common.tr("General")).as(gtk.Widget));
        _ = self.notebook.appendPage(self.optionsTab().as(gtk.Widget), gtk.Label.new(common.tr("Options")).as(gtk.Widget));
        _ = self.notebook.appendPage(self.queueTab().as(gtk.Widget), gtk.Label.new(common.tr("Queue")).as(gtk.Widget));
        _ = self.notebook.appendPage(scrolled(self.maintenanceTab().as(gtk.Widget)).as(gtk.Widget), gtk.Label.new(common.tr("Maintenance")).as(gtk.Widget));
        self.notebook.setCurrentPage(tab);
        window.setChild(self.notebook.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(window, *PrinterWindow, &onDestroy, self, .{});
        self.loadDetails();
        self.loadOptions();
        self.loadJobs();
        self.showAbout();
        page.startProbe();
        self.timer = glib.timeoutAddSeconds(3, onTimer, self);
        window.present();
    }

    fn onDestroy(_: *gtk.Window, self: *PrinterWindow) callconv(.c) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.closed = true;
        self.guard.kill();
        // An elevated command may still be running with its callback pointing here.
        common.elevate.whenIdle(freeSelf, self);
    }

    fn freeSelf(data: *anyopaque) void {
        const self: *PrinterWindow = @ptrCast(@alignCast(data));
        self.page_guard.release();
        if (self.long_out) |o| gpa.free(o);
        if (self.maint_key) |k| gpa.free(k);
        self.arena.deinit();
        gpa.free(self.name);
        gpa.destroy(self);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *PrinterWindow = @ptrCast(@alignCast(data.?));
        self.loadJobs();
        self.loadDetails();
        self.showAbout();
        return 1;
    }

    /// The ink, driver and sharing the page last learned about this printer.
    fn showAbout(self: *PrinterWindow) void {
        if (self.page_guard.dead) return;
        const about = self.page.aboutPrinter(self.name);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const markers = pp.parseMarkers(a, about) catch &.{};
        if (about.len == 0) {
            hwp.clear(self.ink_box);
            const wait = gtk.Label.new(common.tr("Asking the printer\u{2026}"));
            wait.setXalign(0);
            wait.as(gtk.Widget).addCssClass("dim-label");
            self.ink_box.append(wait.as(gtk.Widget));
        } else fillInk(self.ink_box, a, markers);
        var buf: [300]u8 = undefined;
        const model = pp.ippValue(about, "printer-make-and-model") orelse "";
        self.driver.setText(if (model.len > 0) dupeZ(a, pp.unescape(&buf, model)).ptr else "");
        const shared = if (pp.ippValue(about, "printer-is-shared")) |v| std.mem.eql(u8, v, "true") else false;
        self.share_updating = true;
        self.share_switch.setActive(@intFromBool(shared));
        self.share_updating = false;
        self.fillPaper(a, about);
        self.fillMaintenance(a, about, model);
        self.share_note.setText(if (!self.page.share_on)
            common.tr("Sharing is off for this whole computer. Turn it on at the top of the Printers page.")
        else if (shared)
            common.tr("Other computers on the network can print to this printer.")
        else
            "");
    }

    // ---- General ----

    fn generalTab(self: *PrinterWindow) *gtk.Box {
        const box = gtk.Box.new(.vertical, 8);
        padded(box);
        self.state.setXalign(0);
        self.address.setXalign(0);
        self.address.setSelectable(1);
        self.address.setEllipsize(.middle);
        self.address.as(gtk.Widget).addCssClass("dim-label");
        win.SettingsWindow.addRowDesc(box, common.tr("Status"), null, self.state.as(gtk.Widget));
        win.SettingsWindow.addRowDesc(box, common.tr("Address"), null, self.address.as(gtk.Widget));
        const ink_title = gtk.Label.new(common.tr("Ink and toner"));
        ink_title.setXalign(0);
        ink_title.as(gtk.Widget).addCssClass("heading");
        box.append(ink_title.as(gtk.Widget));
        self.ink_box.as(gtk.Widget).addCssClass("dkde-setting-row");
        box.append(self.ink_box.as(gtk.Widget));
        const paper_title = gtk.Label.new(common.tr("Paper"));
        paper_title.setXalign(0);
        paper_title.as(gtk.Widget).addCssClass("heading");
        box.append(paper_title.as(gtk.Widget));
        self.paper_box.as(gtk.Widget).addCssClass("dkde-setting-row");
        box.append(self.paper_box.as(gtk.Widget));
        self.description.as(gtk.Widget).setHexpand(1);
        self.location.as(gtk.Widget).setHexpand(1);
        win.SettingsWindow.addRowDesc(box, common.tr("Name"), common.tr("Shown in print dialogs."), self.description.as(gtk.Widget));
        win.SettingsWindow.addRowDesc(box, common.tr("Location"), common.tr("For example: Office, second floor."), self.location.as(gtk.Widget));
        const save = hwp.button(PrinterWindow, self, common.tr("Save name and location"), onSave, "", "");
        common.elevate.gate(save.as(gtk.Widget));
        save.as(gtk.Widget).setHalign(.end);
        box.append(save.as(gtk.Widget));

        _ = _separator(box);
        self.driver.setXalign(0);
        self.driver.setWrap(1);
        self.driver.setSelectable(1);
        self.driver.as(gtk.Widget).addCssClass("dim-label");
        const change = hwp.button(PrinterWindow, self, common.tr("Change driver\u{2026}"), onChangeDriver, "", "");
        common.elevate.gate(change.as(gtk.Widget));
        win.SettingsWindow.addRowDesc(box, common.tr("Driver"), common.tr("What turns documents into something this printer understands."), change.as(gtk.Widget));
        box.append(self.driver.as(gtk.Widget));
        self.share_switch.as(gtk.Widget).setValign(.center);
        common.elevate.gate(self.share_switch.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(self.share_switch, *PrinterWindow, &onShareToggled, self, .{ .detail = "active" });
        win.SettingsWindow.addRowDesc(box, common.tr("Share this printer"), null, self.share_switch.as(gtk.Widget));
        self.share_note.setXalign(0);
        self.share_note.setWrap(1);
        self.share_note.as(gtk.Widget).addCssClass("dim-label");
        box.append(self.share_note.as(gtk.Widget));
        const default = hwp.button(PrinterWindow, self, common.tr("Use as default"), onDefault, "", "");
        const test_page = hwp.button(PrinterWindow, self, common.tr("Print a test page"), onTestPage, "", "");
        win.SettingsWindow.addRowDesc(box, common.tr("Printing"), common.tr("The default printer is the one chosen first in print dialogs."), hwp.buttonRow(&.{ default, test_page }).as(gtk.Widget));
        common.elevate.gate(self.pause.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(self.pause, *PrinterWindow, &onPauseClicked, self, .{});
        win.SettingsWindow.addRowDesc(box, common.tr("Pause"), common.tr("A paused printer keeps the jobs sent to it and prints them when it is resumed."), self.pause.as(gtk.Widget));
        const remove = hwp.button(PrinterWindow, self, common.tr("Remove\u{2026}"), onRemove, "", "");
        remove.as(gtk.Widget).addCssClass("destructive-action");
        common.elevate.gate(remove.as(gtk.Widget));
        win.SettingsWindow.addRowDesc(box, common.tr("Remove"), common.tr("Deletes the printer and its waiting jobs from this computer."), remove.as(gtk.Widget));
        return box;
    }

    fn loadDetails(self: *PrinterWindow) void {
        hw.run(PrinterWindow, self.guard, &(c_locale ++ [_][]const u8{ "lpstat", "-l", "-p", self.name }), onDetails);
    }

    fn onDetails(self: *PrinterWindow, ok: bool, out: []const u8) void {
        if (!ok) return;
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const printers = pp.parsePrinters(a, out) catch return;
        if (printers.len == 0) return;
        const p = printers[0];
        self.paused = p.state == .paused;
        var line: std.ArrayList(u8) = .empty;
        line.appendSlice(a, stateText(p.state)) catch {};
        var alerts = std.mem.tokenizeAny(u8, p.alerts, ", ");
        while (alerts.next()) |code| line.print(a, "; {s}", .{pp.alertText(code)}) catch {};
        self.state.setText(dupeZ(a, line.items).ptr);
        self.pause.setLabel(if (self.paused) common.tr("Resume") else common.tr("Pause"));
        // The fields keep what the person is typing: set once, when still empty.
        if (self.description.as(gtk.Editable).getText()[0] == 0 and self.location.as(gtk.Editable).getText()[0] == 0) {
            self.description.as(gtk.Editable).setText(dupeZ(a, p.description).ptr);
            self.location.as(gtk.Editable).setText(dupeZ(a, p.location).ptr);
        }
        hw.run(PrinterWindow, self.guard, &(c_locale ++ [_][]const u8{ "lpstat", "-v", self.name }), onAddress);
    }

    fn onAddress(self: *PrinterWindow, _: bool, out: []const u8) void {
        const a = self.arena.allocator();
        self.address.setText(dupeZ(a, pp.deviceOf(out, self.name)).ptr);
    }

    fn onChangeDriver(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        // The printer's own name ("HP ENVY 5000 series [A63865] (USB)" -> "HP ENVY 5000 series"): the
        // make and model a driver is listed under. The queue's own model is often only "HP Printer".
        const named = entryText(self.description);
        const stop = std.mem.indexOfAny(u8, named, "[(") orelse named.len;
        const first = std.mem.trim(u8, named[0..stop], " ");
        if (self.page_guard.dead) return;
        DriverWindow.open(self.page, self.name, null, first, self.page.window.window.as(gtk.Window));
    }

    fn onShareToggled(sw: *gtk.Switch, _: *gobject.ParamSpec, self: *PrinterWindow) callconv(.c) void {
        if (self.share_updating) return;
        const on = sw.getActive() != 0;
        common.elevate.run(self.window, if (on) common.tr("Share this printer.") else common.tr("Stop sharing this printer."), &.{ "lpadmin", "-p", self.name, "-o", if (on) "printer-is-shared=true" else "printer-is-shared=false" }, "", PrinterWindow, onSharedDone, self);
    }

    fn onSharedDone(self: *PrinterWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) {
            if (!self.page_guard.dead) self.page.startProbe();
            return;
        }
        if (outcome == .failed) hwp.showError(self.window, common.tr("Sharing could not be changed"), message);
        // The page asks the printer again; this window shows it within a few seconds.
        if (!self.page_guard.dead) self.page.startProbe();
    }

    fn onSave(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        common.elevate.run(self.window, common.tr("Change this printer's name and location."), &.{ "lpadmin", "-p", self.name, "-D", entryText(self.description), "-L", entryText(self.location) }, "", PrinterWindow, onElevated, self);
    }

    fn onElevated(self: *PrinterWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) {
            if (!self.page_guard.dead) self.page.refresh();
            return;
        }
        if (outcome == .failed) hwp.showError(self.window, common.tr("The printer could not be changed"), message);
        self.loadDetails();
        if (!self.page_guard.dead) self.page.refresh();
    }

    fn onDefault(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        hw.run(PrinterWindow, self.guard, &.{ "lpoptions", "-d", self.name }, onDefaultSet);
    }

    fn onDefaultSet(self: *PrinterWindow, ok: bool, _: []const u8) void {
        self.state.setText(if (ok) common.tr("Now the default printer.") else common.tr("The default printer could not be set."));
        if (!self.page_guard.dead) self.page.refresh();
    }

    fn onTestPage(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        const path = testPagePath() orelse return;
        defer gpa.free(path);
        hw.run(PrinterWindow, self.guard, &.{ "lp", "-d", self.name, path }, onTestSent);
    }

    fn onTestSent(self: *PrinterWindow, ok: bool, _: []const u8) void {
        self.state.setText(if (ok) common.tr("Test page sent to the printer.") else common.tr("The test page could not be sent."));
        self.loadJobs();
    }

    fn onPauseClicked(_: *gtk.Button, self: *PrinterWindow) callconv(.c) void {
        const tool: []const u8 = if (self.paused) "cupsenable" else "cupsdisable";
        common.elevate.run(self.window, if (self.paused) common.tr("Resume this printer.") else common.tr("Pause this printer."), &.{ tool, self.name }, "", PrinterWindow, onElevated, self);
    }

    fn onRemove(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        common.elevate.runAsked(self.window, common.tr("Remove this printer?"), "Its waiting jobs are deleted. You can add it again later.", common.tr("Remove"), common.tr("Remove this printer."), &.{ "lpadmin", "-x", self.name }, "", PrinterWindow, onRemoved, self);
    }

    fn onRemoved(self: *PrinterWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) {
            if (!self.page_guard.dead) self.page.refresh();
            return;
        }
        if (outcome == .failed) return hwp.showError(self.window, common.tr("The printer could not be removed"), message);
        if (outcome != .ok) return;
        if (!self.page_guard.dead) self.page.refresh();
        self.window.destroy();
    }


    // ---- Paper ----

    /// The trays the printer reports, how full each is, and what paper is loaded.
    fn fillPaper(self: *PrinterWindow, a: std.mem.Allocator, about: []const u8) void {
        hwp.clear(self.paper_box);
        const trays = pp.parseTrays(a, about) catch &.{};
        const ready = pp.parseList(a, about, "media-ready") catch &.{};
        for (trays) |t| {
            const row = gtk.Box.new(.horizontal, 10);
            const name = gtk.Label.new(dupeZ(a, if (t.name.len > 0) t.name else t.kind).ptr);
            name.setXalign(0);
            name.as(gtk.Widget).setHexpand(1);
            row.append(name.as(gtk.Widget));
            if (t.percent >= 0) {
                const bar = gtk.LevelBar.new();
                bar.setMinValue(0);
                bar.setMaxValue(100);
                bar.setValue(@floatFromInt(t.percent));
                bar.as(gtk.Widget).setSizeRequest(140, 10);
                bar.as(gtk.Widget).setValign(.center);
                bar.as(gtk.Widget).addCssClass("dkde-ink");
                bar.as(gtk.Widget).addCssClass("dkde-ink-other");
                row.append(bar.as(gtk.Widget));
                const pct = gtk.Label.new(std.fmt.allocPrintSentinel(a, "{d}%", .{t.percent}, 0) catch "");
                pct.as(gtk.Widget).addCssClass("dkde-numeric");
                if (t.percent <= 10) pct.as(gtk.Widget).addCssClass("error");
                row.append(pct.as(gtk.Widget));
            } else {
                const unknown = gtk.Label.new(common.tr("Level not reported"));
                unknown.as(gtk.Widget).addCssClass("dim-label");
                row.append(unknown.as(gtk.Widget));
            }
            self.paper_box.append(row.as(gtk.Widget));
        }
        if (ready.len > 0) {
            var line: std.ArrayList(u8) = .empty;
            for (ready, 0..) |r, i| {
                var buf: [96]u8 = undefined;
                if (i > 0) line.appendSlice(a, ", ") catch {};
                line.appendSlice(a, pp.mediaLabel(&buf, r)) catch {};
            }
            const loaded = gtk.Label.new(std.fmt.allocPrintSentinel(a, "Loaded: {s}", .{line.items}, 0) catch "");
            loaded.setXalign(0);
            loaded.setWrap(1);
            loaded.as(gtk.Widget).addCssClass("dim-label");
            self.paper_box.append(loaded.as(gtk.Widget));
        }
        if (trays.len == 0 and ready.len == 0) {
            const none = gtk.Label.new(common.tr("This printer does not report its paper trays. Paper size and tray are chosen in the Options tab."));
            none.setXalign(0);
            none.setWrap(1);
            none.as(gtk.Widget).addCssClass("dim-label");
            self.paper_box.append(none.as(gtk.Widget));
        }
    }

    // ---- Maintenance ----

    fn maintenanceTab(self: *PrinterWindow) *gtk.Box {
        const box = gtk.Box.new(.vertical, 8);
        padded(box);
        box.append(self.maint_box.as(gtk.Widget));
        self.maint_status.setXalign(0);
        self.maint_status.setWrap(1);
        self.maint_status.as(gtk.Widget).addCssClass("dim-label");
        box.append(self.maint_status.as(gtk.Widget));
        return box;
    }

    /// Offers what this printer can do about itself: the standard ways (find it, CUPS' clean and
    /// alignment commands) and HP's own tools for an HP printer. Rebuilt only when that set changes.
    fn fillMaintenance(self: *PrinterWindow, a: std.mem.Allocator, about: []const u8, model: []const u8) void {
        const m = pp.maintenance(a, about);
        const hp = (pp.isHp(model, entryText(self.description)) or pp.isHp(entryText(self.description), "")) and hw.hasProgram("hp-clean");
        const key = std.fmt.allocPrint(a, "{any}{any}{any}{any}{any}{any}", .{ m.identify, m.clean, m.alignment, m.self_test, hp, about.len > 0 }) catch return;
        if (self.maint_key) |old| {
            if (std.mem.eql(u8, old, key)) return;
            gpa.free(old);
        }
        self.maint_key = gpa.dupe(u8, key) catch null;
        hwp.clear(self.maint_box);
        if (about.len == 0) return;
        if (m.identify) win.SettingsWindow.addRowDesc(self.maint_box, common.tr("Find this printer"), common.tr("Makes the printer flash or beep, to tell which one it is."), hwp.button(PrinterWindow, self, common.tr("Identify"), onIdentify, "", "").as(gtk.Widget));
        if (m.clean) win.SettingsWindow.addRowDesc(self.maint_box, common.tr("Clean the print head"), common.tr("Use this when lines or colours are missing. It uses a little ink."), hwp.button(PrinterWindow, self, common.tr("Clean"), onCommand, "Clean all", "").as(gtk.Widget));
        if (m.alignment) win.SettingsWindow.addRowDesc(self.maint_box, common.tr("Align the print head"), common.tr("Prints an alignment page."), hwp.button(PrinterWindow, self, common.tr("Print"), onCommand, "PrintAlignmentPage", "").as(gtk.Widget));
        if (m.self_test) win.SettingsWindow.addRowDesc(self.maint_box, common.tr("Self-test page"), common.tr("Prints the printer's own report."), hwp.button(PrinterWindow, self, common.tr("Print"), onCommand, "PrintSelfTestPage", "").as(gtk.Widget));
        if (hp) {
            win.SettingsWindow.addRowDesc(self.maint_box, common.tr("Clean the print heads (HP)"), common.tr("HP's own tool: it walks through the cleaning levels."), hwp.button(PrinterWindow, self, common.tr("Open"), onHpTool, "hp-clean", "").as(gtk.Widget));
            win.SettingsWindow.addRowDesc(self.maint_box, common.tr("Align the print heads (HP)"), common.tr("HP's own tool: prints a page and asks which patterns look best."), hwp.button(PrinterWindow, self, common.tr("Open"), onHpTool, "hp-align", "").as(gtk.Widget));
            if (hw.hasProgram("hp-colorcal")) win.SettingsWindow.addRowDesc(self.maint_box, common.tr("Calibrate the colours (HP)"), common.tr("HP's own tool, for printers that support it."), hwp.button(PrinterWindow, self, common.tr("Open"), onHpTool, "hp-colorcal", "").as(gtk.Widget));
        }
        if (self.maint_box.as(gtk.Widget).getFirstChild() == null) {
            const none = gtk.Label.new(common.tr("This printer offers no maintenance functions through the standard interfaces. Use the buttons on the printer, or its maker's own tool."));
            none.setXalign(0);
            none.setWrap(1);
            none.as(gtk.Widget).addCssClass("dim-label");
            self.maint_box.append(none.as(gtk.Widget));
        }
    }

    fn cacheFile(name: []const u8, data: []const u8) ?[:0]u8 {
        const dir = std.fmt.allocPrintSentinel(gpa, "{s}/dkde", .{std.mem.span(glib.getUserCacheDir())}, 0) catch return null;
        defer gpa.free(dir);
        _ = glib.mkdirWithParents(dir, 0o755);
        const path = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, name }, 0) catch return null;
        if (!common.fsio.tryWrite(path, data)) {
            gpa.free(path);
            return null;
        }
        return path;
    }

    /// Identify-Printer (RFC 8011 and PWG 5100.13), asked of the printer itself when its own address
    /// is known, else through its queue.
    fn onIdentify(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        const test_file =
            \\{
            \\  OPERATION Identify-Printer
            \\  GROUP operation-attributes-tag
            \\  ATTR charset attributes-charset utf-8
            \\  ATTR language attributes-natural-language en
            \\  ATTR uri printer-uri $uri
            \\  ATTR keyword identify-actions flash,sound
            \\  STATUS successful-ok
            \\}
            \\
        ;
        const path = cacheFile("identify-printer.test", test_file) orelse return;
        defer gpa.free(path);
        var uri_buf: [260]u8 = undefined;
        const direct = pp.directUri(if (self.page_guard.dead) "" else self.page.aboutPrinter(self.name));
        const uri = direct orelse (std.fmt.bufPrint(&uri_buf, "ipp://localhost/printers/{s}", .{self.name}) catch return);
        hw.run(PrinterWindow, self.guard, &.{ "ipptool", "-t", uri, path }, onMaintenanceDone);
    }

    /// A CUPS command file: the printer's driver turns the command into what the model needs.
    fn onCommand(self: *PrinterWindow, command: []const u8, _: []const u8) void {
        var buf: [80]u8 = undefined;
        const body = std.fmt.bufPrint(&buf, "#CUPS-COMMAND\n{s}\n", .{command}) catch return;
        const path = cacheFile("printer-command.txt", body) orelse return;
        defer gpa.free(path);
        hw.run(PrinterWindow, self.guard, &.{ "lp", "-d", self.name, "-o", "document-format=application/vnd.cups-command", path }, onMaintenanceDone);
    }

    fn onMaintenanceDone(self: *PrinterWindow, ok: bool, _: []const u8) void {
        self.maint_status.setText(if (ok) common.tr("Sent to the printer.") else common.tr("The printer did not accept it. It may be asleep, busy or offline."));
    }

    fn onHpTool(self: *PrinterWindow, tool: []const u8, _: []const u8) void {
        common.appinfo.spawn(gpa, &.{tool});
        self.maint_status.setText(common.tr("HP's tool opens in its own window. Follow its steps."));
    }

    // ---- Options ----

    fn optionsTab(self: *PrinterWindow) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 8);
        padded(box);
        _ = hwp.note(box, common.tr("Your own choices for this printer: paper, quality, two-sided printing. They apply to what you print, not to other accounts."));
        box.append(self.options_box.as(gtk.Widget));
        return scrolled(box.as(gtk.Widget)).as(gtk.Widget);
    }

    fn loadOptions(self: *PrinterWindow) void {
        hw.run(PrinterWindow, self.guard, &.{ "lpoptions", "-p", self.name, "-l" }, onOptions);
    }

    fn onOptions(self: *PrinterWindow, ok: bool, out: []const u8) void {
        hwp.clear(self.options_box);
        const options = pp.parseOptions(gpa, out) catch &.{};
        defer if (options.len > 0) pp.freeOptions(gpa, @constCast(options));
        if (!ok or options.len == 0) {
            _ = hwp.note(self.options_box, common.tr("This printer offers no options to change."));
            return;
        }
        for (options) |o| {
            const choice = gpa.create(OptionChoice) catch continue;
            choice.* = .{ .window = self, .key = gpa.dupe(u8, o.key) catch "", .values = &.{} };
            var values: std.ArrayList([]u8) = .empty;
            for (o.choices) |c| values.append(gpa, gpa.dupe(u8, c) catch continue) catch {};
            choice.values = values.toOwnedSlice(gpa) catch &.{};
            var labels: std.ArrayList([]const u8) = .empty;
            defer labels.deinit(gpa);
            const arena_a = self.arena.allocator();
            for (o.choices) |c| {
                var lbuf: [96]u8 = undefined;
                labels.append(gpa, arena_a.dupe(u8, pp.choiceLabel(&lbuf, c)) catch c) catch {};
            }
            const dropdown = hwp.dropdownOf(labels.items);
            dropdown.setSelected(@intCast(o.chosen));
            _ = gobject.Object.signals.notify.connect(dropdown, *OptionChoice, &OptionChoice.picked, choice, .{ .detail = "selected" });
            _ = gtk.Widget.signals.destroy.connect(dropdown, *OptionChoice, &OptionChoice.destroyed, choice, .{});
            win.SettingsWindow.addRowDesc(self.options_box, dupeZ(self.arena.allocator(), o.label), null, dropdown.as(gtk.Widget));
        }
    }

    // ---- Queue ----

    fn queueTab(self: *PrinterWindow) *gtk.Box {
        const box = gtk.Box.new(.vertical, 8);
        padded(box);
        self.jobs_status.setXalign(0);
        self.jobs_status.as(gtk.Widget).addCssClass("dim-label");
        const cancel_all = hwp.button(PrinterWindow, self, common.tr("Cancel all jobs"), onCancelAll, "", "");
        cancel_all.as(gtk.Widget).setHalign(.start);
        box.append(cancel_all.as(gtk.Widget));
        box.append(self.jobs_status.as(gtk.Widget));
        box.append(scrolled(self.jobs_box.as(gtk.Widget)).as(gtk.Widget));
        return box;
    }

    fn loadJobs(self: *PrinterWindow) void {
        hw.run(PrinterWindow, self.guard, &(c_locale ++ [_][]const u8{ "lpstat", "-W", "not-completed", "-o", self.name }), onJobs);
    }

    fn onJobs(self: *PrinterWindow, _: bool, out: []const u8) void {
        const jobs = pp.parseJobs(gpa, out) catch &.{};
        defer if (jobs.len > 0) gpa.free(jobs);
        hwp.clear(self.jobs_box);
        self.jobs_status.setText(if (jobs.len == 0) common.tr("Nothing is waiting to print.") else "");
        for (jobs) |j| {
            const row = gtk.Box.new(.horizontal, 12);
            row.as(gtk.Widget).addCssClass("dkde-setting-row");
            const texts = gtk.Box.new(.vertical, 2);
            texts.as(gtk.Widget).setHexpand(1);
            var buf: [300]u8 = undefined;
            const title = std.fmt.bufPrintSentinel(&buf, "{s}", .{j.id}, 0) catch "";
            const name = gtk.Label.new(title);
            name.setXalign(0);
            texts.append(name.as(gtk.Widget));
            var info: [300]u8 = undefined;
            const detail = std.fmt.bufPrintSentinel(&info, "{s} \u{2014} {s}", .{ j.user, j.when }, 0) catch "";
            const sub = gtk.Label.new(detail);
            sub.setXalign(0);
            sub.setEllipsize(.end);
            sub.as(gtk.Widget).addCssClass("dim-label");
            texts.append(sub.as(gtk.Widget));
            row.append(texts.as(gtk.Widget));
            row.append(hwp.button(PrinterWindow, self, common.tr("Cancel"), onCancelJob, j.id, "").as(gtk.Widget));
            self.jobs_box.append(row.as(gtk.Widget));
        }
    }

    fn onCancelJob(self: *PrinterWindow, id: []const u8, _: []const u8) void {
        hw.run(PrinterWindow, self.guard, &.{ "cancel", id }, onCancelled);
    }

    fn onCancelAll(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        hw.run(PrinterWindow, self.guard, &.{ "cancel", "-a", self.name }, onCancelled);
    }

    fn onCancelled(self: *PrinterWindow, ok: bool, _: []const u8) void {
        if (!ok) self.jobs_status.setText(common.tr("A job could not be cancelled. Jobs of other accounts need the administrator."));
        self.loadJobs();
        if (!self.page_guard.dead) self.page.refresh();
    }
};

fn _separator(box: *gtk.Box) *gtk.Separator {
    const s = gtk.Separator.new(.horizontal);
    box.append(s.as(gtk.Widget));
    return s;
}

/// One option's drop-down: picking a value stores it as the account's own default.
const OptionChoice = struct {
    window: *PrinterWindow,
    key: []const u8,
    values: [][]u8,

    fn picked(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *OptionChoice) callconv(.c) void {
        const i = dd.getSelected();
        if (i >= self.values.len or self.window.guard.dead) return;
        const setting = std.fmt.allocPrint(gpa, "{s}={s}", .{ self.key, self.values[i] }) catch return;
        defer gpa.free(setting);
        hw.run(PrinterWindow, self.window.guard, &.{ "lpoptions", "-p", self.window.name, "-o", setting }, saved);
    }

    fn saved(self: *PrinterWindow, ok: bool, _: []const u8) void {
        if (!ok) self.state.setText(common.tr("The option could not be saved."));
    }

    fn destroyed(_: *gtk.DropDown, self: *OptionChoice) callconv(.c) void {
        for (self.values) |v| gpa.free(v);
        gpa.free(self.values);
        gpa.free(self.key);
        gpa.destroy(self);
    }
};

// ============================================================================================
// Choose a driver
// ============================================================================================

/// Searches the drivers CUPS knows by make and model and puts the chosen one on a printer: one that
/// is set up already, or one that is being added (`uri` is then its address).
const DriverWindow = struct {
    page: *PrintersPage,
    page_guard: *hw.Guard(PrintersPage) = undefined,
    closed: bool = false,
    guard: *hw.Guard(DriverWindow) = undefined,
    window: *gtk.Window,
    /// The queue to change, or the name a new printer is given.
    name: [:0]u8,
    uri: ?[:0]u8,
    search_entry: *gtk.Entry,
    results: *gtk.Box,
    status: *gtk.Label,
    arena: std.heap.ArenaAllocator,

    fn open(page: *PrintersPage, name: []const u8, uri: ?[]const u8, prefill: []const u8, parent: *gtk.Window) void {
        const self = gpa.create(DriverWindow) catch return;
        const window = newWindow(parent, common.tr("Choose a driver"), 560, 520);
        window.setModal(1);
        self.* = .{
            .page = page,
            .window = window,
            .name = gpa.dupeSentinel(u8, name, 0) catch {
                gpa.destroy(self);
                return;
            },
            .uri = if (uri) |u| (gpa.dupeSentinel(u8, u, 0) catch null) else null,
            .search_entry = gtk.Entry.new(),
            .results = gtk.Box.new(.vertical, 6),
            .status = gtk.Label.new(""),
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        self.guard = hw.Guard(DriverWindow).create(self);
        self.page_guard = page.guard;
        page.guard.hold();

        const box = gtk.Box.new(.vertical, 8);
        padded(box);
        const hint = gtk.Label.new(common.tr("Most printers made in the last ten years need no driver: choose \"IPP Everywhere\" or a \"driverless\" entry. Older ones need the driver of their maker (HPLIP for HP, for example)."));
        hint.setXalign(0);
        hint.setWrap(1);
        hint.as(gtk.Widget).addCssClass("dim-label");
        box.append(hint.as(gtk.Widget));
        const bar = gtk.Box.new(.horizontal, 8);
        self.search_entry.as(gtk.Widget).setHexpand(1);
        self.search_entry.as(gtk.Editable).setText(dupeZ(self.arena.allocator(), prefill).ptr);
        _ = gtk.Entry.signals.activate.connect(self.search_entry, *DriverWindow, &onEntryActivated, self, .{});
        bar.append(self.search_entry.as(gtk.Widget));
        bar.append(hwp.button(DriverWindow, self, common.tr("Search"), onSearch, "", "").as(gtk.Widget));
        box.append(bar.as(gtk.Widget));
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        box.append(self.status.as(gtk.Widget));
        box.append(scrolled(self.results.as(gtk.Widget)).as(gtk.Widget));
        window.setChild(box.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(window, *DriverWindow, &onDestroy, self, .{});
        window.present();
        self.search();
    }

    fn onDestroy(_: *gtk.Window, self: *DriverWindow) callconv(.c) void {
        self.closed = true;
        self.guard.kill();
        common.elevate.whenIdle(freeSelf, self);
    }

    fn freeSelf(data: *anyopaque) void {
        const self: *DriverWindow = @ptrCast(@alignCast(data));
        self.page_guard.release();
        self.arena.deinit();
        gpa.free(self.name);
        if (self.uri) |u| gpa.free(u);
        gpa.destroy(self);
    }

    fn onEntryActivated(_: *gtk.Entry, self: *DriverWindow) callconv(.c) void {
        self.search();
    }

    fn onSearch(self: *DriverWindow, _: []const u8, _: []const u8) void {
        self.search();
    }

    fn search(self: *DriverWindow) void {
        const query = std.mem.trim(u8, entryText(self.search_entry), " ");
        if (query.len < 2) {
            self.status.setText(common.tr("Type the make and model of the printer, for example: HP Envy"));
            return;
        }
        self.status.setText(common.tr("Searching the drivers\u{2026}"));
        hwp.clear(self.results);
        hw.run(DriverWindow, self.guard, &.{ "lpinfo", "--make-and-model", query, "-m" }, onModels);
    }

    fn onModels(self: *DriverWindow, ok: bool, out: []const u8) void {
        if (!ok and out.len == 0) {
            // Some systems let only an administrator list drivers.
            common.elevate.runCapture(self.window, common.tr("List the printer drivers."), &.{ "lpinfo", "--make-and-model", std.mem.trim(u8, entryText(self.search_entry), " "), "-m" }, DriverWindow, onModelsElevated, self);
            return;
        }
        self.show(out);
    }

    fn onModelsElevated(self: *DriverWindow, outcome: common.elevate.Outcome, out: []const u8) void {
        if (self.closed) return;
        if (outcome != .ok) {
            self.status.setText(common.tr("The drivers could not be listed."));
            return;
        }
        self.show(out);
    }

    fn show(self: *DriverWindow, out: []const u8) void {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const models = pp.parseModels(a, out, 150) catch &.{};
        self.status.setText(if (models.len == 0) common.tr("No driver matches. Try fewer words, or only the make.") else if (models.len >= 150) common.tr("Many drivers match; the first are shown. Add more words to narrow them down.") else "");
        hwp.clear(self.results);
        for (models) |m| {
            const row = gtk.Box.new(.horizontal, 12);
            row.as(gtk.Widget).addCssClass("dkde-setting-row");
            const texts = gtk.Box.new(.vertical, 2);
            texts.as(gtk.Widget).setHexpand(1);
            const name = gtk.Label.new(dupeZ(a, m.name).ptr);
            name.setXalign(0);
            name.setWrap(1);
            texts.append(name.as(gtk.Widget));
            const id = gtk.Label.new(dupeZ(a, m.id).ptr);
            id.setXalign(0);
            id.setEllipsize(.middle);
            id.as(gtk.Widget).addCssClass("dim-label");
            texts.append(id.as(gtk.Widget));
            row.append(texts.as(gtk.Widget));
            const use = hwp.button(DriverWindow, self, common.tr("Use"), onUse, m.id, "");
            common.elevate.gate(use.as(gtk.Widget));
            row.append(use.as(gtk.Widget));
            self.results.append(row.as(gtk.Widget));
        }
    }

    fn onUse(self: *DriverWindow, id: []const u8, _: []const u8) void {
        if (self.uri) |uri| {
            var buf: [64]u8 = undefined;
            const queue = pp.freeQueueName(&buf, self.name, if (self.page_guard.dead) &.{} else self.page.probe_names.items);
            common.elevate.run(self.window, common.tr("Add a printer."), &.{ "lpadmin", "-p", queue, "-E", "-v", uri, "-m", id, "-D", self.name }, "", DriverWindow, onDone, self);
        } else {
            common.elevate.run(self.window, common.tr("Change this printer's driver."), &.{ "lpadmin", "-p", self.name, "-m", id }, "", DriverWindow, onDone, self);
        }
    }

    fn onDone(self: *DriverWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) {
            if (!self.page_guard.dead) {
                self.page.refresh();
                self.page.startProbe();
            }
            return;
        }
        if (outcome == .failed) return hwp.showError(self.window, common.tr("The driver could not be set"), message);
        if (outcome != .ok) return;
        if (!self.page_guard.dead) {
            self.page.refresh();
            self.page.startProbe();
        }
        self.window.destroy();
    }
};

test {
    _ = pp;
}
