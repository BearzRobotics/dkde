// SPDX-License-Identifier: GPL-2.0-or-later
//! The Terminal shortcuts page: every dkde-term action with its key, to change,
//! switch off or put back. The keys are term.toml `[shortcuts]` (term.toml(5));
//! the list of actions and their defaults is common.termkeys, the table
//! dkde-term itself reads. Changes are staged like the rest of the Terminal
//! settings and written by Apply; dkde-term reads them when a window opens.

const std = @import("std");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gtk = @import("gtk4");
const common = @import("common");

const hwpages = @import("hwpages.zig");
const win = @import("window.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.termkeys);
const tk = common.termkeys;

/// What the file says about one action: nothing (the default applies), "" (switched off), or an accelerator.
const sentinel = "\x00";

pub const TermKeysPage = struct {
    window: *win.SettingsWindow,
    content: *gtk.Box,
    status: *gtk.Label,

    pub fn build(window: *win.SettingsWindow) *gtk.Box {
        const page = win.SettingsWindow.newPage(common.tr("Terminal shortcuts"));
        const self = gpa.create(TermKeysPage) catch @panic("OOM");
        self.* = .{ .window = window, .content = gtk.Box.new(.vertical, 8), .status = gtk.Label.new("") };
        _ = hwpages.note(page, common.tr("Keys that dkde-term catches before the program in it sees them. Choose Change, then press the new keys; Switch off gives the key back to the program (vim, tmux, your macros); Reset restores the default. Press Apply to save. Terminal windows that are already open keep their old keys."));
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("error");
        page.append(self.status.as(gtk.Widget));
        const reset_all = hwpages.button(TermKeysPage, self, common.tr("Reset all"), onResetAll, "", "");
        reset_all.as(gtk.Widget).setHalign(.start);
        page.append(reset_all.as(gtk.Widget));
        page.append(self.content.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *TermKeysPage, &onDestroy, self, .{});
        self.rebuild();
        return page;
    }

    fn onDestroy(_: *gtk.Box, self: *TermKeysPage) callconv(.c) void {
        gpa.destroy(self);
    }

    // ---- reading and writing term.toml ----------------------------------------------------------

    /// The stored value: null when the file does not mention the action.
    fn stored(self: *TermKeysPage, name: [:0]const u8) ?[]u8 {
        const v = self.window.term.getString(gpa, "shortcuts", name, sentinel) catch return null;
        if (v.len == 1 and v[0] == 0) {
            gpa.free(v);
            return null;
        }
        return v;
    }

    /// The key in effect (the stored one, else the default); null when the action has none.
    /// A stored value GTK cannot read counts as the default, as dkde-term treats it.
    fn effective(self: *TermKeysPage, a: tk.Action) ?[:0]u8 {
        if (self.stored(a.name)) |v| {
            defer gpa.free(v);
            if (v.len == 0) return null;
            if (parse(v)) |_| return gpa.dupeSentinel(u8, v, 0) catch null;
        }
        const d = a.accel orelse return null;
        return gpa.dupeSentinel(u8, d, 0) catch null;
    }

    const Parsed = struct { key: c_uint, mods: gdk.ModifierType };

    fn parse(text: []const u8) ?Parsed {
        var buf: [96]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch return null;
        var p: Parsed = .{ .key = 0, .mods = .{} };
        if (gtk.acceleratorParse(z, &p.key, &p.mods) == 0 or p.key == 0) return null;
        return p;
    }

    fn same(x: Parsed, y: Parsed) bool {
        return x.key == y.key and @as(c_uint, @bitCast(x.mods)) == @as(c_uint, @bitCast(y.mods));
    }

    /// The action other than `skip` that already has these keys, if any.
    fn ownerOf(self: *TermKeysPage, want: Parsed, skip: usize) ?tk.Action {
        for (tk.actions, 0..) |a, i| {
            if (i == skip) continue;
            const e = self.effective(a) orelse continue;
            defer gpa.free(e);
            if (parse(e)) |p| if (same(p, want)) return a;
        }
        return null;
    }

    fn show(text: []const u8, buf: []u8) [:0]const u8 {
        const p = parse(text) orelse return std.fmt.bufPrintSentinel(buf, "{s}", .{text}, 0) catch "?";
        const label = gtk.acceleratorGetLabel(p.key, p.mods);
        defer glib.free(label);
        return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(label)}, 0) catch "?";
    }

    /// Writes `value` for the action; the default is not written, it is simply removed from the file.
    fn store(self: *TermKeysPage, a: tk.Action, value: [:0]const u8) void {
        const is_default = if (a.accel) |d| std.mem.eql(u8, d, value) else false;
        const result = if (is_default)
            self.window.term.removeKey("shortcuts", a.name)
        else
            self.window.term.setString("shortcuts", a.name, value);
        result catch |err| {
            log.warn("cannot save shortcut {s}: {s}", .{ a.name, @errorName(err) });
            self.status.setText(common.tr("The shortcut could not be saved."));
        };
        self.rebuild();
    }

    // ---- the list -------------------------------------------------------------------------------

    fn rebuild(self: *TermKeysPage) void {
        hwpages.clear(self.content);
        for (tk.actions, 0..) |a, i| {
            const set = self.stored(a.name);
            defer if (set) |v| gpa.free(v);
            const key = self.effective(a);
            defer if (key) |k| gpa.free(k);

            var buf: [128]u8 = undefined;
            const shown: [:0]const u8 = if (key) |k| show(k, &buf) else if (set != null) common.tr("Off") else common.tr("None");
            const cap = gtk.Label.new(shown);
            cap.as(gtk.Widget).addCssClass("dkde-keycap");
            if (key == null) cap.as(gtk.Widget).addCssClass("dim-label");

            var idx_buf: [8]u8 = undefined;
            const idx = std.fmt.bufPrint(&idx_buf, "{d}", .{i}) catch continue;
            const change = hwpages.button(TermKeysPage, self, common.tr("Change\u{2026}"), onChange, idx, "");
            const off = hwpages.button(TermKeysPage, self, common.tr("Switch off"), onOff, idx, "");
            off.as(gtk.Widget).setSensitive(@intFromBool(key != null));
            const reset = hwpages.button(TermKeysPage, self, common.tr("Reset"), onReset, idx, "");
            reset.as(gtk.Widget).setSensitive(@intFromBool(set != null));

            const controls = gtk.Box.new(.horizontal, 8);
            controls.append(cap.as(gtk.Widget));
            controls.append(change.as(gtk.Widget));
            controls.append(off.as(gtk.Widget));
            controls.append(reset.as(gtk.Widget));
            var name_z: [96]u8 = undefined;
            const label = std.fmt.bufPrintSentinel(&name_z, "{s}", .{common.i18n.translate(a.label)}, 0) catch continue;
            win.SettingsWindow.addRow(self.content, label, controls.as(gtk.Widget));
        }
    }

    fn actionAt(idx: []const u8) ?struct { i: usize, a: tk.Action } {
        const i = std.fmt.parseInt(usize, idx, 10) catch return null;
        if (i >= tk.actions.len) return null;
        return .{ .i = i, .a = tk.actions[i] };
    }

    fn onOff(self: *TermKeysPage, idx: []const u8, _: []const u8) void {
        const at = actionAt(idx) orelse return;
        self.status.setText("");
        // "" is a value of its own: it overrides the default, where removing the entry would bring it back.
        self.window.term.setString("shortcuts", at.a.name, "") catch |err| {
            log.warn("cannot save shortcut {s}: {s}", .{ at.a.name, @errorName(err) });
            self.status.setText(common.tr("The shortcut could not be saved."));
        };
        self.rebuild();
    }

    fn onReset(self: *TermKeysPage, idx: []const u8, _: []const u8) void {
        const at = actionAt(idx) orelse return;
        self.status.setText("");
        self.window.term.removeKey("shortcuts", at.a.name) catch |err| log.warn("cannot reset shortcut {s}: {s}", .{ at.a.name, @errorName(err) });
        self.rebuild();
    }

    fn onResetAll(self: *TermKeysPage, _: []const u8, _: []const u8) void {
        self.status.setText("");
        for (tk.actions) |a| if (self.stored(a.name)) |v| {
            gpa.free(v);
            self.window.term.removeKey("shortcuts", a.name) catch |err| log.warn("cannot reset shortcut {s}: {s}", .{ a.name, @errorName(err) });
        };
        self.rebuild();
    }

    /// Gives the action the keys, unless another action already has them.
    fn apply(self: *TermKeysPage, index: usize, accel: [:0]const u8) void {
        self.status.setText("");
        const a = tk.actions[index];
        const want = parse(accel) orelse return;
        if (self.ownerOf(want, index)) |other| {
            var buf: [128]u8 = undefined;
            var z: [256]u8 = undefined;
            self.status.setText(std.fmt.bufPrintSentinel(&z, "{s} is already used by \"{s}\". Switch that one off or change it first.", .{ show(accel, &buf), common.i18n.translate(other.label) }, 0) catch "That shortcut is already used.");
            return;
        }
        self.store(a, accel);
    }

    // ---- capturing the keys ---------------------------------------------------------------------

    const Capture = struct {
        page: *TermKeysPage,
        dialog: *gtk.Window,
        index: usize,
    };

    fn onChange(self: *TermKeysPage, idx: []const u8, _: []const u8) void {
        const at = actionAt(idx) orelse return;
        const dialog = gtk.Window.new();
        dialog.setTitle(common.tr("New shortcut"));
        dialog.setTransientFor(self.window.window.as(gtk.Window));
        dialog.setModal(1);
        common.dialogs.closeOnEscape(dialog);
        dialog.setDefaultSize(380, 150);
        dialog.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 10);
        common.widgets.margins(box.as(gtk.Widget), 20);
        dialog.setChild(box.as(gtk.Widget));
        var z: [160]u8 = undefined;
        const heading = gtk.Label.new(std.fmt.bufPrintSentinel(&z, "Press the new shortcut for \"{s}\"", .{common.i18n.translate(at.a.label)}, 0) catch "");
        heading.as(gtk.Widget).addCssClass("heading");
        heading.setWrap(1);
        box.append(heading.as(gtk.Widget));
        const hint = gtk.Label.new(common.tr("Hold the modifiers and press a key, for example Ctrl+Shift+T. A function key can be used alone. Esc cancels."));
        hint.setWrap(1);
        hint.as(gtk.Widget).addCssClass("dim-label");
        box.append(hint.as(gtk.Widget));

        const cap = gpa.create(Capture) catch return;
        cap.* = .{ .page = self, .dialog = dialog, .index = at.i };
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Capture, &onCapturePressed, cap, .{});
        dialog.as(gtk.Widget).addController(keys.as(gtk.EventController));
        _ = gtk.Widget.signals.destroy.connect(dialog, *Capture, &onCaptureDestroy, cap, .{});
        dialog.present();
    }

    fn onCaptureDestroy(_: *gtk.Window, cap: *Capture) callconv(.c) void {
        gpa.destroy(cap);
    }

    fn onCapturePressed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, cap: *Capture) callconv(.c) c_int {
        const lower = gdk.keyvalToLower(keyval);
        const name = if (gdk.keyvalName(lower)) |n| std.mem.span(n) else return 1;
        // Only these modifiers make a shortcut: Caps Lock and Num Lock must not.
        const mods: gdk.ModifierType = .{ .control_mask = state.control_mask, .alt_mask = state.alt_mask, .shift_mask = state.shift_mask, .super_mask = state.super_mask };
        if (std.mem.eql(u8, name, "Escape") and !mods.control_mask and !mods.alt_mask and !mods.super_mask) {
            cap.dialog.destroy();
            return 1;
        }
        // A modifier alone is not a shortcut: wait for the key.
        for ([_][]const u8{ "Shift_", "Control_", "Alt_", "Super_", "Meta_", "Hyper_", "ISO_Level", "Caps_Lock", "Num_Lock" }) |pre| {
            if (std.mem.startsWith(u8, name, pre)) return 1;
        }
        // A key that types a character, with nothing or only Shift, would stop that character reaching the program.
        if (!mods.control_mask and !mods.alt_mask and !mods.super_mask and gdk.keyvalToUnicode(lower) != 0) return 1;
        const accel = gtk.acceleratorName(lower, mods);
        defer glib.free(accel);
        var buf: [96]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{std.mem.span(accel)}, 0) catch return 1;
        // The dialog goes first: applying rebuilds the list behind it.
        const page = cap.page;
        const index = cap.index;
        cap.dialog.destroy();
        page.apply(index, text);
        return 1;
    }
};
