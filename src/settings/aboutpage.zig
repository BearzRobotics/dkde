// SPDX-License-Identifier: GPL-2.0-or-later
//! The About page (SPEC.md 5.5): what this computer is, in one place, with a
//! button that copies it for a bug report.

const std = @import("std");
const builtin = @import("builtin");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");
const common = @import("common");
const build_options = @import("build_options");

const info = @import("sysinfo.zig");
const win = @import("window.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;

fn readText(path: [:0]const u8) ?[]u8 {
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return null;
    defer glib.free(contents);
    return gpa.dupe(u8, contents[0..length]) catch null;
}

/// Free space and size of the file system holding `/`.
fn rootStorage(buf: []u8) []const u8 {
    const root = gio.File.newForPath("/");
    defer root.as(gobject.Object).unref();
    const fi = root.queryFilesystemInfo("filesystem::size,filesystem::free", null, null) orelse return "—";
    defer fi.as(gobject.Object).unref();
    const size = fi.getAttributeUint64("filesystem::size");
    const free = fi.getAttributeUint64("filesystem::free");
    if (size == 0) return "—";
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} free of {s}", .{ info.formatBytes(&a, free), info.formatBytes(&b, size) }) catch "—";
}

pub const AboutPage = struct {
    /// "Label: value" lines, for the Copy button.
    text: std.ArrayList(u8) = .empty,
    window: *SettingsWindow,

    fn release(data: ?*anyopaque) callconv(.c) void {
        const self: *AboutPage = @ptrCast(@alignCast(data.?));
        self.text.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = SettingsWindow.newPage(common.tr("About"));
        const self = gpa.create(AboutPage) catch @panic("OOM");
        self.* = .{ .window = window };
        // Freed with the page, after everything on it is gone.
        page.as(gobject.Object).setDataFull("dkde-state", self, release);

        var buf: [160]u8 = undefined;

        self.row(page, "Device name", std.mem.span(glib.getHostName()));
        {
            const vendor = readText("/sys/class/dmi/id/sys_vendor");
            defer if (vendor) |x| gpa.free(x);
            const product = readText("/sys/class/dmi/id/product_name");
            defer if (product) |x| gpa.free(x);
            var mb: [128]u8 = undefined;
            if (info.machineName(&mb, vendor orelse "", product orelse "")) |m| self.row(page, "Model", m);
        }

        var os_text: []const u8 = "Linux";
        const os_file = readText("/etc/os-release") orelse readText("/usr/lib/os-release");
        defer if (os_file) |f| gpa.free(f);
        if (os_file) |f| os_text = info.osPrettyName(f) orelse os_text;
        self.row(page, "Operating system", os_text);
        if (os_file) |f| {
            if (info.shellValue(f, "VERSION")) |v| self.row(page, "Version", v) else if (info.shellValue(f, "VERSION_ID")) |v| self.row(page, "Version", v);
            if (info.shellValue(f, "BUILD_ID")) |v| self.row(page, "Build", v);
            if (info.shellValue(f, "HOME_URL")) |v| self.row(page, "Website", v);
        }

        const kernel = readText("/proc/sys/kernel/osrelease");
        defer if (kernel) |k| gpa.free(k);
        self.row(page, "Kernel", std.fmt.bufPrint(&buf, "Linux {s}", .{std.mem.trim(u8, kernel orelse "?", " \n")}) catch "Linux");
        self.row(page, "Architecture", @tagName(builtin.cpu.arch));

        const cpuinfo = readText("/proc/cpuinfo");
        defer if (cpuinfo) |c| gpa.free(c);
        if (cpuinfo) |c| {
            const cpu = info.parseCpu(c);
            self.row(page, "Processor", std.fmt.bufPrint(&buf, "{s} ({d} logical)", .{ if (cpu.model.len > 0) cpu.model else "unknown", cpu.logical }) catch "unknown");
        }

        const meminfo = readText("/proc/meminfo");
        defer if (meminfo) |m| gpa.free(m);
        if (meminfo) |m| if (info.memTotalKb(m)) |kb| {
            var mb: [24]u8 = undefined;
            self.row(page, "Memory", info.formatBytes(&mb, kb *| 1024));
        };

        if (meminfo) |m| if (info.memKb(m, "SwapTotal")) |kb| if (kb > 0) {
            var mb: [24]u8 = undefined;
            self.row(page, "Swap", info.formatBytes(&mb, kb *| 1024));
        };

        self.graphicsRows(page);
        self.displayRows(page);

        var sb: [64]u8 = undefined;
        self.row(page, "Storage", rootStorage(&sb));

        const up = readText("/proc/uptime");
        defer if (up) |u| gpa.free(u);
        if (up) |u| {
            const secs = std.fmt.parseFloat(f64, std.mem.sliceTo(u, ' ')) catch 0;
            const s: u64 = if (std.math.isFinite(secs) and secs >= 0 and secs < 1e12) @intFromFloat(secs) else 0;
            self.row(page, "Up time", std.fmt.bufPrint(&buf, "{d} days, {d} hours, {d} minutes", .{ s / 86400, s % 86400 / 3600, s % 3600 / 60 }) catch "");
        }

        self.row(page, "Firmware", if (glib.fileTest("/sys/firmware/efi", .{ .is_dir = true }) != 0) "UEFI" else "BIOS (legacy)");
        if (glib.getenv("XDG_SESSION_TYPE")) |t| self.row(page, "Session", std.mem.span(t));

        self.row(page, "DKDE", build_options.version);

        const copy = gtk.Button.newWithLabel(common.tr("Copy"));
        copy.as(gtk.Widget).setHalign(.start);
        _ = gtk.Button.signals.clicked.connect(copy, *AboutPage, &onCopy, self, .{});
        page.append(copy.as(gtk.Widget));
        return page;
    }

    /// The graphics adapters of /sys/class/drm, named from pci.ids where the system has it.
    fn graphicsRows(self: *AboutPage, page: *gtk.Box) void {
        const ids = readText("/usr/share/hwdata/pci.ids") orelse readText("/usr/share/misc/pci.ids");
        defer if (ids) |i| gpa.free(i);
        var seen: [4][8]u8 = undefined;
        var n_seen: usize = 0;
        var card: u8 = 0;
        while (card < 8) : (card += 1) {
            var pb: [64:0]u8 = undefined;
            const vp = std.fmt.bufPrintSentinel(&pb, "/sys/class/drm/card{d}/device/vendor", .{card}, 0) catch continue;
            const v = readText(vp) orelse continue;
            defer gpa.free(v);
            var pb2: [64:0]u8 = undefined;
            const dp = std.fmt.bufPrintSentinel(&pb2, "/sys/class/drm/card{d}/device/device", .{card}, 0) catch continue;
            const d = readText(dp) orelse continue;
            defer gpa.free(d);
            const vid = std.mem.trim(u8, v, " \n");
            const did = std.mem.trim(u8, d, " \n");
            if (vid.len != 6 or did.len != 6) continue; // "0x8086"
            // One line for each different adapter (a card and its render node would repeat).
            // Exactly the eight digits: a spare byte would be compared while still undefined.
            var key: [8]u8 = undefined;
            _ = std.fmt.bufPrint(&key, "{s}{s}", .{ vid[2..], did[2..] }) catch continue;
            var dup = false;
            for (seen[0..n_seen]) |k| if (std.mem.eql(u8, &k, &key)) {
                dup = true;
            };
            if (dup or n_seen >= seen.len) continue;
            seen[n_seen] = key;
            n_seen += 1;
            var nb: [160]u8 = undefined;
            const name = if (ids) |i| info.pciName(&nb, i, vid[2..], did[2..]) else null;
            var fb: [32]u8 = undefined;
            self.row(page, "Graphics", name orelse (std.fmt.bufPrint(&fb, "{s}:{s}", .{ vid[2..], did[2..] }) catch "unknown"));
        }
    }

    /// Each screen's size and refresh rate, as the toolkit sees them.
    fn displayRows(self: *AboutPage, page: *gtk.Box) void {
        const display = gdk.Display.getDefault() orelse return;
        const monitors = display.getMonitors();
        var i: u32 = 0;
        while (i < monitors.getNItems() and i < 8) : (i += 1) {
            const item = monitors.getItem(i) orelse continue;
            const mon: *gdk.Monitor = @ptrCast(@alignCast(item));
            defer mon.as(gobject.Object).unref();
            var rect: gdk.Rectangle = undefined;
            mon.getGeometry(&rect);
            const scale = mon.getScaleFactor();
            const hz = @as(f64, @floatFromInt(mon.getRefreshRate())) / 1000.0;
            var b: [128]u8 = undefined;
            var model: []const u8 = if (mon.getModel()) |m| std.mem.span(m) else "";
            if (std.ascii.eqlIgnoreCase(model, "unknown")) model = "";
            var w: std.Io.Writer = .fixed(&b);
            w.print("{d} x {d}", .{ rect.f_width * scale, rect.f_height * scale }) catch {};
            if (hz >= 1) w.print(" @ {d:.0} Hz", .{hz}) catch {};
            if (model.len > 0) w.print(", {s}", .{model}) catch {};
            const text = w.buffered();
            self.row(page, "Display", text);
        }
    }

    fn row(self: *AboutPage, page: *gtk.Box, label: [:0]const u8, value: []const u8) void {
        const z = gpa.dupeSentinel(u8, value, 0) catch return;
        defer gpa.free(z);
        const v = gtk.Label.new(z);
        v.setSelectable(1);
        v.setXalign(1);
        v.setWrap(1);
        SettingsWindow.addRow(page, label, v.as(gtk.Widget));
        self.text.print(gpa, "{s}: {s}\n", .{ label, value }) catch {};
    }

    fn onCopy(_: *gtk.Button, self: *AboutPage) callconv(.c) void {
        const z = gpa.dupeSentinel(u8, self.text.items, 0) catch return;
        defer gpa.free(z);
        self.window.window.as(gtk.Widget).getClipboard().setText(z);
    }
};
