// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-osk: the on-screen keyboard. A layer-shell surface that never takes the keyboard focus, drawing the keys of
//! the chosen layout; a key press is typed through a virtual keyboard on the seat. It works on the login screen
//! and on the desktop. `dkde-osk toggle|show|hide` talks to the one that runs.

const std = @import("std");
const cli = @import("cli");
const core = @import("core");
const common = @import("common");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gio = @import("gio2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");

const layer = @import("layer.zig");
const layout = @import("layout.zig");
const state = @import("state.zig");
const vk = @import("vk.zig");
const xkb = @import("xkb.zig");
const typecli = @import("typecli.zig");
const syslayouts = @import("system.zig");
const toml = @import("toml");
const x11 = @import("x11.zig");

pub const std_options: std.Options = .{ .logFn = core.log.logFn, .log_level = .debug };

const log = std.log.scoped(.osk);

/// One key on the screen.
const KeyView = struct {
    app: *Osk,
    /// The Linux input code it types.
    code: u16,
    label: *gtk.Label,
    widget: *gtk.Widget,
    mod: ?state.Mod = null,
    /// For a custom layout: what the key types plain and with Shift.
    chars: ?struct { normal: u21, shifted: u21 } = null,
    /// Down now (so the release sends the key up).
    down: bool = false,
};

const Command = enum { toggle, show, hide };

pub const Osk = struct {
    allocator: std.mem.Allocator,
    gtk_app: *gtk.Application,
    window: ?*gtk.Window = null,
    root: ?*gtk.Box = null,
    layout_button: ?*gtk.Button = null,
    keyboard: ?vk.Keyboard = null,
    keyboard_error: ?[]const u8 = null,
    st: state.State = .{},
    map: ?xkb.Keymap = null,
    cfg: common.Config,
    /// The layout on screen, as a config name ("us", "de(nodeadkeys)", "custom:NAME").
    current: []u8,
    keys: std.ArrayList(*KeyView) = .empty,
    key_height: c_int = 48,
    /// The system's layouts, read once: for the chooser.
    catalog: std.ArrayList(Entry) = .empty,
    catalog_text: ?[]u8 = null,
    chooser: ?*gtk.Popover = null,
    chooser_list: ?*gtk.Box = null,

    const Entry = struct { id: []u8, name: []u8 };

    // ---- start ---------------------------------------------------------------------------------

    fn create(allocator: std.mem.Allocator, gtk_app: *gtk.Application, wanted: ?[]const u8) !*Osk {
        const self = try allocator.create(Osk);
        errdefer allocator.destroy(self);
        var cfg = try common.Config.load(allocator, "dkde.toml");
        errdefer cfg.deinit();
        const first = try firstLayout(allocator, &cfg, wanted);
        self.* = .{ .allocator = allocator, .gtk_app = gtk_app, .cfg = cfg, .current = first };
        self.key_height = std.math.clamp(cfg.getInt("osk", "key-height", 48), 24, 120);
        return self;
    }

    /// The layouts of the real keyboard: the compositor's setting, the X server's, else XKB_DEFAULT_*.
    fn systemLayouts(a: std.mem.Allocator, out: *std.ArrayList([]u8)) void {
        if (glib.getenv("DKDE_SESSION_COMPOSITOR")) |who| if (std.mem.eql(u8, std.mem.span(who), "dkde-compositor")) {
            compositorLayouts(a, out);
            if (out.items.len > 0) return;
        };
        if (x11.active()) {
            var buf: [1024]u8 = undefined;
            const rules = syslayouts.rulesNames(x11.rulesProperty(&buf));
            syslayouts.ids(a, rules.layout, rules.variant, out) catch {};
            if (out.items.len > 0) return;
        }
        const layouts = std.mem.span(glib.getenv("XKB_DEFAULT_LAYOUT") orelse return);
        const variants = if (glib.getenv("XKB_DEFAULT_VARIANT")) |v| std.mem.span(v) else "";
        syslayouts.ids(a, layouts, variants, out) catch {};
    }

    /// compositor.toml's [input] layout and variant.
    fn compositorLayouts(a: std.mem.Allocator, out: *std.ArrayList([]u8)) void {
        const path = if (glib.getenv("DKDE_COMPOSITOR_CONFIG")) |p|
            a.dupeSentinel(u8, std.mem.span(p), 0) catch return
        else
            std.fmt.allocPrintSentinel(a, "{s}/dkde/compositor.toml", .{std.mem.span(glib.getUserConfigDir())}, 0) catch return;
        defer a.free(path);
        var data: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents(path.ptr, @ptrCast(&data), &len, null) == 0) return;
        defer glib.free(data);
        var doc = toml.Document.parse(a, data[0..len], .{}, null) catch return;
        defer doc.deinit();
        const input = doc.root.getTable("input") orelse return;
        const layouts = input.get("layout") orelse return;
        if (layouts != .string) return;
        const variants = if (input.get("variant")) |v| (if (v == .string) v.string else "") else "";
        syslayouts.ids(a, layouts.string, variants, out) catch {};
    }

    /// The layouts that are yours: the ones listed in dkde.toml, or with none listed the real keyboard's.
    fn yourLayouts(a: std.mem.Allocator, cfg: *common.Config, out: *std.ArrayList([]u8)) void {
        if (cfg.getStringList(a, "osk", "layouts") catch null) |list| {
            defer common.config.freeStringList(a, list);
            for (list) |name| {
                if (layout.parseId(name) == null) continue;
                const copy = a.dupe(u8, name) catch continue;
                out.append(a, copy) catch a.free(copy);
            }
        }
        const own = out.items.len > 0;
        if (out.items.len == 0) systemLayouts(a, out);
        for (out.items) |name| log.debug("layout {s} ({s})", .{ name, if (own) "[osk] layouts" else "the system's" });
    }

    /// The layout to start with: the one asked for on the command line, the last one used, else the first of yours.
    fn firstLayout(allocator: std.mem.Allocator, cfg: *common.Config, wanted: ?[]const u8) ![]u8 {
        if (wanted) |w| if (layout.parseId(w) != null) return allocator.dupe(u8, w);
        const last = try cfg.getString(allocator, "osk", "layout", "");
        if (last.len > 0 and layout.parseId(last) != null) return last;
        allocator.free(last);
        var yours: std.ArrayList([]u8) = .empty;
        defer {
            for (yours.items) |name| allocator.free(name);
            yours.deinit(allocator);
        }
        yourLayouts(allocator, cfg, &yours);
        for (yours.items) |name| if (layout.parseId(name) != null) return allocator.dupe(u8, name);
        return allocator.dupe(u8, "us");
    }

    fn ensureWindow(self: *Osk) void {
        if (self.window != null) return;
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde-osk");
        window.setTitle("dkde-osk");
        layer.setup(window, .{
            .name_space = "dkde-osk",
            .layer = .overlay, // above a full-screen window, so it also shows over the login screen
            .anchors = &.{ .left, .right, .bottom },
            .auto_exclusive = self.cfg.getBool("osk", "reserve-space", true),
            .keyboard_mode = .none, // the keys go to the program that has the focus, not to this window
        });
        const root = gtk.Box.new(.vertical, 4);
        common.widgets.margins(root.as(gtk.Widget), 6);
        window.setChild(root.as(gtk.Widget));
        self.window = window;
        self.root = root;
        self.openKeyboard();
        self.rebuild();
    }

    fn openKeyboard(self: *Osk) void {
        if (self.keyboard != null) return;
        self.keyboard = vk.Keyboard.open() catch |err| {
            self.keyboard_error = switch (err) {
                error.NoVirtualKeyboard => "This compositor cannot type for the on-screen keyboard (no virtual keyboard).",
                error.NoCompositor => "The on-screen keyboard cannot reach the compositor.",
                error.NoSeat => "No seat to type to.",
                error.NoDisplay => "Cannot connect to the X server.",
                error.NoXTest => "The X server has no XTEST extension, so the keyboard cannot type.",
                error.NoSpareKey => "The X server has no spare key to type with.",
            };
            log.warn("{s}", .{self.keyboard_error.?});
            return;
        };
    }

    fn show(self: *Osk, command: Command) void {
        self.ensureWindow();
        const window = self.window.?;
        const visible = window.as(gtk.Widget).isVisible() != 0;
        const want = switch (command) {
            .toggle => !visible,
            .show => true,
            .hide => false,
        };
        if (want == visible) return;
        if (want) {
            window.present();
        } else {
            self.st.clear();
            window.as(gtk.Widget).setVisible(0);
        }
    }

    // ---- building the board ------------------------------------------------------------------------

    fn clearBoard(self: *Osk) void {
        // The layout list hangs from a button of the board, so it goes first. It may be what was just
        // clicked, so its last reference is dropped once the click is over.
        if (self.chooser) |old| {
            self.chooser = null;
            self.chooser_list = null;
            _ = old.as(gobject.Object).ref();
            old.popdown();
            old.as(gtk.Widget).unparent();
            _ = glib.idleAdd(unrefLater, old);
        }
        // A key held down while the board is made again (a second finger chose a layout) is let go, and
        // can no longer report anything. The key views are freed only after their widgets are gone: taking
        // a widget away cancels its press, which asks the view.
        for (self.keys.items) |k| if (k.down) {
            k.down = false;
            if (self.keyboard) |*kb| {
                var out: [4]state.Event = undefined;
                kb.send(self.st.finish(k.code, &out));
            }
        };
        const root = self.root.?;
        common.widgets.clear(root);
        for (self.keys.items) |k| self.allocator.destroy(k);
        self.keys.clearRetainingCapacity();
    }

    fn rebuild(self: *Osk) void {
        self.clearBoard();
        if (self.map) |*m| m.deinit();
        self.map = null;
        self.st.clear();
        const root = self.root.?;

        root.append(self.topRow().as(gtk.Widget));

        if (self.keyboard_error) |why| {
            const text = self.allocator.dupeSentinel(u8, why, 0) catch return;
            defer self.allocator.free(text);
            root.append(gtk.Label.new(text).as(gtk.Widget));
            return;
        }
        const id = layout.parseId(self.current) orelse layout.parseId("us").?;
        switch (id) {
            .xkb => |x| self.buildStandard(x.layout, x.variant),
            .custom => |name| self.buildCustom(name),
        }
        self.updateLayoutButton();
    }

    fn topRow(self: *Osk) *gtk.Grid {
        const grid = gtk.Grid.new();
        grid.setColumnHomogeneous(1);
        grid.setColumnSpacing(4);
        const button = gtk.Button.newWithLabel("");
        button.as(gtk.Widget).addCssClass("dkde-osk-key");
        button.as(gtk.Widget).setSizeRequest(-1, self.key_height - 12);
        _ = gtk.Button.signals.clicked.connect(button, *Osk, &onLayoutButton, self, .{});
        grid.attach(button.as(gtk.Widget), 0, 0, 8, 1);
        self.layout_button = button;
        var col: c_int = 8;
        const specials = [_]struct { code: u16, w: c_int }{.{ .code = layout.code.esc, .w = 4 }};
        for (specials) |s| {
            self.addKey(grid, s.code, col, 0, s.w, null, self.key_height - 12);
            col += s.w;
        }
        var f: u16 = 0;
        while (f < 12) : (f += 1) {
            const c: u16 = if (f < 10) layout.code.f1 + f else if (f == 10) 87 else 88;
            self.addKey(grid, c, col, 0, 3, null, self.key_height - 12);
            col += 3;
        }
        for ([_]u16{ layout.code.home, layout.code.end, layout.code.delete }) |c| {
            self.addKey(grid, c, col, 0, 3, null, self.key_height - 12);
            col += 3;
        }
        const hide = gtk.Button.newWithLabel("\u{2193}");
        hide.as(gtk.Widget).addCssClass("dkde-osk-key");
        hide.as(gtk.Widget).setTooltipText("Hide the keyboard");
        hide.as(gtk.Widget).setSizeRequest(-1, self.key_height - 12);
        _ = gtk.Button.signals.clicked.connect(hide, *Osk, &onHide, self, .{});
        grid.attach(hide.as(gtk.Widget), col, 0, 3, 1);
        return grid;
    }

    /// A key of the board in `grid`. `chars` are a custom layout's characters.
    fn addKey(self: *Osk, grid: *gtk.Grid, code: u16, col: c_int, row: c_int, w: c_int, chars: ?layout.CustomKey, height: c_int) void {
        _ = chars;
        // The slot first: a view that could not be listed would stay on screen with a handler that reads it after it is freed.
        self.keys.ensureUnusedCapacity(self.allocator, 1) catch return;
        const view = self.allocator.create(KeyView) catch return;
        const label = gtk.Label.new("");
        const cell = gtk.Box.new(.horizontal, 0);
        cell.append(label.as(gtk.Widget));
        label.as(gtk.Widget).setHexpand(1);
        cell.as(gtk.Widget).addCssClass("dkde-osk-key");
        cell.as(gtk.Widget).setSizeRequest(-1, height);
        cell.as(gtk.Widget).setFocusable(0);
        view.* = .{ .app = self, .code = code, .label = label, .widget = cell.as(gtk.Widget), .mod = modOf(code) };
        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setTouchOnly(0);
        _ = gtk.GestureClick.signals.pressed.connect(click, *KeyView, &onKeyPressed, view, .{});
        _ = gtk.GestureClick.signals.released.connect(click, *KeyView, &onKeyReleased, view, .{});
        // Not `stopped`: that only says the double-click time is over, with the button perhaps still held.
        _ = gtk.Gesture.signals.cancel.connect(click.as(gtk.Gesture), *KeyView, &onKeyCancelled, view, .{});
        cell.as(gtk.Widget).addController(click.as(gtk.EventController));
        grid.attach(cell.as(gtk.Widget), col, row, w, 1);
        self.keys.appendAssumeCapacity(view);
        self.setCap(view);
    }

    fn modOf(code: u16) ?state.Mod {
        return switch (code) {
            layout.code.lshift, layout.code.rshift => .shift,
            layout.code.ctrl => .ctrl,
            layout.code.alt => .alt,
            layout.code.super => .super,
            layout.code.altgr => .altgr,
            layout.code.caps => .caps,
            else => null,
        };
    }

    fn buildStandard(self: *Osk, layout_name: []const u8, variant: []const u8) void {
        const km = xkb.Keymap.fromNames(.{ .layout = layout_name, .variant = variant }) orelse {
            log.warn("no such layout: {s}", .{self.current});
            return self.fallback();
        };
        self.map = km;
        if (self.map.?.asText()) |text| {
            defer xkb.Keymap.freeText(text);
            if (self.keyboard) |*k| _ = k.setKeymap(text);
        }
        const root = self.root.?;
        var iso_present = false;
        var probe: [16]u8 = undefined;
        if (self.map) |*m| iso_present = m.hasKey(layout.code.iso) and m.label(layout.code.iso, &probe).len > 0;
        for (layout.rows_standard, 0..) |row, r| {
            const grid = gtk.Grid.new();
            grid.setColumnHomogeneous(1);
            grid.setColumnSpacing(4);
            var col: c_int = 0;
            for (row) |cell| {
                var w: c_int = cell.w;
                if (cell.code == layout.code.iso) {
                    if (!iso_present) continue;
                } else if (cell.code == layout.code.lshift and r == 3 and !iso_present) {
                    w += 4;
                }
                self.addKey(grid, cell.code, col, 0, w, null, self.key_height);
                col += w;
            }
            root.append(grid.as(gtk.Widget));
        }
        self.refreshCaps();
    }

    fn buildCustom(self: *Osk, name: []const u8) void {
        const a = self.allocator;
        const text = readCustomFile(a, name) orelse {
            log.warn("custom layout {s} not found", .{name});
            return self.fallback();
        };
        defer a.free(text);
        var custom = layout.parseCustom(text) catch |err| {
            log.warn("custom layout {s}: {s}", .{ name, @errorName(err) });
            return self.fallback();
        };
        const keymap_text = layout.buildKeymap(a, &custom) catch return;
        defer a.free(keymap_text);
        const zbuf = a.alloc(u8, keymap_text.len + 1) catch return;
        defer a.free(zbuf);
        self.map = xkb.Keymap.fromText(keymap_text, zbuf);
        if (self.keyboard) |*k| _ = k.setKeymap(keymap_text);
        const root = self.root.?;
        for (custom.rows[0..custom.row_count], 0..) |row, r| {
            const grid = gtk.Grid.new();
            grid.setColumnHomogeneous(1);
            grid.setColumnSpacing(4);
            var col: c_int = 0;
            for (row[0..custom.row_len[r]]) |key| {
                switch (key) {
                    .char => |ch| {
                        self.addKey(grid, ch.code, col, 0, 4, key, self.key_height);
                        if (self.keys.items.len > 0) self.keys.items[self.keys.items.len - 1].chars = .{ .normal = ch.normal, .shifted = ch.shifted };
                        col += 4;
                    },
                    .special => |s| {
                        const c: u16, const w: c_int = switch (s) {
                            .shift => .{ layout.code.lshift, 6 },
                            .back => .{ layout.code.backspace, 6 },
                            .enter => .{ layout.code.enter, 6 },
                            .space => .{ layout.code.space, 16 },
                            .tab => .{ layout.code.tab, 5 },
                            .caps => .{ layout.code.caps, 6 },
                            .ctrl => .{ layout.code.ctrl, 5 },
                            .alt => .{ layout.code.alt, 5 },
                        };
                        self.addKey(grid, c, col, 0, w, null, self.key_height);
                        col += w;
                    },
                }
            }
            root.append(grid.as(gtk.Widget));
        }
        self.refreshCaps();
    }

    /// A layout that cannot be shown: the first of the standard one.
    fn fallback(self: *Osk) void {
        if (std.mem.eql(u8, self.current, "us")) return;
        const us = self.allocator.dupe(u8, "us") catch return;
        self.allocator.free(self.current);
        self.current = us;
        self.rebuild();
    }

    // ---- caps ------------------------------------------------------------------------------------

    fn setCap(self: *Osk, view: *KeyView) void {
        var buf: [32]u8 = undefined;
        const mask = self.st.mask();
        const shifted = (mask & 1 != 0) != (mask & 2 != 0);
        const text: []const u8 = blk: {
            if (layout.capName(view.code)) |name| break :blk name;
            if (view.chars) |ch| {
                const cp = if (shifted) ch.shifted else ch.normal;
                const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                break :blk buf[0..n];
            }
            if (self.map) |*m| break :blk m.label(view.code, &buf);
            break :blk "";
        };
        const z = self.allocator.dupeSentinel(u8, text, 0) catch return;
        defer self.allocator.free(z);
        view.label.setText(z);
        if (view.mod) |mod| {
            if (self.st.get(mod) != .off) view.widget.addCssClass("dkde-osk-on") else view.widget.removeCssClass("dkde-osk-on");
        }
    }

    fn refreshCaps(self: *Osk) void {
        if (self.map) |*m| m.setMods(self.st.mask());
        for (self.keys.items) |k| self.setCap(k);
    }

    fn updateLayoutButton(self: *Osk) void {
        const button = self.layout_button orelse return;
        const shown = if (std.mem.startsWith(u8, self.current, "custom:")) self.current["custom:".len..] else self.current;
        const z = self.allocator.dupeSentinel(u8, shown, 0) catch return;
        defer self.allocator.free(z);
        button.setLabel(z);
    }

    // ---- key presses -------------------------------------------------------------------------------

    fn onKeyPressed(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, view: *KeyView) callconv(.c) void {
        const self = view.app;
        if (view.mod != null) return; // a modifier acts when it is let go
        const kb = if (self.keyboard) |*k| k else return;
        var out: [4]state.Event = undefined;
        kb.send(self.st.begin(view.code, &out));
        view.down = true;
        view.widget.addCssClass("dkde-osk-down");
    }

    fn onKeyReleased(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, view: *KeyView) callconv(.c) void {
        view.app.releaseKey(view);
    }

    fn onKeyCancelled(_: *gtk.Gesture, _: ?*gdk.EventSequence, view: *KeyView) callconv(.c) void {
        // The press was taken away (a drag, the window hidden): do not leave the key down.
        if (view.down) view.app.releaseKey(view);
    }

    fn releaseKey(self: *Osk, view: *KeyView) void {
        if (view.mod) |mod| {
            self.st.tap(mod);
            self.refreshCaps();
            return;
        }
        if (!view.down) return;
        view.down = false;
        view.widget.removeCssClass("dkde-osk-down");
        const kb = if (self.keyboard) |*k| k else return;
        var out: [4]state.Event = undefined;
        kb.send(self.st.finish(view.code, &out));
        self.refreshCaps();
    }

    fn onHide(_: *gtk.Button, self: *Osk) callconv(.c) void {
        self.show(.hide);
    }

    // ---- choosing a layout --------------------------------------------------------------------------

    fn onLayoutButton(button: *gtk.Button, self: *Osk) callconv(.c) void {
        self.openChooser(button.as(gtk.Widget));
    }

    fn selectLayout(self: *Osk, id: []const u8) void {
        if (layout.parseId(id) == null) return;
        const copy = self.allocator.dupe(u8, id) catch return;
        self.allocator.free(self.current);
        self.current = copy;
        const z = self.allocator.dupeSentinel(u8, id, 0) catch return;
        defer self.allocator.free(z);
        self.cfg.setString("osk", "layout", z) catch {};
        self.rebuild();
    }

    // ---- the list of layouts ----------------------------------------------------------------------------

    fn xkbRoot() []const u8 {
        return if (glib.getenv("XKB_CONFIG_ROOT")) |r| std.mem.span(r) else "/usr/share/X11/xkb";
    }

    fn addEntry(self: *Osk, id: []const u8, name: []const u8) void {
        const i = self.allocator.dupe(u8, id) catch return;
        const n = self.allocator.dupe(u8, name) catch {
            self.allocator.free(i);
            return;
        };
        self.catalog.append(self.allocator, .{ .id = i, .name = n }) catch {
            self.allocator.free(i);
            self.allocator.free(n);
        };
    }

    /// The layouts the chooser offers: yours first, then your own files, then every layout and variant of the system.
    fn loadCatalog(self: *Osk) void {
        if (self.catalog.items.len > 0) return;
        const a = self.allocator;
        var yours: std.ArrayList([]u8) = .empty;
        defer {
            for (yours.items) |id| a.free(id);
            yours.deinit(a);
        }
        yourLayouts(a, &self.cfg, &yours);
        for (yours.items) |id| if (layout.parseId(id) != null) self.addEntry(id, id);
        var custom: std.ArrayList([]u8) = .empty;
        defer {
            for (custom.items) |c| a.free(c);
            custom.deinit(a);
        }
        customNames(a, &custom);
        for (custom.items) |id| self.addEntry(id, id["custom:".len..]);
        const path = std.fmt.allocPrintSentinel(a, "{s}/rules/base.lst", .{xkbRoot()}, 0) catch return;
        defer a.free(path);
        var content: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents(path, &content, &length, null) == 0) return;
        defer glib.free(content);
        const text = a.dupe(u8, content[0..length]) catch return;
        if (self.catalog_text) |old| a.free(old);
        self.catalog_text = text;
        var layouts: [512]xkb.Standard = undefined;
        for (xkb.parseLayoutList(text, &layouts)) |l| self.addEntry(l.code, l.name);
        var variants: [2048]xkb.Variant = undefined;
        for (xkb.parseVariantList(text, &variants)) |v| {
            var id_buf: [96]u8 = undefined;
            const id = std.fmt.bufPrint(&id_buf, "{s}({s})", .{ v.layout, v.variant }) catch continue;
            self.addEntry(id, v.name);
        }
    }

    fn openChooser(self: *Osk, parent: *gtk.Widget) void {
        self.loadCatalog();
        if (self.chooser) |old| {
            old.popdown();
            old.as(gtk.Widget).unparent();
            self.chooser = null;
        }
        const popover = gtk.Popover.new();
        popover.as(gtk.Widget).setParent(parent);
        popover.setPosition(.top);
        log.debug("layout chooser: {d} layouts", .{self.catalog.items.len});
        const box = gtk.Box.new(.vertical, 6);
        common.widgets.margins(box.as(gtk.Widget), 8);
        const search = gtk.SearchEntry.new();
        _ = gtk.SearchEntry.signals.search_changed.connect(search, *Osk, &onSearch, self, .{});
        const list = gtk.Box.new(.vertical, 2);
        const scroll = gtk.ScrolledWindow.new();
        scroll.setMinContentHeight(200);
        scroll.setMinContentWidth(340);
        scroll.setChild(list.as(gtk.Widget));
        box.append(search.as(gtk.Widget));
        box.append(scroll.as(gtk.Widget));
        popover.setChild(box.as(gtk.Widget));
        self.chooser = popover;
        self.chooser_list = list;
        self.fillChooser("");
        // The search box needs the real keyboard while the list is open; the keys go back to the program after.
        if (self.window) |w| layer.setKeyboardMode(w, .on_demand);
        _ = gtk.Popover.signals.closed.connect(popover, *Osk, &onChooserClosed, self, .{});
        popover.popup();
    }

    fn onChooserClosed(_: *gtk.Popover, self: *Osk) callconv(.c) void {
        if (self.window) |w| layer.setKeyboardMode(w, .none);
    }

    fn onSearch(entry: *gtk.SearchEntry, self: *Osk) callconv(.c) void {
        self.fillChooser(std.mem.span(entry.as(gtk.Editable).getText()));
    }

    fn contains(hay: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        return std.ascii.findIgnoreCase(hay, needle) != null;
    }

    fn fillChooser(self: *Osk, filter: []const u8) void {
        const list = self.chooser_list orelse return;
        common.widgets.clear(list);
        var shown: usize = 0;
        for (self.catalog.items, 0..) |entry, i| {
            if (shown >= 80) break;
            if (!contains(entry.name, filter) and !contains(entry.id, filter)) continue;
            const text = std.fmt.allocPrintSentinel(self.allocator, "{s}   ({s})", .{ entry.name, entry.id }, 0) catch continue;
            defer self.allocator.free(text);
            const button = gtk.Button.newWithLabel(text);
            button.as(gtk.Button).setHasFrame(0);
            if (button.as(gtk.Button).getChild()) |child| {
                const label: *gtk.Label = @ptrCast(@alignCast(child));
                label.setXalign(0);
            }
            gobject.Object.setData(button.as(gobject.Object), "dkde-idx", @ptrFromInt(i + 1));
            _ = gtk.Button.signals.clicked.connect(button, *Osk, &onChoose, self, .{});
            list.append(button.as(gtk.Widget));
            shown += 1;
        }
    }

    fn onChoose(button: *gtk.Button, self: *Osk) callconv(.c) void {
        const raw = @intFromPtr(gobject.Object.getData(button.as(gobject.Object), "dkde-idx"));
        if (raw == 0 or raw > self.catalog.items.len) return;
        const id = self.allocator.dupe(u8, self.catalog.items[raw - 1].id) catch return;
        defer self.allocator.free(id);
        if (self.chooser) |p| p.popdown();
        self.selectLayout(id);
    }
};

/// The folders custom layouts are looked for in, the user's first: the same for reading a file and listing the names.
fn layoutDirs(allocator: std.mem.Allocator) std.ArrayList([]u8) {
    var dirs: std.ArrayList([]u8) = .empty;
    if (std.fmt.allocPrint(allocator, "{s}/dkde/osk", .{std.mem.span(glib.getUserConfigDir())})) |d| dirs.append(allocator, d) catch allocator.free(d) else |_| {}
    if (glib.getenv("DKDE_DATA_DIR")) |env| {
        if (std.fmt.allocPrint(allocator, "{s}/osk", .{std.mem.span(env)})) |d| dirs.append(allocator, d) catch allocator.free(d) else |_| {}
    }
    const system: [*]const ?[*:0]const u8 = @ptrCast(glib.getSystemDataDirs());
    var i: usize = 0;
    while (system[i]) |dir| : (i += 1) {
        if (std.fmt.allocPrint(allocator, "{s}/dkde/osk", .{std.mem.span(dir)})) |d| dirs.append(allocator, d) catch allocator.free(d) else |_| {}
    }
    return dirs;
}

fn freeDirs(allocator: std.mem.Allocator, dirs: *std.ArrayList([]u8)) void {
    for (dirs.items) |d| allocator.free(d);
    dirs.deinit(allocator);
}

/// Where custom layouts live: `~/.config/dkde/osk/NAME.layout`, then `osk/NAME.layout` in the data folders.
fn readCustomFile(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    var dirs = layoutDirs(allocator);
    defer freeDirs(allocator, &dirs);
    for (dirs.items) |dir| {
        const path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}.layout", .{ dir, name }, 0) catch continue;
        defer allocator.free(path);
        if (!common.fsio.isPlainFileUnder(path, 64 * 1024)) continue;
        var content: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents(path, &content, &length, null) == 0) continue;
        defer glib.free(content);
        return allocator.dupe(u8, content[0..length]) catch null;
    }
    return null;
}

extern fn g_dir_read_name(dir: *glib.Dir) ?[*:0]const u8;

/// The names of the custom layouts there are: the files `*.layout` in the same folders.
fn customNames(allocator: std.mem.Allocator, out: *std.ArrayList([]u8)) void {
    var dirs = layoutDirs(allocator);
    defer freeDirs(allocator, &dirs);
    for (dirs.items) |dir| {
        const dir_z = allocator.dupeSentinel(u8, dir, 0) catch continue;
        defer allocator.free(dir_z);
        const handle = glib.Dir.open(dir_z, 0, null) orelse continue;
        defer handle.close();
        while (g_dir_read_name(handle)) |entry| {
            const file = std.mem.span(entry);
            if (!std.mem.endsWith(u8, file, ".layout")) continue;
            const stem = file[0 .. file.len - ".layout".len];
            var id_buf: [80]u8 = undefined;
            const id = std.fmt.bufPrint(&id_buf, "custom:{s}", .{stem}) catch continue;
            if (layout.parseId(id) == null) continue;
            var seen = false;
            for (out.items) |o| if (std.mem.eql(u8, o, id)) {
                seen = true;
            };
            if (seen) continue;
            const copy = allocator.dupe(u8, id) catch continue;
            out.append(allocator, copy) catch allocator.free(copy);
        }
    }
}

/// What the command line asks for: `toggle` (the default once running), `show` or `hide`, and `--layout ID`.
const Request = struct { command: ?Command = null, layout: ?[]const u8 = null, bad: bool = false };

fn parseRequest(args: []const []const u8) Request {
    var r: Request = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--layout")) {
            i += 1;
            if (i >= args.len) {
                r.bad = true;
                break;
            }
            r.layout = args[i];
        } else if (std.mem.startsWith(u8, a, "--layout=")) {
            r.layout = a["--layout=".len..];
        } else if (std.meta.stringToEnum(Command, a)) |c| {
            if (r.command != null) r.bad = true;
            r.command = c;
        } else r.bad = true;
    }
    return r;
}

test "the command line" {
    try std.testing.expectEqual(Command.show, parseRequest(&.{"show"}).command.?);
    try std.testing.expectEqualStrings("de", parseRequest(&.{ "--layout", "de" }).layout.?);
    try std.testing.expectEqualStrings("fr", parseRequest(&.{"--layout=fr"}).layout.?);
    try std.testing.expect(parseRequest(&.{"bogus"}).bad);
    try std.testing.expect(parseRequest(&.{ "show", "hide" }).bad);
    try std.testing.expect(parseRequest(&.{"--layout"}).bad);
    try std.testing.expect(!parseRequest(&.{}).bad);
}

const Runner = struct {
    allocator: std.mem.Allocator,
    osk: ?*Osk = null,
    appearance: ?*common.style.Appearance = null,

    fn onCommandLine(gtk_app: *gtk.Application, cmdline: *gio.ApplicationCommandLine, self: *Runner) callconv(.c) c_int {
        const app = gtk_app.as(gio.Application);
        var argc: c_int = 0;
        const argv = cmdline.getArguments(&argc);
        // The list is the caller's (transfer full); the strings are only read inside this call.
        defer glib.strfreev(@ptrCast(argv));
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.allocator);
        var i: usize = 1;
        while (i < @as(usize, @intCast(argc))) : (i += 1) args.append(self.allocator, std.mem.span(argv[i])) catch {};
        const request = parseRequest(args.items);
        if (request.bad) {
            cmdline.printerr("usage: dkde-osk [toggle|show|hide] [--layout ID]\n");
            return 2;
        }
        const fresh = self.osk == null;
        if (fresh) {
            common.style.load(self.allocator) catch {};
            self.appearance = common.style.Appearance.create(self.allocator) catch null;
            self.osk = Osk.create(self.allocator, gtk_app, request.layout) catch |err| {
                cmdline.printerr("dkde-osk: cannot start\n");
                log.err("{s}", .{@errorName(err)});
                return 1;
            };
            app.hold();
        }
        const osk = self.osk.?;
        if (!fresh) if (request.layout) |l| osk.selectLayout(l);
        // A first start shows the keyboard; later, `toggle` is the default.
        osk.show(request.command orelse if (fresh) .show else .toggle);
        return 0;
    }
};

fn unrefLater(data: ?*anyopaque) callconv(.c) c_int {
    const object: *gobject.Object = @ptrCast(@alignCast(data.?));
    object.unref();
    return 0;
}

/// `dkde-osk type`: opens the virtual keyboard with a US keymap, types each chord, closes it. Returns the exit status.
fn typeChords(chords: []const [*:0]const u8) u8 {
    var events: [typecli.max_events]state.Event = undefined;
    if (chords.len == 0) {
        std.debug.print("usage: dkde-osk type CHORD...\n", .{});
        return 2;
    }
    // Every name is checked before anything is typed.
    for (chords) |c| if (typecli.chord(std.mem.span(c), &events) == null) {
        std.debug.print("dkde-osk: not a key chord: {s}\n", .{c});
        return 2;
    };
    // Wayland when there is a compositor to talk to (also for programs on Xwayland), else X11. GTK is not
    // started here, so it cannot be asked which.
    const wayland = std.c.getenv("WAYLAND_DISPLAY") != null;
    if (!wayland and std.c.getenv("DISPLAY") != null) {
        for (chords, 0..) |c, i| {
            if (i > 0) std.Io.sleep(common.fsio.io(), .fromMilliseconds(300), .awake) catch {};
            x11.typeRaw(typecli.chord(std.mem.span(c), &events).?) catch |err| {
                std.debug.print("dkde-osk: cannot type: {s}\n", .{@errorName(err)});
                return 1;
            };
        }
        return 0;
    }
    var keyboard = vk.Keyboard.open() catch |err| {
        std.debug.print("dkde-osk: cannot type: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer keyboard.close();
    var kmap = xkb.Keymap.fromNames(.{ .layout = "us" }) orelse {
        std.debug.print("dkde-osk: cannot make the US keymap\n", .{});
        return 1;
    };
    defer kmap.deinit();
    const text = kmap.asText() orelse return 1;
    defer xkb.Keymap.freeText(text);
    if (!keyboard.setKeymap(text)) {
        std.debug.print("dkde-osk: the compositor did not take the keymap\n", .{});
        return 1;
    }
    // The program with the focus takes the new keymap before it is given keys that mean something in it.
    std.Io.sleep(common.fsio.io(), .fromMilliseconds(300), .awake) catch {};
    for (chords) |c| {
        keyboard.send(typecli.chord(std.mem.span(c), &events).?);
        // A moment between chords, so a program sees one key at a time.
        std.Io.sleep(common.fsio.io(), .fromMilliseconds(300), .awake) catch {};
    }
    return 0;
}

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-osk",
        .summary = "On-screen keyboard for the login screen and the desktop",
        .usage = "[toggle|show|hide] [--layout ID] | type CHORD...",
        .options =
        \\A keyboard on the screen that types into whatever has the focus. On
        \\Wayland it needs the virtual keyboard protocol (dkde-compositor and
        \\labwc have it); on X11 it types through XTEST. One runs at a time:
        \\starting it again acts on the running one.
        \\
        \\  toggle        show it, or hide it when it is showing (the default
        \\                when one is already running)
        \\  show, hide
        \\  --layout ID   start on this layout: an xkb name such as us, de or
        \\                de(nodeadkeys), or custom:NAME for a file
        \\                ~/.config/dkde/osk/NAME.layout
        \\
        \\Layouts: the button at the top left lists yours (dkde.toml [osk]
        \\layouts), your own files and every layout of the system.
        \\EXIT STATUS: 0 done; 1 it could not start; 2 wrong usage.
        \\EXAMPLES:
        \\  dkde-osk toggle
        \\  dkde-osk show --layout "de(nodeadkeys)"
        \\  dkde-osk type ctrl+shift+t
        \\  type CHORD... type key chords through the virtual keyboard, without
        \\                showing the keyboard: modifiers and a key joined by +,
        \\                such as ctrl+shift+9 or Return, the key named by its place
        \\                on a US keyboard. Needs a compositor with the virtual
        \\                keyboard protocol (or X11 with XTEST). Exit 1 when it
        \\                cannot type, 2 for a name it does not know.
        \\
        \\Manual: man dkde-osk
        ,
        .value_options = &.{"--layout"},
    });
    const allocator = std.heap.c_allocator;
    if (init.args.vector.len >= 2 and std.mem.eql(u8, std.mem.span(init.args.vector[1]), "type"))
        std.process.exit(typeChords(init.args.vector[2..]));
    var runner: Runner = .{ .allocator = allocator };
    common.perf.init(); // before GTK: it picks the renderer
    const app = gtk.Application.new("org.dkde.osk", .{ .handles_command_line = true });
    defer app.as(gobject.Object).unref();
    _ = gio.Application.signals.command_line.connect(app, *Runner, &Runner.onCommandLine, &runner, .{});
    _ = app.as(gio.Application).run(@intCast(init.args.vector.len), @ptrCast(@constCast(init.args.vector.ptr)));
}

test {
    _ = @import("typecli.zig");
    _ = @import("xkb.zig");
    _ = @import("layout.zig");
    _ = @import("system.zig");
    _ = @import("state.zig");
}
