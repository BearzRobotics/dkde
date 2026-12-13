// SPDX-License-Identifier: GPL-2.0-or-later
//! Settings > Printers. A card for each printer (name, status, what it reports, jobs waiting),
//! a window for one printer with its details, its print options and its queue, and a window that
//! finds printers on the network (and USB) and adds them. Everything goes through CUPS' command-line
//! tools (see printerparse.zig); changes that need the administrator go through `common.elevate`,
//! the user's own choices (default printer, print options) do not.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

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
        };
        self.guard = hw.Guard(PrintersPage).create(self);
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        const bar = gtk.Box.new(.horizontal, 8);
        const add = hwp.button(PrintersPage, self, common.tr("Add a printer\u{2026}"), onAdd, "", "");
        add.as(gtk.Widget).addCssClass("suggested-action");
        const refresh_button = hwp.button(PrintersPage, self, common.tr("Refresh"), onRefresh, "", "");
        bar.append(add.as(gtk.Widget));
        bar.append(refresh_button.as(gtk.Widget));
        page.append(bar.as(gtk.Widget));
        page.append(self.status.as(gtk.Widget));
        page.append(self.list.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *PrintersPage, &onDestroy, self, .{});
        _ = gtk.Widget.signals.map.connect(page, *PrintersPage, &onMap, self, .{});
        _ = gtk.Widget.signals.unmap.connect(page, *PrintersPage, &onUnmap, self, .{});
        return page;
    }

    fn onDestroy(_: *gtk.Box, self: *PrintersPage) callconv(.c) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.guard.kill();
        if (self.long_out) |o| gpa.free(o);
        if (self.default_out) |o| gpa.free(o);
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn onMap(_: *gtk.Box, self: *PrintersPage) callconv(.c) void {
        self.mapped = true;
        self.refresh();
        // Jobs finish and printers run out of paper while the page is open.
        if (self.timer == 0) self.timer = glib.timeoutAddSeconds(6, onTimer, self);
    }

    fn onUnmap(_: *gtk.Box, self: *PrintersPage) callconv(.c) void {
        self.mapped = false;
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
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

    fn onRefresh(self: *PrintersPage, _: []const u8, _: []const u8) void {
        self.refresh();
    }

    pub fn refresh(self: *PrintersPage) void {
        hw.run(PrintersPage, self.guard, &.{ "lpstat", "-l", "-p" }, onList);
    }

    fn onList(self: *PrintersPage, ok: bool, out: []const u8) void {
        if (self.long_out) |o| gpa.free(o);
        self.long_out = if (ok) gpa.dupe(u8, out) catch null else null;
        hw.run(PrintersPage, self.guard, &.{ "lpstat", "-d" }, onDefault);
    }

    fn onDefault(self: *PrintersPage, _: bool, out: []const u8) void {
        if (self.default_out) |o| gpa.free(o);
        self.default_out = gpa.dupe(u8, out) catch null;
        hw.run(PrintersPage, self.guard, &.{ "lpstat", "-W", "not-completed", "-o" }, onJobs);
    }

    fn onJobs(self: *PrintersPage, _: bool, out: []const u8) void {
        hwp.clear(self.list);
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const printers = pp.parsePrinters(a, self.long_out orelse "") catch &.{};
        if (printers.len == 0) {
            self.status.setText(common.tr("No printers are set up yet. Add one, or check that the CUPS service (cupsd) is running."));
            return;
        }
        self.status.setText("");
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
        if (said.items.len > 0) {
            const alert = gtk.Label.new(dupeZ(a, said.items).ptr);
            alert.setXalign(0);
            alert.setWrap(1);
            alert.as(gtk.Widget).addCssClass("error");
            texts.append(alert.as(gtk.Widget));
        }
        row.append(texts.as(gtk.Widget));

        const queue = hwp.button(PrintersPage, self, common.tr("Queue"), onQueue, p.name, "");
        const settings = hwp.button(PrintersPage, self, common.tr("Settings\u{2026}"), onSettings, p.name, "");
        row.append(hwp.buttonRow(&.{ queue, settings }).as(gtk.Widget));
        self.list.append(row.as(gtk.Widget));
    }

    fn onSettings(self: *PrintersPage, name: []const u8, _: []const u8) void {
        PrinterWindow.open(self, name, 0);
    }

    fn onQueue(self: *PrintersPage, name: []const u8, _: []const u8) void {
        PrinterWindow.open(self, name, 2);
    }

    fn onAdd(self: *PrintersPage, _: []const u8, _: []const u8) void {
        AddWindow.open(self);
    }
};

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
            .options_box = gtk.Box.new(.vertical, 6),
            .jobs_box = gtk.Box.new(.vertical, 6),
            .jobs_status = gtk.Label.new(""),
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        self.guard = hw.Guard(PrinterWindow).create(self);
        page.guard.hold();

        _ = self.notebook.appendPage(self.generalTab().as(gtk.Widget), gtk.Label.new(common.tr("General")).as(gtk.Widget));
        _ = self.notebook.appendPage(self.optionsTab().as(gtk.Widget), gtk.Label.new(common.tr("Options")).as(gtk.Widget));
        _ = self.notebook.appendPage(self.queueTab().as(gtk.Widget), gtk.Label.new(common.tr("Queue")).as(gtk.Widget));
        self.notebook.setCurrentPage(tab);
        window.setChild(self.notebook.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(window, *PrinterWindow, &onDestroy, self, .{});
        self.loadDetails();
        self.loadOptions();
        self.loadJobs();
        self.timer = glib.timeoutAddSeconds(3, onTimer, self);
        window.present();
    }

    fn onDestroy(_: *gtk.Window, self: *PrinterWindow) callconv(.c) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.guard.kill();
        self.page.guard.release();
        if (self.long_out) |o| gpa.free(o);
        self.arena.deinit();
        gpa.free(self.name);
        gpa.destroy(self);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *PrinterWindow = @ptrCast(@alignCast(data.?));
        self.loadJobs();
        self.loadDetails();
        return 1;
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
        self.description.as(gtk.Widget).setHexpand(1);
        self.location.as(gtk.Widget).setHexpand(1);
        win.SettingsWindow.addRowDesc(box, common.tr("Name"), common.tr("Shown in print dialogs."), self.description.as(gtk.Widget));
        win.SettingsWindow.addRowDesc(box, common.tr("Location"), common.tr("For example: Office, second floor."), self.location.as(gtk.Widget));
        const save = hwp.button(PrinterWindow, self, common.tr("Save name and location"), onSave, "", "");
        save.as(gtk.Widget).setHalign(.end);
        box.append(save.as(gtk.Widget));

        _ = _separator(box);
        const default = hwp.button(PrinterWindow, self, common.tr("Use as default"), onDefault, "", "");
        const test_page = hwp.button(PrinterWindow, self, common.tr("Print a test page"), onTestPage, "", "");
        win.SettingsWindow.addRowDesc(box, common.tr("Printing"), common.tr("The default printer is the one chosen first in print dialogs."), hwp.buttonRow(&.{ default, test_page }).as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(self.pause, *PrinterWindow, &onPauseClicked, self, .{});
        win.SettingsWindow.addRowDesc(box, common.tr("Pause"), common.tr("A paused printer keeps the jobs sent to it and prints them when it is resumed."), self.pause.as(gtk.Widget));
        const remove = hwp.button(PrinterWindow, self, common.tr("Remove\u{2026}"), onRemove, "", "");
        remove.as(gtk.Widget).addCssClass("destructive-action");
        win.SettingsWindow.addRowDesc(box, common.tr("Remove"), common.tr("Deletes the printer and its waiting jobs from this computer."), remove.as(gtk.Widget));
        return box;
    }

    fn loadDetails(self: *PrinterWindow) void {
        hw.run(PrinterWindow, self.guard, &.{ "lpstat", "-l", "-p", self.name }, onDetails);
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
        hw.run(PrinterWindow, self.guard, &.{ "lpstat", "-v", self.name }, onAddress);
    }

    fn onAddress(self: *PrinterWindow, _: bool, out: []const u8) void {
        const a = self.arena.allocator();
        self.address.setText(dupeZ(a, pp.deviceOf(out, self.name)).ptr);
    }

    fn onSave(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        common.elevate.run(self.window, common.tr("Change this printer's name and location."), &.{ "lpadmin", "-p", self.name, "-D", entryText(self.description), "-L", entryText(self.location) }, "", PrinterWindow, onElevated, self);
    }

    fn onElevated(self: *PrinterWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        if (outcome == .failed) hwp.showError(self.window, common.tr("The printer could not be changed"), message);
        self.loadDetails();
        if (!self.page.guard.dead) self.page.refresh();
    }

    fn onDefault(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        hw.run(PrinterWindow, self.guard, &.{ "lpoptions", "-d", self.name }, onDefaultSet);
    }

    fn onDefaultSet(self: *PrinterWindow, ok: bool, _: []const u8) void {
        self.state.setText(if (ok) common.tr("Now the default printer.") else common.tr("The default printer could not be set."));
        if (!self.page.guard.dead) self.page.refresh();
    }

    const test_text = "dkde printer test page\n\nIf you can read this, the printer works.\n\nABCDEFGHIJKLMNOPQRSTUVWXYZ\nabcdefghijklmnopqrstuvwxyz\n0123456789\n";

    fn onTestPage(self: *PrinterWindow, _: []const u8, _: []const u8) void {
        const cache = std.mem.span(glib.getUserCacheDir());
        const path = std.fmt.allocPrintSentinel(gpa, "{s}/dkde-test-page.txt", .{cache}, 0) catch return;
        defer gpa.free(path);
        _ = glib.mkdirWithParents(cache, 0o755);
        if (!common.fsio.tryWrite(path, test_text)) return;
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
        if (outcome == .failed) return hwp.showError(self.window, common.tr("The printer could not be removed"), message);
        if (outcome != .ok) return;
        if (!self.page.guard.dead) self.page.refresh();
        self.window.destroy();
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
            const dropdown = hwp.dropdownOf(o.choices);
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
        hw.run(PrinterWindow, self.guard, &.{ "lpstat", "-W", "not-completed", "-o", self.name }, onJobs);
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
        if (!self.page.guard.dead) self.page.refresh();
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
// Add a printer
// ============================================================================================

const AddWindow = struct {
    page: *PrintersPage,
    guard: *hw.Guard(AddWindow) = undefined,
    window: *gtk.Window,
    found_box: *gtk.Box,
    status: *gtk.Label,
    address: *gtk.Entry,
    arena: std.heap.ArenaAllocator,

    fn open(page: *PrintersPage) void {
        const self = gpa.create(AddWindow) catch return;
        const window = newWindow(page.window.window.as(gtk.Window), common.tr("Add a printer"), 540, 520);
        window.setModal(1);
        self.* = .{
            .page = page,
            .window = window,
            .found_box = gtk.Box.new(.vertical, 6),
            .status = gtk.Label.new(""),
            .address = gtk.Entry.new(),
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        self.guard = hw.Guard(AddWindow).create(self);
        page.guard.hold();

        const box = gtk.Box.new(.vertical, 8);
        padded(box);
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        box.append(self.status.as(gtk.Widget));
        box.append(scrolled(self.found_box.as(gtk.Widget)).as(gtk.Widget));
        const tools = gtk.Box.new(.horizontal, 8);
        tools.append(hwp.button(AddWindow, self, common.tr("Search again"), onSearch, "", "").as(gtk.Widget));
        tools.append(hwp.button(AddWindow, self, common.tr("Look for USB printers"), onUsb, "", "").as(gtk.Widget));
        box.append(tools.as(gtk.Widget));
        _ = _separator(box);
        const l = gtk.Label.new(common.tr("Or type the printer's address, for example ipp://192.168.1.20/ipp/print"));
        l.setXalign(0);
        l.setWrap(1);
        box.append(l.as(gtk.Widget));
        const address_row = gtk.Box.new(.horizontal, 8);
        self.address.as(gtk.Widget).setHexpand(1);
        address_row.append(self.address.as(gtk.Widget));
        address_row.append(hwp.button(AddWindow, self, common.tr("Add"), onAddAddress, "", "").as(gtk.Widget));
        box.append(address_row.as(gtk.Widget));
        window.setChild(box.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(window, *AddWindow, &onDestroy, self, .{});
        window.present();
        self.search();
    }

    fn onDestroy(_: *gtk.Window, self: *AddWindow) callconv(.c) void {
        self.guard.kill();
        self.page.guard.release();
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn onSearch(self: *AddWindow, _: []const u8, _: []const u8) void {
        self.search();
    }

    fn search(self: *AddWindow) void {
        if (!hw.hasProgram("ippfind")) {
            self.status.setText(common.tr("Searching the network needs the cups-ipp-utils package (ippfind). You can still type an address below."));
            return;
        }
        self.status.setText(common.tr("Looking for printers on the network\u{2026}"));
        hwp.clear(self.found_box);
        hw.run(AddWindow, self.guard, &.{ "ippfind", "-T", "4", "_ipp._tcp", "_ipps._tcp", "--exec", "echo", "{service_name}|{service_uri}|{txt_ty}", ";" }, onFound);
    }

    fn onFound(self: *AddWindow, _: bool, out: []const u8) void {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const found = pp.parseFound(a, out) catch &.{};
        self.status.setText(if (found.len == 0)
            common.tr("No printers found on the network. Check that the printer is on and on the same network, or type its address below.")
        else
            common.tr("Printers found on the network:"));
        for (found) |f| self.row(f.name, if (f.model.len > 0) f.model else f.uri, f.uri, f.name);
    }

    fn onUsb(self: *AddWindow, _: []const u8, _: []const u8) void {
        common.elevate.runCapture(self.window, common.tr("Look for printers connected to this computer."), &.{ "lpinfo", "-v" }, AddWindow, onDevices, self);
    }

    fn onDevices(self: *AddWindow, outcome: common.elevate.Outcome, out: []const u8) void {
        if (outcome != .ok) return;
        const a = self.arena.allocator();
        const devices = pp.parseDevices(a, out) catch &.{};
        self.status.setText(if (devices.len == 0) common.tr("No USB printers found.") else common.tr("Printers connected to this computer:"));
        for (devices) |d| {
            // usb://Brother/HL-L2350DW?serial=... : the make and model are in the address.
            var label = d.uri;
            if (std.mem.startsWith(u8, label, "usb://")) label = label["usb://".len..];
            if (std.mem.indexOfScalar(u8, label, '?')) |q| label = label[0..q];
            self.row(label, d.uri, d.uri, label);
        }
    }

    fn row(self: *AddWindow, name: []const u8, detail: []const u8, uri: []const u8, title: []const u8) void {
        const a = self.arena.allocator();
        const r = gtk.Box.new(.horizontal, 12);
        r.as(gtk.Widget).addCssClass("dkde-setting-row");
        const icon = gtk.Image.newFromIconName("printer-symbolic");
        icon.setPixelSize(24);
        r.append(icon.as(gtk.Widget));
        const texts = gtk.Box.new(.vertical, 2);
        texts.as(gtk.Widget).setHexpand(1);
        const n = gtk.Label.new(dupeZ(a, name).ptr);
        n.setXalign(0);
        n.setEllipsize(.end);
        texts.append(n.as(gtk.Widget));
        const d = gtk.Label.new(dupeZ(a, detail).ptr);
        d.setXalign(0);
        d.setEllipsize(.middle);
        d.as(gtk.Widget).addCssClass("dim-label");
        texts.append(d.as(gtk.Widget));
        r.append(texts.as(gtk.Widget));
        r.append(hwp.button(AddWindow, self, common.tr("Add"), onAddFound, uri, title).as(gtk.Widget));
        self.found_box.append(r.as(gtk.Widget));
    }

    fn onAddFound(self: *AddWindow, uri: []const u8, title: []const u8) void {
        self.add(uri, title);
    }

    fn onAddAddress(self: *AddWindow, _: []const u8, _: []const u8) void {
        const uri = std.mem.trim(u8, entryText(self.address), " ");
        if (uri.len == 0) return;
        // The last part of the address names it: ipp://host/ipp/print -> host.
        const after = if (std.mem.indexOf(u8, uri, "://")) |i| uri[i + 3 ..] else uri;
        const host = after[0 .. std.mem.indexOfAny(u8, after, "/:") orelse after.len];
        self.add(uri, host);
    }

    /// "everywhere" is driverless IPP, which most printers made in the last decade speak.
    fn add(self: *AddWindow, uri: []const u8, title: []const u8) void {
        var name_buf: [64]u8 = undefined;
        const name = pp.queueName(&name_buf, title);
        common.elevate.run(self.window, common.tr("Add a printer."), &.{ "lpadmin", "-p", name, "-E", "-v", uri, "-m", "everywhere", "-D", title }, "", AddWindow, onAdded, self);
    }

    fn onAdded(self: *AddWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        if (outcome == .failed) return hwp.showError(self.window, common.tr("The printer was not added"), message);
        if (outcome != .ok) return;
        if (!self.page.guard.dead) self.page.refresh();
        self.window.destroy();
    }
};

test {
    _ = pp;
}
