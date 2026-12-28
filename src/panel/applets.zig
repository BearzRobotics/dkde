// SPDX-License-Identifier: GPL-2.0-or-later
//! Applets: programs of the user's own, named in `["applet:NAME"]` tables of panel.toml, that the
//! panel runs and shows on the bar. See applet.zig for what they print and dkde-panel(1) for the
//! settings. There is no plugin interface: a program is started like any other, with no shell, and
//! only its text, tooltip and icon are read.
//!
//! A program with an `interval` is run again that many seconds after it ended, and stopped if it takes
//! more than ten seconds. A program with `stream = true` is kept running and each line it prints
//! replaces what is shown; when it stops it is started again after a wait that grows to two minutes.
//! A run that is still going when the settings change is ended.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

const common = @import("common");
const iconfile = @import("iconfile.zig");
const applet = @import("applet.zig");

const log = std.log.scoped(.applets);

/// How long a run is allowed to take, in milliseconds.
const run_limit_ms = 10_000;

/// The shell a stream program runs under. It ends the program when its own input
/// closes, which is when the panel is done with it or gone. Its output is the
/// program's alone, so the pipe ends when the program does.
const stream_wrapper = "\"$@\" & p=$!; exec >/dev/null; cat; kill $p";

const Applet = struct {
    name: []u8,
    argv: [][:0]u8,
    click: ?[][:0]u8 = null,
    right_click: ?[][:0]u8 = null,
    interval: u32 = 60,
    stream: bool = false,
    max_chars: u32 = 24,
    /// What is shown now.
    text: [:0]u8,
    tooltip: [:0]u8,
    icon: [:0]u8,
    /// The timer to the next run (0 when none), and how long a stopped stream waits.
    timer: c_uint = 0,
    backoff: u32 = 0,
    running: bool = false,
};

/// One running of a program.
const Run = struct {
    host: *Applets,
    index: usize,
    generation: u32,
    sub: *gio.Subprocess,
    out: *gio.InputStream,
    cancel: *gio.Cancellable,
    splitter: applet.LineSplitter = .{},
    started_us: i64,
    stream: bool,
    limit_timer: c_uint = 0,
    /// An interval program's first line is the answer; the rest is read and thrown away.
    answered: bool = false,
};

/// An applet in one bar.
const Slot = struct {
    host: *Applets,
    generation: u32,
    index: usize,
    box: *gtk.Box,
    button: *gtk.Button,
    image: *gtk.Image,
    label: *gtk.Label,
};

pub const Applets = struct {
    allocator: std.mem.Allocator,
    config: *common.Config,
    items: std.ArrayList(*Applet) = .empty,
    runs: std.ArrayList(*Run) = .empty,
    slots: std.ArrayList(*Slot) = .empty,
    boxes: std.ArrayList(*gtk.Box) = .empty,
    /// Changes whenever the applets are made again; a run or slot of an earlier one is dead.
    generation: u32 = 0,
    signature: []u8 = &.{},

    pub fn create(allocator: std.mem.Allocator, config: *common.Config) ?*Applets {
        const self = allocator.create(Applets) catch return null;
        self.* = .{ .allocator = allocator, .config = config };
        self.reload();
        return self;
    }

    pub fn destroy(self: *Applets) void {
        self.stopAll();
        self.clearSlots();
        // A cancelled read is still to be answered, and the answer reads this: left allocated, as this
        // happens only when the panel exits.
        if (self.runs.items.len > 0) return;
        self.boxes.deinit(self.allocator);
        self.slots.deinit(self.allocator);
        self.runs.deinit(self.allocator);
        self.items.deinit(self.allocator);
        self.allocator.free(self.signature);
        self.allocator.destroy(self);
    }

    /// Adds a bar's box; its applets appear in it at once.
    pub fn addBox(self: *Applets, box: *gtk.Box) void {
        self.boxes.append(self.allocator, box) catch return;
        self.populate(box);
    }

    pub fn removeBox(self: *Applets, box: *gtk.Box) void {
        var i: usize = 0;
        while (i < self.slots.items.len) {
            const s = self.slots.items[i];
            if (s.box == box) {
                box.remove(s.button.as(gtk.Widget)); // its destroy handler takes the slot out
            } else i += 1;
        }
        for (self.boxes.items, 0..) |b, k| {
            if (b == box) {
                _ = self.boxes.orderedRemove(k);
                break;
            }
        }
    }

    // ---- the settings ---------------------------------------------------------------------

    /// Reads panel.toml again; nothing changes (and nothing restarts) when the applets' settings are the same.
    pub fn reload(self: *Applets) void {
        const a = self.allocator;
        var specs: std.ArrayList(*Applet) = .empty;
        var sig: std.ArrayList(u8) = .empty;
        defer sig.deinit(a);
        self.read(&specs, &sig);
        if (std.mem.eql(u8, sig.items, self.signature)) {
            for (specs.items) |s| freeApplet(a, s);
            specs.deinit(a);
            return;
        }
        self.stopAll();
        self.clearSlots();
        self.items.deinit(a);
        self.items = specs;
        a.free(self.signature);
        self.signature = a.dupe(u8, sig.items) catch &.{};
        for (self.boxes.items) |box| self.populate(box);
        for (self.items.items, 0..) |_, i| self.start(i);
    }

    fn read(self: *Applets, specs: *std.ArrayList(*Applet), sig: *std.ArrayList(u8)) void {
        const a = self.allocator;
        const names = self.config.groupsWithPrefix(a, "applet:") catch return;
        defer common.config.freeStringList(a, names);
        for (names) |name| {
            if (specs.items.len >= applet.most) {
                log.warn("panel.toml: at most {d} applets are run; [applet:{s}] and the rest are left out", .{ applet.most, name });
                break;
            }
            if (!applet.validName(name)) {
                log.warn("panel.toml: [applet:{s}]: a name has letters, digits, - and _ only; left out", .{name});
                continue;
            }
            var gbuf: [64]u8 = undefined;
            const group = std.fmt.bufPrintSentinel(&gbuf, "applet:{s}", .{name}, 0) catch continue;
            if (!self.config.getBool(group, "enabled", true)) continue;
            const command = self.config.getString(a, group, "command", "") catch continue;
            defer a.free(command);
            const argv = parseCommand(a, command) orelse {
                log.warn("panel.toml: [applet:{s}]: command is missing or cannot be read; left out", .{name});
                continue;
            };
            const click_text = self.config.getString(a, group, "on-click", "") catch "";
            defer if (click_text.len > 0) a.free(click_text);
            const right_text = self.config.getString(a, group, "on-right-click", "") catch "";
            defer if (right_text.len > 0) a.free(right_text);
            var interval: i64 = self.config.getInt(group, "interval", 60);
            if (!applet.validInterval(interval)) {
                log.warn("panel.toml: [applet:{s}] interval = {d}: expected 1 to 86400 seconds; using 60", .{ name, interval });
                interval = 60;
            }
            var max_chars: i64 = self.config.getInt(group, "max-chars", 24);
            if (max_chars < 1 or max_chars > 80) {
                log.warn("panel.toml: [applet:{s}] max-chars = {d}: expected 1 to 80; using 24", .{ name, max_chars });
                max_chars = 24;
            }
            const stream = self.config.getBool(group, "stream", false);
            const item = makeApplet(a, name, argv, click_text, right_text, @intCast(interval), stream, @intCast(max_chars)) catch {
                freeArgv(a, argv);
                continue;
            };
            specs.append(a, item) catch {
                freeApplet(a, item);
                continue;
            };
            // The signature has no limit on a line's length, so a long command line still shows a change.
            sig.print(a, "{s}\x00{s}\x00{s}\x00{s}\x00{d}\x00{any}\x00{d}\x01", .{ name, command, click_text, right_text, interval, stream, max_chars }) catch {};
        }
    }

    // ---- running --------------------------------------------------------------------------

    fn stopAll(self: *Applets) void {
        self.generation +%= 1;
        for (self.items.items) |it| {
            if (it.timer != 0) _ = glib.Source.remove(it.timer);
            it.timer = 0;
        }
        // Each run ends by itself and frees itself when its read comes back cancelled.
        for (self.runs.items) |r| {
            r.cancel.cancel();
            end(r);
        }
        for (self.items.items) |it| freeApplet(self.allocator, it);
        self.items.clearRetainingCapacity();
    }

    /// Ends a run's program. A stream's shell is told by closing its input;
    /// killing the shell would leave the program running.
    fn end(run: *Run) void {
        if (!run.stream) return run.sub.forceExit();
        if (run.sub.getStdinPipe()) |input| _ = input.close(null, null);
    }

    fn start(self: *Applets, index: usize) void {
        const it = self.items.items[index];
        it.timer = 0;
        if (it.running) return;
        const a = self.allocator;

        // A stream is kept apart from the panel's life by a shell that ends the program when
        // the panel goes (its end of the pipe closes); an interval program is run as it is.
        var args: std.ArrayList(?[*:0]const u8) = .empty;
        defer args.deinit(a);
        if (it.stream) {
            args.appendSlice(a, &.{ "sh", "-c", stream_wrapper, "dkde-applet" }) catch return;
        }
        for (it.argv) |arg| args.append(a, arg.ptr) catch return;
        args.append(a, null) catch return;

        const launcher = gio.SubprocessLauncher.new(.{ .stdout_pipe = true, .stderr_silence = true, .stdin_pipe = it.stream });
        defer launcher.as(gobject.Object).unref();
        if (!it.stream) launcher.setStdinFilePath("/dev/null");
        var err: ?*glib.Error = null;
        const sub = launcher.spawnv(@ptrCast(args.items.ptr), &err) orelse {
            log.warn("applet {s}: cannot start: {s}", .{ it.name, if (err) |e| std.mem.span(e.f_message orelse "?") else "?" });
            if (err) |e| e.free();
            self.later(index, if (it.stream) 60 else @max(it.interval, 30));
            return;
        };
        const out = sub.getStdoutPipe() orelse {
            sub.forceExit();
            sub.as(gobject.Object).unref();
            self.later(index, 60);
            return;
        };
        const run = a.create(Run) catch {
            sub.forceExit();
            sub.as(gobject.Object).unref();
            return;
        };
        run.* = .{ .host = self, .index = index, .generation = self.generation, .sub = sub, .out = out, .cancel = gio.Cancellable.new(), .started_us = glib.getMonotonicTime(), .stream = it.stream };
        self.runs.append(a, run) catch {
            sub.forceExit();
            sub.as(gobject.Object).unref();
            run.cancel.as(gobject.Object).unref();
            a.destroy(run);
            return;
        };
        it.running = true;
        if (!it.stream) run.limit_timer = glib.timeoutAdd(run_limit_ms, onLimit, run);
        readNext(run);
    }

    fn later(self: *Applets, index: usize, seconds: u32) void {
        const it = self.items.items[index];
        if (it.timer != 0) _ = glib.Source.remove(it.timer);
        const arg = self.allocator.create(Later) catch return;
        arg.* = .{ .host = self, .index = index, .generation = self.generation };
        it.timer = glib.timeoutAddFull(0, seconds * 1000, onLater, arg, destroyLater);
    }

    const Later = struct { host: *Applets, index: usize, generation: u32 };

    fn onLater(data: ?*anyopaque) callconv(.c) c_int {
        const arg: *Later = @ptrCast(@alignCast(data.?));
        const self = arg.host;
        if (arg.generation == self.generation and arg.index < self.items.items.len) {
            self.items.items[arg.index].timer = 0;
            self.start(arg.index);
        }
        return 0;
    }

    fn destroyLater(data: ?*anyopaque) callconv(.c) void {
        const arg: *Later = @ptrCast(@alignCast(data.?));
        arg.host.allocator.destroy(arg);
    }

    fn onLimit(data: ?*anyopaque) callconv(.c) c_int {
        const run: *Run = @ptrCast(@alignCast(data.?));
        run.limit_timer = 0;
        log.warn("applet: a program took more than {d} s and was stopped", .{run_limit_ms / 1000});
        run.sub.forceExit();
        // A child of the program may still hold the pipe open: stop reading too,
        // or the applet would count as running for good.
        run.cancel.cancel();
        return 0;
    }

    fn readNext(run: *Run) void {
        run.out.readBytesAsync(4096, 0, run.cancel, &onRead, run);
    }

    fn onRead(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const run: *Run = @ptrCast(@alignCast(data.?));
        const stream: *gio.InputStream = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const bytes = stream.readBytesFinish(result, &err);
        if (err) |e| e.free();
        const got = bytes orelse return run.host.finish(run);
        defer got.unref();
        var size: usize = 0;
        const ptr = got.getData(&size) orelse return run.host.finish(run);
        if (size == 0 or run.generation != run.host.generation) return run.host.finish(run);
        var rest: []const u8 = ptr[0..size];
        while (run.splitter.next(&rest)) |one| run.host.line(run, one);
        readNext(run);
    }

    fn line(self: *Applets, run: *Run, text: []const u8) void {
        const it = self.items.items[run.index];
        if (!it.stream) {
            if (run.answered or text.len == 0) return;
            run.answered = true;
        }
        const u = applet.parseLine(text);
        var tbuf: [applet.max_line + 8]u8 = undefined;
        var ttbuf: [applet.max_tooltip + 8]u8 = undefined;
        const clean = applet.cleanText(&tbuf, u.text, it.max_chars) orelse return;
        const tip = applet.cleanTooltip(&ttbuf, u.tooltip) orelse "";
        const icon: []const u8 = if (applet.validIcon(u.icon)) u.icon else "";
        const a = self.allocator;
        const new_text = a.dupeSentinel(u8, clean, 0) catch return;
        const new_tip = a.dupeSentinel(u8, tip, 0) catch return;
        const new_icon = a.dupeSentinel(u8, icon, 0) catch return;
        a.free(it.text);
        a.free(it.tooltip);
        a.free(it.icon);
        it.text = new_text;
        it.tooltip = new_tip;
        it.icon = new_icon;
        for (self.slots.items) |s| if (s.index == run.index) self.paint(s);
    }

    /// The program ended (or was stopped): clean up and decide when it runs again.
    fn finish(self: *Applets, run: *Run) void {
        const a = self.allocator;
        if (run.limit_timer != 0) _ = glib.Source.remove(run.limit_timer);
        for (self.runs.items, 0..) |r, i| if (r == run) {
            _ = self.runs.orderedRemove(i);
            break;
        };
        const current = run.generation == self.generation and run.index < self.items.items.len;
        const lived: u32 = @intCast(@max(0, @divTrunc(glib.getMonotonicTime() - run.started_us, 1_000_000)));
        // Taken before the run is freed.
        const index = run.index;
        end(run);
        run.sub.as(gobject.Object).unref();
        run.cancel.as(gobject.Object).unref();
        a.destroy(run);
        if (!current) return;
        const it = self.items.items[index];
        it.running = false;
        if (it.stream) {
            it.backoff = applet.nextBackoff(it.backoff, lived);
            self.later(index, it.backoff);
        } else {
            self.later(index, it.interval);
        }
    }

    // ---- the bars -------------------------------------------------------------------------

    fn populate(self: *Applets, box: *gtk.Box) void {
        for (self.items.items, 0..) |_, i| self.makeSlot(box, i);
    }

    fn clearSlots(self: *Applets) void {
        while (self.slots.items.len > 0) {
            const s = self.slots.items[self.slots.items.len - 1];
            s.box.remove(s.button.as(gtk.Widget));
        }
    }

    fn makeSlot(self: *Applets, box: *gtk.Box, index: usize) void {
        const a = self.allocator;
        const s = a.create(Slot) catch return;
        const button = gtk.Button.new();
        const content = gtk.Box.new(.horizontal, 6);
        const image = gtk.Image.new();
        image.setPixelSize(16);
        const label = gtk.Label.new(null);
        content.append(image.as(gtk.Widget));
        content.append(label.as(gtk.Widget));
        button.setChild(content.as(gtk.Widget));
        button.as(gtk.Widget).addCssClass("dkde-applet");
        s.* = .{ .host = self, .generation = self.generation, .index = index, .box = box, .button = button, .image = image, .label = label };
        self.slots.append(a, s) catch {
            a.destroy(s);
            return;
        };
        _ = gtk.Button.signals.clicked.connect(button, *Slot, &onClicked, s, .{});
        const right = gtk.GestureClick.new();
        right.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(right, *Slot, &onRightClicked, s, .{});
        button.as(gtk.Widget).addController(right.as(gtk.EventController));
        _ = gtk.Widget.signals.destroy.connect(button, *Slot, &onSlotDestroy, s, .{});
        box.append(button.as(gtk.Widget));
        self.paint(s);
    }

    fn onSlotDestroy(_: *gtk.Button, s: *Slot) callconv(.c) void {
        const self = s.host;
        for (self.slots.items, 0..) |x, i| if (x == s) {
            _ = self.slots.orderedRemove(i);
            break;
        };
        self.allocator.destroy(s);
    }

    /// Shows what the applet last said: nothing at all while it says nothing.
    fn paint(self: *Applets, s: *Slot) void {
        if (s.generation != self.generation or s.index >= self.items.items.len) return;
        const it = self.items.items[s.index];
        const has_icon = it.icon.len > 0;
        const has_text = it.text.len > 0;
        const vertical = s.box.as(gtk.Orientable).getOrientation() == .vertical;
        s.button.as(gtk.Widget).setVisible(@intFromBool(has_icon or has_text));
        s.label.setLabel(it.text.ptr);
        // A side bar is too narrow for words beside a picture.
        s.label.as(gtk.Widget).setVisible(@intFromBool(has_text and !(vertical and has_icon)));
        s.image.as(gtk.Widget).setVisible(@intFromBool(has_icon));
        if (has_icon) {
            if (it.icon[0] == '/') (if (iconfile.safe(it.icon)) s.image.setFromFile(it.icon.ptr) else s.image.setFromIconName("application-x-executable")) else s.image.setFromIconName(it.icon.ptr);
        }
        s.button.as(gtk.Widget).setTooltipText(if (it.tooltip.len > 0) it.tooltip.ptr else null);
    }

    fn onClicked(_: *gtk.Button, s: *Slot) callconv(.c) void {
        s.host.act(s, false);
    }

    fn onRightClicked(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, s: *Slot) callconv(.c) void {
        s.host.act(s, true);
    }

    fn act(self: *Applets, s: *Slot, right: bool) void {
        if (s.generation != self.generation or s.index >= self.items.items.len) return;
        const it = self.items.items[s.index];
        const command = if (right) it.right_click else it.click;
        const argv = command orelse return;
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(self.allocator);
        for (argv) |arg| list.append(self.allocator, arg) catch return;
        common.appinfo.spawn(self.allocator, list.items);
        // What a click changes shows soon, not at the next run.
        if (!right and !it.stream and !it.running) self.later(s.index, 1);
    }
};

/// A command as the words a shell would split it into (quotes and backslashes), with no shell:
/// no variables, no pipes, no ~. Null when it is empty or the quotes do not close.
fn parseCommand(a: std.mem.Allocator, command: []const u8) ?[][:0]u8 {
    const z = a.dupeSentinel(u8, command, 0) catch return null;
    defer a.free(z);
    var argc: c_int = 0;
    var argv: [*:null]?[*:0]u8 = undefined;
    if (glib.shellParseArgv(z, &argc, &argv, null) == 0) return null;
    defer glib.strfreev(argv);
    if (argc <= 0) return null;
    const out = a.alloc([:0]u8, @intCast(argc)) catch return null;
    var made: usize = 0;
    for (argv[0..@intCast(argc)]) |arg| {
        out[made] = a.dupeSentinel(u8, std.mem.span(arg.?), 0) catch {
            for (out[0..made]) |o| a.free(o);
            a.free(out);
            return null;
        };
        made += 1;
    }
    return out;
}

fn freeArgv(a: std.mem.Allocator, argv: [][:0]u8) void {
    for (argv) |x| a.free(x);
    a.free(argv);
}

/// An applet from its settings; on failure everything made so far is freed, but not `argv`, which stays the caller's.
fn makeApplet(a: std.mem.Allocator, name: []const u8, argv: [][:0]u8, click_text: []const u8, right_text: []const u8, interval: u32, stream: bool, max_chars: u32) !*Applet {
    const item = try a.create(Applet);
    errdefer a.destroy(item);
    const own_name = try a.dupe(u8, name);
    errdefer a.free(own_name);
    const click = if (click_text.len > 0) parseCommand(a, click_text) else null;
    errdefer if (click) |c| freeArgv(a, c);
    const right = if (right_text.len > 0) parseCommand(a, right_text) else null;
    errdefer if (right) |c| freeArgv(a, c);
    const text = try a.dupeSentinel(u8, "", 0);
    errdefer a.free(text);
    const tooltip = try a.dupeSentinel(u8, "", 0);
    errdefer a.free(tooltip);
    const icon = try a.dupeSentinel(u8, "", 0);
    errdefer a.free(icon);
    item.* = .{
        .name = own_name,
        .argv = argv,
        .click = click,
        .right_click = right,
        .interval = interval,
        .stream = stream,
        .max_chars = max_chars,
        .text = text,
        .tooltip = tooltip,
        .icon = icon,
    };
    return item;
}

fn freeApplet(a: std.mem.Allocator, it: *Applet) void {
    a.free(it.name);
    for (it.argv) |x| a.free(x);
    a.free(it.argv);
    if (it.click) |c| {
        for (c) |x| a.free(x);
        a.free(c);
    }
    if (it.right_click) |c| {
        for (c) |x| a.free(x);
        a.free(c);
    }
    a.free(it.text);
    a.free(it.tooltip);
    a.free(it.icon);
    a.destroy(it);
}

test "a stream's shell ends its program, and ends its output with it" {
    const start = struct {
        fn f(program: [*:0]const u8) !*gio.Subprocess {
            var args = [_]?[*:0]const u8{ "sh", "-c", stream_wrapper, "dkde-applet", "sh", "-c", program, null };
            const launcher = gio.SubprocessLauncher.new(.{ .stdout_pipe = true, .stdin_pipe = true });
            defer launcher.as(gobject.Object).unref();
            return launcher.spawnv(@ptrCast(&args), null) orelse error.NoSpawn;
        }
        /// Reads to the end of the output; hangs (and the test times out) if there is none.
        fn drain(sub: *gio.Subprocess) void {
            const out = sub.getStdoutPipe().?;
            while (true) {
                const bytes = out.readBytes(256, null, null) orelse return;
                defer bytes.unref();
                if (bytes.getSize() == 0) return;
            }
        }
    };
    // A program that ends by itself: the output ends though the input is still open.
    const short = try start.f("echo x");
    defer short.as(gobject.Object).unref();
    start.drain(short);
    _ = short.getStdinPipe().?.close(null, null);
    // One that does not: closing the input ends it.
    const long = try start.f("exec sleep 600");
    defer long.as(gobject.Object).unref();
    _ = long.getStdinPipe().?.close(null, null);
    start.drain(long);
}

test "a command is split like a shell would, with no shell" {
    const a = std.testing.allocator;
    const argv = parseCommand(a, "sh -c 'echo \"a b\"; date'").?;
    defer {
        for (argv) |x| a.free(x);
        a.free(argv);
    }
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("echo \"a b\"; date", argv[2]);
    try std.testing.expect(parseCommand(a, "") == null);
    try std.testing.expect(parseCommand(a, "echo 'open") == null);
}
