// SPDX-License-Identifier: GPL-2.0-or-later
//! The "For developers" page: logging for dkde's own programs, the GTK inspector and a diagnostics report.
//! Everything here affects dkde programs only. The choices live in `developer.toml` ([developer]); dkde
//! programs started afterwards read them (see common/log.zig), and the environment still wins over the file.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const build_options = @import("build_options");

const win = @import("window.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;
const t = common.tr;

const level_keys = [_][:0]const u8{ "default", "error", "warn", "info", "debug" };

/// A row for each common.log.Area, in its order.
const area_rows = [_][2][:0]const u8{
    .{ "Pointer", "Shake to find, pointer theme and size." },
    .{ "Keyboard layouts", "Which layouts the desktop and the on-screen keyboard use." },
    .{ "Windows", "Placing, resizing and window requests (mostly X11)." },
    .{ "Compositing (X11)", "Shadows and effects of dkde-xcomp." },
    .{ "Start menu", "Entries made for games and other programs." },
    .{ "Login screen", "Sessions, accounts and the keyboard layout chosen there." },
};

pub const DeveloperPage = struct {
    window: *SettingsWindow,
    config: common.Config,
    status: *gtk.Label,

    fn release(data: ?*anyopaque) callconv(.c) void {
        const self: *DeveloperPage = @ptrCast(@alignCast(data.?));
        self.config.deinit();
        gpa.destroy(self);
    }

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = SettingsWindow.newPage(t("For developers"));
        const self = gpa.create(DeveloperPage) catch @panic("OOM");
        self.* = .{ .window = window, .config = common.Config.load(gpa, "developer.toml") catch @panic("OOM"), .status = gtk.Label.new("") };
        // Freed with the page, after everything on it is gone.
        page.as(gobject.Object).setDataFull("dkde-state", self, release);

        const note = gtk.Label.new(t("These options are for people working on DKDE. They affect only DKDE programs, and only the ones started after a change."));
        note.setWrap(1);
        note.setXalign(0);
        note.as(gtk.Widget).addCssClass("dim-label");
        page.append(note.as(gtk.Widget));

        // Logging.
        const levels = [_]?[*:0]const u8{ "Default (warnings and errors)", "Errors only", "Warnings", "Information", "Debug (everything)", null };
        const level = gtk.DropDown.newFromStrings(@ptrCast(&levels));
        const current = self.config.getString(gpa, "developer", "log-level", "default") catch null;
        defer if (current) |c| gpa.free(c);
        for (level_keys, 0..) |k, i| if (std.mem.eql(u8, current orelse "default", k)) level.setSelected(@intCast(i));
        _ = gobject.Object.signals.notify.connect(level, *DeveloperPage, &onLevel, self, .{ .detail = "selected" });
        SettingsWindow.addRowDesc(page, t("Log level"), t("How much DKDE programs say. Lines go to the program's error output, which a terminal shows."), level.as(gtk.Widget));

        const files = gtk.Switch.new();
        files.setActive(@intFromBool(self.config.getBool("developer", "log-files", false)));
        _ = gtk.Switch.signals.state_set.connect(files, *DeveloperPage, &onFiles, self, .{});
        var dir_buf: [400]u8 = undefined;
        const dir_text = std.fmt.bufPrintSentinel(&dir_buf, "Write each program's log to {s}/<program>.log, so it survives when the program was not started from a terminal.", .{logDir()}, 0) catch "";
        SettingsWindow.addRowDesc(page, t("Keep log files"), dir_text, files.as(gtk.Widget));

        const glib_debug = gtk.Switch.new();
        glib_debug.setActive(@intFromBool(self.config.getBool("developer", "glib-debug", false)));
        _ = gtk.Switch.signals.state_set.connect(glib_debug, *DeveloperPage, &onGlibDebug, self, .{});
        SettingsWindow.addRowDesc(page, t("Show GTK and GLib debug messages"), t("Adds the toolkit's own diagnostics to the log (G_MESSAGES_DEBUG=all). Noisy."), glib_debug.as(gtk.Widget));

        // One part at a time, for tracing a fault without the noise of everything else.
        const heading = gtk.Label.new(t("Detailed logging for one part"));
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        page.append(heading.as(gtk.Widget));
        const hint = gtk.Label.new(t("Running programs follow these within a few seconds. Turn on Keep log files first, so the lines are saved."));
        hint.setWrap(1);
        hint.setXalign(0);
        hint.as(gtk.Widget).addCssClass("dim-label");
        page.append(hint.as(gtk.Widget));
        const bits = self.areaSetting();
        inline for (area_rows, 0..) |row, i| {
            const sw = gtk.Switch.new();
            sw.setActive(@intFromBool(bits & (@as(u32, 1) << @intCast(i)) != 0));
            sw.as(gobject.Object).setData("dkde-area", @ptrFromInt(i + 1));
            _ = gtk.Switch.signals.state_set.connect(sw, *DeveloperPage, &onArea, self, .{});
            SettingsWindow.addRowDesc(page, t(row[0]), t(row[1]), sw.as(gtk.Widget));
        }

        // The inspector.
        if (inspectorSettings()) |settings| {
            const inspector = gtk.Switch.new();
            inspector.setActive(@intFromBool(settings.getBoolean("enable-inspector-keybinding") != 0));
            _ = gtk.Switch.signals.state_set.connect(inspector, *DeveloperPage, &onInspector, self, .{});
            SettingsWindow.addRowDesc(page, t("GTK inspector shortcut"), t("Ctrl+Shift+I (or Ctrl+Shift+D) opens the inspector in any DKDE program: widget tree, CSS and properties. This is GTK's own setting, so other GTK programs get it too."), inspector.as(gtk.Widget));
            settings.as(gobject.Object).unref();
        }

        // Tools.
        const row = gtk.Box.new(.horizontal, 8);
        const open_dir = gtk.Button.newWithLabel(t("Open log folder"));
        _ = gtk.Button.signals.clicked.connect(open_dir, *DeveloperPage, &onOpenLogs, self, .{});
        const clear = gtk.Button.newWithLabel(t("Delete log files"));
        _ = gtk.Button.signals.clicked.connect(clear, *DeveloperPage, &onClearLogs, self, .{});
        const copy = gtk.Button.newWithLabel(t("Copy report"));
        copy.as(gtk.Widget).setTooltipText(t("Versions, session, tools present, these settings and the end of every log, for a bug report"));
        _ = gtk.Button.signals.clicked.connect(copy, *DeveloperPage, &onCopy, self, .{});
        row.append(open_dir.as(gtk.Widget));
        row.append(clear.as(gtk.Widget));
        row.append(copy.as(gtk.Widget));
        const save = gtk.Button.newWithLabel(t("Save report"));
        save.as(gtk.Widget).setTooltipText(t("Write the same report, with the end of every log, to report.txt in the log folder"));
        _ = gtk.Button.signals.clicked.connect(save, *DeveloperPage, &onSave, self, .{});
        row.append(save.as(gtk.Widget));
        page.append(row.as(gtk.Widget));
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));
        return page;
    }

    fn areaSetting(self: *DeveloperPage) u32 {
        const list = self.config.getString(gpa, "developer", "debug-areas", "") catch return 0;
        defer gpa.free(list);
        return common.log.areaBits(list);
    }

    fn onArea(sw: *gtk.Switch, state: c_int, self: *DeveloperPage) callconv(.c) c_int {
        const i = @intFromPtr(sw.as(gobject.Object).getData("dkde-area") orelse return 0) - 1;
        var bits = self.areaSetting();
        const bit = @as(u32, 1) << @intCast(i);
        bits = if (state != 0) bits | bit else bits & ~bit;
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(gpa);
        for (std.enums.values(common.log.Area), 0..) |a, k| {
            if (bits & (@as(u32, 1) << @intCast(k)) == 0) continue;
            if (list.items.len > 0) list.append(gpa, ',') catch return 0;
            list.appendSlice(gpa, @tagName(a)) catch return 0;
        }
        const value = gpa.dupeSentinel(u8, list.items, 0) catch return 0;
        defer gpa.free(value);
        self.config.setString("developer", "debug-areas", value) catch {};
        return 0;
    }

    fn logDir() []const u8 {
        const S = struct {
            var buf: [400]u8 = undefined;
        };
        return std.fmt.bufPrint(&S.buf, "{s}/dkde", .{std.mem.span(glib.getUserStateDir())}) catch "~/.local/state/dkde";
    }

    fn inspectorSettings() ?*gio.Settings {
        const source = gio.SettingsSchemaSource.getDefault() orelse return null;
        const schema = source.lookup("org.gtk.gtk4.Settings.Debug", 1) orelse return null;
        schema.unref();
        return gio.Settings.new("org.gtk.gtk4.Settings.Debug");
    }

    fn say(self: *DeveloperPage, text: []const u8) void {
        var buf: [300]u8 = undefined;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "");
    }

    fn onLevel(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *DeveloperPage) callconv(.c) void {
        const i = dd.getSelected();
        if (i >= level_keys.len) return;
        self.config.setString("developer", "log-level", level_keys[i]) catch {};
        self.say("Saved. Programs started from now on use it.");
    }

    fn onFiles(_: *gtk.Switch, state: c_int, self: *DeveloperPage) callconv(.c) c_int {
        self.config.setBool("developer", "log-files", state != 0) catch {};
        return 0;
    }

    fn onGlibDebug(_: *gtk.Switch, state: c_int, self: *DeveloperPage) callconv(.c) c_int {
        self.config.setBool("developer", "glib-debug", state != 0) catch {};
        return 0;
    }

    fn onInspector(_: *gtk.Switch, state: c_int, self: *DeveloperPage) callconv(.c) c_int {
        const settings = inspectorSettings() orelse return 0;
        defer settings.as(gobject.Object).unref();
        _ = settings.setBoolean("enable-inspector-keybinding", @intFromBool(state != 0));
        gio.Settings.sync();
        self.say("Saved.");
        return 0;
    }

    fn onOpenLogs(_: *gtk.Button, self: *DeveloperPage) callconv(.c) void {
        _ = glib.mkdirWithParents(logDirZ(), 0o755);
        var buf: [460]u8 = undefined;
        const uri = std.fmt.bufPrintSentinel(&buf, "file://{s}", .{logDir()}, 0) catch return;
        var err: ?*glib.Error = null;
        const hush = common.appinfo.Hush.begin();
        const started = gio.AppInfo.launchDefaultForUri(uri, null, &err);
        hush.end();
        if (started == 0) {
            self.say("No program is set to open folders. Default apps in Settings chooses one.");
            if (err) |e| e.free();
        }
    }

    fn onClearLogs(_: *gtk.Button, self: *DeveloperPage) callconv(.c) void {
        var removed: usize = 0;
        const folder = gio.File.newForPath(logDirZ());
        defer folder.as(gobject.Object).unref();
        const list = folder.enumerateChildren("standard::name", .{}, null, null) orelse return self.say("There are no log files.");
        defer list.as(gobject.Object).unref();
        while (list.nextFile(null, null)) |info| {
            defer info.as(gobject.Object).unref();
            const n = std.mem.span(info.getName());
            if (!std.mem.endsWith(u8, n, ".log")) continue;
            var buf: [600]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ logDir(), n }, 0) catch continue;
            if (glib.unlink(path) == 0) removed += 1;
        }
        var msg: [80]u8 = undefined;
        self.say(std.fmt.bufPrint(&msg, "Deleted {d} log file{s}.", .{ removed, if (removed == 1) "" else "s" }) catch "Done.");
    }

    fn logDirZ() [:0]const u8 {
        const S = struct {
            var buf: [400]u8 = undefined;
        };
        return std.fmt.bufPrintSentinel(&S.buf, "{s}/dkde", .{std.mem.span(glib.getUserStateDir())}, 0) catch "";
    }

    /// The last bytes of the plain file at `path` (a link is not followed), or null.
    fn readTail(path: []const u8, tail: []u8) ?usize {
        const io = common.fsio.io();
        const file = std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false }) catch return null;
        defer file.close(io);
        const st = file.stat(io) catch return null;
        if (st.kind != .file) return null;
        return file.readPositionalAll(io, tail, st.size -| tail.len) catch null;
    }

    /// Whatever the bytes are, the report stays text.
    fn appendText(text: *std.ArrayList(u8), shown: []const u8) void {
        if (std.unicode.utf8ValidateSlice(shown)) text.appendSlice(gpa, shown) catch return else for (shown) |c| text.append(gpa, if (c == '\n' or (c >= 0x20 and c < 0x7f)) c else '?') catch return;
    }

    /// The login screen runs as another user and logs to /tmp (see
    /// dkde-greeter-session). /tmp is anyone's to write in, so only a plain file
    /// is read, never what a link there leads to.
    fn appendGreeterLogs(text: *std.ArrayList(u8), folder: []const u8) void {
        const io = common.fsio.io();
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "dkde-greeter-") or !std.mem.endsWith(u8, entry.name, ".log")) continue;
            const file = dir.openFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            defer file.close(io);
            const st = file.stat(io) catch continue;
            if (st.kind != .file) continue;
            var tail: [6144]u8 = undefined;
            const from = st.size -| tail.len;
            const got = file.readPositionalAll(io, &tail, from) catch continue;
            text.print(gpa, "\n---- {s}/{s} (the login screen{s}) ----\n", .{ folder, entry.name, if (from > 0) "; its end" else "" }) catch return;
            const shown = tail[0..got];
            appendText(text, shown);
        }
    }

    test "the login screen's log is read, and nothing a link there leads to" {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = std.testing.io;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = buf[0..try tmp.dir.realPath(io, &buf)];
        try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "PRIVATE" });
        try tmp.dir.writeFile(io, .{ .sub_path = "dkde-greeter-117.log", .data = "the greeter said this\n" });
        try tmp.dir.symLink(io, "secret", "dkde-greeter-118.log", .{});
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        appendGreeterLogs(&text, root);
        try std.testing.expect(std.mem.indexOf(u8, text.items, "the greeter said this") != null);
        try std.testing.expect(std.mem.indexOf(u8, text.items, "PRIVATE") == null);
    }

    /// Everything a bug report needs: versions, session, tools present, the settings, and the end of each log.
    fn report(self: *DeveloperPage) std.ArrayList(u8) {
        var text: std.ArrayList(u8) = .empty;
        const env = struct {
            fn get(name: [:0]const u8) []const u8 {
                return if (glib.getenv(name)) |v| std.mem.span(v) else "(not set)";
            }
        };
        text.print(gpa, "dkde {s}\nsession: {s}\nGTK {d}.{d}.{d}, GLib {d}.{d}.{d}\n", .{
            build_options.version,
            @tagName(common.session.kind()),
            gtk.getMajorVersion(),
            gtk.getMinorVersion(),
            gtk.getMicroVersion(),
            glib.MAJOR_VERSION,
            glib.MINOR_VERSION,
            glib.MICRO_VERSION,
        }) catch return text;
        var uts: std.c.utsname = undefined;
        if (std.c.uname(&uts) == 0) text.print(gpa, "kernel: {s} {s} {s}\n", .{ std.mem.sliceTo(&uts.sysname, 0), std.mem.sliceTo(&uts.release, 0), std.mem.sliceTo(&uts.machine, 0) }) catch {};
        for ([_][:0]const u8{ "WAYLAND_DISPLAY", "DISPLAY", "XDG_CURRENT_DESKTOP", "XDG_SESSION_TYPE", "LANG" }) |name| text.print(gpa, "{s}: {s}\n", .{ name, env.get(name) }) catch {};
        for ([_][:0]const u8{ "DKDE_LOG", "DKDE_LOG_FILE", "DKDE_SESSION_COMPOSITOR", "DKDE_DATA_DIR", "GDK_BACKEND", "GSK_RENDERER", "GTK_THEME" }) |name| {
            if (glib.getenv(name)) |v| text.print(gpa, "{s}={s}\n", .{ name, std.mem.span(v) }) catch {};
        }
        const level = self.config.getString(gpa, "developer", "log-level", "default") catch null;
        defer if (level) |l| gpa.free(l);
        text.print(gpa, "developer: log level {s}, log files {}, GLib debug {}\n", .{
            level orelse "default",
            self.config.getBool("developer", "log-files", false),
            self.config.getBool("developer", "glib-debug", false),
        }) catch {};

        // Tools that stand behind the optional features.
        text.appendSlice(gpa, "tools present:") catch {};
        for ([_][:0]const u8{ "wpctl", "pactl", "nmcli", "bluetoothctl", "nft", "iptables", "ufw", "firewall-cmd", "swaylock", "gtklock", "wlr-randr", "xrandr", "labwc", "dkde-compositor", "dkde-wm", "Xwayland", "systemctl", "dinitctl" }) |tool| {
            if (glib.findProgramInPath(tool)) |p| {
                glib.free(p);
                text.print(gpa, " {s}", .{tool}) catch {};
            }
        }
        text.append(gpa, '\n') catch {};

        appendGreeterLogs(&text, "/tmp");

        // The end of each log.
        text.print(gpa, "\nlogs in {s}:\n", .{logDir()}) catch {};
        const folder = gio.File.newForPath(logDirZ());
        defer folder.as(gobject.Object).unref();
        const list = folder.enumerateChildren("standard::name", .{}, null, null) orelse {
            text.appendSlice(gpa, "(none)\n") catch {};
            return text;
        };
        defer list.as(gobject.Object).unref();
        while (list.nextFile(null, null)) |info| {
            defer info.as(gobject.Object).unref();
            const n = std.mem.span(info.getName());
            if (!std.mem.endsWith(u8, n, ".log")) continue;
            var buf: [600]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ logDir(), n }, 0) catch continue;
            // Only the end of the file is read: a log can be large, and this runs on the GTK thread.
            var tail: [6144]u8 = undefined;
            const got = readTail(path, &tail) orelse continue;
            const contents = tail[0..got];
            // The last 40 lines, at most 6 KB.
            var start: usize = 0;
            var lines: usize = 0;
            var k = contents.len;
            while (k > 0) {
                k -= 1;
                if (contents[k] == '\n') {
                    lines += 1;
                    if (lines > 40) {
                        start = k + 1;
                        break;
                    }
                }
            }
            text.print(gpa, "--- {s} (last lines)\n", .{n}) catch {};
            appendText(&text, contents[start..]);
            text.append(gpa, '\n') catch {};
        }
        return text;
    }

    fn onCopy(_: *gtk.Button, self: *DeveloperPage) callconv(.c) void {
        var text = self.report();
        defer text.deinit(gpa);
        const z = gpa.dupeSentinel(u8, text.items, 0) catch return;
        defer gpa.free(z);
        self.window.window.as(gtk.Widget).getClipboard().setText(z);
        self.say("Copied. Paste it into the bug report.");
    }

    fn onSave(_: *gtk.Button, self: *DeveloperPage) callconv(.c) void {
        var text = self.report();
        defer text.deinit(gpa);
        _ = glib.mkdirWithParents(logDirZ(), 0o755);
        var buf: [460]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/report.txt", .{logDir()}, 0) catch return;
        var err: ?*glib.Error = null;
        if (glib.fileSetContents(path, text.items.ptr, @intCast(text.items.len), &err) == 0) {
            self.say("The report could not be saved.");
            if (err) |e| e.free();
            return;
        }
        var msg: [500]u8 = undefined;
        self.say(std.fmt.bufPrint(&msg, "Saved to {s}.", .{path}) catch "Saved.");
    }
};
