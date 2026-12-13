//! The Windows page's "Where each program opens" section: rules for single programs (compositor.toml
//! `[[rules]]`), added and removed here instead of by hand. See windowrules.zig for the text edits.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const rules = @import("windowrules.zig");
const win = @import("window.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;
const t = common.tr;

const positions = [_]?[*:0]const u8{ "Where the window manager puts it", "Centre", "Top left", "Top", "Top right", "Left", "Right", "Bottom left", "Bottom", "Bottom right", null };
const position_names = [_][]const u8{ "", "center", "top-left", "top", "top-right", "left", "right", "bottom-left", "bottom", "bottom-right" };

pub const Panel = struct {
    window: *SettingsWindow,
    list: *gtk.Box,
    app: *gtk.Entry,
    width: *gtk.SpinButton,
    height: *gtk.SpinButton,
    position: *gtk.DropDown,
    desktop: *gtk.SpinButton,
    maximized: *gtk.CheckButton,

    pub fn add(window: *SettingsWindow, page: *gtk.Box) void {
        const self = gpa.create(Panel) catch return;
        self.* = .{
            .window = window,
            .list = gtk.Box.new(.vertical, 4),
            .app = gtk.Entry.new(),
            .width = gtk.SpinButton.newWithRange(0, 16000, 10),
            .height = gtk.SpinButton.newWithRange(0, 16000, 10),
            .position = gtk.DropDown.newFromStrings(@ptrCast(&positions)),
            .desktop = gtk.SpinButton.newWithRange(0, 32, 1),
            .maximized = gtk.CheckButton.newWithLabel(t("Open maximized")),
        };
        const heading = gtk.Label.new(t("Where each program opens"));
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        page.append(heading.as(gtk.Widget));
        const hint = gtk.Label.new(t("A rule gives one program its own size, place or desktop every time it opens. The program name is the window's application id, such as dkde-calc, dkde-term or firefox (a * matches anything). A size or desktop of 0 means leave it alone."));
        hint.setXalign(0);
        hint.setWrap(1);
        hint.as(gtk.Widget).addCssClass("dkde-setting-desc");
        page.append(hint.as(gtk.Widget));
        page.append(self.list.as(gtk.Widget));

        self.app.setPlaceholderText("dkde-calc");
        SettingsWindow.addRowDesc(page, t("Program"), t("Its application id."), self.app.as(gtk.Widget));
        SettingsWindow.addRowDesc(page, t("Width (pixels)"), null, self.width.as(gtk.Widget));
        SettingsWindow.addRowDesc(page, t("Height (pixels)"), null, self.height.as(gtk.Widget));
        SettingsWindow.addRowDesc(page, t("Place"), null, self.position.as(gtk.Widget));
        SettingsWindow.addRowDesc(page, t("Desktop"), t("Which desktop it opens on, counting from 1."), self.desktop.as(gtk.Widget));
        SettingsWindow.addRowDesc(page, t("Size"), null, self.maximized.as(gtk.Widget));
        const button = gtk.Button.newWithLabel(t("Add rule"));
        button.as(gtk.Widget).setHalign(.start);
        _ = gtk.Button.signals.clicked.connect(button, *Panel, &onAdd, self, .{});
        page.append(button.as(gtk.Widget));
        self.list.as(gobject.Object).setDataFull("dkde-state", self, release);
        self.refresh();
    }

    fn release(data: ?*anyopaque) callconv(.c) void {
        gpa.destroy(@as(*Panel, @ptrCast(@alignCast(data.?))));
    }

    fn describe(buf: []u8, r: anytype) [:0]const u8 {
        var w = std.Io.Writer.fixed(buf[0 .. buf.len - 1]);
        w.print("{s}", .{r.app_id orelse r.title orelse "?"}) catch {};
        if (r.width != null or r.height != null) w.print("  {d}\u{d7}{d}", .{ r.width orelse 0, r.height orelse 0 }) catch {};
        if (r.position) |p| w.print("  {s}", .{@tagName(p)}) catch {};
        if (r.x != null or r.y != null) w.print("  at {d},{d}", .{ r.x orelse 0, r.y orelse 0 }) catch {};
        if (r.workspace) |d| w.print("  desktop {d}", .{d + 1}) catch {};
        if (r.maximized orelse false) w.writeAll("  maximized") catch {};
        const n = w.end;
        buf[n] = 0;
        return buf[0..n :0];
    }

    fn refresh(self: *Panel) void {
        while (self.list.as(gtk.Widget).getFirstChild()) |child| self.list.remove(child);
        const cfg = self.window.compositorConfig();
        defer @import("shared").config.free(self.window.allocator, cfg);
        for (cfg.rules, 0..) |r, i| {
            const row = gtk.Box.new(.horizontal, 8);
            row.as(gtk.Widget).addCssClass("dkde-setting-row");
            var buf: [200]u8 = undefined;
            const label = gtk.Label.new(describe(&buf, r));
            label.setXalign(0);
            label.as(gtk.Widget).setHexpand(1);
            row.append(label.as(gtk.Widget));
            const rm = gtk.Button.newWithLabel(t("Remove"));
            rm.as(gobject.Object).setData("dkde-index", @ptrFromInt(i + 1));
            _ = gtk.Button.signals.clicked.connect(rm, *Panel, &onRemove, self, .{});
            row.append(rm.as(gtk.Widget));
            self.list.append(row.as(gtk.Widget));
        }
        if (cfg.rules.len == 0) {
            const none = gtk.Label.new(t("No rules yet."));
            none.setXalign(0);
            none.as(gtk.Widget).addCssClass("dim-label");
            self.list.append(none.as(gtk.Widget));
        }
    }

    fn onAdd(_: *gtk.Button, self: *Panel) callconv(.c) void {
        const entered = std.mem.span(self.app.as(gtk.Editable).getText());
        const w: i32 = @intFromFloat(self.width.getValue());
        const h: i32 = @intFromFloat(self.height.getValue());
        const d: i32 = @intFromFloat(self.desktop.getValue());
        const sel = self.position.getSelected();
        const spec: rules.Spec = .{
            .app_id = entered,
            .width = if (w > 0) w else null,
            .height = if (h > 0) h else null,
            .position = if (sel < position_names.len) position_names[sel] else "",
            .maximized = self.maximized.getActive() != 0,
            .workspace = if (d > 0) @intCast(d) else null,
        };
        if (!rules.valid(spec)) {
            common.dialogs.showError(self.window.window.as(gtk.Window), t("The rule is not complete"), t("Give the program's application id and at least one thing to set (a size, a place, a desktop or maximized)."));
            return;
        }
        const before = self.window.readCompositorToml() catch return;
        defer gpa.free(before);
        const after = rules.append(gpa, before, spec) catch return;
        defer gpa.free(after);
        if (!self.window.writeCompositorToml(after)) return;
        self.app.as(gtk.Editable).setText("");
        self.refresh();
    }

    fn onRemove(button: *gtk.Button, self: *Panel) callconv(.c) void {
        const raw = @intFromPtr(button.as(gobject.Object).getData("dkde-index") orelse return);
        if (raw == 0) return;
        const before = self.window.readCompositorToml() catch return;
        defer gpa.free(before);
        const after = rules.remove(gpa, before, raw - 1) catch return;
        defer gpa.free(after);
        if (!self.window.writeCompositorToml(after)) return;
        self.refresh();
    }
};
