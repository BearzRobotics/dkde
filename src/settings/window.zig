// SPDX-License-Identifier: GPL-2.0-or-later
//! The settings window (SPEC.md 5.5): major categories on the left, a list of pages and then a page on the
//! right. Every control writes its config file the moment it changes; the
//! running components pick the change up through their file monitors.

const std = @import("std");
const termschemes = @import("termschemes");
const gdk = @import("gdk4");
const gio = @import("gio2");
const giounix = @import("giounix2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const pango = @import("pango1");
const common = @import("common");

const labwc = common.labwc;
const shared = @import("shared");
const windowrulespage = @import("windowrulespage.zig");
const sessionconf = @import("sessionconf.zig");
const audio = common.audio;
const users = @import("users.zig");
const hwpages = @import("hwpages.zig");
const aboutpage = @import("aboutpage.zig");
const developerpage = @import("developerpage.zig");
const regionpage = @import("regionpage.zig");
const onlinepage = @import("onlinepage.zig");
const editorpage = @import("editorpage.zig");
const termkeyspage = @import("termkeyspage.zig");
const loginpage = @import("loginpage.zig");
const sourcespage = @import("sourcespage.zig");
const freezepage = @import("freezepage.zig");
const termpreview = @import("termpreview.zig");
const fontpicker = @import("fontpicker.zig");

const log = std.log.scoped(.settings);

const Page = struct { id: [:0]const u8, title: [:0]const u8, icon: [:0]const u8, category: usize, desc: [:0]const u8 };
const Section = struct { id: [:0]const u8, title: [:0]const u8, icon: [:0]const u8 };

/// The sidebar: major categories. Each opens a list of its pages (SPEC.md 5.5).
const sections = [_]Section{
    .{ .id = "personalization", .title = "Personalization", .icon = "applications-graphics-symbolic" },
    .{ .id = "system", .title = "System", .icon = "computer-symbolic" },
    .{ .id = "devices", .title = "Network & devices", .icon = "network-wireless-symbolic" },
    .{ .id = "apps", .title = "Apps", .icon = "view-app-grid-symbolic" },
    .{ .id = "time", .title = "Time & language", .icon = "preferences-system-time-symbolic" },
    .{ .id = "accounts", .title = "Accounts", .icon = "avatar-default-symbolic" },
};

/// The pages. `id` is what `--page` takes; `category` indexes `sections`.
const pages = [_]Page{
    .{ .id = "appearance", .title = "Appearance", .icon = "applications-graphics-symbolic", .category = 0, .desc = "Dark mode, accent colour, icons, wallpaper" },
    .{ .id = "taskbar", .title = "Taskbar", .icon = "view-list-symbolic", .category = 0, .desc = "The panel: position, size, clock and tray" },
    .{ .id = "windows", .title = "Windows", .icon = "view-restore-symbolic", .category = 0, .desc = "Floating or tiling windows, gaps, focus, and which window system starts" },
    .{ .id = "effects", .title = "Effects", .icon = "applications-graphics-symbolic", .category = 0, .desc = "Optional window animations, Scale and Expo overviews, dimming" },
    .{ .id = "startmenu", .title = "Start menu", .icon = "start-here-symbolic", .category = 0, .desc = "Pinned apps and how the menu looks" },
    .{ .id = "display", .title = "Display", .icon = "video-display-symbolic", .category = 1, .desc = "Resolution, scale, arrangement and night light" },
    .{ .id = "audio", .title = "Sound", .icon = "audio-volume-high-symbolic", .category = 1, .desc = "Volume and the input and output devices" },
    .{ .id = "power", .title = "Power & lock", .icon = "system-shutdown-symbolic", .category = 1, .desc = "Sleep, screen lock and the power button" },
    .{ .id = "network", .title = "Network", .icon = "network-wireless-symbolic", .category = 2, .desc = "Wi-Fi and wired connections" },
    .{ .id = "bluetooth", .title = "Bluetooth", .icon = "bluetooth-symbolic", .category = 2, .desc = "Pair and manage Bluetooth devices" },
    .{ .id = "printers", .title = "Printers", .icon = "printer-symbolic", .category = 2, .desc = "Printers and print queues" },
    .{ .id = "mouse", .title = "Mouse & touchpad", .icon = "input-mouse-symbolic", .category = 2, .desc = "Pointer speed, size and theme, scrolling and tapping" },
    .{ .id = "keyboard", .title = "Keyboard", .icon = "input-keyboard-symbolic", .category = 2, .desc = "Layouts for typing" },
    .{ .id = "access", .title = "Accessibility", .icon = "preferences-desktop-accessibility-symbolic", .category = 2, .desc = "Text size, cursor size, high contrast, reduced motion and the on-screen keyboard" },
    .{ .id = "shortcuts", .title = "Keyboard shortcuts", .icon = "preferences-desktop-keyboard-shortcuts-symbolic", .category = 2, .desc = "Keys that open apps and manage windows" },
    .{ .id = "defaults", .title = "Default apps", .icon = "preferences-other-symbolic", .category = 3, .desc = "Which app opens which kind of file" },
    .{ .id = "files", .title = "Files", .icon = "system-file-manager-symbolic", .category = 3, .desc = "The file manager: view, sort, sidebar and right-click menu" },
    .{ .id = "editor", .title = "Text editor", .icon = "accessories-text-editor-symbolic", .category = 3, .desc = "dkde-edit: language servers for errors, documentation and go to definition" },
    .{ .id = "terminal", .title = "Terminal", .icon = "utilities-terminal-symbolic", .category = 3, .desc = "The terminal window you open on the desktop (dkde-term). Your own settings, with profiles" },
    .{ .id = "termkeys", .title = "Terminal shortcuts", .icon = "preferences-desktop-keyboard-shortcuts-symbolic", .category = 3, .desc = "The keys dkde-term catches: change them, or switch them off to keep them for your programs and macros" },
    .{ .id = "sources", .title = "Software sources", .icon = "system-software-install-symbolic", .category = 3, .desc = "Where Software gets apps: apk repositories and Flatpak remotes (administrator)" },
    .{ .id = "datetime", .title = "Date & time", .icon = "preferences-system-time-symbolic", .category = 4, .desc = "Time zone, clock and calendar system" },
    .{ .id = "region", .title = "Language & region", .icon = "preferences-desktop-locale-symbolic", .category = 4, .desc = "Language, and how dates, numbers, currency and measurements are written" },
    .{ .id = "freeze", .title = "Reset on reboot", .icon = "view-refresh-symbolic", .category = 1, .desc = "dkfreeze: undo everything at each reboot, for library and lab computers (administrator; where dkfreeze is installed)" },
    .{ .id = "about", .title = "About", .icon = "help-about-symbolic", .category = 1, .desc = "This computer: name, system, processor, memory, graphics, storage, DKDE version" },
    .{ .id = "developer", .title = "For developers", .icon = "applications-development-symbolic", .category = 1, .desc = "Logging, the GTK inspector and diagnostics for DKDE programs" },
    .{ .id = "online", .title = "Online accounts", .icon = "preferences-system-network-symbolic", .category = 5, .desc = "Optional online calendars for the calendar and its reminders" },
    .{ .id = "loginscreen", .title = "Login screen", .icon = "system-lock-screen-symbolic", .category = 5, .desc = "How the login screen looks: accounts, background, colours (administrator)" },
    .{ .id = "users", .title = "User", .icon = "avatar-default-symbolic", .category = 5, .desc = "Your account and the other accounts on this computer" },
};

/// Ties one control to one config key.
/// One in-place font chooser (see `SettingsWindow.fontRow`).
const FontRow = struct {
    window: *SettingsWindow,
    config: *common.Config,
    group: [:0]const u8,
    key: [:0]const u8,
    names: [][:0]u8,
    dropdown: *gtk.DropDown,
    size: *gtk.SpinButton,
    sample: *gtk.Label,

    fn text(self: *const FontRow, buf: []u8) ?[]const u8 {
        const i = self.dropdown.getSelected();
        if (i >= self.names.len) return null;
        return fontpicker.join(buf, self.names[i], @intCast(self.size.getValueAsInt()));
    }

    /// The sample line in the chosen font.
    fn showSample(self: *FontRow) void {
        var buf: [256]u8 = undefined;
        const value = self.text(&buf) orelse return;
        var z: [260]u8 = undefined;
        const desc_text = std.fmt.bufPrintSentinel(&z, "{s}", .{value}, 0) catch return;
        const desc = pango.FontDescription.fromString(desc_text);
        defer desc.free();
        const attrs = pango.AttrList.new();
        defer attrs.unref();
        attrs.insert(pango.AttrFontDesc.new(desc));
        self.sample.setAttributes(attrs);
    }

    fn save(self: *FontRow) void {
        var buf: [256]u8 = undefined;
        const value = self.text(&buf) orelse return;
        var z: [260]u8 = undefined;
        const zvalue = std.fmt.bufPrintSentinel(&z, "{s}", .{value}, 0) catch return;
        self.config.setString(self.group, self.key, zvalue) catch |err| log.warn("cannot save {s}: {s}", .{ self.key, @errorName(err) });
        self.showSample();
    }

    fn onChanged(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *FontRow) callconv(.c) void {
        self.save();
    }

    fn onSize(_: *gtk.SpinButton, self: *FontRow) callconv(.c) void {
        self.save();
    }
};

const Binding = struct {
    window: *SettingsWindow,
    config: *common.Config,
    group: [:0]const u8,
    key: [:0]const u8,
};

pub const SettingsWindow = struct {
    allocator: std.mem.Allocator,
    window: *gtk.ApplicationWindow,
    stack: *gtk.Stack,
    scroller: *gtk.ScrolledWindow = undefined,

    shared: common.Config, // dkde.toml
    panel: common.Config, // panel.toml
    term: common.Config, // term.toml
    files: common.Config, // files.toml, written at once

    bindings: std.ArrayList(*Binding) = .empty,
    font_rows: std.ArrayList(*FontRow) = .empty,
    /// The eight "which snap layouts" check boxes, in the order of the card.
    snap_checks: [8]?*gtk.CheckButton = @splat(null),
    /// Config group names that bindings point at; freed with the window.
    strings: std.ArrayList([:0]u8) = .empty,
    /// Installed apps, for the pickers.
    apps: std.ArrayList(*gio.AppInfo) = .empty,
    pinned: std.ArrayList([]u8) = .empty,
    /// Names of the icon themes in the Appearance drop-down, in order.
    icon_themes: std.ArrayList([:0]u8) = .empty,
    ui_icon_themes: std.ArrayList([:0]u8) = .empty,
    /// Ids of the installed dkde themes, in the order the picker lists them after "Default".
    themes: std.ArrayList([:0]u8) = .empty,
    pinned_box: ?*gtk.Box = null,
    profile_box: ?*gtk.Box = null,
    bookmark_box: ?*gtk.Box = null,
    command_box: ?*gtk.Box = null,
    command_name: ?*gtk.Entry = null,
    command_line: ?*gtk.Entry = null,
    /// The previews in the profile cards; they follow the staged values.
    term_previews: std.ArrayList(*termpreview.TermPreview) = .empty,
    profile_name: ?[]u8 = null,
    debounce_source: c_uint = 0,
    /// The pointer speed `debounce_source` is waiting to write.
    speed_pending: f64 = 0,
    /// The sound tool that answered, found when the Sound page is built.
    audio_backend: ?audio.Backend = null,
    accounts_list: ?*gtk.ListBox = null,
    /// Where the add-user, password, name and groups forms open, under the account buttons.
    account_form: ?*gtk.Box = null,
    /// The Sound page runs external tools, so it is built on first visit.
    audio_built: bool = false,
    sidebar: ?*gtk.ListBox = null,
    /// The bar above a page: back to its category, and where you are.
    crumb_bar: *gtk.Box = undefined,
    crumb_label: *gtk.Label = undefined,
    crumb_section: *gtk.Button = undefined,
    /// The page being shown, or null while a category's list is shown.
    current_sub: ?usize = null,
    current_cat: usize = 0,
    /// Set while the code selects a sidebar row itself.
    nav_busy: bool = false,
    search_text: [64]u8 = undefined,
    search_len: usize = 0,
    account_names: std.ArrayList([:0]u8) = .empty,
    selected_account: ?usize = null,
    /// The bar that appears when settings are changed but not applied.
    apply_bar: *gtk.Box = undefined,
    apply_label: *gtk.Label = undefined,

    pub fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*SettingsWindow {
        const self = try allocator.create(SettingsWindow);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = gtk.ApplicationWindow.new(app),
            .stack = gtk.Stack.new(),
            .shared = try common.Config.load(allocator, "dkde.toml"),
            .panel = try common.Config.load(allocator, "panel.toml"),
            .term = try common.Config.load(allocator, "term.toml"),
            .files = try common.Config.load(allocator, "files.toml"),
        };
        self.loadApps();
        // Changes are held until Apply: the files are not written before.
        self.shared.stage(SettingsWindow, onStaged, self);
        self.panel.stage(SettingsWindow, onStaged, self);
        self.term.stage(SettingsWindow, onStaged, self);

        const window = self.window;
        window.as(gtk.Window).setTitle(common.tr("Settings"));
        // Roomy enough for the longest pages (Appearance with the theme, fonts and wallpaper), but no
        // bigger than the first monitor, so the window always fits.
        var want_w: c_int = 1120;
        var want_h: c_int = 800;
        if (gdk.Display.getDefault()) |display| {
            if (display.getMonitors().getItem(0)) |item| {
                const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
                var geometry: gdk.Rectangle = undefined;
                monitor.getGeometry(&geometry);
                if (geometry.f_width > 0) want_w = @min(want_w, geometry.f_width - 40);
                if (geometry.f_height > 0) want_h = @min(want_h, geometry.f_height - 80);
            }
        }
        window.as(gtk.Window).setDefaultSize(want_w, want_h);
        window.as(gtk.Widget).addCssClass("dkde");
        const header = common.header.create(window.as(gtk.Window), "preferences-system", true);
        // The administrator padlock: unlock once for the pages that change the system (time zone, network
        // address, printers, accounts) instead of typing the password for each change.
        header.packEnd(common.elevate.padlock(window.as(gtk.Window)).as(gtk.Widget));

        const sidebar = gtk.ListBox.new();
        self.sidebar = sidebar;
        sidebar.as(gtk.Widget).addCssClass("navigation-sidebar");
        inline for (sections) |page| {
            const row = gtk.Box.new(.horizontal, 12);
            row.as(gtk.Widget).setMarginTop(8);
            row.as(gtk.Widget).setMarginBottom(8);
            row.as(gtk.Widget).setMarginStart(8);
            row.append(gtk.Image.newFromIconName(page.icon).as(gtk.Widget));
            const label = gtk.Label.new(common.tr(page.title));
            label.setXalign(0);
            row.append(label.as(gtk.Widget));
            sidebar.append(row.as(gtk.Widget));
        }
        sidebar.setFilterFunc(filterPages, self, null);
        _ = gtk.ListBox.signals.row_selected.connect(sidebar, *SettingsWindow, &onCategory, self, .{});

        self.addEagerPages();

        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(self.stack.as(gtk.Widget));
        scroller.as(gtk.Widget).setHexpand(1);
        scroller.as(gtk.Widget).addCssClass("dkde-settings-content");
        self.scroller = scroller;
        // Each page is as tall as it is, not as tall as the tallest one.
        self.stack.setVhomogeneous(0);

        const crumb_bar = gtk.Box.new(.horizontal, 8);
        crumb_bar.as(gtk.Widget).setMarginTop(8);
        crumb_bar.as(gtk.Widget).setMarginStart(16);
        const back = gtk.Button.newFromIconName("go-previous-symbolic");
        back.as(gtk.Widget).addCssClass("flat");
        back.as(gtk.Widget).setTooltipText(common.tr("Back"));
        _ = gtk.Button.signals.clicked.connect(back, *SettingsWindow, &onBack, self, .{});
        crumb_bar.append(back.as(gtk.Widget));
        // The section's name is a link back to its list, as the arrow is.
        const crumb_section = gtk.Button.newWithLabel("");
        crumb_section.as(gtk.Widget).addCssClass("flat");
        _ = gtk.Button.signals.clicked.connect(crumb_section, *SettingsWindow, &onBack, self, .{});
        crumb_bar.append(crumb_section.as(gtk.Widget));
        self.crumb_section = crumb_section;
        self.crumb_label = gtk.Label.new("");
        self.crumb_label.as(gtk.Widget).addCssClass("dim-label");
        crumb_bar.append(self.crumb_label.as(gtk.Widget));
        crumb_bar.as(gtk.Widget).setVisible(0);
        self.crumb_bar = crumb_bar;
        const content = gtk.Box.new(.vertical, 0);
        content.append(crumb_bar.as(gtk.Widget));
        scroller.as(gtk.Widget).setVexpand(1);
        content.append(scroller.as(gtk.Widget));
        content.as(gtk.Widget).setHexpand(1);

        const paned = gtk.Paned.new(.horizontal);
        const side_scroller = gtk.ScrolledWindow.new();
        side_scroller.setChild(sidebar.as(gtk.Widget));
        side_scroller.as(gtk.Widget).setVexpand(1);

        // Left column: who you are, a search box, then the categories.
        const side = gtk.Box.new(.vertical, 8);
        side.as(gtk.Widget).addCssClass("dkde-settings-side");
        side.as(gtk.Widget).setSizeRequest(260, -1);
        side.append(self.profileCard().as(gtk.Widget));
        const search = gtk.SearchEntry.new();
        search.setPlaceholderText(common.tr("Find a setting"));
        search.as(gtk.Widget).setMarginStart(8);
        search.as(gtk.Widget).setMarginEnd(8);
        _ = gtk.SearchEntry.signals.search_changed.connect(search, *SettingsWindow, &onSearch, self, .{});
        side.append(search.as(gtk.Widget));
        side.append(side_scroller.as(gtk.Widget));
        paned.setStartChild(side.as(gtk.Widget));
        paned.setEndChild(content.as(gtk.Widget));
        paned.setShrinkStartChild(0);
        paned.setResizeStartChild(0);
        paned.as(gtk.Widget).setVexpand(1);

        // The Apply bar, shown only while there is something to apply.
        self.apply_bar = gtk.Box.new(.horizontal, 8);
        self.apply_bar.as(gtk.Widget).addCssClass("dkde-apply-bar");
        self.apply_bar.as(gtk.Widget).setMarginTop(8);
        self.apply_bar.as(gtk.Widget).setMarginBottom(8);
        self.apply_bar.as(gtk.Widget).setMarginStart(16);
        self.apply_bar.as(gtk.Widget).setMarginEnd(16);
        self.apply_label = gtk.Label.new("");
        self.apply_label.setXalign(0);
        self.apply_label.as(gtk.Widget).setHexpand(1);
        self.apply_bar.append(self.apply_label.as(gtk.Widget));
        const revert = gtk.Button.newWithLabel(common.tr("Revert"));
        const apply = gtk.Button.newWithLabel(common.tr("Apply"));
        apply.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(revert, *SettingsWindow, &onRevert, self, .{});
        _ = gtk.Button.signals.clicked.connect(apply, *SettingsWindow, &onApply, self, .{});
        self.apply_bar.append(revert.as(gtk.Widget));
        self.apply_bar.append(apply.as(gtk.Widget));
        self.apply_bar.as(gtk.Widget).setVisible(0);

        const body = gtk.Box.new(.vertical, 0);
        body.append(paned.as(gtk.Widget));
        body.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
        body.append(self.apply_bar.as(gtk.Widget));
        window.as(gtk.Window).setChild(body.as(gtk.Widget));

        _ = gtk.Window.signals.close_request.connect(window.as(gtk.Window), *SettingsWindow, &onCloseRequest, self, .{});
        _ = gtk.Widget.signals.destroy.connect(window, *SettingsWindow, &onDestroy, self, .{});
        if (sidebar.getRowAtIndex(0)) |row| sidebar.selectRow(row);
        return self;
    }

    /// The pages whose settings are plain config values.
    fn addEagerPages(self: *SettingsWindow) void {
        _ = self.stack.addNamed(self.appearancePage().as(gtk.Widget), "appearance");
        _ = self.stack.addNamed(self.taskbarPage().as(gtk.Widget), "taskbar");
        _ = self.stack.addNamed(self.windowsPage().as(gtk.Widget), "windows");
        _ = self.stack.addNamed(self.effectsPage().as(gtk.Widget), "effects");
        _ = self.stack.addNamed(self.startMenuPage().as(gtk.Widget), "startmenu");
        _ = self.stack.addNamed(self.terminalPage().as(gtk.Widget), "terminal");
        _ = self.stack.addNamed(self.filesPage().as(gtk.Widget), "files");
        _ = self.stack.addNamed(self.keyboardPage().as(gtk.Widget), "keyboard");
        _ = self.stack.addNamed(self.accessPage().as(gtk.Widget), "access");
        _ = self.stack.addNamed(self.mousePage().as(gtk.Widget), "mouse");
        _ = self.stack.addNamed(self.defaultsPage().as(gtk.Widget), "defaults");
        _ = self.stack.addNamed(self.userPage().as(gtk.Widget), "users");
    }

    // ---- Apply and Revert ------------------------------------------------

    fn pendingCount(self: *const SettingsWindow) usize {
        return self.shared.pendingCount() + self.panel.pendingCount() + self.term.pendingCount();
    }

    fn onStaged(self: *SettingsWindow) void {
        for (self.term_previews.items) |p| p.refresh();
        const n = self.pendingCount();
        self.apply_bar.as(gtk.Widget).setVisible(@intFromBool(n > 0));
        var buf: [96]u8 = undefined;
        self.apply_label.setText(std.fmt.bufPrintSentinel(&buf, "{d} change{s} not applied yet", .{ n, if (n == 1) "" else "s" }, 0) catch "");
    }

    /// Writes every pending change; returns false if a file could not be written.
    fn applyAll(self: *SettingsWindow) bool {
        var ok = true;
        for ([_]*common.Config{ &self.shared, &self.panel, &self.term }) |cfg| {
            cfg.apply() catch {
                ok = false;
            };
        }
        if (!ok) common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot save the settings"), common.tr("A settings file could not be written. Your changes are still pending."));
        return ok;
    }

    fn onApply(_: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        _ = self.applyAll();
    }

    fn onRevert(_: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        self.revertAll();
    }

    /// Forgets the pending changes and shows the saved values again.
    fn revertAll(self: *SettingsWindow) void {
        for ([_]*common.Config{ &self.shared, &self.panel, &self.term }) |cfg| cfg.discard() catch {};
        // The controls still show the unapplied values: build the pages again.
        const sidebar = self.sidebar orelse return;
        while (self.stack.as(gtk.Widget).getFirstChild()) |child| {
            // A page is freed when its widget goes, which waits for any
            // administrator command that will answer to it.
            _ = child.as(gobject.Object).ref();
            self.stack.remove(child);
            common.elevate.whenIdle(releaseWidget, child);
        }
        self.audio_built = false;
        self.addEagerPages();
        _ = sidebar;
        if (self.current_sub) |i| self.openSub(i) else self.openCategory(self.current_cat);
    }

    fn releaseWidget(raw: *anyopaque) void {
        const widget: *gtk.Widget = @ptrCast(@alignCast(raw));
        widget.as(gobject.Object).unref();
    }

    fn onCloseRequest(_: *gtk.Window, self: *SettingsWindow) callconv(.c) c_int {
        // While the window is still there to report a failure.
        self.flushSpeed();
        if (self.pendingCount() == 0) return 0;
        common.dialogs.chooseWithDefault(
            self.window.as(gtk.Window),
            common.tr("Apply your changes?"),
            common.tr("Some settings have been changed but not applied."),
            &.{ "Cancel", "Discard", "Apply" },
            0,
            2,
            SettingsWindow,
            onCloseAnswer,
            self,
        );
        return 1;
    }

    fn onCloseAnswer(self: *SettingsWindow, index: c_int) void {
        switch (index) {
            1 => {
                for ([_]*common.Config{ &self.shared, &self.panel, &self.term }) |cfg| cfg.discard() catch {};
                self.window.as(gtk.Window).close();
            },
            2 => if (self.applyAll()) self.window.as(gtk.Window).close(),
            else => {},
        }
    }

    /// The account card at the top of the navigation, like Windows 11's.
    fn profileCard(self: *SettingsWindow) *gtk.Box {
        const card = gtk.Box.new(.horizontal, 12);
        card.as(gtk.Widget).addCssClass("dkde-profile-card");
        const avatar = gtk.Image.new();
        avatar.setPixelSize(48);
        avatar.as(gtk.Widget).addCssClass("dkde-avatar");
        self.showPicture(avatar);
        card.append(avatar.as(gtk.Widget));

        const texts = gtk.Box.new(.vertical, 0);
        texts.as(gtk.Widget).setValign(.center);
        const name = gtk.Label.new(common.user.displayName());
        name.setXalign(0);
        name.as(gtk.Widget).addCssClass("dkde-profile-name");
        const kind = gtk.Label.new(if (common.user.currentUserIsAdmin(self.allocator)) common.tr("Administrator") else common.tr("Local account"));
        kind.setXalign(0);
        kind.as(gtk.Widget).addCssClass("dkde-setting-desc");
        texts.append(name.as(gtk.Widget));
        texts.append(kind.as(gtk.Widget));
        card.append(texts.as(gtk.Widget));
        return card;
    }

    fn matches(self: *const SettingsWindow, title: []const u8) bool {
        return self.search_len == 0 or std.ascii.findIgnoreCase(title, self.search_text[0..self.search_len]) != null;
    }

    /// A category shows while searching if it or any of its pages matches.
    fn filterPages(row: *gtk.ListBoxRow, data: ?*anyopaque) callconv(.c) c_int {
        const self: *SettingsWindow = @ptrCast(@alignCast(data.?));
        if (self.search_len == 0) return 1;
        const index: usize = @intCast(row.getIndex());
        if (index >= sections.len) return 1;
        if (self.matches(sections[index].title)) return 1;
        for (pages) |p| if (p.category == index and self.matches(p.title)) return 1;
        return 0;
    }

    fn onSearch(entry: *gtk.SearchEntry, self: *SettingsWindow) callconv(.c) void {
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        self.search_len = @min(text.len, self.search_text.len);
        @memcpy(self.search_text[0..self.search_len], text[0..self.search_len]);
        if (self.sidebar) |sb| sb.invalidateFilter();
        // Matching pages from every category, each a link that opens it.
        if (self.search_len > 0) return self.openSearchResults();
        if (self.current_sub == null) self.openCategory(self.current_cat);
    }

    /// Opens the page with this id (`users`, `taskbar`, ...) or the category
    /// with this id; unknown ids are ignored.
    pub fn showPage(self: *SettingsWindow, id: []const u8) void {
        for (pages, 0..) |page, i| {
            if (!std.mem.eql(u8, page.id, id)) continue;
            self.selectCategory(page.category);
            self.openSub(i);
            return;
        }
        for (sections, 0..) |c, i| {
            if (!std.mem.eql(u8, c.id, id)) continue;
            self.selectCategory(i);
            self.openCategory(i);
        }
    }

    fn selectCategory(self: *SettingsWindow, index: usize) void {
        const sidebar = self.sidebar orelse return;
        self.nav_busy = true;
        defer self.nav_busy = false;
        if (sidebar.getRowAtIndex(@intCast(index))) |row| sidebar.selectRow(row);
    }

    pub fn present(self: *SettingsWindow) void {
        self.window.as(gtk.Window).present();
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *SettingsWindow) callconv(.c) void {
        self.flushSpeed();
        for (self.font_rows.items) |r| {
            for (r.names) |n| self.allocator.free(n);
            self.allocator.free(r.names);
            self.allocator.destroy(r);
        }
        self.font_rows.deinit(self.allocator);
        for (self.bindings.items) |b| self.allocator.destroy(b);
        self.bindings.deinit(self.allocator);
        for (self.term_previews.items) |p| p.destroy();
        self.term_previews.deinit(self.allocator);
        for (self.account_names.items) |n| self.allocator.free(n);
        self.account_names.deinit(self.allocator);
        for (self.themes.items) |t| self.allocator.free(t);
        self.themes.deinit(self.allocator);
        for (self.icon_themes.items) |t| self.allocator.free(t);
        self.icon_themes.deinit(self.allocator);
        for (self.ui_icon_themes.items) |t| self.allocator.free(t);
        self.ui_icon_themes.deinit(self.allocator);
        for (self.strings.items) |str| self.allocator.free(str);
        self.strings.deinit(self.allocator);
        for (self.apps.items) |a| a.as(gobject.Object).unref();
        self.apps.deinit(self.allocator);
        common.state.freeList(self.allocator, &self.pinned);
        if (self.profile_name) |n| self.allocator.free(n);
        self.shared.deinit();
        self.panel.deinit();
        self.term.deinit();
        self.files.deinit();
        self.allocator.destroy(self);
    }

    fn onCategory(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *SettingsWindow) callconv(.c) void {
        if (self.nav_busy) return;
        const r = row orelse return;
        const index: usize = @intCast(r.getIndex());
        if (index >= sections.len) return;
        self.openCategory(index);
    }

    fn onBack(_: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        self.openCategory(self.current_cat);
    }

    /// Back to the top: a page left scrolled down must not hide the next one.
    fn scrollToTop(self: *SettingsWindow) void {
        self.scroller.getVadjustment().setValue(0);
    }

    /// The list of a category's pages, each with its icon and a line on what it is for.
    fn openCategory(self: *SettingsWindow, index: usize) void {
        self.current_cat = index;
        self.current_sub = null;
        self.crumb_bar.as(gtk.Widget).setVisible(0);

        // Built again each time, so a search narrows it.
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "cat:{s}", .{sections[index].id}, 0) catch return;
        if (self.stack.getChildByName(name)) |old| self.stack.remove(old);

        const page = newPage(sections[index].title);
        for (pages, 0..) |p, i| {
            if (p.category != index) continue;
            if (!self.matches(p.title) and !self.matches(sections[index].title)) continue;
            const button = self.pageRow(i, p) orelse continue;
            page.append(button.as(gtk.Widget));
        }
        _ = self.stack.addNamed(page.as(gtk.Widget), name);
        self.stack.setVisibleChildName(name);
        self.scrollToTop();
    }

    /// One row of a list of pages: icon, title, what it is for; opens the page.
    fn pageRow(self: *SettingsWindow, i: usize, p: Page) ?*gtk.Button {
        const button = gtk.Button.new();
        button.as(gtk.Widget).addCssClass("flat");
        button.as(gtk.Widget).addCssClass("dkde-setting-row");
        const row = gtk.Box.new(.horizontal, 12);
        row.append(gtk.Image.newFromIconName(p.icon).as(gtk.Widget));
        const texts = gtk.Box.new(.vertical, 2);
        texts.as(gtk.Widget).setHexpand(1);
        const title = gtk.Label.new(p.title);
        title.setXalign(0);
        texts.append(title.as(gtk.Widget));
        const sub = gtk.Label.new(p.desc);
        sub.setXalign(0);
        sub.setWrap(1);
        sub.as(gtk.Widget).addCssClass("dkde-setting-desc");
        texts.append(sub.as(gtk.Widget));
        row.append(texts.as(gtk.Widget));
        row.append(gtk.Image.newFromIconName("go-next-symbolic").as(gtk.Widget));
        button.setChild(row.as(gtk.Widget));
        const ctx = self.allocator.create(OpenCtx) catch return null;
        ctx.* = .{ .window = self, .index = i };
        _ = gtk.Button.signals.clicked.connect(button, *OpenCtx, &onOpenPage, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(button, *OpenCtx, &onOpenDestroy, ctx, .{});
        return button;
    }

    /// While something is typed in the search box: every page that matches, from any category,
    /// each one a link that opens that page.
    fn openSearchResults(self: *SettingsWindow) void {
        self.current_sub = null;
        self.crumb_bar.as(gtk.Widget).setVisible(0);
        if (self.stack.getChildByName("search-results")) |old| self.stack.remove(old);
        const page = newPage(common.tr("Search results"));
        var found = false;
        for (pages, 0..) |p, i| {
            if (!self.matches(p.title) and !self.matches(p.desc) and !self.matches(sections[p.category].title)) continue;
            const button = self.pageRow(i, p) orelse continue;
            page.append(button.as(gtk.Widget));
            found = true;
        }
        if (!found) {
            const none = gtk.Label.new(common.tr("No setting matches that."));
            none.setXalign(0);
            none.as(gtk.Widget).addCssClass("dim-label");
            page.append(none.as(gtk.Widget));
        }
        _ = self.stack.addNamed(page.as(gtk.Widget), "search-results");
        self.stack.setVisibleChildName("search-results");
        self.scrollToTop();
    }

    const OpenCtx = struct { window: *SettingsWindow, index: usize };

    fn onOpenPage(_: *gtk.Button, ctx: *OpenCtx) callconv(.c) void {
        ctx.window.openSub(ctx.index);
    }

    fn onOpenDestroy(_: *gtk.Button, ctx: *OpenCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    /// Shows one page, with the way back to its category above it.
    fn openSub(self: *SettingsWindow, index: usize) void {
        if (index >= pages.len) return;
        const id = pages[index].id;
        if (std.mem.eql(u8, id, "audio") and !self.audio_built) {
            self.audio_built = true;
            _ = self.stack.addNamed(self.audioPage().as(gtk.Widget), "audio");
        }
        // These pages run external tools, so they are built on first visit.
        if (self.stack.getChildByName(id) == null) {
            const built: ?*gtk.Box = if (std.mem.eql(u8, id, "display"))
                hwpages.DisplayPage.build(self)
            else if (std.mem.eql(u8, id, "network"))
                hwpages.NetworkPage.build(self)
            else if (std.mem.eql(u8, id, "bluetooth"))
                hwpages.BluetoothPage.build(self)
            else if (std.mem.eql(u8, id, "shortcuts"))
                hwpages.ShortcutsPage.build(self)
            else if (std.mem.eql(u8, id, "termkeys"))
                termkeyspage.TermKeysPage.build(self)
            else if (std.mem.eql(u8, id, "about"))
                aboutpage.AboutPage.build(self)
            else if (std.mem.eql(u8, id, "developer"))
                developerpage.DeveloperPage.build(self)
            else if (std.mem.eql(u8, id, "region"))
                regionpage.RegionPage.build(self)
            else if (std.mem.eql(u8, id, "editor"))
                editorpage.EditorPage.build(self)
            else if (std.mem.eql(u8, id, "online"))
                onlinepage.OnlinePage.build(self)
            else if (std.mem.eql(u8, id, "loginscreen"))
                loginpage.LoginPage.build(self)
            else if (std.mem.eql(u8, id, "sources"))
                sourcespage.SourcesPage.build(self)
            else if (std.mem.eql(u8, id, "freeze"))
                freezepage.FreezePage.build(self)
            else if (std.mem.eql(u8, id, "power"))
                hwpages.PowerPage.build(self)
            else if (std.mem.eql(u8, id, "datetime"))
                hwpages.DateTimePage.build(self)
            else if (std.mem.eql(u8, id, "printers"))
                hwpages.PrintersPage.build(self)
            else
                null;
            if (built) |b| _ = self.stack.addNamed(b.as(gtk.Widget), id);
        }
        self.current_sub = index;
        self.current_cat = pages[index].category;
        var buf: [160]u8 = undefined;
        self.crumb_section.setLabel(sections[pages[index].category].title);
        self.crumb_label.setText(std.fmt.bufPrintSentinel(&buf, "\u{203A}  {s}", .{pages[index].title}, 0) catch "");
        self.crumb_bar.as(gtk.Widget).setVisible(1);
        self.stack.setVisibleChildName(id);
        self.scrollToTop();
    }

    // ---- page building blocks -------------------------------------------

    pub fn newPage(title: [:0]const u8) *gtk.Box {
        const page = gtk.Box.new(.vertical, 12);
        const widget = page.as(gtk.Widget);
        widget.setMarginTop(20);
        widget.setMarginBottom(20);
        widget.setMarginStart(24);
        widget.setMarginEnd(24);
        const heading = gtk.Label.new(title);
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("dkde-page-title");
        page.append(heading.as(gtk.Widget));
        return page;
    }

    /// A heading over a group of setting cards.
    pub fn addSection(page: *gtk.Box, title: [:0]const u8) void {
        const heading = gtk.Label.new(title);
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        heading.as(gtk.Widget).setMarginTop(10);
        page.append(heading.as(gtk.Widget));
    }

    pub fn addRow(page: *gtk.Box, label: [:0]const u8, control: *gtk.Widget) void {
        addRowDesc(page, label, null, control);
    }

    /// A setting card: the name, an optional one-line explanation underneath
    /// it, and the control at the right (as in Windows 11).
    pub fn addRowDesc(page: *gtk.Box, label: [:0]const u8, desc: ?[:0]const u8, control: *gtk.Widget) void {
        const row = gtk.Box.new(.horizontal, 12);
        row.as(gtk.Widget).addCssClass("dkde-setting-row");
        const texts = gtk.Box.new(.vertical, 2);
        texts.as(gtk.Widget).setHexpand(1);
        texts.as(gtk.Widget).setValign(.center);
        const text = gtk.Label.new(label);
        text.setXalign(0);
        texts.append(text.as(gtk.Widget));
        if (desc) |d| {
            const sub = gtk.Label.new(d);
            sub.setXalign(0);
            sub.setWrap(1);
            sub.as(gtk.Widget).addCssClass("dkde-setting-desc");
            texts.append(sub.as(gtk.Widget));
        }
        row.append(texts.as(gtk.Widget));
        control.setValign(.center);
        row.append(control);
        page.append(row.as(gtk.Widget));
    }

    fn bind(self: *SettingsWindow, config: *common.Config, group: [:0]const u8, key: [:0]const u8) *Binding {
        const b = self.allocator.create(Binding) catch @panic("OOM");
        b.* = .{ .window = self, .config = config, .group = group, .key = key };
        self.bindings.append(self.allocator, b) catch @panic("OOM");
        return b;
    }

    pub fn textEntry(self: *SettingsWindow, config: *common.Config, group: [:0]const u8, key: [:0]const u8, default: []const u8) *gtk.Entry {
        const value = config.getString(self.allocator, group, key, default) catch null;
        defer if (value) |v| self.allocator.free(v);
        return self.textEntryShowing(config, group, key, value orelse default);
    }

    /// `textEntry` with `shown` in the box instead of the stored value. Set before the change handler is
    /// connected, so that opening the page stages nothing.
    fn textEntryShowing(self: *SettingsWindow, config: *common.Config, group: [:0]const u8, key: [:0]const u8, shown: []const u8) *gtk.Entry {
        const entry = gtk.Entry.new();
        // Copied at any length: a cut or empty box would replace the stored value when typed in.
        if (self.allocator.dupeSentinel(u8, shown, 0)) |text| {
            defer self.allocator.free(text);
            entry.as(gtk.Editable).setText(text);
        } else |_| entry.as(gtk.Widget).setSensitive(0);
        entry.as(gtk.Widget).setSizeRequest(260, -1);
        _ = gtk.Editable.signals.changed.connect(entry, *Binding, &onEntryChanged, self.bind(config, group, key), .{});
        return entry;
    }

    fn onEntryChanged(entry: *gtk.Entry, b: *Binding) callconv(.c) void {
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        b.config.setString(b.group, b.key, text) catch |err| log.warn("cannot save {s}: {s}", .{ b.key, @errorName(err) });
    }

    pub fn spin(self: *SettingsWindow, config: *common.Config, group: [:0]const u8, key: [:0]const u8, min: f64, max: f64, default: i32) *gtk.SpinButton {
        const button = gtk.SpinButton.newWithRange(min, max, 1);
        button.setValue(@floatFromInt(config.getInt(group, key, default)));
        _ = gtk.SpinButton.signals.value_changed.connect(button, *Binding, &onSpinChanged, self.bind(config, group, key), .{});
        return button;
    }

    fn onSpinChanged(button: *gtk.SpinButton, b: *Binding) callconv(.c) void {
        b.config.setInt(b.group, b.key, button.getValueAsInt()) catch |err| log.warn("cannot save {s}: {s}", .{ b.key, @errorName(err) });
    }

    pub fn toggle(self: *SettingsWindow, config: *common.Config, group: [:0]const u8, key: [:0]const u8, default: bool) *gtk.Switch {
        const sw = gtk.Switch.new();
        sw.setActive(@intFromBool(config.getBool(group, key, default)));
        _ = gtk.Switch.signals.state_set.connect(sw, *Binding, &onSwitch, self.bind(config, group, key), .{});
        return sw;
    }

    fn onSwitch(_: *gtk.Switch, state: c_int, b: *Binding) callconv(.c) c_int {
        b.config.setBool(b.group, b.key, state != 0) catch |err| log.warn("cannot save {s}: {s}", .{ b.key, @errorName(err) });
        return 0; // let GTK update the switch
    }

    fn onMutedApps(entry: *gtk.Entry, self: *SettingsWindow) callconv(.c) void {
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var it = std.mem.tokenizeScalar(u8, text, ',');
        while (it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len > 0 and names.items.len < 64) names.append(self.allocator, name) catch {};
        }
        self.panel.setStringList("notifications", "muted", names.items) catch |err|
            log.warn("cannot save muted programs: {s}", .{@errorName(err)});
    }

    /// "All screens" plus one entry per connected screen; stored as `panel.screen` ("all" or a connector).
    fn screenPicker(self: *SettingsWindow) *gtk.DropDown {
        const list = gtk.StringList.new(null);
        list.append(common.tr("All screens"));
        var selected: c_uint = 0;
        const current = self.panel.getString(self.allocator, "panel", "screen", "all") catch null;
        defer if (current) |c| self.allocator.free(c);
        if (gdk.Display.getDefault()) |display| {
            const monitors = display.getMonitors();
            var i: c_uint = 0;
            while (i < monitors.getNItems()) : (i += 1) {
                const item = monitors.getItem(i) orelse continue;
                const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
                defer monitor.as(gobject.Object).unref();
                const connector = monitor.getConnector() orelse continue;
                var buf: [160]u8 = undefined;
                const model = if (monitor.getModel()) |m| std.mem.span(m) else "";
const text = std.fmt.bufPrint(&buf, "{s}{s}{s}\x00", .{ connector, if (model.len > 0) " - " else "", model }) catch continue;
                list.append(@ptrCast(text.ptr));
                if (current) |c| if (std.mem.eql(u8, c, std.mem.span(connector))) {
                    selected = i + 1;
                };
            }
        }
        const dropdown = gtk.DropDown.new(list.as(gio.ListModel), null);
        dropdown.setSelected(selected);
        _ = gobject.Object.signals.notify.connect(dropdown, *SettingsWindow, &onScreenPicked, self, .{ .detail = "selected" });
        return dropdown;
    }

    fn onScreenPicked(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const index = dd.getSelected();
        var name: [:0]const u8 = "all";
        if (index > 0) if (gdk.Display.getDefault()) |display| {
            const monitors = display.getMonitors();
            var seen: c_uint = 0;
            var i: c_uint = 0;
            while (i < monitors.getNItems()) : (i += 1) {
                const item = monitors.getItem(i) orelse continue;
                const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
                defer monitor.as(gobject.Object).unref();
                const connector = monitor.getConnector() orelse continue;
                seen += 1;
                if (seen == index) {
                    name = std.mem.span(connector);
                    break;
                }
            }
        };
        self.panel.setString("panel", "screen", name) catch |err| log.warn("cannot save panel.screen: {s}", .{@errorName(err)});
    }

    /// A dropdown over fixed string `options`, stored by name.
    pub fn choice(self: *SettingsWindow, config: *common.Config, group: [:0]const u8, key: [:0]const u8, comptime options: []const [:0]const u8, default: []const u8) *gtk.DropDown {
        var labels: [options.len][:0]const u8 = undefined;
        for (options, 0..) |o, i| labels[i] = o;
        return self.labelledChoice(config, group, key, options, &labels, default);
    }

    /// `choice` showing `labels[i]` for the stored value `options[i]`.
    fn labelledChoice(self: *SettingsWindow, config: *common.Config, group: [:0]const u8, key: [:0]const u8, comptime options: []const [:0]const u8, labels: *const [options.len][:0]const u8, default: []const u8) *gtk.DropDown {
        var terminated: [options.len + 1]?[*:0]const u8 = undefined;
        for (labels, 0..) |l, i| terminated[i] = l.ptr;
        terminated[options.len] = null;
        const dropdown = gtk.DropDown.newFromStrings(@ptrCast(&terminated));

        const current = config.getString(self.allocator, group, key, default) catch null;
        defer if (current) |c| self.allocator.free(c);
        inline for (options, 0..) |o, i| {
            if (std.mem.eql(u8, current orelse default, o)) dropdown.setSelected(i);
        }

        const Picker = struct {
            fn onSelected(dd: *gtk.DropDown, _: *gobject.ParamSpec, b: *Binding) callconv(.c) void {
                const index = dd.getSelected();
                if (index >= options.len) return;
                inline for (options, 0..) |o, i| {
                    if (index == i) b.config.setString(b.group, b.key, o) catch {};
                }
            }
        };
        _ = gobject.Object.signals.notify.connect(dropdown, *Binding, &Picker.onSelected, self.bind(config, group, key), .{ .detail = "selected" });
        return dropdown;
    }

    // ---- fonts ------------------------------------------------------------

    /// A font setting ("Family 11") chosen in the row itself: a drop-down of the installed
    /// families with a search box, the size, and a line of sample text. `mono_only` lists the
    /// fixed-width families (terminal, editor). A family that is not installed stays selectable
    /// as the first entry so an old setting is not lost.
    pub fn fontRow(self: *SettingsWindow, config: *common.Config, group: [:0]const u8, key: [:0]const u8, default: []const u8, mono_only: bool) *gtk.Widget {
        const row = self.allocator.create(FontRow) catch @panic("OOM");
        const current = config.getString(self.allocator, group, key, default) catch null;
        defer if (current) |c| self.allocator.free(c);
        // An empty setting means "the system's font": show the default instead of the first family.
        var parts = fontpicker.split(current orelse default);
        if (parts.family.len == 0) parts = fontpicker.split(default);
        const context = self.window.as(gtk.Widget).getPangoContext();
        var names = fontpicker.families(self.allocator, context, mono_only) catch (self.allocator.alloc([:0]u8, 0) catch @panic("OOM"));
        if (names.len > 0 and fontpicker.indexOf(names, parts.family) == null and parts.family.len > 0) {
            // Not installed (or not fixed-width): keep it, first in the list.
            if (self.allocator.alloc([:0]u8, names.len + 1)) |grown| {
                grown[0] = self.allocator.dupeSentinel(u8, parts.family, 0) catch names[0];
                @memcpy(grown[1..], names);
                self.allocator.free(names);
                names = grown;
            } else |_| {}
        }
        const list = gtk.StringList.new(null);
        for (names) |n| list.append(n.ptr);
        const dropdown = gtk.DropDown.new(list.as(gio.ListModel), null);
        dropdown.setEnableSearch(1);
        dropdown.setExpression(@ptrCast(gtk.PropertyExpression.new(gtk.StringObject.getGObjectType(), null, "string")));
        dropdown.as(gtk.Widget).setSizeRequest(220, -1);
        if (fontpicker.indexOf(names, parts.family)) |i| dropdown.setSelected(@intCast(i));
        const size = gtk.SpinButton.newWithRange(@floatFromInt(fontpicker.min_size), @floatFromInt(fontpicker.max_size), 1);
        size.setValue(@floatFromInt(parts.size));
        const sample = gtk.Label.new(common.tr("The quick brown fox jumps over the lazy dog 0123456789"));
        sample.setXalign(0);
        sample.setEllipsize(.end);
        sample.as(gtk.Widget).addCssClass("dim-label");
        row.* = .{ .window = self, .config = config, .group = group, .key = key, .names = names, .dropdown = dropdown, .size = size, .sample = sample };
        self.font_rows.append(self.allocator, row) catch @panic("OOM");
        row.showSample();
        _ = gobject.Object.signals.notify.connect(dropdown, *FontRow, &FontRow.onChanged, row, .{ .detail = "selected" });
        _ = gtk.SpinButton.signals.value_changed.connect(size, *FontRow, &FontRow.onSize, row, .{});
        const top = gtk.Box.new(.horizontal, 6);
        top.append(dropdown.as(gtk.Widget));
        top.append(size.as(gtk.Widget));
        const box = gtk.Box.new(.vertical, 4);
        box.append(top.as(gtk.Widget));
        box.append(sample.as(gtk.Widget));
        return box.as(gtk.Widget);
    }

    // ---- appearance ------------------------------------------------------

    fn appearancePage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Appearance"));

        addSection(page, common.tr("Look"));
        addRowDesc(page, common.tr("Theme"), common.tr("A complete look: colours, icons, fonts and wallpaper. Choosing one replaces your own choices for the things it sets"), self.themeRow());
        addRowDesc(page, common.tr("Dark mode"), common.tr("Use a dark colour scheme for dkde apps"), self.toggle(&self.shared, "appearance", "dark", false).as(gtk.Widget));

        const accent = gtk.ColorDialogButton.new(gtk.ColorDialog.new());
        var rgba: gdk.RGBA = undefined;
        const current = self.shared.getString(self.allocator, "appearance", "accent", common.style.default_accent) catch null;
        defer if (current) |c| self.allocator.free(c);
        var cbuf: [64]u8 = undefined;
        const current_z = std.fmt.bufPrintSentinel(&cbuf, "{s}", .{current orelse common.style.default_accent}, 0) catch common.style.default_accent;
        if (rgba.parse(current_z) != 0) accent.setRgba(&rgba);
        _ = gobject.Object.signals.notify.connect(accent, *Binding, &onAccent, self.bind(&self.shared, "appearance", "accent"), .{ .detail = "rgba" });
        addRowDesc(page, common.tr("Accent colour"), common.tr("Used for the Start button, selections and highlights"), accent.as(gtk.Widget));

        addSection(page, common.tr("Icons"));
        addRowDesc(page, common.tr("Icon theme"), common.tr("Icons for apps, folders and file types"), self.iconThemePicker(false).as(gtk.Widget));
        addRowDesc(page, common.tr("Interface icons"), common.tr("The small glyphs on buttons, toolbars and window controls; they are looked up before the icon theme"), self.iconThemePicker(true).as(gtk.Widget));

        addSection(page, common.tr("Fonts"));
        addRowDesc(page, common.tr("Interface font"), common.tr("The font dkde apps use for their text"), self.fontRow(&self.shared, "appearance", "font", "Sans 11", false));
        addRowDesc(page, common.tr("Monospace font"), common.tr("What programs get when they ask for Monospace: the terminal, the editor, code. Takes effect as they start"), self.fontRow(&self.shared, "appearance", "monospace-font", "Monospace 11", true));

        addSection(page, common.tr("Wallpaper"));
        const wallpaper = self.textEntry(&self.panel, "wallpaper", "image", "");
        const browse = gtk.Button.newWithLabel(common.tr("Browse…"));
        _ = gtk.Button.signals.clicked.connect(browse, *gtk.Entry, &onBrowseWallpaper, wallpaper, .{});
        const wallpaper_row = gtk.Box.new(.horizontal, 6);
        wallpaper_row.append(wallpaper.as(gtk.Widget));
        wallpaper_row.append(browse.as(gtk.Widget));
        addRowDesc(page, common.tr("Wallpaper image"), "A picture for the desktop background", wallpaper_row.as(gtk.Widget));

        addRowDesc(page, common.tr("Wallpaper colour"), common.tr("Shown behind the picture, or on its own"), self.textEntry(&self.panel, "wallpaper", "color", "#3a6ea5").as(gtk.Widget));
        addRowDesc(page, common.tr("Wallpaper fit"), common.tr("How the picture fills the screen"), self.choice(&self.panel, "wallpaper", "fit", &.{ "cover", "contain", "fill", "center" }, "cover").as(gtk.Widget));

        const slide_dir = self.textEntry(&self.panel, "wallpaper", "slideshow-dir", "");
        const slide_browse = gtk.Button.newWithLabel(common.tr("Browse…"));
        _ = gtk.Button.signals.clicked.connect(slide_browse, *gtk.Entry, &onBrowseFolder, slide_dir, .{});
        const slide_row = gtk.Box.new(.horizontal, 6);
        slide_row.append(slide_dir.as(gtk.Widget));
        slide_row.append(slide_browse.as(gtk.Widget));
        addRowDesc(page, common.tr("Slideshow folder"), common.tr("Cycle through the pictures in a folder"), slide_row.as(gtk.Widget));
        addRow(page, common.tr("Change picture every (minutes)"), self.spin(&self.panel, "wallpaper", "slideshow-minutes", 0, 1440, 10).as(gtk.Widget));
        const hint = gtk.Label.new(common.tr("A slideshow folder replaces the single wallpaper image. 0 minutes keeps the first picture."));
        hint.setXalign(0);
        hint.setWrap(1);
        hint.as(gtk.Widget).addCssClass("dim-label");
        page.append(hint.as(gtk.Widget));
        return page;
    }

    /// The theme drop-down, and buttons that install a theme from its folder or a packed archive.
    fn themeRow(self: *SettingsWindow) *gtk.Widget {
        const row = gtk.Box.new(.horizontal, 6);
        const dropdown = self.themePicker();
        row.append(dropdown.as(gtk.Widget));
        const folder = gtk.Button.newWithLabel(common.tr("Add folder…"));
        folder.as(gtk.Widget).setTooltipText(common.tr("Install a theme folder, such as one made with dkde-theme new"));
        _ = gtk.Button.signals.clicked.connect(folder, *gtk.DropDown, &onAddThemeFolder, dropdown, .{});
        row.append(folder.as(gtk.Widget));
        const archive = gtk.Button.newWithLabel(common.tr("Add file…"));
        archive.as(gtk.Widget).setTooltipText(common.tr("Install a packed theme (.tar.gz or .zip)"));
        _ = gtk.Button.signals.clicked.connect(archive, *gtk.DropDown, &onAddThemeFile, dropdown, .{});
        row.append(archive.as(gtk.Widget));
        // The window, for the handlers that only get the drop-down.
        dropdown.as(gobject.Object).setData("dkde-settings", self);
        return row.as(gtk.Widget);
    }

    fn onAddThemeFolder(button: *gtk.Button, dropdown: *gtk.DropDown) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Choose a theme folder (it holds theme.toml)"));
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        _ = dropdown.as(gobject.Object).ref();
        dialog.selectFolder(parent, null, onThemeFolder, dropdown);
    }

    fn onAddThemeFile(button: *gtk.Button, dropdown: *gtk.DropDown) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Choose a packed theme (.tar.gz or .zip)"));
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        _ = dropdown.as(gobject.Object).ref();
        dialog.open(parent, null, onThemeFile, dropdown);
    }

    fn onThemeFolder(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const dropdown: *gtk.DropDown = @ptrCast(@alignCast(data.?));
        defer dropdown.as(gobject.Object).unref();
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const file = dialog.selectFolderFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        installTheme(dropdown, file);
    }

    fn onThemeFile(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const dropdown: *gtk.DropDown = @ptrCast(@alignCast(data.?));
        defer dropdown.as(gobject.Object).unref();
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const file = dialog.openFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        installTheme(dropdown, file);
    }

    /// Installs with `dkde-theme install`, which checks the theme, then picks the one that is new. Takes `file`.
    fn installTheme(dropdown: *gtk.DropDown, file: *gio.File) void {
        defer file.as(gobject.Object).unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const self: *SettingsWindow = @ptrCast(@alignCast(dropdown.as(gobject.Object).getData("dkde-settings") orelse return));
        const argv = [_:null]?[*:0]const u8{ "dkde-theme", "install", path };
        var status: c_int = 0;
        var said: [*:0]u8 = undefined;
        var err: ?*glib.Error = null;
        if (glib.spawnSync(null, @ptrCast(@constCast(&argv)), null, .{ .search_path = true }, null, null, null, @ptrCast(&said), &status, &err) == 0) {
            if (err) |e| e.free();
            return pointerFailed(dropdown, common.tr("dkde-theme could not be run."));
        }
        defer glib.free(said);
        if (status != 0) return pointerFailed(dropdown, said);
        const infos = common.theme.list(self.allocator) catch return;
        defer common.theme.freeList(self.allocator, infos);
        const model: *gtk.StringList = @ptrCast(@alignCast(dropdown.getModel().?));
        next: for (infos) |info| {
            for (self.themes.items) |known| if (std.mem.eql(u8, known, info.id)) continue :next;
            const id = self.allocator.dupeSentinel(u8, info.id, 0) catch return;
            self.themes.append(self.allocator, id) catch return self.allocator.free(id);
            const label = self.allocator.dupeSentinel(u8, info.name, 0) catch return;
            defer self.allocator.free(label);
            model.append(label.ptr);
            dropdown.setSelected(@intCast(self.themes.items.len));
        }
    }

    /// A drop-down of the installed dkde themes; the first entry is no theme (the built-in look).
    fn themePicker(self: *SettingsWindow) *gtk.DropDown {
        const infos = common.theme.list(self.allocator) catch &.{};
        defer common.theme.freeList(self.allocator, @constCast(infos));
        const model = gtk.StringList.new(null);
        model.append(common.tr("Default"));
        for (self.themes.items) |t| self.allocator.free(t);
        self.themes.clearRetainingCapacity();
        const current = self.shared.getString(self.allocator, "appearance", "theme", "") catch null;
        defer if (current) |c| self.allocator.free(c);
        var selected: c_uint = 0;
        for (infos) |info| {
            const id = self.allocator.dupeSentinel(u8, info.id, 0) catch continue;
            self.themes.append(self.allocator, id) catch {
                self.allocator.free(id);
                continue;
            };
            const label = self.allocator.dupeSentinel(u8, info.name, 0) catch continue;
            defer self.allocator.free(label);
            model.append(label.ptr);
            if (current != null and std.mem.eql(u8, current.?, info.id)) selected = @intCast(self.themes.items.len);
        }
        const dd = gtk.DropDown.new(model.as(gio.ListModel), null);
        dd.setSelected(selected);
        _ = gobject.Object.signals.notify.connect(dd, *Binding, &onTheme, self.bind(&self.shared, "appearance", "theme"), .{ .detail = "selected" });
        return dd;
    }

    /// Picking a theme sets `theme` and drops the user's own values for what the theme sets,
    /// so it shows; picking "Default" drops `theme` only.
    fn onTheme(dd: *gtk.DropDown, _: *gobject.ParamSpec, b: *Binding) callconv(.c) void {
        const self = b.window;
        const index = dd.getSelected();
        if (index == 0 or index - 1 >= self.themes.items.len) {
            self.shared.removeKey("appearance", "theme") catch {};
            return;
        }
        const id = self.themes.items[index - 1];
        self.shared.setString("appearance", "theme", id) catch {};
        var theme = common.theme.load(self.allocator, id) orelse return;
        defer theme.deinit();
        for (common.theme.appearance_keys) |key| {
            if (theme.string("appearance", key) == null and theme.boolean("appearance", key) == null) continue;
            const z = self.allocator.dupeSentinel(u8, key, 0) catch continue;
            defer self.allocator.free(z);
            self.shared.removeKey("appearance", z) catch {};
        }
        for (common.theme.wallpaper_keys) |key| {
            if (theme.string("wallpaper", key) == null) continue;
            const z = self.allocator.dupeSentinel(u8, key, 0) catch continue;
            defer self.allocator.free(z);
            self.panel.removeKey("wallpaper", z) catch {};
        }
    }

    /// A drop-down of the installed icon themes. The first entries are not themes:
    /// "Default" (empty value) and, for the interface icons, "Same as the icon
    /// theme" (value "same"). `ui` picks the interface-icons setting.
    fn iconThemePicker(self: *SettingsWindow, ui: bool) *gtk.DropDown {
        const names = common.icons.list(self.allocator) catch &.{};
        defer common.icons.free(self.allocator, @constCast(names));
        const key: [:0]const u8 = if (ui) "ui-icon-theme" else "icon-theme";
        const store = if (ui) &self.ui_icon_themes else &self.icon_themes;
        const list = gtk.StringList.new(null);
        list.append(if (ui) common.tr("Default (dkde-ui, Microsoft Fluent UI)") else common.tr("Default (Fluent)"));
        var lead: c_uint = 1;
        if (ui) {
            list.append(common.tr("Same as the icon theme"));
            lead = 2;
        }
        for (store.items) |t| self.allocator.free(t);
        store.clearRetainingCapacity();
        const current = self.shared.getString(self.allocator, "appearance", key, "") catch null;
        defer if (current) |c| self.allocator.free(c);
        var selected: c_uint = if (ui and current != null and std.mem.eql(u8, current.?, "same")) 1 else 0;
        for (names) |n| {
            // The generated stacking theme is not for choosing (it is also hidden).
            const z = self.allocator.dupeSentinel(u8, n, 0) catch continue;
            store.append(self.allocator, z) catch {
                self.allocator.free(z);
                continue;
            };
            list.append(z.ptr);
            if (current != null and std.mem.eql(u8, current.?, n)) selected = @intCast(store.items.len - 1 + lead);
        }
        const dd = gtk.DropDown.new(list.as(gio.ListModel), null);
        dd.setSelected(selected);
        _ = gobject.Object.signals.notify.connect(dd, *Binding, &onIconTheme, self.bind(&self.shared, "appearance", key), .{ .detail = "selected" });
        return dd;
    }

    fn onIconTheme(dd: *gtk.DropDown, _: *gobject.ParamSpec, b: *Binding) callconv(.c) void {
        const ui = std.mem.eql(u8, b.key, "ui-icon-theme");
        const store = if (ui) &b.window.ui_icon_themes else &b.window.icon_themes;
        const lead: c_uint = if (ui) 2 else 1;
        const index = dd.getSelected();
        const value: [:0]const u8 = if (index == 0) "" else if (ui and index == 1) "same" else if (index < lead or index - lead >= store.items.len) "" else store.items[index - lead];
        b.config.setString(b.group, b.key, value) catch {};
    }

    fn onAccent(button: *gtk.ColorDialogButton, _: *gobject.ParamSpec, b: *Binding) callconv(.c) void {
        const text = button.getRgba().toString();
        defer glib.free(text);
        b.config.setString(b.group, b.key, std.mem.span(text)) catch {};
    }

    fn onBrowseWallpaper(button: *gtk.Button, entry: *gtk.Entry) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Choose a wallpaper"));
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        // Kept until the answer, though Revert may build the page again meanwhile.
        _ = entry.as(gobject.Object).ref();
        dialog.open(parent, null, onWallpaperChosen, entry);
    }

    fn onBrowseStartIcon(button: *gtk.Button, entry: *gtk.Entry) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Choose an icon"));
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        _ = entry.as(gobject.Object).ref();
        dialog.open(parent, null, onWallpaperChosen, entry);
    }

    fn onBrowseFolder(button: *gtk.Button, entry: *gtk.Entry) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Choose a folder"));
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        _ = entry.as(gobject.Object).ref();
        dialog.selectFolder(parent, null, onFolderChosen, entry);
    }

    fn onFolderChosen(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const entry: *gtk.Entry = @ptrCast(@alignCast(data.?));
        defer entry.as(gobject.Object).unref();
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const file = dialog.selectFolderFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer file.as(gobject.Object).unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        // The box stores what it is given, and shows it.
        entry.as(gtk.Editable).setText(path);
    }

    fn onWallpaperChosen(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const entry: *gtk.Entry = @ptrCast(@alignCast(data.?));
        defer entry.as(gobject.Object).unref();
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const file = dialog.openFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer file.as(gobject.Object).unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        // The box stores what it is given, and shows it.
        entry.as(gtk.Editable).setText(path);
    }

    // ---- user ------------------------------------------------------------

    const PictureCtx = struct { window: *SettingsWindow, image: *gtk.Image };

    fn userPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("User"));

        const image = gtk.Image.new();
        image.setPixelSize(96);
        image.as(gtk.Widget).addCssClass("dkde-avatar");
        self.showPicture(image);
        const ctx = self.allocator.create(PictureCtx) catch @panic("OOM");
        ctx.* = .{ .window = self, .image = image };
        const choose = gtk.Button.newWithLabel(common.tr("Choose picture…"));
        _ = gtk.Button.signals.clicked.connect(choose, *PictureCtx, &onChoosePicture, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(choose, *PictureCtx, &onPictureDestroy, ctx, .{});
        const reset = gtk.Button.newWithLabel(common.tr("Use default"));
        _ = gtk.Button.signals.clicked.connect(reset, *PictureCtx, &onResetPicture, ctx, .{});
        const buttons = gtk.Box.new(.horizontal, 6);
        buttons.append(choose.as(gtk.Widget));
        buttons.append(reset.as(gtk.Widget));
        const column = gtk.Box.new(.vertical, 8);
        column.append(image.as(gtk.Widget));
        column.append(buttons.as(gtk.Widget));
        page.append(column.as(gtk.Widget));

        addRow(page, common.tr("Name"), gtk.Label.new(common.user.displayName()).as(gtk.Widget));
        addRow(page, common.tr("Login"), gtk.Label.new(glib.getUserName()).as(gtk.Widget));
        const admin = common.user.currentUserIsAdmin(self.allocator);
        addRow(page, common.tr("Administrator (sudo)"), gtk.Label.new(if (admin) common.tr("Yes") else common.tr("No")).as(gtk.Widget));
        addRowDesc(page, common.tr("Administrator padlock locks after (minutes)"), common.tr("After this long without an administrator action the padlock closes and the password is forgotten. 0 keeps it open until the program closes. Applies the next time it is unlocked."), self.spin(&self.shared, "security", "unlock-minutes", 0, 240, 5).as(gtk.Widget));

        // Accounts: every change asks for the administrator password.
        const heading = gtk.Label.new(common.tr("Accounts"));
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        heading.as(gtk.Widget).setMarginTop(12);
        page.append(heading.as(gtk.Widget));

        const list = gtk.ListBox.new();
        list.as(gtk.Widget).addCssClass("boxed-list");
        _ = gtk.ListBox.signals.row_selected.connect(list, *SettingsWindow, &onAccountSelected, self, .{});
        self.accounts_list = list;
        page.append(list.as(gtk.Widget));

        // A flow box, so the buttons wrap instead of widening the page.
        const actions = gtk.FlowBox.new();
        actions.setSelectionMode(.none);
        actions.setColumnSpacing(6);
        actions.setRowSpacing(6);
        actions.setMaxChildrenPerLine(6);
        for ([_]struct { [:0]const u8, [:0]const u8 }{
            .{ "Add user…", "add" },
            .{ "Groups…", "groups" },
            .{ "Administrator", "admin" },
            .{ "Password…", "password" },
            .{ "Full name…", "name" },
            .{ "Delete…", "delete" },
        }) |entry| {
            const button = gtk.Button.newWithLabel(entry[0]);
            if (std.mem.eql(u8, entry[1], "delete")) button.as(gtk.Widget).addCssClass("destructive-action");
            const action_ctx = self.allocator.create(AccountAction) catch continue;
            action_ctx.* = .{ .window = self, .action = entry[1] };
            _ = gtk.Button.signals.clicked.connect(button, *AccountAction, &onAccountAction, action_ctx, .{});
            _ = gtk.Widget.signals.destroy.connect(button, *AccountAction, &onAccountActionDestroy, action_ctx, .{});
            actions.append(button.as(gtk.Widget));
        }
        common.elevate.gate(actions.as(gtk.Widget));
        page.append(actions.as(gtk.Widget));
        const form_slot = gtk.Box.new(.vertical, 0);
        self.account_form = form_slot;
        page.append(form_slot.as(gtk.Widget));

        const note = gtk.Label.new(common.tr("Changes need an administrator (sudo) account: unlock the padlock at the top of the window first. Changes ask for your password and need an administrator (sudo) account. The \"Administrator\" button grants or removes administrator rights for the selected account."));
        note.setXalign(0);
        note.setWrap(1);
        note.as(gtk.Widget).addCssClass("dim-label");
        page.append(note.as(gtk.Widget));
        self.rebuildAccounts();
        return page;
    }

    fn showPicture(self: *SettingsWindow, image: *gtk.Image) void {
        if (common.user.picturePath(self.allocator, &self.shared)) |path| {
            defer self.allocator.free(path);
            if (self.allocator.dupeSentinel(u8, path, 0)) |z| {
                defer self.allocator.free(z);
                image.setFromFile(z);
                return;
            } else |_| {}
        }
        image.setFromIconName("avatar-default-symbolic");
    }

    fn onPictureDestroy(_: *gtk.Button, ctx: *PictureCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    fn onChoosePicture(button: *gtk.Button, ctx: *PictureCtx) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Choose a profile picture"));
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        dialog.open(parent, null, onPictureChosen, ctx);
    }

    fn onPictureChosen(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const ctx: *PictureCtx = @ptrCast(@alignCast(data.?));
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const file = dialog.openFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer file.as(gobject.Object).unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        ctx.window.shared.setString("user", "picture", std.mem.span(path)) catch return;
        ctx.window.showPicture(ctx.image);
    }

    fn onResetPicture(_: *gtk.Button, ctx: *PictureCtx) callconv(.c) void {
        ctx.window.shared.setString("user", "picture", "") catch return;
        ctx.window.showPicture(ctx.image);
    }

    // ---- accounts ----------------------------------------------------------

    const AccountAction = struct { window: *SettingsWindow, action: []const u8 };

    fn onAccountActionDestroy(_: *gtk.Button, ctx: *AccountAction) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    fn onAccountAction(_: *gtk.Button, ctx: *AccountAction) callconv(.c) void {
        ctx.window.accountAction(ctx.action);
    }

    fn onAccountSelected(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *SettingsWindow) callconv(.c) void {
        self.selected_account = if (row) |r| @intCast(r.getIndex()) else null;
    }

    fn readText(self: *SettingsWindow, path: [:0]const u8) ?[]u8 {
        var contents: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents(path, &contents, &length, null) == 0) return null;
        defer glib.free(contents);
        return self.allocator.dupe(u8, contents[0..length]) catch null;
    }

    fn rebuildAccounts(self: *SettingsWindow) void {
        const list = self.accounts_list orelse return;
        common.widgets.clear(list);
        for (self.account_names.items) |n| self.allocator.free(n);
        self.account_names.clearRetainingCapacity();
        self.selected_account = null;

        const passwd = self.readText("/etc/passwd") orelse return;
        defer self.allocator.free(passwd);
        const group_file = self.readText("/etc/group") orelse return;
        defer self.allocator.free(group_file);
        const found = users.parsePasswd(self.allocator, passwd) catch return;
        defer self.allocator.free(found);
        const admin = users.adminGroup(group_file);

        for (found) |u| {
            const is_admin = if (admin) |g| users.isMember(group_file, g, u.name) else false;
            var buf: [256]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}{s}", .{
                u.name,
                if (u.full_name.len > 0) "  —  " else "",
                u.full_name,
                if (is_admin) "   [Administrator]" else "",
            }, 0) catch continue;
            const label = gtk.Label.new(text);
            label.setXalign(0);
            label.as(gtk.Widget).setMarginTop(8);
            label.as(gtk.Widget).setMarginBottom(8);
            label.as(gtk.Widget).setMarginStart(10);
            list.append(label.as(gtk.Widget));
            self.account_names.append(self.allocator, self.allocator.dupeSentinel(u8, u.name, 0) catch continue) catch {};
        }
    }

    fn selectedName(self: *SettingsWindow) ?[:0]const u8 {
        const i = self.selected_account orelse return null;
        if (i >= self.account_names.items.len) return null;
        return self.account_names.items[i];
    }

    fn accountAction(self: *SettingsWindow, action: []const u8) void {
        const eql = std.mem.eql;
        if (eql(u8, action, "add")) return self.openForm(.add_user, null, common.tr("Add user"), &.{
            .{ .label = "Username", .kind = .text },
            .{ .label = "Full name", .kind = .text },
            .{ .label = "Password", .kind = .password },
            .{ .label = "Confirm password", .kind = .password },
            .{ .label = "Administrator (sudo)", .kind = .check },
            .{ .label = "Access to devices: graphics, sound, input, drives, serial ports, printers, virtual machines, network and Bluetooth", .kind = .check, .initial = "yes" },
        }, common.tr("Create"));

        const name = self.selectedName() orelse {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Select an account first"), null);
            return;
        };
        if (eql(u8, action, "password")) return self.openForm(.set_password, name, common.tr("Change password"), &.{
            .{ .label = "New password", .kind = .password },
            .{ .label = "Confirm password", .kind = .password },
        }, common.tr("Change"));
        if (eql(u8, action, "name")) return self.openForm(.edit_name, name, common.tr("Full name"), &.{
            .{ .label = "Full name", .kind = .text },
        }, common.tr("Save"));
        if (eql(u8, action, "groups")) return self.openGroups(name);
        if (eql(u8, action, "admin")) return self.toggleAdmin(name);
        if (eql(u8, action, "delete")) return self.askDelete(name);
    }

    /// Runs `argv` as root after asking for the password, then refreshes.
    fn elevated(self: *SettingsWindow, reason: []const u8, argv: []const []const u8, stdin_data: []const u8) void {
        common.elevate.run(self.window.as(gtk.Window), reason, argv, stdin_data, SettingsWindow, onElevated, self);
    }

    fn onElevated(self: *SettingsWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        if (outcome == .failed) {
            var buf: [512]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{message}, 0) catch "";
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("The change could not be made"), text);
        }
        self.rebuildAccounts();
    }

    fn isSelf(name: []const u8) bool {
        return std.mem.eql(u8, name, std.mem.span(glib.getUserName()));
    }

    fn toggleAdmin(self: *SettingsWindow, name: []const u8) void {
        const group_file = self.readText("/etc/group") orelse return;
        defer self.allocator.free(group_file);
        const group = users.adminGroup(group_file) orelse {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("No administrator group found"), common.tr("Expected a group named sudo, wheel or admin."));
            return;
        };
        var reason_buf: [200]u8 = undefined;
        if (users.isMember(group_file, group, name)) {
            if (isSelf(name)) {
                common.dialogs.showError(self.window.as(gtk.Window), common.tr("You cannot remove your own administrator rights"), common.tr("Use another administrator account for that, so you cannot lock yourself out."));
                return;
            }
            const reason = std.fmt.bufPrint(&reason_buf, "Remove administrator rights from {s}", .{name}) catch return;
            self.elevated(reason, &.{ "gpasswd", "-d", name, group }, "");
        } else {
            const reason = std.fmt.bufPrint(&reason_buf, "Make {s} an administrator", .{name}) catch return;
            self.elevated(reason, &.{ "usermod", "-aG", group, "--", name }, "");
        }
    }

    const DeleteCtx = struct { window: *SettingsWindow, name: [:0]u8 };

    fn askDelete(self: *SettingsWindow, name: [:0]const u8) void {
        if (isSelf(name) or std.mem.eql(u8, name, "root")) {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("This account cannot be deleted"), common.tr("You cannot delete the account you are signed in with, or root."));
            return;
        }
        const ctx = std.heap.c_allocator.create(DeleteCtx) catch return;
        ctx.* = .{ .window = self, .name = std.heap.c_allocator.dupeSentinel(u8, name, 0) catch return };
        var buf: [160]u8 = undefined;
        const message = std.fmt.bufPrintSentinel(&buf, "Delete the account \"{s}\"?", .{name}, 0) catch return;
        common.dialogs.choose(
            self.window.as(gtk.Window),
            message,
            common.tr("The account must not be signed in. Deleting its files cannot be undone."),
            &.{ "Cancel", "Delete account, keep files", "Delete account and files" },
            0,
            DeleteCtx,
            onDeleteAnswer,
            ctx,
        );
    }

    fn onDeleteAnswer(ctx: *DeleteCtx, index: c_int) void {
        defer {
            std.heap.c_allocator.free(ctx.name);
            std.heap.c_allocator.destroy(ctx);
        }
        if (index != 1 and index != 2) return;
        var reason_buf: [160]u8 = undefined;
        const reason = std.fmt.bufPrint(&reason_buf, "Delete the account {s}", .{ctx.name}) catch return;
        if (index == 2) {
            ctx.window.elevated(reason, &.{ "userdel", "-r", "--", ctx.name }, "");
        } else ctx.window.elevated(reason, &.{ "userdel", "--", ctx.name }, "");
    }

    // ---- form dialog -------------------------------------------------------

    const FormTag = enum { add_user, set_password, edit_name };
    const FieldKind = enum { text, password, check };
    const Field = struct { label: [:0]const u8, kind: FieldKind, initial: [:0]const u8 = "" };

    const FormCtx = struct {
        window: *SettingsWindow,
        tag: FormTag,
        target: ?[:0]u8,
        dialog: *gtk.Box,
        kinds: [8]FieldKind = undefined,
        widgets: [8]*gtk.Widget = undefined,
        count: usize = 0,
        error_label: *gtk.Label,
    };

    fn openForm(self: *SettingsWindow, tag: FormTag, target: ?[:0]const u8, title: [:0]const u8, fields: []const Field, ok_label: [:0]const u8) void {
        const dialog = self.openInline(title) orelse return;
        const box = dialog;

        const ctx = std.heap.c_allocator.create(FormCtx) catch return;
        ctx.* = .{
            .window = self,
            .tag = tag,
            .target = if (target) |t| std.heap.c_allocator.dupeSentinel(u8, t, 0) catch null else null,
            .dialog = dialog,
            .error_label = gtk.Label.new(""),
        };
        for (fields) |f| {
            if (ctx.count >= ctx.widgets.len) break;
            const widget: *gtk.Widget = switch (f.kind) {
                .text => blk: {
                    const e = gtk.Entry.new();
                    e.as(gtk.Editable).setText(f.initial);
                    break :blk e.as(gtk.Widget);
                },
                .password => blk: {
                    common.proc.protectMemory();
                    break :blk gtk.PasswordEntry.new().as(gtk.Widget);
                },
                .check => blk: {
                    const c = gtk.CheckButton.newWithLabel(f.label);
                    c.setActive(@intFromBool(std.mem.eql(u8, f.initial, "yes")));
                    break :blk c.as(gtk.Widget);
                },
            };
            if (f.kind != .check) {
                const l = gtk.Label.new(f.label);
                l.setXalign(0);
                box.append(l.as(gtk.Widget));
            }
            box.append(widget);
            ctx.kinds[ctx.count] = f.kind;
            ctx.widgets[ctx.count] = widget;
            ctx.count += 1;
        }
        ctx.error_label.setXalign(0);
        ctx.error_label.as(gtk.Widget).addCssClass("error");
        box.append(ctx.error_label.as(gtk.Widget));

        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
        const ok = gtk.Button.newWithLabel(ok_label);
        ok.as(gtk.Widget).addCssClass("suggested-action");
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(ok.as(gtk.Widget));
        box.append(buttons.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(cancel, *FormCtx, &onFormCancel, ctx, .{});
        _ = gtk.Button.signals.clicked.connect(ok, *FormCtx, &onFormOk, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(dialog, *FormCtx, &onFormDestroy, ctx, .{});
    }

    /// A card under the account buttons, in place of a pop-up window. One form at a time.
    fn openInline(self: *SettingsWindow, title: []const u8) ?*gtk.Box {
        const slot = self.account_form orelse return null;
        common.widgets.clear(slot);
        const card = gtk.Box.new(.vertical, 8);
        card.as(gtk.Widget).addCssClass("dkde-setting-row");
        card.as(gtk.Widget).setMarginTop(8);
        var buf: [160]u8 = undefined;
        const heading = gtk.Label.new(std.fmt.bufPrintSentinel(&buf, "{s}", .{title}, 0) catch "");
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        card.append(heading.as(gtk.Widget));
        slot.append(card.as(gtk.Widget));
        return card;
    }

    fn closeInline(card: *gtk.Box) void {
        if (card.as(gtk.Widget).getParent()) |parent| @as(*gtk.Box, @ptrCast(@alignCast(parent))).remove(card.as(gtk.Widget));
    }

    fn onFormDestroy(_: *gtk.Box, ctx: *FormCtx) callconv(.c) void {
        if (ctx.target) |t| std.heap.c_allocator.free(t);
        std.heap.c_allocator.destroy(ctx);
    }

    fn onFormCancel(_: *gtk.Button, ctx: *FormCtx) callconv(.c) void {
        closeInline(ctx.dialog);
    }

    fn fieldText(ctx: *FormCtx, i: usize) []const u8 {
        return switch (ctx.kinds[i]) {
            .text => std.mem.span(@as(*gtk.Entry, @ptrCast(@alignCast(ctx.widgets[i]))).as(gtk.Editable).getText()),
            .password => std.mem.span(@as(*gtk.PasswordEntry, @ptrCast(@alignCast(ctx.widgets[i]))).as(gtk.Editable).getText()),
            .check => if (@as(*gtk.CheckButton, @ptrCast(@alignCast(ctx.widgets[i]))).getActive() != 0) "yes" else "no",
        };
    }

    fn onFormOk(_: *gtk.Button, ctx: *FormCtx) callconv(.c) void {
        const self = ctx.window;
        const fail = struct {
            fn show(c: *FormCtx, text: [:0]const u8) void {
                c.error_label.setText(text);
            }
        }.show;

        switch (ctx.tag) {
            .add_user => {
                const name = fieldText(ctx, 0);
                const full = fieldText(ctx, 1);
                const pw = fieldText(ctx, 2);
                const pw2 = fieldText(ctx, 3);
                const admin = fieldText(ctx, 4);
                const devices = std.mem.eql(u8, fieldText(ctx, 5), "yes");
                if (!users.isValidUsername(name)) return fail(ctx, common.tr("Use lower-case letters, digits, _ and -, starting with a letter."));
                if (!users.isValidFullName(full)) return fail(ctx, common.tr("The full name cannot contain : or , or control characters."));
                if (pw.len == 0) return fail(ctx, common.tr("Enter a password."));
                if (!users.isValidPassword(pw)) return fail(ctx, common.tr("The password cannot contain line breaks."));
                if (!std.mem.eql(u8, pw, pw2)) return fail(ctx, common.tr("The passwords do not match."));
                const passwd = self.readText("/etc/passwd") orelse return;
                defer self.allocator.free(passwd);
                const group_file = self.readText("/etc/group") orelse return;
                defer self.allocator.free(group_file);
                const found = users.parsePasswd(self.allocator, passwd) catch return;
                defer self.allocator.free(found);
                if (users.exists(found, name)) return fail(ctx, common.tr("That username is taken."));

                var stdin_buf: [512]u8 = undefined;
                const stdin_data = std.fmt.bufPrint(&stdin_buf, "{s}\n", .{pw}) catch return fail(ctx, common.tr("That password is too long."));
                defer std.crypto.secureZero(u8, &stdin_buf);
                var reason_buf: [160]u8 = undefined;
                const reason = std.fmt.bufPrint(&reason_buf, "Create the account {s}", .{name}) catch return;
                const group = users.adminGroup(group_file) orelse "sudo";
                ctx.dialog.as(gtk.Widget).setVisible(0);
                self.elevated(reason, &.{ "sh", "-c", users.add_script, "dkde-adduser", name, full, admin, group, if (devices) users.default_groups else "" }, stdin_data);
            },
            .set_password => {
                const pw = fieldText(ctx, 0);
                if (pw.len == 0) return fail(ctx, common.tr("Enter a password."));
                if (!users.isValidPassword(pw)) return fail(ctx, common.tr("The password cannot contain line breaks."));
                if (!std.mem.eql(u8, pw, fieldText(ctx, 1))) return fail(ctx, common.tr("The passwords do not match."));
                var stdin_buf: [512]u8 = undefined;
                const stdin_data = std.fmt.bufPrint(&stdin_buf, "{s}\n", .{pw}) catch return fail(ctx, common.tr("That password is too long."));
                defer std.crypto.secureZero(u8, &stdin_buf);
                const target = ctx.target orelse return;
                var reason_buf: [160]u8 = undefined;
                const reason = std.fmt.bufPrint(&reason_buf, "Change the password of {s}", .{target}) catch return;
                ctx.dialog.as(gtk.Widget).setVisible(0);
                self.elevated(reason, &.{ "sh", "-c", users.password_script, "dkde-passwd", target }, stdin_data);
            },
            .edit_name => {
                const full = fieldText(ctx, 0);
                if (!users.isValidFullName(full)) return fail(ctx, common.tr("The full name cannot contain : or , or control characters."));
                const target = ctx.target orelse return;
                var reason_buf: [160]u8 = undefined;
                const reason = std.fmt.bufPrint(&reason_buf, "Change the full name of {s}", .{target}) catch return;
                ctx.dialog.as(gtk.Widget).setVisible(0);
                self.elevated(reason, &.{ "usermod", "-c", full, "--", target }, "");
            },
        }
        closeInline(ctx.dialog);
    }

    // ---- group membership --------------------------------------------------

    const GroupRow = struct { check: *gtk.CheckButton, name: [:0]u8, was_member: bool };

    const GroupsCtx = struct {
        window: *SettingsWindow,
        user: [:0]u8,
        dialog: *gtk.Box,
        rows: std.ArrayList(GroupRow) = .empty,
        existing: std.ArrayList([:0]u8) = .empty,
        error_label: *gtk.Label,
        new_entry: *gtk.Entry,
    };

    fn openGroups(self: *SettingsWindow, user: [:0]const u8) void {
        const group_file = self.readText("/etc/group") orelse return;
        defer self.allocator.free(group_file);
        const found = users.parseGroups(self.allocator, group_file) catch return;
        defer self.allocator.free(found);

        const c = std.heap.c_allocator;
        var title_buf: [96]u8 = undefined;
        const dialog = self.openInline(std.fmt.bufPrintSentinel(&title_buf, "Groups of {s}", .{user}, 0) catch "Groups") orelse return;

        const ctx = c.create(GroupsCtx) catch return;
        ctx.* = .{
            .window = self,
            .user = c.dupeSentinel(u8, user, 0) catch return,
            .dialog = dialog,
            .error_label = gtk.Label.new(""),
            .new_entry = gtk.Entry.new(),
        };

        const box = dialog;

        const hint = gtk.Label.new(common.tr("Tick the groups this account belongs to. Groups you created can be deleted."));
        hint.setXalign(0);
        hint.setWrap(1);
        box.append(hint.as(gtk.Widget));

        const list = gtk.Box.new(.vertical, 2);
        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(list.as(gtk.Widget));
        scroller.setMinContentHeight(240);
        scroller.setMaxContentHeight(240);
        box.append(scroller.as(gtk.Widget));

        // People-made groups first, then the system's.
        for ([_]bool{ true, false }) |user_groups| {
            for (found) |g| {
                if (g.isUserGroup() != user_groups) continue;
                const row = gtk.Box.new(.horizontal, 6);
                const name_z = c.dupeSentinel(u8, g.name, 0) catch continue;
                const check = gtk.CheckButton.newWithLabel(name_z);
                check.as(gtk.Widget).setHexpand(1);
                const member = g.has(user);
                check.setActive(@intFromBool(member));
                row.append(check.as(gtk.Widget));
                if (user_groups) {
                    const del = gtk.Button.newFromIconName("user-trash-symbolic");
                    del.setHasFrame(0);
                    del.as(gtk.Widget).setTooltipText(common.tr("Delete this group"));
                    const dctx = c.create(DeleteGroupCtx) catch continue;
                    dctx.* = .{ .groups = ctx, .name = name_z };
                    _ = gtk.Button.signals.clicked.connect(del, *DeleteGroupCtx, &onDeleteGroup, dctx, .{});
                    _ = gtk.Widget.signals.destroy.connect(del, *DeleteGroupCtx, &onDeleteGroupDestroy, dctx, .{});
                    row.append(del.as(gtk.Widget));
                }
                list.append(row.as(gtk.Widget));
                ctx.rows.append(c, .{ .check = check, .name = name_z, .was_member = member }) catch {};
                ctx.existing.append(c, name_z) catch {};
            }
        }

        const new_row = gtk.Box.new(.horizontal, 6);
        ctx.new_entry.setPlaceholderText(common.tr("New group name"));
        ctx.new_entry.as(gtk.Widget).setHexpand(1);
        const create_button = gtk.Button.newWithLabel(common.tr("Create group"));
        _ = gtk.Button.signals.clicked.connect(create_button, *GroupsCtx, &onCreateGroup, ctx, .{});
        new_row.append(ctx.new_entry.as(gtk.Widget));
        new_row.append(create_button.as(gtk.Widget));
        box.append(new_row.as(gtk.Widget));

        ctx.error_label.setXalign(0);
        ctx.error_label.setWrap(1);
        ctx.error_label.as(gtk.Widget).addCssClass("error");
        box.append(ctx.error_label.as(gtk.Widget));

        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
        const apply = gtk.Button.newWithLabel(common.tr("Apply"));
        apply.as(gtk.Widget).addCssClass("suggested-action");
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(apply.as(gtk.Widget));
        box.append(buttons.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(cancel, *GroupsCtx, &onGroupsCancel, ctx, .{});
        _ = gtk.Button.signals.clicked.connect(apply, *GroupsCtx, &onGroupsApply, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(dialog, *GroupsCtx, &onGroupsDestroy, ctx, .{});
    }

    fn onGroupsDestroy(_: *gtk.Box, ctx: *GroupsCtx) callconv(.c) void {
        const c = std.heap.c_allocator;
        for (ctx.rows.items) |row| c.free(row.name);
        ctx.rows.deinit(c);
        ctx.existing.deinit(c);
        c.free(ctx.user);
        c.destroy(ctx);
    }

    fn onGroupsCancel(_: *gtk.Button, ctx: *GroupsCtx) callconv(.c) void {
        closeInline(ctx.dialog);
    }

    fn onGroupsApply(_: *gtk.Button, ctx: *GroupsCtx) callconv(.c) void {
        const self = ctx.window;
        const c = std.heap.c_allocator;
        var join: std.ArrayList(u8) = .empty;
        defer join.deinit(c);
        var leave: std.ArrayList(u8) = .empty;
        defer leave.deinit(c);

        const group_file = self.readText("/etc/group") orelse return;
        defer self.allocator.free(group_file);
        const admin = users.adminGroup(group_file);

        for (ctx.rows.items) |row| {
            const now = row.check.getActive() != 0;
            if (now == row.was_member) continue;
            if (!users.isValidGroupName(row.name)) continue;
            if (!now and isSelf(ctx.user) and admin != null and std.mem.eql(u8, row.name, admin.?)) {
                ctx.error_label.setText(common.tr("You cannot remove your own administrator rights; use another administrator account."));
                return;
            }
            const list = if (now) &join else &leave;
            if (list.items.len > 0) list.append(c, ' ') catch return;
            list.appendSlice(c, row.name) catch return;
        }
        if (join.items.len == 0 and leave.items.len == 0) return closeInline(ctx.dialog);

        var reason_buf: [160]u8 = undefined;
        const reason = std.fmt.bufPrint(&reason_buf, "Change the groups of {s}", .{ctx.user}) catch return;
        // Copy before the dialog (and its context) goes away.
        const user = self.allocator.dupe(u8, ctx.user) catch return;
        defer self.allocator.free(user);
        ctx.dialog.as(gtk.Widget).setVisible(0);
        self.elevated(reason, &.{ "sh", "-c", users.groups_script, "dkde-groups", user, join.items, leave.items }, "");
        closeInline(ctx.dialog);
    }

    fn onCreateGroup(_: *gtk.Button, ctx: *GroupsCtx) callconv(.c) void {
        const self = ctx.window;
        const name = std.mem.span(ctx.new_entry.as(gtk.Editable).getText());
        if (!users.isValidGroupName(name)) {
            ctx.error_label.setText(common.tr("Use lower-case letters, digits, _, - and ., starting with a letter."));
            return;
        }
        for (ctx.existing.items) |e| if (std.mem.eql(u8, e, name)) {
            ctx.error_label.setText(common.tr("That group already exists."));
            return;
        };
        var reason_buf: [160]u8 = undefined;
        const reason = std.fmt.bufPrint(&reason_buf, "Create the group {s}", .{name}) catch return;
        ctx.dialog.as(gtk.Widget).setVisible(0);
        self.elevated(reason, &.{ "groupadd", "--", name }, "");
        closeInline(ctx.dialog);
    }

    const DeleteGroupCtx = struct { groups: *GroupsCtx, name: [:0]const u8 };

    fn onDeleteGroupDestroy(_: *gtk.Button, ctx: *DeleteGroupCtx) callconv(.c) void {
        std.heap.c_allocator.destroy(ctx);
    }

    const ConfirmGroupDelete = struct { window: *SettingsWindow, name: [:0]u8 };

    fn onDeleteGroup(_: *gtk.Button, ctx: *DeleteGroupCtx) callconv(.c) void {
        const confirm = std.heap.c_allocator.create(ConfirmGroupDelete) catch return;
        confirm.* = .{ .window = ctx.groups.window, .name = std.heap.c_allocator.dupeSentinel(u8, ctx.name, 0) catch return };
        var buf: [128]u8 = undefined;
        const message = std.fmt.bufPrintSentinel(&buf, "Delete the group \"{s}\"?", .{ctx.name}, 0) catch return;
        common.dialogs.choose(
            ctx.groups.window.window.as(gtk.Window),
            message,
            common.tr("Files owned by this group keep the group's number."),
            &.{ "Cancel", "Delete group" },
            0,
            ConfirmGroupDelete,
            onConfirmGroupDelete,
            confirm,
        );
    }

    fn onConfirmGroupDelete(confirm: *ConfirmGroupDelete, index: c_int) void {
        defer {
            std.heap.c_allocator.free(confirm.name);
            std.heap.c_allocator.destroy(confirm);
        }
        if (index != 1) return;
        var reason_buf: [160]u8 = undefined;
        const reason = std.fmt.bufPrint(&reason_buf, "Delete the group {s}", .{confirm.name}) catch return;
        confirm.window.elevated(reason, &.{ "groupdel", "--", confirm.name }, "");
    }

    // ---- taskbar ---------------------------------------------------------

    // ---- windows ---------------------------------------------------------

    fn sessionConfPath(self: *SettingsWindow) ![:0]u8 {
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/dkde/session.conf", .{std.mem.span(glib.getUserConfigDir())}, 0);
    }

    /// The file's text; empty only when there is no file yet. Any other
    /// failure is an error, so that nothing is written over what was not read.
    fn readConfigText(self: *SettingsWindow, path: []const u8) ![]u8 {
        return (try common.fsio.readFile(self.allocator, path, 4 << 20)) orelse try self.allocator.dupe(u8, "");
    }

    fn readSessionConf(self: *SettingsWindow) ![]u8 {
        const path = try self.sessionConfPath();
        defer self.allocator.free(path);
        return self.readConfigText(path);
    }

    fn cannotRead(self: *SettingsWindow, what: []const u8, err: anyerror) void {
        std.log.warn("cannot read {s}: {s}", .{ what, @errorName(err) });
        var buf: [300]u8 = undefined;
        const detail = std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ what, @errorName(err) }, 0) catch "";
        common.dialogs.showError(self.window.as(gtk.Window), common.tr("The settings file could not be read, so nothing was changed"), detail);
    }

    /// Whether apps remember their window's size, in all and one by one.
    fn windowMemoryRows(self: *SettingsWindow, page: *gtk.Box) *gtk.Box {
        const all = self.toggle(&self.shared, "window-memory", "enabled", true);
        addRowDesc(page, common.tr("Remember window sizes"), common.tr("Open each app's window at the size it was last closed at. A size you set in an app's own config always wins. Off, nothing is remembered."), all.as(gtk.Widget));
        const each = gtk.Box.new(.vertical, 0);
        const apps = [_]struct { key: [:0]const u8, title: [:0]const u8 }{
            .{ .key = "view", .title = common.tr("Picture viewer") },
            .{ .key = "term", .title = common.tr("Terminal") },
            .{ .key = "edit", .title = common.tr("Text editor") },
            .{ .key = "tasks", .title = common.tr("Task Manager") },
            .{ .key = "hex", .title = common.tr("Hex editor") },
        };
        for (apps) |app| addRow(each, app.title, self.toggle(&self.shared, "window-memory", app.key, true).as(gtk.Widget));
        _ = gobject.Object.bindProperty(all.as(gobject.Object), "active", each.as(gobject.Object), "sensitive", .{ .sync_create = true });
        page.append(each.as(gtk.Widget));
        return each;
    }

    fn windowsPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Windows"));

        // Which window system starts at the next sign-in (dkde-session reads session.conf).
        // For showing only: a change reads the file again and stops if it cannot.
        const read_text: ?[]u8 = self.readSessionConf() catch null;
        defer if (read_text) |r| self.allocator.free(r);
        const text: []const u8 = read_text orelse "";
        const choices = [_]?[*:0]const u8{ "DKDE compositor (Wayland)", "DKDE window manager (X11)", "labwc (backup, being phased out)", null };
        const picker = gtk.DropDown.newFromStrings(@ptrCast(&choices));
        picker.setSelected(@backingInt(sessionconf.current(text)));
        _ = gobject.Object.signals.notify.connect(picker, *SettingsWindow, &onSessionPicked, self, .{ .detail = "selected" });
        addRowDesc(page, common.tr("Window system at next sign-in"), common.tr("Takes effect the next time you sign in. labwc is used instead of the DKDE compositor when that is not installed or fails to start. New features come to the DKDE compositor and window manager only."), picker.as(gtk.Widget));

        const memory = self.windowMemoryRows(page);

        if (!self.ownSession()) {
            const note = gtk.Label.new(common.tr("The options below are for DKDE's own compositor and window manager. This session runs labwc, which is set through its own files."));
            note.setWrap(1);
            note.setXalign(0);
            note.as(gtk.Widget).addCssClass("dim-label");
            page.append(note.as(gtk.Widget));
            return page;
        }
        const cfg = self.compositorConfig();
        defer shared.config.free(self.allocator, cfg);

        const layouts = [_]?[*:0]const u8{ "Floating", "Tiling", null };
        const layout_drop = gtk.DropDown.newFromStrings(@ptrCast(&layouts));
        layout_drop.setSelected(if (cfg.policy == .tiling) 1 else 0);
        _ = gobject.Object.signals.notify.connect(layout_drop, *SettingsWindow, &onWindowLayoutPicked, self, .{ .detail = "selected" });
        addRowDesc(page, common.tr("Window layout"), common.tr("Floating keeps windows where you put them; tiling shares the screen between them (Super+T switches)."), layout_drop.as(gtk.Widget));

        const kinds = [_]?[*:0]const u8{ "Main window and stack", "Columns", "Rows", "Main window on top", "Grid", "One at a time (monocle)", null };
        const kind_drop = gtk.DropDown.newFromStrings(@ptrCast(&kinds));
        kind_drop.setSelected(@intFromEnum(cfg.options.kind));
        _ = gobject.Object.signals.notify.connect(kind_drop, *SettingsWindow, &onTileKindPicked, self, .{ .detail = "selected" });
        addRowDesc(page, common.tr("How tiled windows are arranged"), common.tr("Super+Shift+T switches between these while you work; Super+H, J, K, L moves focus, with Shift swaps places, Super+Shift+Return makes a window the main one, Super+Ctrl+H and L resize it."), kind_drop.as(gtk.Widget));

        const gap = gtk.SpinButton.newWithRange(0, 100, 1);
        gap.setValue(@floatFromInt(cfg.options.gap));
        _ = gtk.SpinButton.signals.value_changed.connect(gap, *SettingsWindow, &onGapChanged, self, .{});
        addRowDesc(page, common.tr("Gap between tiled windows"), common.tr("In pixels."), gap.as(gtk.Widget));

        const ratio = gtk.SpinButton.newWithRange(10, 90, 1);
        ratio.setValue(@round(@as(f64, cfg.options.master_ratio) * 100));
        _ = gtk.SpinButton.signals.value_changed.connect(ratio, *SettingsWindow, &onRatioChanged, self, .{});
        addRowDesc(page, common.tr("Main window width when tiling"), common.tr("Percent of the screen the first tiled window takes."), ratio.as(gtk.Widget));

        const edge = gtk.Switch.new();
        edge.setActive(@intFromBool(cfg.edge_snap));
        _ = gtk.Switch.signals.state_set.connect(edge, *SettingsWindow, &onEdgeSnap, self, .{});
        addRowDesc(page, common.tr("Snap windows dragged to a screen edge"), common.tr("Drop a window on the left or right edge for that half, on a corner for that quarter, on the very top edge to maximize; a tinted outline shows where it will go. Drag to the top of the screen for a card of more layouts (thirds, mixed); Super+Z offers the same ones from the keyboard."), edge.as(gtk.Widget));

        const layouts_switch = gtk.Switch.new();
        layouts_switch.setActive(@intFromBool(cfg.snap_layouts));
        _ = gtk.Switch.signals.state_set.connect(layouts_switch, *SettingsWindow, &onSnapLayouts, self, .{});
        addRowDesc(page, common.tr("Show snap layouts when dragging to the top"), common.tr("The small card of more layouts (thirds, mixed) that appears at the top of the screen while you drag a window, and the list of windows offered for the empty zones after you drop on it. Off: dragging to an edge or corner still snaps. Needs the setting above."), layouts_switch.as(gtk.Widget));

        // Which layouts the card offers. Eight check boxes laid out as the layouts are in the list.
        const choice_names = [8][:0]const u8{ "Two halves", "Two thirds, one third", "One third, two thirds", "Three thirds", "Four quarters", "Half, two quarters", "Two quarters, half", "Top and bottom" };
        const choice_grid = gtk.Grid.new();
        choice_grid.setColumnSpacing(18);
        choice_grid.setRowSpacing(4);
        inline for (choice_names, 0..) |label, i| {
            const check = gtk.CheckButton.newWithLabel(common.tr(label));
            check.setActive(@intFromBool(cfg.snap_layout_choices & (@as(u16, 1) << @intCast(i)) != 0));
            _ = gtk.CheckButton.signals.toggled.connect(check, *SettingsWindow, &onSnapChoice, self, .{});
            self.snap_checks[i] = check;
            choice_grid.attach(check.as(gtk.Widget), @intCast(i % 4), @intCast(i / 4), 1, 1);
        }
        addRowDesc(page, common.tr("Layouts on the card"), common.tr("Choose which arrangements the card at the top of the screen, and Super+Z, offer. With none chosen the card is not shown and the top edge maximizes."), choice_grid.as(gtk.Widget));

        const places = [_]?[*:0]const u8{ "Cascade", "Centre", "Smart (cover the least)", "At the pointer", null };
        const place_drop = gtk.DropDown.newFromStrings(@ptrCast(&places));
        place_drop.setSelected(@backingInt(cfg.placement));
        _ = gobject.Object.signals.notify.connect(place_drop, *SettingsWindow, &onPlacementPicked, self, .{ .detail = "selected" });
        addRowDesc(page, common.tr("Where new windows open"), common.tr("A single program can have its own size and place: see \"Where each program opens\" below."), place_drop.as(gtk.Widget));

        const remember = gtk.Switch.new();
        remember.setActive(@intFromBool(cfg.remember_geometry));
        _ = gtk.Switch.signals.state_set.connect(remember, *SettingsWindow, &onRememberGeometry, self, .{});
        addRowDesc(memory, common.tr("Remember each program's size and place"), common.tr("For DKDE's compositor and window manager: a floating window opens as big, and where, it was when you last closed that program. A rule below takes priority. Remembered places are kept in ~/.local/state/dkde/window-geometry (delete it to forget them)."), remember.as(gtk.Widget));

        const magnet = gtk.Switch.new();
        magnet.setActive(@intFromBool(cfg.snap_windows));
        _ = gtk.Switch.signals.state_set.connect(magnet, *SettingsWindow, &onSnapWindows, self, .{});
        addRowDesc(page, common.tr("Windows stick to edges"), common.tr("A window you drag meets the edges of the screen and of other windows."), magnet.as(gtk.Widget));

        // Focus following the mouse is the X11 window manager's; the compositor focuses on click.
        if (common.session.kind() == .dkde_wm) {
            const focus = [_]?[*:0]const u8{ "Click to focus", "Focus follows the mouse", null };
            const focus_drop = gtk.DropDown.newFromStrings(@ptrCast(&focus));
            focus_drop.setSelected(if (cfg.focus_follows_mouse) 1 else 0);
            _ = gobject.Object.signals.notify.connect(focus_drop, *SettingsWindow, &onFocusPicked, self, .{ .detail = "selected" });
            addRowDesc(page, common.tr("Keyboard focus"), common.tr("Whether a window gets the keyboard by clicking it or by pointing at it."), focus_drop.as(gtk.Widget));
        }
        if (self.ownSession()) windowrulespage.Panel.add(self, page);
        return page;
    }

    fn onSessionPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const index = drop.getSelected();
        if (index > 2) return;
        const picked: sessionconf.Choice = @fromBackingInt(@intCast(index));
        const before = self.readSessionConf() catch |err| return self.cannotRead("session.conf", err);
        defer self.allocator.free(before);
        if (sessionconf.current(before) == picked) return;
        const after = sessionconf.set(self.allocator, before, picked) catch return;
        defer self.allocator.free(after);
        const path = self.sessionConfPath() catch return;
        defer self.allocator.free(path);
        const dir = glib.pathGetDirname(path);
        defer glib.free(dir);
        _ = glib.mkdirWithParents(dir, 0o755);
        if (!common.fsio.tryWrite(path, after)) common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot write the session choice"), path);
    }

    fn onWindowLayoutPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        self.setCompositorValue("windows", "layout", if (drop.getSelected() == 1) "layout = \"tiling\"" else "layout = \"floating\"");
    }

    fn onEdgeSnap(_: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        self.setCompositorValue("windows", "edge-snap", if (state != 0) "edge-snap = true" else "edge-snap = false");
        return 0;
    }

    fn onSnapLayouts(_: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        self.setCompositorValue("windows", "snap-layouts", if (state != 0) "snap-layouts = true" else "snap-layouts = false");
        return 0;
    }

    fn onSnapChoice(_: *gtk.CheckButton, self: *SettingsWindow) callconv(.c) void {
        var line: [96]u8 = undefined;
        var w = std.Io.Writer.fixed(&line);
        w.writeAll("snap-layout-choices = [") catch return;
        var first = true;
        for (self.snap_checks, 0..) |check, i| {
            const on = check orelse continue;
            if (on.getActive() == 0) continue;
            w.print("{s}{d}", .{ if (first) "" else ", ", i + 1 }) catch return;
            first = false;
        }
        w.writeAll("]") catch return;
        self.setCompositorValue("windows", "snap-layout-choices", w.buffered());
    }

    fn onGapChanged(button: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        var buf: [32]u8 = undefined;
        self.setCompositorValue("windows", "gap", std.fmt.bufPrint(&buf, "gap = {d}", .{button.getValueAsInt()}) catch return);
    }

    fn onTileKindPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const names = [_][]const u8{ "master-stack", "columns", "rows", "bottom-stack", "grid", "monocle" };
        const i = drop.getSelected();
        if (i >= names.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("windows", "tile_layout", std.fmt.bufPrint(&buf, "tile_layout = \"{s}\"", .{names[i]}) catch return);
    }

    fn onRatioChanged(button: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        var buf: [48]u8 = undefined;
        self.setCompositorValue("windows", "master_ratio", std.fmt.bufPrint(&buf, "master_ratio = {d:.2}", .{button.getValue() / 100.0}) catch return);
    }

    fn onPlacementPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const names = [_][]const u8{ "cascade", "center", "smart", "pointer" };
        const i = drop.getSelected();
        if (i >= names.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("windows", "placement", std.fmt.bufPrint(&buf, "placement = \"{s}\"", .{names[i]}) catch return);
    }

    fn onRememberGeometry(_: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        self.setCompositorValue("windows", "remember-geometry", if (state != 0) "remember-geometry = true" else "remember-geometry = false");
        return 0;
    }

    fn onSnapWindows(_: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        self.setCompositorValue("windows", "snap-windows", if (state != 0) "snap-windows = true" else "snap-windows = false");
        return 0;
    }

    // ---- Effects: the compositor's optional extras ([effects] in compositor.toml) -------------------

    fn newGroup() *gtk.Box {
        const box = gtk.Box.new(.vertical, 12);
        box.as(gtk.Widget).setMarginTop(8);
        return box;
    }

    fn effectsPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Effects"));
        const session_kind = common.session.kind();
        if (session_kind == .labwc) {
            const note = gtk.Label.new(common.tr("Effects are part of DKDE's own compositor (Wayland) and of dkde-wm with its compositing manager dkde-xcomp (X11). They are not available under labwc, where nothing draws the windows but the program itself. Choose a DKDE window system under Windows to use them."));
            note.setWrap(1);
            note.setXalign(0);
            note.as(gtk.Widget).addCssClass("dim-label");
            page.append(note.as(gtk.Widget));
            return page;
        }
        // On X11 dkde-xcomp draws them; it is started with the session and only composes while a setting here needs it.
        const x11 = session_kind == .dkde_wm;
        if (x11) {
            const note = gtk.Label.new(common.tr("On X11 these effects are drawn by dkde-xcomp, DKDE's compositing manager (the session starts it). Scale, Expo, the Alt+Tab previews, wobbly windows, fire, drawing on the screen and the shelf are only in the Wayland compositor, so they are not listed."));
            note.setWrap(1);
            note.setXalign(0);
            note.as(gtk.Widget).addCssClass("dim-label");
            page.append(note.as(gtk.Widget));
        }
        const cfg = self.compositorConfig();
        defer shared.config.free(self.allocator, cfg);

        // Five groups, one tab each: a page of thirty switches in one list is hard to read.
        const anim_box = newGroup();
        const win_box = newGroup();
        const nav_box = newGroup();
        const scr_box = newGroup();
        const fun_box = newGroup();
        const group_stack = gtk.Stack.new();
        group_stack.setHhomogeneous(0);
        group_stack.setVhomogeneous(0);
        _ = group_stack.addTitled(anim_box.as(gtk.Widget), "animations", common.tr("Animations"));
        _ = group_stack.addTitled(win_box.as(gtk.Widget), "windows", common.tr("Windows"));
        _ = group_stack.addTitled(nav_box.as(gtk.Widget), "switching", common.tr("Switching"));
        _ = group_stack.addTitled(scr_box.as(gtk.Widget), "screen", common.tr("Screen"));
        _ = group_stack.addTitled(fun_box.as(gtk.Widget), "fun", common.tr("Fun"));
        const tabs = gtk.StackSwitcher.new();
        tabs.setStack(group_stack);
        tabs.as(gtk.Widget).setHalign(.start);
        page.append(tabs.as(gtk.Widget));
        page.append(group_stack.as(gtk.Widget));

        const anim = gtk.Switch.new();
        anim.setActive(@intFromBool(cfg.effects.animations));
        _ = gtk.Switch.signals.state_set.connect(anim, *SettingsWindow, &onEffectSwitch, self, .{});
        anim.as(gtk.Widget).setName("animations");
        addRowDesc(anim_box, common.tr("Window animations"), common.tr("Windows fade and grow when they open, and shrink away when minimized."), anim.as(gtk.Widget));

        const ms = gtk.SpinButton.newWithRange(50, 2000, 50);
        ms.setValue(@floatFromInt(cfg.effects.animation_ms));
        _ = gtk.SpinButton.signals.value_changed.connect(ms, *SettingsWindow, &onAnimationMs, self, .{});
        addRowDesc(anim_box, common.tr("Animation length"), common.tr("In milliseconds."), ms.as(gtk.Widget));

        const scale = gtk.Switch.new();
        scale.setActive(@intFromBool(cfg.effects.scale));
        _ = gtk.Switch.signals.state_set.connect(scale, *SettingsWindow, &onEffectSwitch, self, .{});
        scale.as(gtk.Widget).setName("scale");
        if (!x11) addRowDesc(nav_box, common.tr("Scale (Super+W)"), common.tr("Shows every window of the desktop at once. Click one, or press Return, to go to it; Escape leaves."), scale.as(gtk.Widget));

        const expo = gtk.Switch.new();
        expo.setActive(@intFromBool(cfg.effects.expo));
        _ = gtk.Switch.signals.state_set.connect(expo, *SettingsWindow, &onEffectSwitch, self, .{});
        expo.as(gtk.Widget).setName("expo");
        if (!x11) addRowDesc(nav_box, common.tr("Expo (Super+Shift+E)"), common.tr("Shows every desktop as a tile with its windows. Click a tile to go there, or drag a window onto another tile to move it."), expo.as(gtk.Widget));

        const switchers = [_]?[*:0]const u8{ "Standard (no previews)", "Strip of window previews", "Ring of window previews", "Cover-flow of window previews", null };
        const switch_drop = gtk.DropDown.newFromStrings(@ptrCast(&switchers));
        switch_drop.setSelected(@backingInt(cfg.effects.switcher));
        _ = gobject.Object.signals.notify.connect(switch_drop, *SettingsWindow, &onSwitcherPicked, self, .{ .detail = "selected" });
        if (!x11) addRowDesc(nav_box, common.tr("Window switcher (Alt+Tab)"), common.tr("Hold Alt and press Tab to step through the windows with previews; let go of Alt to go to the one shown in front. Escape cancels."), switch_drop.as(gtk.Widget));

        const filter_names = [_]?[*:0]const u8{ "None", "Negative (invert colours)", "Grayscale", "Sepia", "High contrast", "Simulate protanopia", "Simulate deuteranopia", "Simulate tritanopia", null };
        const filter_drop = gtk.DropDown.newFromStrings(@ptrCast(&filter_names));
        filter_drop.setSelected(@backingInt(cfg.effects.filter));
        _ = gobject.Object.signals.notify.connect(filter_drop, *SettingsWindow, &onFilterPicked, self, .{ .detail = "selected" });
        addRowDesc(scr_box, common.tr("Screen colour filter"), common.tr("Changes the colours of everything on the screen (Super+Ctrl+F steps through them). The colour-blindness entries show how the screen looks to someone with that condition. Needs the GLES renderer."), filter_drop.as(gtk.Widget));

        const close_names = [_]?[*:0]const u8{ "Fade", "Burn up in flames", "Shatter like glass", "A different one each time", "Slide down", "Switch off like a TV", "Genie (into the taskbar)", "Dream (wavy)", "Spin away", "Flip over", "Fall off the screen", "Accordion", null };
        const close_drop = gtk.DropDown.newFromStrings(@ptrCast(&close_names));
        close_drop.setSelected(@backingInt(cfg.effects.close_effect));
        _ = gobject.Object.signals.notify.connect(close_drop, *SettingsWindow, &onCloseEffectPicked, self, .{ .detail = "selected" });
        addRowDesc(anim_box, common.tr("When a window closes"), common.tr("How a window goes away. Needs Animations and the GLES renderer."), close_drop.as(gtk.Widget));

        const style_names = [_]?[*:0]const u8{ "Grow and fade", "Fade only", "Slide up", "Switch on like a TV", "Genie (out of the taskbar)", "Dream (wavy)", "Spin in", "Flip over", "Drop in", "Accordion", "A different one each time", null };
        const open_drop = gtk.DropDown.newFromStrings(@ptrCast(&style_names));
        open_drop.setSelected(@backingInt(cfg.effects.open_style));
        _ = gobject.Object.signals.notify.connect(open_drop, *SettingsWindow, &onOpenStylePicked, self, .{ .detail = "selected" });
        addRowDesc(anim_box, common.tr("When a window opens"), common.tr("How a window appears, and how it comes back from minimized. Needs Animations; the styles that bend the window need the GLES renderer."), open_drop.as(gtk.Widget));

        const min_names = [_]?[*:0]const u8{ "Shrink and fade", "Fade only", "Slide down", "Switch off like a TV", "Genie (into the taskbar)", "Dream (wavy)", "Spin away", "Flip over", "Fall off the screen", "Accordion", "A different one each time", null };
        const min_drop = gtk.DropDown.newFromStrings(@ptrCast(&min_names));
        min_drop.setSelected(@backingInt(cfg.effects.minimize_style));
        _ = gobject.Object.signals.notify.connect(min_drop, *SettingsWindow, &onMinimizeStylePicked, self, .{ .detail = "selected" });
        if (!x11) addRowDesc(anim_box, common.tr("When a window is minimized"), common.tr("How a window goes away when you minimize it. Needs Animations; the styles that bend the window need the GLES renderer."), min_drop.as(gtk.Widget));

        const trail_names = [_]?[*:0]const u8{ "None", "Sparkles", "Comet", "Rainbow", null };
        const trail_drop = gtk.DropDown.newFromStrings(@ptrCast(&trail_names));
        trail_drop.setSelected(@backingInt(cfg.effects.pointer_trail));
        _ = gobject.Object.signals.notify.connect(trail_drop, *SettingsWindow, &onTrailPicked, self, .{ .detail = "selected" });
        if (!x11) addRowDesc(fun_box, common.tr("Pointer trail"), common.tr("Little lights that follow the pointer as it moves. Needs the GLES renderer."), trail_drop.as(gtk.Widget));

        const click_names = [_]?[*:0]const u8{ "None", "Burst of sparks", "Stars", null };
        const click_drop = gtk.DropDown.newFromStrings(@ptrCast(&click_names));
        click_drop.setSelected(@backingInt(cfg.effects.click_effect));
        _ = gobject.Object.signals.notify.connect(click_drop, *SettingsWindow, &onClickEffectPicked, self, .{ .detail = "selected" });
        if (!x11) addRowDesc(fun_box, common.tr("Click effect"), common.tr("What a mouse click leaves behind. Needs the GLES renderer."), click_drop.as(gtk.Widget));

        const zoom = gtk.Switch.new();
        zoom.setActive(@intFromBool(cfg.effects.zoom));
        _ = gtk.Switch.signals.state_set.connect(zoom, *SettingsWindow, &onEffectSwitch, self, .{});
        zoom.as(gtk.Widget).setName("zoom");
        const night = gtk.Switch.new();
        night.setActive(@intFromBool(cfg.effects.night_light));
        _ = gtk.Switch.signals.state_set.connect(night, *SettingsWindow, &onEffectSwitch, self, .{});
        night.as(gtk.Widget).setName("night-light");
        addRowDesc(scr_box, common.tr("Night light"), common.tr("The screen turns warmer in the evening and goes back in the morning, which is easier on the eyes. It changes gradually over half an hour. Needs the GLES renderer."), night.as(gtk.Widget));

        const warmth = gtk.SpinButton.newWithRange(1000, 6500, 100);
        warmth.setValue(@floatFromInt(cfg.effects.night_temperature));
        warmth.as(gtk.Widget).setName("night-light-temperature");
        _ = gtk.SpinButton.signals.value_changed.connect(warmth, *SettingsWindow, &onEffectNumber, self, .{});
        addRowDesc(scr_box, common.tr("Night light warmth"), common.tr("The colour temperature in kelvin: lower is warmer, 6500 changes nothing."), warmth.as(gtk.Widget));

        inline for (.{ .{ "night-light-start", "Night light starts", cfg.effects.night_start }, .{ "night-light-end", "Night light ends", cfg.effects.night_end } }) |when| {
            const entry = gtk.Entry.new();
            var text: [8]u8 = undefined;
            const shown: [:0]const u8 = std.fmt.bufPrintSentinel(&text, "{d:0>2}:{d:0>2}", .{ when[2] / 60, when[2] % 60 }, 0) catch "21:00";
            entry.as(gtk.Editable).setText(shown.ptr);
            entry.as(gtk.Editable).setMaxWidthChars(5);
            entry.as(gtk.Editable).setWidthChars(6);
            entry.as(gtk.Widget).setName(when[0]);
            _ = gtk.Editable.signals.changed.connect(entry, *SettingsWindow, &onNightTime, self, .{});
            addRowDesc(scr_box, common.tr(when[1]), common.tr("A time of day as hours and minutes, like 21:00 (24-hour clock)."), entry.as(gtk.Widget));
        }

        addRowDesc(scr_box, common.tr("Screen magnifier (Super+= and Super+-)"), common.tr("Magnifies the screen around the pointer, up to eight times; Super+0 puts it back. Needs the GLES renderer."), zoom.as(gtk.Widget));

        const wobbly = gtk.Switch.new();
        wobbly.setActive(@intFromBool(cfg.effects.wobbly));
        _ = gtk.Switch.signals.state_set.connect(wobbly, *SettingsWindow, &onEffectSwitch, self, .{});
        wobbly.as(gtk.Widget).setName("wobbly");
        if (!x11) addRowDesc(anim_box, common.tr("Wobbly windows"), common.tr("Windows stretch and swing like jelly when you drag them, snap them or maximize them. Needs the GLES renderer."), wobbly.as(gtk.Widget));

        const blur = gtk.Switch.new();
        blur.setActive(@intFromBool(cfg.effects.blur));
        _ = gtk.Switch.signals.state_set.connect(blur, *SettingsWindow, &onEffectSwitch, self, .{});
        blur.as(gtk.Widget).setName("blur");
        addRowDesc(win_box, common.tr("Blur behind see-through windows"), common.tr("A window that is made translucent (the opacity below, or a rule) shows a frosted copy of what is behind it. Needs the GLES renderer."), blur.as(gtk.Widget));

        const change_names = [_]?[*:0]const u8{ "Plain", "Turning cube", "Slide", "Zoom out and slide", "Cover", "Cross-fade", "Flip over", null };
        const change_drop = gtk.DropDown.newFromStrings(@ptrCast(&change_names));
        // The old `cube = true` is the same as the cube.
        change_drop.setSelected(if (cfg.effects.workspace_switch == .none and cfg.effects.cube) 1 else @backingInt(cfg.effects.workspace_switch));
        _ = gobject.Object.signals.notify.connect(change_drop, *SettingsWindow, &onWorkspaceChangePicked, self, .{ .detail = "selected" });
        addRowDesc(nav_box, common.tr("Changing desktops"), common.tr("How the screen changes when you switch to another desktop. The cube needs at least three desktops. Needs the GLES renderer."), change_drop.as(gtk.Widget));

        const corner_names = [_]?[*:0]const u8{ "Nothing", "Show all windows", "Show all desktops", "Show the desktop", "Previous desktop", "Next desktop", "Next window", "Magnifier lens", null };
        inline for (.{ .{ "top-left", "Top left corner" }, .{ "top-right", "Top right corner" }, .{ "bottom-left", "Bottom left corner" }, .{ "bottom-right", "Bottom right corner" } }) |corner| {
            const drop = gtk.DropDown.newFromStrings(@ptrCast(&corner_names));
            var chosen: u32 = 0;
            for (cfg.corners) |e| if (std.mem.eql(u8, e.key, corner[0])) {
                for (corner_keys, 0..) |k, i| if (std.mem.eql(u8, k, e.action)) {
                    chosen = @intCast(i);
                };
            };
            drop.setSelected(chosen);
            drop.as(gtk.Widget).setName(corner[0]);
            _ = gobject.Object.signals.notify.connect(drop, *SettingsWindow, &onCornerPicked, self, .{ .detail = "selected" });
            addRowDesc(nav_box, common.tr(corner[1]), common.tr("What happens when the pointer rests in this corner of the screen. Needs the dkde compositor."), drop.as(gtk.Widget));
        }

        const weather_names = [_]?[*:0]const u8{ "None", "Snow", "Rain", "Falling leaves", "Blossom petals", "Fireflies", "Bubbles", "Matrix rain", null };
        const weather_drop = gtk.DropDown.newFromStrings(@ptrCast(&weather_names));
        // The old `snow = true` is the same as snow.
        weather_drop.setSelected(if (cfg.effects.weather == .none and cfg.effects.snow) 1 else @backingInt(cfg.effects.weather));
        _ = gobject.Object.signals.notify.connect(weather_drop, *SettingsWindow, &onWeatherPicked, self, .{ .detail = "selected" });
        addRowDesc(fun_box, common.tr("Weather"), common.tr("Things that fall or drift over the desktop. Needs the GLES renderer. (Super+P also shows a ring around the pointer for a moment, to find it.)"), weather_drop.as(gtk.Widget));

        const amount = gtk.SpinButton.newWithRange(1, 100, 5);
        amount.setValue(@floatFromInt(cfg.effects.weather_amount));
        _ = gtk.SpinButton.signals.value_changed.connect(amount, *SettingsWindow, &onWeatherAmount, self, .{});
        addRowDesc(fun_box, common.tr("How much"), common.tr("Percent of the usual number of snowflakes, drops and so on."), amount.as(gtk.Widget));

        const pace = gtk.SpinButton.newWithRange(25, 300, 5);
        pace.setValue(@floatFromInt(cfg.effects.weather_speed));
        _ = gtk.SpinButton.signals.value_changed.connect(pace, *SettingsWindow, &onWeatherSpeed, self, .{});
        addRowDesc(fun_box, common.tr("How fast"), common.tr("Percent of the usual speed."), pace.as(gtk.Widget));

        const trailfocus = gtk.Switch.new();
        trailfocus.setActive(@intFromBool(cfg.effects.trailfocus));
        _ = gtk.Switch.signals.state_set.connect(trailfocus, *SettingsWindow, &onEffectSwitch, self, .{});
        trailfocus.as(gtk.Widget).setName("trailfocus");
        const numbers = .{
            .{ .key = "dim-parent", .title = "Dim behind dialogs", .desc = "The window a dialog belongs to is drawn darker while you are in the dialog, in percent. 0 turns it off. Needs the GLES renderer.", .min = 0, .max = 80, .step = 5, .value = cfg.effects.dim_parent },
            .{ .key = "shadow-size", .title = "Shadow size", .desc = "A soft shadow under each window, for windows that draw none of their own. 0 turns it off. In pixels.", .min = 0, .max = 60, .step = 2, .value = cfg.effects.shadow_size },
            .{ .key = "shadow-strength", .title = "Shadow darkness", .desc = "How dark the shadow is, in percent.", .min = 5, .max = 100, .step = 5, .value = cfg.effects.shadow_strength },
            .{ .key = "corner-radius", .title = "Rounded corners", .desc = "Cuts the corners of windows round, in pixels. 0 leaves them square. Maximized windows stay square.", .min = 0, .max = 30, .step = 1, .value = cfg.effects.corner_radius },
        };
        inline for (numbers) |n| {
            const field = gtk.SpinButton.newWithRange(n.min, n.max, n.step);
            field.setValue(@floatFromInt(n.value));
            field.as(gtk.Widget).setName(n.key);
            _ = gtk.SpinButton.signals.value_changed.connect(field, *SettingsWindow, &onEffectNumber, self, .{});
            addRowDesc(win_box, common.tr(n.title), common.tr(n.desc), field.as(gtk.Widget));
        }
        const details = .{
            .{ .box = anim_box, .key = "wobble-stiffness", .title = "Wobble stiffness", .desc = "How hard a wobbly window snaps back, in percent of the usual. Higher is stiffer.", .min = 25, .max = 300, .step = 5, .value = cfg.effects.wobble_stiffness },
            .{ .box = anim_box, .key = "wobble-friction", .title = "Wobble friction", .desc = "How quickly a wobbly window settles, in percent of the usual. Lower lets it swing for longer.", .min = 25, .max = 300, .step = 5, .value = cfg.effects.wobble_friction },
            .{ .box = anim_box, .key = "motion-blur-amount", .title = "Motion blur amount", .desc = "How much of the last frame is mixed into the next while things move, in percent.", .min = 10, .max = 90, .step = 5, .value = cfg.effects.motion_blur_amount },
            .{ .box = win_box, .key = "blur-strength", .title = "Blur strength", .desc = "How strongly the background behind see-through windows is blurred, 1 (light) to 4 (heavy). Stronger blur costs more.", .min = 1, .max = 4, .step = 1, .value = cfg.effects.blur_strength },
            .{ .box = nav_box, .key = "switch-speed", .title = "Desktop change speed", .desc = "How fast the screen changes when you switch desktops, in percent of the usual. Higher is faster.", .min = 25, .max = 300, .step = 5, .value = cfg.effects.switch_speed },
            .{ .box = scr_box, .key = "zoom-step", .title = "Magnifier step", .desc = "How much each press of the magnifier keys zooms, in percent.", .min = 10, .max = 100, .step = 5, .value = cfg.effects.zoom_step },
        };
        inline for (details) |d| {
            // Wobbly windows are only in the Wayland compositor.
            const is_wobble = comptime std.mem.startsWith(u8, d.key, "wobble");
            if (!(x11 and is_wobble)) {
                const field = gtk.SpinButton.newWithRange(d.min, d.max, d.step);
                field.setValue(@floatFromInt(d.value));
                field.as(gtk.Widget).setName(d.key);
                _ = gtk.SpinButton.signals.value_changed.connect(field, *SettingsWindow, &onEffectNumber, self, .{});
                addRowDesc(d.box, common.tr(d.title), common.tr(d.desc), field.as(gtk.Widget));
            }
        }
        const glow = gtk.Switch.new();
        glow.setActive(@intFromBool(cfg.effects.focus_glow));
        _ = gtk.Switch.signals.state_set.connect(glow, *SettingsWindow, &onEffectSwitch, self, .{});
        glow.as(gtk.Widget).setName("focus-glow");
        addRowDesc(win_box, common.tr("Focus glow"), common.tr("A soft glow around the window you are working in. Its colour is focus-glow-color in compositor.toml. Needs the GLES renderer."), glow.as(gtk.Widget));

        addRowDesc(win_box, common.tr("Trailing focus"), common.tr("Windows further back in the order you used them are more see-through, instead of one dimming for every window without focus."), trailfocus.as(gtk.Widget));

        const lens = gtk.Switch.new();
        lens.setActive(@intFromBool(cfg.effects.lens));
        _ = gtk.Switch.signals.state_set.connect(lens, *SettingsWindow, &onEffectSwitch, self, .{});
        lens.as(gtk.Widget).setName("lens");
        addRowDesc(scr_box, common.tr("Magnifier lens (Super+M)"), common.tr("A round lens that magnifies what is under the pointer. Super+M turns it on and off. Needs the GLES renderer."), lens.as(gtk.Widget));

        const water = gtk.Switch.new();
        water.setActive(@intFromBool(cfg.effects.water));
        _ = gtk.Switch.signals.state_set.connect(water, *SettingsWindow, &onEffectSwitch, self, .{});
        water.as(gtk.Widget).setName("water");
        addRowDesc(fun_box, common.tr("Water ripples"), common.tr("Ripples spread from the pointer as you move it. Needs the GLES renderer."), water.as(gtk.Widget));

        const fire = gtk.Switch.new();
        fire.setActive(@intFromBool(cfg.effects.fire));
        _ = gtk.Switch.signals.state_set.connect(fire, *SettingsWindow, &onEffectSwitch, self, .{});
        fire.as(gtk.Widget).setName("fire");
        if (!x11) addRowDesc(fun_box, common.tr("Fire (Super+Shift+F)"), common.tr("Flames follow the pointer; Super+Shift+F turns them on and off. Needs the GLES renderer."), fire.as(gtk.Widget));

        const paint = gtk.Switch.new();
        paint.setActive(@intFromBool(cfg.effects.paint));
        _ = gtk.Switch.signals.state_set.connect(paint, *SettingsWindow, &onEffectSwitch, self, .{});
        paint.as(gtk.Widget).setName("paint");
        if (!x11) addRowDesc(fun_box, common.tr("Draw on the screen (Super+Shift+P)"), common.tr("Super+Shift+P lets you draw on the screen with the pointer (Escape stops, Super+Shift+C wipes it). Needs the GLES renderer."), paint.as(gtk.Widget));

        const opacify = gtk.Switch.new();
        opacify.setActive(@intFromBool(cfg.effects.opacify));
        _ = gtk.Switch.signals.state_set.connect(opacify, *SettingsWindow, &onEffectSwitch, self, .{});
        opacify.as(gtk.Widget).setName("opacify");
        addRowDesc(win_box, common.tr("Opacify"), common.tr("Windows on top of the one you point at turn see-through, so you can see it without raising it."), opacify.as(gtk.Widget));

        const motion_blur = gtk.Switch.new();
        motion_blur.setActive(@intFromBool(cfg.effects.motion_blur));
        _ = gtk.Switch.signals.state_set.connect(motion_blur, *SettingsWindow, &onEffectSwitch, self, .{});
        motion_blur.as(gtk.Widget).setName("motion-blur");
        addRowDesc(anim_box, common.tr("Motion blur"), common.tr("A faint trail follows windows as they move (a drag, an animation, the cube). Needs the GLES renderer."), motion_blur.as(gtk.Widget));

        const gestures = gtk.Switch.new();
        gestures.setActive(@intFromBool(cfg.effects.gestures));
        _ = gtk.Switch.signals.state_set.connect(gestures, *SettingsWindow, &onEffectSwitch, self, .{});
        gestures.as(gtk.Widget).setName("gestures");
        addRowDesc(nav_box, common.tr("Mouse gestures"), common.tr("Hold Super and drag with the right button; the direction you draw runs an action (left and right change desktop, up maximizes, down shows the desktop). More in compositor.toml under [gestures]."), gestures.as(gtk.Widget));

        const shelf = gtk.Switch.new();
        shelf.setActive(@intFromBool(cfg.effects.shelf));
        _ = gtk.Switch.signals.state_set.connect(shelf, *SettingsWindow, &onEffectSwitch, self, .{});
        shelf.as(gtk.Widget).setName("shelf");
        if (!x11) addRowDesc(nav_box, common.tr("Shelf (Super+Shift+S)"), common.tr("Shrinks the window to a thumbnail at the bottom right; click the thumbnail to bring it back."), shelf.as(gtk.Widget));

        const groups = gtk.Switch.new();
        groups.setActive(@intFromBool(cfg.effects.groups));
        _ = gtk.Switch.signals.state_set.connect(groups, *SettingsWindow, &onEffectSwitch, self, .{});
        groups.as(gtk.Widget).setName("groups");
        addRowDesc(nav_box, common.tr("Tab groups (Super+G)"), common.tr("Super+G groups the window with the one below it into tabs (a strip of coloured tabs shows above it); Super+] and Super+[ switch tabs, Super+G again takes the window out."), groups.as(gtk.Widget));

        const dim = gtk.SpinButton.newWithRange(10, 100, 5);
        dim.setValue(@round(@as(f64, cfg.inactive_opacity) * 100));
        _ = gtk.SpinButton.signals.value_changed.connect(dim, *SettingsWindow, &onInactiveOpacity, self, .{});
        addRowDesc(win_box, common.tr("Opacity of windows without focus"), common.tr("Percent; 100 turns dimming off. Super+Ctrl+Up and Down change the opacity of one window."), dim.as(gtk.Widget));
        return page;
    }

    /// The switches of the Effects page; the widget's name is the key in [effects].
    fn onEffectSwitch(sw: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        const key = std.mem.span(sw.as(gtk.Widget).getName());
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", key, std.fmt.bufPrint(&buf, "{s} = {s}", .{ key, if (state != 0) "true" else "false" }) catch return 0);
        return 0;
    }

    fn onEffectNumber(field: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        const key = std.mem.span(field.as(gtk.Widget).getName());
        var buf: [64]u8 = undefined;
        self.setCompositorValue("effects", key, std.fmt.bufPrint(&buf, "{s} = {d}", .{ key, field.getValueAsInt() }) catch return);
    }

    fn onSwitcherPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const names = [_][]const u8{ "off", "strip", "ring", "coverflow" };
        const i = drop.getSelected();
        if (i >= names.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "switcher", std.fmt.bufPrint(&buf, "switcher = \"{s}\"", .{names[i]}) catch return);
    }

    fn onNightTime(entry: *gtk.Entry, self: *SettingsWindow) callconv(.c) void {
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        // Only a whole, valid time is written: HH:MM, hours 00 to 23, minutes 00 to 59.
        if (text.len != 5 or text[2] != ':') return;
        const h = std.fmt.parseInt(u8, text[0..2], 10) catch return;
        const m = std.fmt.parseInt(u8, text[3..5], 10) catch return;
        if (h > 23 or m > 59) return;
        const key = std.mem.span(entry.as(gtk.Widget).getName());
        var buf: [64]u8 = undefined;
        self.setCompositorValue("effects", key, std.fmt.bufPrint(&buf, "{s} = \"{s}\"", .{ key, text }) catch return);
    }

    const corner_keys = [_][]const u8{ "none", "scale", "expo", "show-desktop", "workspace-prev", "workspace-next", "next-window", "lens" };

    fn onCornerPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const i = drop.getSelected();
        if (i >= corner_keys.len) return;
        const key = std.mem.span(drop.as(gtk.Widget).getName());
        var buf: [96]u8 = undefined;
        self.setCompositorValue("corners", key, std.fmt.bufPrint(&buf, "{s} = \"{s}\"", .{ key, corner_keys[i] }) catch return);
    }

    const change_keys = [_][]const u8{ "none", "cube", "slide", "zoom", "cover", "fade", "flip" };

    fn onWorkspaceChangePicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const i = drop.getSelected();
        if (i >= change_keys.len) return;
        var buf: [64]u8 = undefined;
        self.setCompositorValue("effects", "workspace-switch", std.fmt.bufPrint(&buf, "workspace-switch = \"{s}\"", .{change_keys[i]}) catch return);
        // The old switch would bring the cube back under "Plain".
        self.setCompositorValue("effects", "cube", "cube = false");
    }

    const weather_keys = [_][]const u8{ "none", "snow", "rain", "leaves", "petals", "fireflies", "bubbles", "matrix" };

    fn onWeatherPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const i = drop.getSelected();
        if (i >= weather_keys.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "weather", std.fmt.bufPrint(&buf, "weather = \"{s}\"", .{weather_keys[i]}) catch return);
        // The old switch would bring snow back under "None".
        self.setCompositorValue("effects", "snow", "snow = false");
    }

    fn onWeatherAmount(button: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "weather-amount", std.fmt.bufPrint(&buf, "weather-amount = {d}", .{button.getValueAsInt()}) catch return);
    }

    fn onWeatherSpeed(button: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "weather-speed", std.fmt.bufPrint(&buf, "weather-speed = {d}", .{button.getValueAsInt()}) catch return);
    }

    const style_keys = [_][]const u8{ "zoom", "fade", "slide", "tv", "genie", "dream", "spin", "flip", "fall", "accordion", "random" };

    fn onOpenStylePicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const i = drop.getSelected();
        if (i >= style_keys.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "open-style", std.fmt.bufPrint(&buf, "open-style = \"{s}\"", .{style_keys[i]}) catch return);
    }

    fn onMinimizeStylePicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const i = drop.getSelected();
        if (i >= style_keys.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "minimize-style", std.fmt.bufPrint(&buf, "minimize-style = \"{s}\"", .{style_keys[i]}) catch return);
    }

    fn onCloseEffectPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const names = [_][]const u8{ "fade", "burn", "shatter", "random", "slide", "tv", "genie", "dream", "spin", "flip", "fall", "accordion" };
        const i = drop.getSelected();
        if (i >= names.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "close-effect", std.fmt.bufPrint(&buf, "close-effect = \"{s}\"", .{names[i]}) catch return);
    }

    fn onTrailPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const names = [_][]const u8{ "none", "sparkle", "comet", "rainbow" };
        const i = drop.getSelected();
        if (i >= names.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "pointer-trail", std.fmt.bufPrint(&buf, "pointer-trail = \"{s}\"", .{names[i]}) catch return);
    }

    fn onClickEffectPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const names = [_][]const u8{ "none", "burst", "stars" };
        const i = drop.getSelected();
        if (i >= names.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "click-effect", std.fmt.bufPrint(&buf, "click-effect = \"{s}\"", .{names[i]}) catch return);
    }

    fn onShake(_: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        self.setCompositorValue("input", "shake_to_find", if (state != 0) "shake_to_find = true" else "shake_to_find = false");
        return 0;
    }

    fn onFilterPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        const names = [_][]const u8{ "none", "negative", "grayscale", "sepia", "high-contrast", "protanopia", "deuteranopia", "tritanopia" };
        const i = drop.getSelected();
        if (i >= names.len) return;
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "filter", std.fmt.bufPrint(&buf, "filter = \"{s}\"", .{names[i]}) catch return);
    }

    fn onAnimationMs(button: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        var buf: [48]u8 = undefined;
        self.setCompositorValue("effects", "animation-ms", std.fmt.bufPrint(&buf, "animation-ms = {d}", .{button.getValueAsInt()}) catch return);
    }

    fn onInactiveOpacity(button: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        var buf: [48]u8 = undefined;
        self.setCompositorValue("windows", "inactive-opacity", std.fmt.bufPrint(&buf, "inactive-opacity = {d:.2}", .{button.getValue() / 100.0}) catch return);
    }

    fn onFocusPicked(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *SettingsWindow) callconv(.c) void {
        self.setCompositorValue("windows", "focus", if (drop.getSelected() == 1) "focus = \"follow\"" else "focus = \"click\"");
    }

    fn taskbarPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Taskbar"));
        addSection(page, common.tr("Layout"));
        addRowDesc(page, common.tr("Position on screen"), common.tr("Which edge of the screen the taskbar sits on"), self.choice(&self.panel, "panel", "position", &.{ "bottom", "top", "left", "right" }, "bottom").as(gtk.Widget));
        addRowDesc(page, common.tr("Automatically hide"), common.tr("Slide the taskbar out of the way; touch the edge to show it"), self.toggle(&self.panel, "panel", "autohide", false).as(gtk.Widget));
        addRowDesc(page, common.tr("Show taskbar on"), common.tr("Every screen, or only one of them"), self.screenPicker().as(gtk.Widget));
        addRowDesc(page, common.tr("Show on other screens"), common.tr("When the taskbar is on every screen: also put it on the second and later ones"), self.toggle(&self.panel, "panel", "other-monitors", true).as(gtk.Widget));
        addRow(page, common.tr("Size (pixels)"), self.spin(&self.panel, "panel", "height", 24, 120, 40).as(gtk.Widget));
        addSection(page, common.tr("Start button"));
        const start_icon = self.textEntry(&self.panel, "panel", "start-icon", "");
        const browse = gtk.Button.newWithLabel(common.tr("Browse…"));
        _ = gtk.Button.signals.clicked.connect(browse, *gtk.Entry, &onBrowseStartIcon, start_icon, .{});
        const start_row = gtk.Box.new(.horizontal, 6);
        start_row.append(start_icon.as(gtk.Widget));
        start_row.append(browse.as(gtk.Widget));
        addRowDesc(page, common.tr("Start button icon"), common.tr("A picture file or the name of a theme icon. Empty shows the grid icon"), start_row.as(gtk.Widget));
        addRowDesc(page, common.tr("Show the word Start"), common.tr("Turn off to show only the icon, in place of the button"), self.toggle(&self.panel, "panel", "start-label", true).as(gtk.Widget));
        addSection(page, common.tr("Quick settings"));
        hwpages.QuickRows.add(self, page);
        addSection(page, common.tr("Desktop"));
        {
            var current: f64 = 4;
            if (self.ownSession()) {
                const cfg = self.compositorConfig();
                defer shared.config.free(self.allocator, cfg);
                current = @floatFromInt(cfg.workspaces);
            } else {
                const rc = self.readLabwcFile("rc.xml") catch null;
                defer if (rc) |c| self.allocator.free(c);
                if (rc) |c| if (std.mem.indexOf(u8, c, "<desktops>") != null) {
                    current = xmlValueFloat(c, "number") orelse 4;
                };
            }
            const spin_button = gtk.SpinButton.newWithRange(1, 9, 1);
            spin_button.setValue(current);
            _ = gtk.SpinButton.signals.value_changed.connect(spin_button, *SettingsWindow, &onDesktopsChanged, self, .{});
            addRowDesc(page, common.tr("Virtual desktops"), common.tr("How many desktops to switch between. Ctrl+Alt+Left/Right switches; add Shift to take the window along"), spin_button.as(gtk.Widget));
        }
        addRowDesc(page, common.tr("Show desktop icons"), common.tr("Needs the panel to be restarted to take effect"), self.toggle(&self.panel, "desktop", "icons", true).as(gtk.Widget));
        addRowDesc(page, common.tr("Align desktop icons to grid"), common.tr("Off lets icons rest anywhere you drop them"), self.toggle(&self.panel, "desktop", "snap-to-grid", true).as(gtk.Widget));
        addSection(page, common.tr("Window buttons"));
        addRowDesc(page, common.tr("Combine windows of the same app"), common.tr("Group an app's windows into one button"), self.toggle(&self.panel, "panel", "group-windows", true).as(gtk.Widget));
        addRowDesc(page, common.tr("Show window titles (off for icons only)"), common.tr("Turn off for a compact, icons-only taskbar"), self.toggle(&self.panel, "panel", "show-labels", false).as(gtk.Widget));
        addSection(page, common.tr("Notification area"));
        addRowDesc(page, common.tr("Show battery percentage in the bar"), common.tr("Writes the charge level beside the battery icon. Laptops only."), self.toggle(&self.panel, "panel", "battery-percent", false).as(gtk.Widget));
        addRowDesc(page, common.tr("Notify when the network connects or disconnects"), common.tr("A popup when the computer gets on a network or loses its connection."), self.toggle(&self.panel, "panel", "network-notifications", true).as(gtk.Widget));

        addSection(page, common.tr("Notifications"));
        addRowDesc(page, common.tr("Do Not Disturb"), common.tr("No popups; everything still goes to the notification history (open it from the quick settings)."), self.toggle(&self.panel, "notifications", "dnd", false).as(gtk.Widget));
        addRowDesc(page, common.tr("Urgent notifications break through"), common.tr("Critical notifications still pop up while Do Not Disturb is on."), self.toggle(&self.panel, "notifications", "critical-through-dnd", true).as(gtk.Widget));
        addRowDesc(page, common.tr("Popup position"), common.tr("Applies when the popups on the screen are gone."), self.labelledChoice(&self.panel, "notifications", "position", &.{ "top-right", "top-left", "bottom-right", "bottom-left" }, &.{ common.tr("Top right"), common.tr("Top left"), common.tr("Bottom right"), common.tr("Bottom left") }, "top-right").as(gtk.Widget));
        addRowDesc(page, common.tr("Seconds a popup stays"), common.tr("0 keeps it until it is dismissed. A program that asks for its own time gets it."), self.spin(&self.panel, "notifications", "timeout", 0, 600, 6).as(gtk.Widget));
        const muted = gtk.Entry.new();
        muted.as(gtk.Widget).setHexpand(1);
        muted.as(gtk.Widget).setSizeRequest(260, -1);
        muted.setPlaceholderText(common.tr("program names, separated by commas"));
        if (self.panel.getStringList(self.allocator, "notifications", "muted") catch null) |list| {
            defer common.config.freeStringList(self.allocator, list);
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(self.allocator);
            for (list, 0..) |name, i| {
                if (i > 0) joined.appendSlice(self.allocator, ", ") catch {};
                joined.appendSlice(self.allocator, name) catch {};
            }
            if (self.allocator.dupeSentinel(u8, joined.items, 0)) |z| {
                defer self.allocator.free(z);
                muted.as(gtk.Editable).setText(z);
            } else |_| {}
        }
        _ = gtk.Entry.signals.activate.connect(muted, *SettingsWindow, &onMutedApps, self, .{});
        addRowDesc(page, common.tr("Muted programs"), common.tr("Their popups never show; they are still in the history. Press Enter to save. The name is the one the program sends (dkde-notify -a NAME)."), muted.as(gtk.Widget));
        return page;
    }

    // ---- start menu ------------------------------------------------------

    fn loadApps(self: *SettingsWindow) void {
        const all = gio.AppInfo.getAll();
        defer all.free();
        var node: ?*glib.List = all;
        while (node) |n| : (node = n.f_next) {
            const info: *gio.AppInfo = @ptrCast(@alignCast(n.f_data orelse continue));
            if (info.shouldShow() == 0) continue;
            self.apps.append(self.allocator, @ptrCast(info.as(gobject.Object).ref())) catch return;
        }
        std.mem.sort(*gio.AppInfo, self.apps.items, {}, struct {
            fn less(_: void, a: *gio.AppInfo, b: *gio.AppInfo) bool {
                return std.ascii.lessThanIgnoreCase(std.mem.span(a.getDisplayName()), std.mem.span(b.getDisplayName()));
            }
        }.less);
    }

    fn startMenuPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Start menu"));

        const heading = gtk.Label.new(common.tr("Pinned apps"));
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        page.append(heading.as(gtk.Widget));

        // The page is built again on Revert: from the settings, not on top of
        // what the last build left.
        common.state.freeList(self.allocator, &self.pinned);
        self.pinned = .empty;
        const configured = self.panel.getStringList(self.allocator, "menu", "pinned") catch null;
        if (configured) |list| {
            defer common.config.freeStringList(self.allocator, list);
            for (list) |id| self.pinned.append(self.allocator, self.allocator.dupe(u8, id) catch continue) catch {};
        } else {
            for ([_][]const u8{ "dkde-files.desktop", "dkde-term.desktop", "dkde-settings.desktop" }) |id|
                self.pinned.append(self.allocator, self.allocator.dupe(u8, id) catch continue) catch {};
        }
        const list_box = gtk.Box.new(.vertical, 4);
        self.pinned_box = list_box;
        page.append(list_box.as(gtk.Widget));
        self.rebuildPinned();

        const picker = self.appPicker(null);
        const add = gtk.Button.newWithLabel(common.tr("Pin"));
        _ = gtk.Button.signals.clicked.connect(add, *DropDownCtx, &onPin, self.dropdownCtx(picker), .{});
        const add_row = gtk.Box.new(.horizontal, 6);
        add_row.append(picker.as(gtk.Widget));
        add_row.append(add.as(gtk.Widget));
        page.append(add_row.as(gtk.Widget));

        addRowDesc(page, common.tr("Recent apps shown"), common.tr("How many recently used apps the Start menu lists"), self.spin(&self.panel, "menu", "recent-count", 0, 15, 5).as(gtk.Widget));
        // Empty means the command that fits, which the box shows in grey.
        const a = self.allocator;
        const commands = [_]struct { label: [:0]const u8, key: [:0]const u8, fits: []const u8 }{
            .{ .label = common.tr("Shut Down command"), .key = "shutdown-command", .fits = common.power.detectPoweroff(common.power.system_probe) orelse "" },
            .{ .label = common.tr("Restart command"), .key = "restart-command", .fits = common.power.detectReboot(common.power.system_probe) orelse "" },
            .{ .label = common.tr("Log Off command"), .key = "logoff-command", .fits = common.session.defaultLogoff(common.session.kind()) },
        };
        for (commands) |c| {
            const mine = common.power.chosen(a, &self.panel, c.key);
            defer if (mine) |m| a.free(m);
            const entry = if (mine != null) self.textEntry(&self.panel, "menu", c.key, "") else self.textEntryShowing(&self.panel, "menu", c.key, "");
            var buf: [128]u8 = undefined;
            entry.setPlaceholderText(std.fmt.bufPrintSentinel(&buf, "{s}", .{c.fits}, 0) catch "");
            addRow(page, c.label, entry.as(gtk.Widget));
        }
        return page;
    }

    const DropDownCtx = struct { window: *SettingsWindow, dropdown: *gtk.DropDown };

    fn dropdownCtx(self: *SettingsWindow, dropdown: *gtk.DropDown) *DropDownCtx {
        const ctx = self.allocator.create(DropDownCtx) catch @panic("OOM");
        ctx.* = .{ .window = self, .dropdown = dropdown };
        // Freed with the dropdown.
        _ = gtk.Widget.signals.destroy.connect(dropdown, *DropDownCtx, &onDropDownDestroy, ctx, .{});
        return ctx;
    }

    fn onDropDownDestroy(_: *gtk.DropDown, ctx: *DropDownCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    /// Whether the picker for `category` lists `app`.
    fn listedIn(_: *SettingsWindow, app: *gio.AppInfo, category: ?[]const u8) bool {
        const cat = category orelse return true;
        const desktop: *giounix.DesktopAppInfo = @ptrCast(app);
        const categories = desktop.getCategories() orelse return false;
        return std.mem.indexOf(u8, std.mem.span(categories), cat) != null;
    }

    /// A dropdown of installed apps; when `filter_category` is set, only apps
    /// listing it in their Categories.
    fn appPicker(self: *SettingsWindow, filter_category: ?[]const u8) *gtk.DropDown {
        const names = gtk.StringList.new(null);
        for (self.apps.items) |app| {
            if (filter_category) |cat| {
                const desktop: *giounix.DesktopAppInfo = @ptrCast(app);
                const categories = desktop.getCategories() orelse continue;
                if (std.mem.indexOf(u8, std.mem.span(categories), cat) == null) continue;
            }
            // Two apps with one name (two "Files") cannot be told apart: each says which it is.
            const shown = std.mem.span(app.getDisplayName());
            var twin = false;
            for (self.apps.items) |other| {
                if (other == app or !self.listedIn(other, filter_category)) continue;
                if (std.mem.eql(u8, std.mem.span(other.getDisplayName()), shown)) twin = true;
            }
            if (!twin) {
                names.append(app.getDisplayName());
                continue;
            }
            var buf: [256]u8 = undefined;
            const id = std.mem.span(app.getId() orelse "");
            const bare = if (std.mem.endsWith(u8, id, ".desktop")) id[0 .. id.len - 8] else id;
            names.append(std.fmt.bufPrintSentinel(&buf, "{s} ({s})", .{ shown, bare }, 0) catch app.getDisplayName());
        }
        return gtk.DropDown.new(names.as(gio.ListModel), null);
    }

    /// The app behind position `index` of a (possibly filtered) picker.
    fn appAt(self: *SettingsWindow, filter_category: ?[]const u8, index: usize) ?*gio.AppInfo {
        var seen: usize = 0;
        for (self.apps.items) |app| {
            if (filter_category) |cat| {
                const desktop: *giounix.DesktopAppInfo = @ptrCast(app);
                const categories = desktop.getCategories() orelse continue;
                if (std.mem.indexOf(u8, std.mem.span(categories), cat) == null) continue;
            }
            if (seen == index) return app;
            seen += 1;
        }
        return null;
    }

    fn onPin(_: *gtk.Button, ctx: *DropDownCtx) callconv(.c) void {
        const self = ctx.window;
        const app = self.appAt(null, ctx.dropdown.getSelected()) orelse return;
        const id = std.mem.span(app.getId() orelse return);
        for (self.pinned.items) |p| if (std.mem.eql(u8, p, id)) return;
        self.pinned.append(self.allocator, self.allocator.dupe(u8, id) catch return) catch return;
        self.savePinned();
        self.rebuildPinned();
    }

    fn savePinned(self: *SettingsWindow) void {
        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(self.allocator);
        for (self.pinned.items) |id| ids.append(self.allocator, id) catch return;
        self.panel.setStringList("menu", "pinned", ids.items) catch |err|
            log.warn("cannot save pinned apps: {s}", .{@errorName(err)});
    }

    fn rebuildPinned(self: *SettingsWindow) void {
        const box = self.pinned_box orelse return;
        common.widgets.clear(box);
        for (self.pinned.items, 0..) |id, i| {
            const row = gtk.Box.new(.horizontal, 6);
            var name_buf: [256]u8 = undefined;
            const idz = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{id}, 0) catch continue;
            const info = giounix.DesktopAppInfo.new(idz);
            const label = gtk.Label.new(if (info) |app| app.as(gio.AppInfo).getDisplayName() else idz.ptr);
            if (info) |app| app.as(gobject.Object).unref();
            label.setXalign(0);
            label.as(gtk.Widget).setHexpand(1);
            row.append(label.as(gtk.Widget));
            for ([_]struct { [:0]const u8, [:0]const u8 }{ .{ "go-up-symbolic", "up" }, .{ "go-down-symbolic", "down" }, .{ "list-remove-symbolic", "remove" } }) |b| {
                const button = gtk.Button.newFromIconName(b[0]);
                const ctx = self.allocator.create(PinCtx) catch continue;
                ctx.* = .{ .window = self, .index = i, .action = b[1] };
                _ = gtk.Button.signals.clicked.connect(button, *PinCtx, &onPinAction, ctx, .{});
                _ = gtk.Widget.signals.destroy.connect(button, *PinCtx, &onPinDestroy, ctx, .{});
                row.append(button.as(gtk.Widget));
            }
            box.append(row.as(gtk.Widget));
        }
    }

    const PinCtx = struct { window: *SettingsWindow, index: usize, action: []const u8 };

    fn onPinDestroy(_: *gtk.Button, ctx: *PinCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    fn onPinAction(_: *gtk.Button, ctx: *PinCtx) callconv(.c) void {
        const self = ctx.window;
        const list = &self.pinned;
        const i = ctx.index;
        if (std.mem.eql(u8, ctx.action, "remove")) {
            self.allocator.free(list.orderedRemove(i));
        } else if (std.mem.eql(u8, ctx.action, "up") and i > 0) {
            std.mem.swap([]u8, &list.items[i], &list.items[i - 1]);
        } else if (std.mem.eql(u8, ctx.action, "down") and i + 1 < list.items.len) {
            std.mem.swap([]u8, &list.items[i], &list.items[i + 1]);
        } else return;
        self.savePinned();
        // The button that fired is about to be destroyed; rebuild when idle.
        _ = glib.idleAdd(rebuildPinnedIdle, self);
    }

    fn rebuildPinnedIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *SettingsWindow = @ptrCast(@alignCast(data.?));
        self.rebuildPinned();
        return 0;
    }

    // ---- terminal --------------------------------------------------------

    /// term.toml holds `[terminal] default-profile` and one `[profile:<name>]`
    /// group per profile with `command`, `directory`, `font`, `color-scheme`
    /// and `cursor-style`.
    fn terminalPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Terminal"));

        const default_entry = self.textEntry(&self.term, "terminal", "default-profile", "dksh");
        addRow(page, common.tr("Default profile"), default_entry.as(gtk.Widget));
        addRow(page, common.tr("Scrollback (lines)"), self.spin(&self.term, "terminal", "scrollback-lines", 0, 1000000, 10000).as(gtk.Widget));
        addRowDesc(page, common.tr("Reopen last tabs"), common.tr("Start with the tabs, splits and folders of the last session. Each pane starts a new shell; its text is not kept"), self.toggle(&self.term, "terminal", "restore-session", false).as(gtk.Widget));
        addRowDesc(page, common.tr("Alt menu shortcuts"), common.tr("Alt+F, Alt+E, Alt+V, Alt+P and Alt+T open the terminal's menus. Off by default so these keys reach the program (vim, readline, emacs). Applies to new windows"), self.toggle(&self.term, "terminal", "menu-mnemonics", false).as(gtk.Widget));

        const keys = gtk.Button.newWithLabel(common.tr("Terminal shortcuts\u{2026}"));
        keys.as(gtk.Widget).setHalign(.start);
        _ = gtk.Button.signals.clicked.connect(keys, *SettingsWindow, &onTermKeysClicked, self, .{});
        addRowDesc(page, common.tr("Keyboard shortcuts"), common.tr("Change or switch off the keys the terminal catches, to keep them for your programs"), keys.as(gtk.Widget));

        const heading = gtk.Label.new(common.tr("Profiles"));
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        page.append(heading.as(gtk.Widget));

        const box = gtk.Box.new(.vertical, 8);
        self.profile_box = box;
        page.append(box.as(gtk.Widget));
        self.rebuildProfiles();

        const new_name = gtk.Entry.new();
        new_name.setPlaceholderText(common.tr("New profile name"));
        const add = gtk.Button.newWithLabel(common.tr("Add profile"));
        const ctx = self.allocator.create(NewProfileCtx) catch @panic("OOM");
        ctx.* = .{ .window = self, .entry = new_name };
        _ = gtk.Button.signals.clicked.connect(add, *NewProfileCtx, &onAddProfile, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(add, *NewProfileCtx, &onNewProfileDestroy, ctx, .{});
        const add_row = gtk.Box.new(.horizontal, 6);
        add_row.append(new_name.as(gtk.Widget));
        add_row.append(add.as(gtk.Widget));
        page.append(add_row.as(gtk.Widget));
        return page;
    }

    fn onTermKeysClicked(_: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        self.showPage("termkeys");
    }

    const NewProfileCtx = struct { window: *SettingsWindow, entry: *gtk.Entry };

    fn onNewProfileDestroy(_: *gtk.Button, ctx: *NewProfileCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    fn onAddProfile(_: *gtk.Button, ctx: *NewProfileCtx) callconv(.c) void {
        const self = ctx.window;
        const name = std.mem.span(ctx.entry.as(gtk.Editable).getText());
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "[]\n") != null) return;
        const names = self.term.groupsWithPrefix(self.allocator, "profile:") catch return;
        defer common.config.freeStringList(self.allocator, names);
        for (names) |existing| if (std.mem.eql(u8, existing, name)) {
            // Starting it again would clear its command: show the name as refused.
            ctx.entry.as(gtk.Widget).addCssClass("error");
            return;
        };
        ctx.entry.as(gtk.Widget).removeCssClass("error");
        // Only the built-in "dksh" ran until now: keep it as a saved profile beside the new one.
        if (names.len == 0 and !std.mem.eql(u8, name, "dksh")) self.term.setString("profile:dksh", "command", "") catch return;
        const group = std.fmt.allocPrintSentinel(self.allocator, "profile:{s}", .{name}, 0) catch return;
        defer self.allocator.free(group);
        // A profile exists once it has a key; start it with the login shell.
        self.term.setString(group, "command", "") catch return;
        ctx.entry.as(gtk.Editable).setText("");
        self.rebuildProfiles();
    }

    fn rebuildProfiles(self: *SettingsWindow) void {
        const box = self.profile_box orelse return;
        common.widgets.clear(box);
        for (self.term_previews.items) |p| p.destroy();
        self.term_previews.clearRetainingCapacity();
        const names = self.term.groupsWithPrefix(self.allocator, "profile:") catch return;
        defer common.config.freeStringList(self.allocator, names);

        // With no saved profile the terminal still runs one, "dksh"; show it so it can be edited (the first change saves it).
        const builtin = names.len == 0;
        for (0..if (builtin) 1 else names.len) |index| {
            const name: []const u8 = if (builtin) "dksh" else names[index];
            const frame = gtk.Frame.new(null);
            const inner = gtk.Box.new(.vertical, 6);
            common.widgets.margins(inner.as(gtk.Widget), 8);
            frame.setChild(inner.as(gtk.Widget));

            const title = std.fmt.allocPrintSentinel(self.allocator, "{s}", .{name}, 0) catch continue;
            defer self.allocator.free(title);
            const heading = gtk.Label.new(title);
            heading.setXalign(0);
            heading.as(gtk.Widget).addCssClass("heading");
            inner.append(heading.as(gtk.Widget));

            // Group names must outlive the bindings: keep them with the window.
            const group = std.fmt.allocPrintSentinel(self.allocator, "profile:{s}", .{name}, 0) catch continue;
            self.strings.append(self.allocator, group) catch continue;

            const sub = struct {
                fn section(target: *gtk.Box, text: [:0]const u8) void {
                    const l = gtk.Label.new(text);
                    l.setXalign(0);
                    l.as(gtk.Widget).addCssClass("dim-label");
                    l.as(gtk.Widget).setMarginTop(6);
                    target.append(l.as(gtk.Widget));
                }
            };
            sub.section(inner, common.tr("Start"));
            addRowDesc(inner, common.tr("Command"), common.tr("Program and arguments, for example ssh myserver. Empty runs your login shell"), self.textEntry(&self.term, group, "command", "").as(gtk.Widget));
            addRowDesc(inner, common.tr("Starting directory"), common.tr("Empty starts in your home folder"), self.textEntry(&self.term, group, "directory", "").as(gtk.Widget));
            addRowDesc(inner, common.tr("Environment"), common.tr("Extra variables for the program: NAME=value;OTHER=value"), self.textEntry(&self.term, group, "environment", "").as(gtk.Widget));
            addRowDesc(inner, common.tr("When the program ends"), common.tr("Keep the tab open to read what it printed"), self.choice(&self.term, group, "close-on-exit", &.{ "always", "success", "never" }, "always").as(gtk.Widget));

            sub.section(inner, common.tr("Window"));
            addRowDesc(inner, common.tr("Columns"), common.tr("Width of a new window in characters; 0 uses the default size"), self.spin(&self.term, group, "columns", 0, 500, 0).as(gtk.Widget));
            addRowDesc(inner, common.tr("Rows"), common.tr("Height of a new window in lines; 0 uses the default size"), self.spin(&self.term, group, "rows", 0, 300, 0).as(gtk.Widget));
            addRow(inner, common.tr("Open as"), self.choice(&self.term, group, "startup", &.{ "windowed", "maximized", "fullscreen" }, "windowed").as(gtk.Widget));

            sub.section(inner, common.tr("Tab"));
            addRowDesc(inner, common.tr("Title"), common.tr("Fixed tab title; empty follows the program"), self.textEntry(&self.term, group, "title", "").as(gtk.Widget));
            addRowDesc(inner, common.tr("Icon"), common.tr("An icon name such as utilities-terminal, or an image path"), self.textEntry(&self.term, group, "icon", "").as(gtk.Widget));
            addRowDesc(inner, common.tr("Tab colour"), "A colour such as #e74856 or orange", self.textEntry(&self.term, group, "tab-color", "").as(gtk.Widget));

            sub.section(inner, common.tr("Appearance"));
            const preview = termpreview.TermPreview.create(&self.term, group);
            self.term_previews.append(self.allocator, preview) catch preview.destroy();
            inner.append(preview.widget());
            addRow(inner, common.tr("Font"), self.fontRow(&self.term, group, "font", "Monospace 11", true));
            addRow(inner, common.tr("Colour scheme"), self.schemeChoice(group).as(gtk.Widget));
            inner.append(self.customColours(group));
            addRow(inner, common.tr("Cursor"), self.choice(&self.term, group, "cursor-style", &.{ "block", "bar", "underline" }, "block").as(gtk.Widget));
            addRow(inner, common.tr("Background opacity (%)"), self.spin(&self.term, group, "opacity", 20, 100, 100).as(gtk.Widget));
            addRowDesc(inner, common.tr("Background picture"), common.tr("The path of a picture (PNG, JPEG and others) shown behind the text; empty for none"), self.textEntry(&self.term, group, "background-image", "").as(gtk.Widget));
            addRow(inner, common.tr("Picture fit"), self.choice(&self.term, group, "background-image-fit", &.{ "cover", "contain", "stretch", "center", "tile" }, "cover").as(gtk.Widget));
            addRowDesc(inner, common.tr("Picture strength (%)"), common.tr("How strongly the picture shows through the background colour; lower is easier to read"), self.spin(&self.term, group, "background-image-opacity", 0, 100, 40).as(gtk.Widget));
            addRow(inner, common.tr("Padding (pixels)"), self.spin(&self.term, group, "padding", 0, 40, 4).as(gtk.Widget));

            sub.section(inner, common.tr("Behaviour"));
            addRowDesc(inner, common.tr("Copy on select"), common.tr("Selecting text also copies it to the clipboard"), self.toggle(&self.term, group, "copy-on-select", false).as(gtk.Widget));
            addRow(inner, common.tr("Allow programs to set the clipboard"), self.toggle(&self.term, group, "osc52", true).as(gtk.Widget));
            addRow(inner, common.tr("Tell me when they do"), self.toggle(&self.term, group, "osc52-notice", true).as(gtk.Widget));
            addRowDesc(inner, common.tr("Show pictures"), common.tr("Kitty, sixel and iTerm2 pictures from programs in the terminal"), self.toggle(&self.term, group, "images", true).as(gtk.Widget));

            if (!builtin) {
                const remove = gtk.Button.newWithLabel(common.tr("Remove profile"));
                const ctx = self.allocator.create(RemoveProfileCtx) catch continue;
                ctx.* = .{ .window = self, .group = group };
                _ = gtk.Button.signals.clicked.connect(remove, *RemoveProfileCtx, &onRemoveProfile, ctx, .{});
                _ = gtk.Widget.signals.destroy.connect(remove, *RemoveProfileCtx, &onRemoveProfileDestroy, ctx, .{});
                remove.as(gtk.Widget).setHalign(.end);
                inner.append(remove.as(gtk.Widget));
            }
            box.append(frame.as(gtk.Widget));
        }
    }

    /// One colour button for a profile's `color-*` key; it shows the scheme's colour until the user picks one.
    fn colourButton(self: *SettingsWindow, group: [:0]const u8, index: usize) *gtk.ColorDialogButton {
        const key = termschemes.override_keys[index];
        const button = gtk.ColorDialogButton.new(gtk.ColorDialog.new());
        const name = self.term.getString(self.allocator, group, "color-scheme", termschemes.default_scheme) catch null;
        defer if (name) |n| self.allocator.free(n);
        var shown = termschemes.schemeWithFiles(self.allocator, common.fsio.io(), name orelse termschemes.default_scheme);
        const saved = self.term.getString(self.allocator, group, key, "") catch null;
        defer if (saved) |v| self.allocator.free(v);
        if (saved) |v| termschemes.applyOverride(&shown, index, v);
        const c: u24 = switch (index) {
            0 => shown.background,
            1 => shown.foreground,
            else => shown.ansi[index - 2],
        };
        var rgba: gdk.RGBA = .{ .f_red = @as(f32, @floatFromInt(c >> 16 & 255)) / 255.0, .f_green = @as(f32, @floatFromInt(c >> 8 & 255)) / 255.0, .f_blue = @as(f32, @floatFromInt(c & 255)) / 255.0, .f_alpha = 1.0 };
        button.setRgba(&rgba);
        _ = gobject.Object.signals.notify.connect(button, *Binding, &onTermColour, self.bind(&self.term, group, key), .{ .detail = "rgba" });
        return button;
    }

    /// GTK writes "rgb(r,g,b)"; the profile file keeps "#rrggbb", which is easier to read and edit.
    fn onTermColour(button: *gtk.ColorDialogButton, _: *gobject.ParamSpec, b: *Binding) callconv(.c) void {
        const rgba = button.getRgba();
        var buf: [8]u8 = undefined;
        const r: u8 = @intFromFloat(std.math.clamp(rgba.f_red, 0, 1) * 255 + 0.5);
        const g: u8 = @intFromFloat(std.math.clamp(rgba.f_green, 0, 1) * 255 + 0.5);
        const bl: u8 = @intFromFloat(std.math.clamp(rgba.f_blue, 0, 1) * 255 + 0.5);
        const text = std.fmt.bufPrintSentinel(&buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, bl }, 0) catch return;
        b.config.setString(b.group, b.key, text) catch {};
    }

    const ResetColoursCtx = struct { window: *SettingsWindow, group: [:0]const u8 };

    fn onResetColours(_: *gtk.Button, ctx: *ResetColoursCtx) callconv(.c) void {
        for (termschemes.override_keys) |key| ctx.window.term.removeKey(ctx.group, key) catch {};
        _ = glib.idleAdd(rebuildProfilesIdle, ctx.window);
    }

    fn onResetColoursDestroy(_: *gtk.Button, ctx: *ResetColoursCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    /// "Custom colours": background, text and the 16 ANSI colours, over the chosen scheme.
    fn customColours(self: *SettingsWindow, group: [:0]const u8) *gtk.Widget {
        const expander = gtk.Expander.new(common.tr("Custom colours"));
        const box = gtk.Box.new(.vertical, 6);
        box.as(gtk.Widget).setMarginTop(6);
        const note = gtk.Label.new(common.tr("Change single colours of the scheme above. Red, green and the rest are the ANSI colours programs ask for; the second row is their bright form."));
        note.setXalign(0);
        note.setWrap(1);
        note.as(gtk.Widget).addCssClass("dim-label");
        box.append(note.as(gtk.Widget));
        addRow(box, common.tr("Background"), self.colourButton(group, 0).as(gtk.Widget));
        addRow(box, common.tr("Text"), self.colourButton(group, 1).as(gtk.Widget));
        const labels = [_][:0]const u8{ "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White" };
        inline for (.{ 0, 8 }) |first| {
            const row = gtk.Box.new(.horizontal, 4);
            for (0..8) |i| {
                const b = self.colourButton(group, 2 + first + i);
                b.as(gtk.Widget).setTooltipText(labels[i]);
                row.append(b.as(gtk.Widget));
            }
            box.append(row.as(gtk.Widget));
        }
        const reset = gtk.Button.newWithLabel(common.tr("Back to the scheme\u{2019}s colours"));
        if (self.allocator.create(ResetColoursCtx)) |ctx| {
            ctx.* = .{ .window = self, .group = group };
            _ = gtk.Button.signals.clicked.connect(reset, *ResetColoursCtx, &onResetColours, ctx, .{});
            _ = gtk.Widget.signals.destroy.connect(reset, *ResetColoursCtx, &onResetColoursDestroy, ctx, .{});
        } else |_| {}
        reset.as(gtk.Widget).setHalign(.start);
        box.append(reset.as(gtk.Widget));

        // Save what is shown as a scheme file of its own.
        const save_row = gtk.Box.new(.horizontal, 6);
        const name_entry = gtk.Entry.new();
        name_entry.setPlaceholderText(common.tr("Name for a new scheme"));
        name_entry.as(gtk.Widget).setHexpand(1);
        name_entry.setMaxLength(48);
        const save = gtk.Button.newWithLabel(common.tr("Save as scheme"));
        save.as(gtk.Widget).setTooltipText(common.tr("Writes these colours to a file in ~/.config/dkterm/schemes and chooses it for this profile"));
        if (self.allocator.create(SaveSchemeCtx)) |ctx| {
            ctx.* = .{ .window = self, .group = group, .entry = name_entry };
            _ = gtk.Button.signals.clicked.connect(save, *SaveSchemeCtx, &onSaveScheme, ctx, .{});
            _ = gtk.Widget.signals.destroy.connect(save, *SaveSchemeCtx, &onSaveSchemeDestroy, ctx, .{});
        } else |_| {}
        save_row.append(name_entry.as(gtk.Widget));
        save_row.append(save.as(gtk.Widget));
        box.append(save_row.as(gtk.Widget));
        expander.setChild(box.as(gtk.Widget));
        return expander.as(gtk.Widget);
    }

    /// The colour-scheme drop-down: the built-in names, then the scheme files of the user and the system.
    fn schemeChoice(self: *SettingsWindow, group: [:0]const u8) *gtk.DropDown {
        const listed = termschemes.allNames(self.allocator, common.fsio.io()) catch null;
        defer if (listed) |l| {
            for (l) |n| self.allocator.free(n);
            self.allocator.free(l);
        };
        const count = if (listed) |l| l.len else termschemes.names.len;
        const terminated = self.allocator.alloc(?[*:0]const u8, count + 1) catch @panic("OOM");
        defer self.allocator.free(terminated);
        for (0..count) |i| terminated[i] = if (listed) |l| l[i].ptr else termschemes.names[i].ptr;
        terminated[count] = null;
        const dropdown = gtk.DropDown.newFromStrings(@ptrCast(terminated.ptr));

        const current = self.term.getString(self.allocator, group, "color-scheme", termschemes.default_scheme) catch null;
        defer if (current) |c| self.allocator.free(c);
        for (0..count) |i| {
            const n: []const u8 = std.mem.span(terminated[i].?);
            if (std.ascii.eqlIgnoreCase(current orelse termschemes.default_scheme, n)) dropdown.setSelected(@intCast(i));
        }
        _ = gobject.Object.signals.notify.connect(dropdown, *Binding, &onSchemePicked, self.bind(&self.term, group, "color-scheme"), .{ .detail = "selected" });
        return dropdown;
    }

    fn onSchemePicked(dropdown: *gtk.DropDown, _: *gobject.ParamSpec, b: *Binding) callconv(.c) void {
        const item = dropdown.getSelectedItem() orelse return;
        const text: *gtk.StringObject = @ptrCast(@alignCast(item));
        b.config.setString(b.group, b.key, std.mem.span(text.getString())) catch {};
    }

    const SaveSchemeCtx = struct { window: *SettingsWindow, group: [:0]const u8, entry: *gtk.Entry };

    fn onSaveSchemeDestroy(_: *gtk.Button, ctx: *SaveSchemeCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    /// A scheme file waiting to be written (it may ask first, when the file exists).
    const SaveJob = struct { window: *SettingsWindow, group: [:0]u8, name: [:0]u8, dir: []u8, path: [:0]u8, text: []u8 };

    fn freeSaveJob(job: *SaveJob) void {
        const a = std.heap.c_allocator;
        a.free(job.group);
        a.free(job.name);
        a.free(job.dir);
        a.free(job.path);
        a.free(job.text);
        a.destroy(job);
    }

    fn onSaveScheme(button: *gtk.Button, ctx: *SaveSchemeCtx) callconv(.c) void {
        const self = ctx.window;
        const parent = self.window.as(gtk.Window);
        const raw = std.mem.trim(u8, std.mem.span(ctx.entry.as(gtk.Editable).getText()), " ");
        if (!termschemes.validFileName(raw)) {
            common.dialogs.showError(parent, common.tr("That name cannot be used"), common.tr("Use letters, digits, - and _ (up to 48), for example my-scheme."));
            return;
        }
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = termschemes.userDir(&dir_buf) orelse {
            common.dialogs.showError(parent, common.tr("Cannot find your configuration folder"), common.tr("HOME is not set."));
            return;
        };
        // What the profile shows now: the chosen scheme with the custom colours over it.
        const chosen = self.term.getString(self.allocator, ctx.group, "color-scheme", termschemes.default_scheme) catch null;
        defer if (chosen) |c| self.allocator.free(c);
        var shown = termschemes.schemeWithFiles(self.allocator, common.fsio.io(), chosen orelse termschemes.default_scheme);
        for (termschemes.override_keys, 0..) |key, i| {
            const v = self.term.getString(self.allocator, ctx.group, key, "") catch continue;
            defer self.allocator.free(v);
            if (v.len > 0) termschemes.applyOverride(&shown, i, v);
        }
        const a = std.heap.c_allocator;
        const text = termschemes.render(a, raw, shown) catch return;
        const job = a.create(SaveJob) catch {
            a.free(text);
            return;
        };
        job.* = .{
            .window = self,
            .group = a.dupeSentinel(u8, ctx.group, 0) catch return,
            .name = a.dupeSentinel(u8, raw, 0) catch return,
            .dir = a.dupe(u8, dir) catch return,
            .path = std.fmt.allocPrintSentinel(a, "{s}/{s}.toml", .{ dir, raw }, 0) catch return,
            .text = text,
        };
        _ = button;
        if (common.fsio.exists(job.path)) {
            common.dialogs.choose(parent, common.tr("A scheme with that name exists"), common.tr("Replace it with these colours?"), &.{ "Cancel", "Replace" }, 0, SaveJob, onSaveAnswer, job);
        } else {
            finishSave(job);
        }
    }

    fn onSaveAnswer(job: *SaveJob, index: c_int) void {
        if (index != 1) return freeSaveJob(job);
        finishSave(job);
    }

    fn finishSave(job: *SaveJob) void {
        defer freeSaveJob(job);
        const self = job.window;
        common.fsio.makePath(job.dir) catch {};
        if (!common.fsio.tryWrite(job.path, job.text)) {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot write the scheme"), job.path);
            return;
        }
        // The file holds the colours now: choose it and drop the single-colour changes.
        self.term.setString(job.group, "color-scheme", job.name) catch {};
        for (termschemes.override_keys) |key| self.term.removeKey(job.group, key) catch {};
        _ = glib.idleAdd(rebuildProfilesIdle, self);
    }

    const RemoveProfileCtx = struct { window: *SettingsWindow, group: [:0]u8 };

    fn onRemoveProfileDestroy(_: *gtk.Button, ctx: *RemoveProfileCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    fn onRemoveProfile(_: *gtk.Button, ctx: *RemoveProfileCtx) callconv(.c) void {
        ctx.window.term.removeGroup(ctx.group) catch return;
        _ = glib.idleAdd(rebuildProfilesIdle, ctx.window);
    }

    fn rebuildProfilesIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *SettingsWindow = @ptrCast(@alignCast(data.?));
        self.rebuildProfiles();
        return 0;
    }

    // ---- keyboard --------------------------------------------------------

    /// Looks that help people who see or move less easily. Every DKDE program follows them at once (common/style.zig).
    fn accessPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Accessibility"));
        addRowDesc(page, common.tr("Text size (percent)"), common.tr("Scales the text of every DKDE program. 100 is normal."), self.spin(&self.shared, "accessibility", "text-scale", 75, 250, 100).as(gtk.Widget));
        addRowDesc(page, common.tr("Pointer size (pixels)"), common.tr("The size of the mouse pointer in pixels: 24 is usual, 48 is twice as large. 0 keeps the system's size."), self.spin(&self.shared, "accessibility", "cursor-size", 0, 96, 0).as(gtk.Widget));
        addRowDesc(page, common.tr("High contrast"), common.tr("Black and white colours with strong outlines."), self.toggle(&self.shared, "accessibility", "high-contrast", false).as(gtk.Widget));
        addRowDesc(page, common.tr("Reduce motion"), common.tr("Turns off animations such as fades and slides."), self.toggle(&self.shared, "accessibility", "reduce-motion", false).as(gtk.Widget));
        addRowDesc(page, common.tr("Always show the focus ring"), common.tr("A clear outline round the control the keyboard is on."), self.toggle(&self.shared, "accessibility", "focus-ring", false).as(gtk.Widget));
        const osk = gtk.Button.newWithLabel(common.tr("Show the on-screen keyboard"));
        _ = gtk.Button.signals.clicked.connect(osk, *SettingsWindow, &onShowOsk, self, .{});
        addRowDesc(page, common.tr("On-screen keyboard"), common.tr("Layouts and key size are on the Keyboard page."), osk.as(gtk.Widget));
        return page;
    }

    /// A drop-down of the installed pointer themes, and a button that installs one from a folder.
    fn pointerThemeRow(self: *SettingsWindow) *gtk.Widget {
        const row = gtk.Box.new(.horizontal, 6);
        const list = gtk.StringList.new(null);
        list.append(common.tr("The system's"));
        const current = self.shared.getString(self.allocator, "appearance", "cursor-theme", "") catch null;
        defer if (current) |v| self.allocator.free(v);
        const selected = fillPointerThemes(self.allocator, list, current orelse "");
        const dropdown = gtk.DropDown.new(list.as(gio.ListModel), null);
        dropdown.setSelected(selected);
        _ = gobject.Object.signals.notify.connect(dropdown, *Binding, &onPointerTheme, self.bind(&self.shared, "appearance", "cursor-theme"), .{ .detail = "selected" });
        row.append(dropdown.as(gtk.Widget));
        const add = gtk.Button.newWithLabel(common.tr("Add a theme folder…"));
        _ = gtk.Button.signals.clicked.connect(add, *gtk.DropDown, &onAddPointerTheme, dropdown, .{});
        row.append(add.as(gtk.Widget));
        return row.as(gtk.Widget);
    }

    /// Adds the themes (folders holding `cursors/`) to `list` by name; answers where `current` is.
    fn fillPointerThemes(a: std.mem.Allocator, list: *gtk.StringList, current: []const u8) c_uint {
        var names: std.ArrayList([:0]u8) = .empty;
        defer {
            for (names.items) |n| a.free(n);
            names.deinit(a);
        }
        const home = std.mem.span(glib.getHomeDir());
        const roots = [_][2][]const u8{ .{ home, "/.icons" }, .{ home, "/.local/share/icons" }, .{ "", "/usr/local/share/icons" }, .{ "", "/usr/share/icons" } };
        for (roots) |parts| {
            const path = std.fmt.allocPrintSentinel(a, "{s}{s}", .{ parts[0], parts[1] }, 0) catch continue;
            defer a.free(path);
            const dir = glib.Dir.open(path.ptr, 0, null) orelse continue;
            defer dir.close();
            next: while (true) {
                const raw: ?[*:0]const u8 = @ptrCast(dir.readName());
                const name = std.mem.span(raw orelse break);
                const cursors = std.fmt.allocPrintSentinel(a, "{s}/{s}/cursors", .{ path, name }, 0) catch continue;
                defer a.free(cursors);
                if (glib.fileTest(cursors.ptr, .{ .is_dir = true }) == 0) continue;
                for (names.items) |n| if (std.mem.eql(u8, n, name)) continue :next;
                const copy = a.dupeSentinel(u8, name, 0) catch continue;
                names.append(a, copy) catch a.free(copy);
            }
        }
        std.mem.sort([:0]u8, names.items, {}, struct {
            fn less(_: void, x: [:0]u8, y: [:0]u8) bool {
                return std.ascii.lessThanIgnoreCase(x, y);
            }
        }.less);
        var selected: c_uint = 0;
        for (names.items) |n| {
            list.append(n.ptr);
            if (std.mem.eql(u8, n, current)) selected = list.as(gio.ListModel).getNItems() - 1;
        }
        return selected;
    }

    fn onPointerTheme(dropdown: *gtk.DropDown, _: *gobject.ParamSpec, b: *Binding) callconv(.c) void {
        const index = dropdown.getSelected();
        const item = dropdown.getSelectedItem() orelse return;
        const text: *gtk.StringObject = @ptrCast(@alignCast(item));
        const name = if (index == 0) "" else std.mem.span(text.getString());
        b.config.setString(b.group, b.key, name) catch {};
    }

    fn onAddPointerTheme(button: *gtk.Button, dropdown: *gtk.DropDown) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Choose a pointer theme folder (it holds a folder named cursors)"));
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        _ = dropdown.as(gobject.Object).ref();
        dialog.selectFolder(parent, null, onPointerFolder, dropdown);
    }

    /// Copies the chosen theme into ~/.icons, where both X11 and Wayland programs look, and selects it.
    fn onPointerFolder(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const dropdown: *gtk.DropDown = @ptrCast(@alignCast(data.?));
        defer dropdown.as(gobject.Object).unref();
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const file = dialog.selectFolderFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer file.as(gobject.Object).unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const name_z = file.getBasename() orelse return;
        defer glib.free(name_z);
        const name = std.mem.span(name_z);
        var buf: [4096]u8 = undefined;
        const cursors = std.fmt.bufPrintSentinel(&buf, "{s}/cursors", .{std.mem.span(path)}, 0) catch return;
        if (name.len == 0 or name[0] == '.' or glib.fileTest(cursors.ptr, .{ .is_dir = true }) == 0) return pointerFailed(dropdown, common.tr("That folder has no folder named cursors in it, so it is not a pointer theme."));
        var icons_buf: [4096]u8 = undefined;
        const icons = std.fmt.bufPrintSentinel(&icons_buf, "{s}/.icons", .{std.mem.span(glib.getHomeDir())}, 0) catch return;
        _ = glib.mkdirWithParents(icons.ptr, 0o755);
        var dest_buf: [4096]u8 = undefined;
        const dest = std.fmt.bufPrintSentinel(&dest_buf, "{s}/{s}", .{ icons, name }, 0) catch return;
        if (glib.fileTest(dest.ptr, .{ .exists = true }) != 0) return pointerFailed(dropdown, common.tr("A theme of that name is already in your .icons folder."));
        // -R -P: links stay links, and no ownership or security labels are carried over.
        const argv = [_:null]?[*:0]const u8{ "cp", "-R", "-P", "--", path, dest.ptr };
        var status: c_int = 0;
        if (glib.spawnSync(null, @ptrCast(@constCast(&argv)), null, .{ .search_path = true }, null, null, null, null, &status, null) == 0 or status != 0)
            return pointerFailed(dropdown, common.tr("The theme could not be copied."));
        const list: *gtk.StringList = @ptrCast(@alignCast(dropdown.getModel().?));
        const added = list.as(gio.ListModel).getNItems();
        list.append(name_z);
        dropdown.setSelected(added);
    }

    fn pointerFailed(dropdown: *gtk.DropDown, message: [*:0]const u8) void {
        const alert = gtk.AlertDialog.new("%s", message);
        defer alert.as(gobject.Object).unref();
        const parent: ?*gtk.Window = if (dropdown.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        alert.show(parent);
    }

    fn keyboardPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Keyboard"));

        // The first entry stands for a layout that is not in the list, so that choosing any other is a change.
        const layouts = [_]?[*:0]const u8{ no_choice, "us", "gb", "de", "fr", "es", "it", "pt", "se", "no", "dk", "fi", "pl", "cz", "ru", "us(dvorak)", "us(colemak)", null };
        const picker = gtk.DropDown.newFromStrings(@ptrCast(&layouts));
        addRow(page, common.tr("Common layouts"), picker.as(gtk.Widget));

        const entry = gtk.Entry.new();
        entry.as(gtk.Widget).setSizeRequest(260, -1);
        if (self.ownSession()) {
            const cfg = self.compositorConfig();
            defer shared.config.free(self.allocator, cfg);
            if (cfg.input.layout) |value| {
                var buf: [128]u8 = undefined;
                entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{value}, 0) catch "");
            }
        } else {
            const current = self.readLabwcFile("environment") catch null;
            defer if (current) |c| self.allocator.free(c);
            if (current) |text| if (envValue(text, "XKB_DEFAULT_LAYOUT")) |value| {
                var buf: [128]u8 = undefined;
                entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{value}, 0) catch "");
            };
        }
        const configured = std.mem.span(entry.as(gtk.Editable).getText());
        for (layouts[1 .. layouts.len - 1], 1..) |layout, i| {
            if (std.mem.eql(u8, std.mem.span(layout.?), configured)) picker.setSelected(@intCast(i));
        }
        _ = gobject.Object.signals.notify.connect(picker, *DropDownCtx, &onLayoutPicked, self.dropdownCtx(picker), .{ .detail = "selected" });
        _ = gtk.Entry.signals.activate.connect(entry, *SettingsWindow, &onLayoutEntry, self, .{});
        addRow(page, common.tr("Layout (press Enter to apply)"), entry.as(gtk.Widget));

        addRowDesc(page, common.tr("Input method"), common.tr("For typing Chinese, Japanese or Korean (needs fcitx5 or IBus). Automatic runs one only if the system is in one of those languages. Applies from your next sign-in."), self.choice(&self.panel, "session", "input-method", &.{ "auto", "fcitx5", "ibus", "off" }, "auto").as(gtk.Widget));

        const hint = gtk.Label.new(common.tr("Separate several layouts with commas, for example us,de. Written to compositor.toml, or labwc's environment file under labwc."));
        hint.setXalign(0);
        hint.setWrap(1);
        hint.as(gtk.Widget).addCssClass("dim-label");
        page.append(hint.as(gtk.Widget));

        addSection(page, common.tr("On-screen keyboard"));
        const osk_layouts = gtk.Entry.new();
        osk_layouts.as(gtk.Widget).setSizeRequest(260, -1);
        osk_layouts.setPlaceholderText(common.tr("Empty: the same as your keyboard"));
        if (self.shared.getStringList(self.allocator, "osk", "layouts") catch null) |list| {
            defer common.config.freeStringList(self.allocator, list);
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(self.allocator);
            for (list, 0..) |name, i| {
                if (i > 0) joined.appendSlice(self.allocator, ", ") catch {};
                joined.appendSlice(self.allocator, name) catch {};
            }
            if (self.allocator.dupeSentinel(u8, joined.items, 0)) |z| {
                defer self.allocator.free(z);
                osk_layouts.as(gtk.Editable).setText(z);
            } else |_| {}
        }
        _ = gtk.Entry.signals.activate.connect(osk_layouts, *SettingsWindow, &onOskLayouts, self, .{});
        addRowDesc(page, common.tr("Layouts to switch between"), common.tr("xkb names (the full list is in the keyboard's layout button), or custom:NAME for your own file. Press Enter to save."), osk_layouts.as(gtk.Widget));
        addRowDesc(page, common.tr("Key height (pixels)"), null, self.spin(&self.shared, "osk", "key-height", 24, 120, 48).as(gtk.Widget));
        addRowDesc(page, common.tr("Keep windows clear of the keyboard"), common.tr("Other windows shrink to make room while it shows."), self.toggle(&self.shared, "osk", "reserve-space", true).as(gtk.Widget));
        const osk_buttons = gtk.Box.new(.horizontal, 8);
        const show_osk = gtk.Button.newWithLabel(common.tr("Show the keyboard"));
        _ = gtk.Button.signals.clicked.connect(show_osk, *SettingsWindow, &onShowOsk, self, .{});
        const folder = gtk.Button.newWithLabel(common.tr("Open the folder for your own layouts"));
        _ = gtk.Button.signals.clicked.connect(folder, *SettingsWindow, &onOskFolder, self, .{});
        osk_buttons.append(show_osk.as(gtk.Widget));
        osk_buttons.append(folder.as(gtk.Widget));
        page.append(osk_buttons.as(gtk.Widget));
        return page;
    }

    fn onOskLayouts(entry: *gtk.Entry, self: *SettingsWindow) callconv(.c) void {
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var it = std.mem.tokenizeScalar(u8, text, ',');
        while (it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len > 0 and name.len <= 64 and names.items.len < 32) names.append(self.allocator, name) catch {};
        }
        self.shared.setStringList("osk", "layouts", names.items) catch |err|
            log.warn("cannot save the keyboard layouts: {s}", .{@errorName(err)});
    }

    fn onShowOsk(_: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        common.appinfo.spawn(self.allocator, &.{ "dkde-osk", "show" });
    }

    /// Where own layouts go: made if it is not there yet, then shown in the file manager.
    fn onOskFolder(_: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        const dir = std.fmt.allocPrintSentinel(self.allocator, "{s}/dkde/osk", .{std.mem.span(glib.getUserConfigDir())}, 0) catch return;
        defer self.allocator.free(dir);
        _ = glib.mkdirWithParents(dir, 0o755);
        common.appinfo.spawn(self.allocator, &.{ "dkde-files", dir });
    }

    fn envValue(content: []const u8, key: []const u8) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (std.mem.startsWith(u8, trimmed, key) and trimmed.len > key.len and trimmed[key.len] == '=') return trimmed[key.len + 1 ..];
        }
        return null;
    }

    fn onLayoutPicked(picker: *gtk.DropDown, _: *gobject.ParamSpec, ctx: *DropDownCtx) callconv(.c) void {
        const list = picker.getModel() orelse return;
        const item = list.getItem(picker.getSelected()) orelse return;
        const string: *gtk.StringObject = @ptrCast(@alignCast(item));
        defer string.as(gobject.Object).unref();
        const chosen = std.mem.span(string.getString());
        if (!std.mem.eql(u8, chosen, no_choice)) ctx.window.applyLayout(chosen);
    }

    fn onLayoutEntry(entry: *gtk.Entry, self: *SettingsWindow) callconv(.c) void {
        self.applyLayout(std.mem.span(entry.as(gtk.Editable).getText()));
    }

    fn applyLayout(self: *SettingsWindow, typed: []const u8) void {
        var kept: [128]u8 = undefined;
        const layout = cleanLayout(&kept, typed) orelse {
            if (std.mem.trim(u8, typed, " ").len == 0) return;
            return common.dialogs.showError(self.window.as(gtk.Window), common.tr("That is not a keyboard layout"), common.tr("Use names such as us, de or us(dvorak), with commas between several."));
        };
        if (self.ownSession()) {
            var buf: [192]u8 = undefined;
            self.setCompositorValue("input", "layout", std.fmt.bufPrint(&buf, "layout = \"{s}\"", .{layout}) catch return);
            return;
        }
        self.editLabwcFile("environment", EnvEdit, .{ .key = "XKB_DEFAULT_LAYOUT", .value = layout });
    }

    const EnvEdit = struct {
        key: []const u8,
        value: []const u8,
        pub fn apply(self: @This(), allocator: std.mem.Allocator, content: []const u8) ![]u8 {
            return labwc.setEnvVar(allocator, content, self.key, self.value);
        }
    };

    const DesktopsEdit = struct {
        count: u32,
        pub fn apply(self: @This(), allocator: std.mem.Allocator, content: []const u8) ![]u8 {
            return labwc.setDesktops(allocator, content, self.count);
        }
    };

    fn onDesktopsChanged(button: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        if (self.ownSession()) {
            var buf: [32]u8 = undefined;
            self.setCompositorValue("workspaces", "count", std.fmt.bufPrint(&buf, "count = {d}", .{button.getValueAsInt()}) catch return);
            return;
        }
        self.editLabwcFile("rc.xml", DesktopsEdit, .{ .count = @intCast(button.getValueAsInt()) });
    }

    const LibinputEdit = struct {
        tag: []const u8,
        value: []const u8,
        pub fn apply(self: @This(), allocator: std.mem.Allocator, content: []const u8) ![]u8 {
            return labwc.setLibinput(allocator, content, self.tag, self.value);
        }
    };

    // ---- compositor.toml (DKDE's own compositor and window manager) ----------

    /// Whether this session's window system is DKDE's own, and so configured in compositor.toml.
    pub fn ownSession(_: *SettingsWindow) bool {
        return common.session.kind().isDkde();
    }

    fn compositorTomlPath(self: *SettingsWindow) ![:0]u8 {
        if (glib.getenv("DKDE_COMPOSITOR_CONFIG")) |p| return self.allocator.dupeSentinel(u8, std.mem.span(p), 0);
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/dkde/compositor.toml", .{std.mem.span(glib.getUserConfigDir())}, 0);
    }

    pub fn readCompositorToml(self: *SettingsWindow) ![]u8 {
        const path = try self.compositorTomlPath();
        defer self.allocator.free(path);
        return self.readConfigText(path);
    }

    /// The settings as the compositor reads them. Free with `shared.config.free`.
    pub fn compositorConfig(self: *SettingsWindow) shared.config.Config {
        const text = self.readCompositorToml() catch return .{};
        defer self.allocator.free(text);
        var warnings: std.ArrayList([]const u8) = .empty;
        defer {
            for (warnings.items) |w| self.allocator.free(w);
            warnings.deinit(self.allocator);
        }
        return shared.config.parse(self.allocator, text, &warnings) catch .{};
    }

    /// Writes a whole new compositor.toml (the compositor and window manager watch the file and apply it).
    pub fn writeCompositorToml(self: *SettingsWindow, text: []const u8) bool {
        const path = self.compositorTomlPath() catch return false;
        defer self.allocator.free(path);
        const dir = glib.pathGetDirname(path);
        defer glib.free(dir);
        _ = glib.mkdirWithParents(dir, 0o755);
        if (!common.fsio.tryWrite(path, text)) {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot write the compositor settings"), path);
            return false;
        }
        return true;
    }

    /// Sets one `key = value` line in `[group]` of compositor.toml, keeping everything else as it is.
    pub fn setCompositorValue(self: *SettingsWindow, group: []const u8, key: []const u8, rendered: []const u8) void {
        const before = self.readCompositorToml() catch |err| return self.cannotRead("compositor.toml", err);
        defer self.allocator.free(before);
        const after = common.tomltext.setKey(self.allocator, before, group, key, rendered) catch |err| {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot edit the compositor settings"), @errorName(err));
            return;
        };
        defer self.allocator.free(after);
        _ = self.writeCompositorToml(after);
    }

    // ---- labwc files -----------------------------------------------------

    fn labwcPath(self: *SettingsWindow, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/labwc/{s}", .{ std.mem.span(glib.getUserConfigDir()), name }, 0);
    }

    pub fn readLabwcFile(self: *SettingsWindow, name: []const u8) ![]u8 {
        const path = try self.labwcPath(name);
        defer self.allocator.free(path);
        return self.readConfigText(path);
    }

    /// Applies `edit` to the labwc file `name`, keeping a one-time backup of
    /// the original, then asks labwc to reload (SPEC.md 5.5).
    pub fn editLabwcFile(self: *SettingsWindow, name: []const u8, comptime Edit: type, edit: Edit) void {
        const path = self.labwcPath(name) catch return;
        defer self.allocator.free(path);
        const dir = glib.pathGetDirname(path);
        defer glib.free(dir);
        _ = glib.mkdirWithParents(dir, 0o755);

        const before = self.readLabwcFile(name) catch |err| return self.cannotRead(name, err);
        defer self.allocator.free(before);
        const after = edit.apply(self.allocator, before) catch |err| {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot edit the labwc configuration"), @errorName(err));
            return;
        };
        defer self.allocator.free(after);

        // Back up the original once, before the first edit.
        const backup = std.fmt.allocPrintSentinel(self.allocator, "{s}.dkde-backup", .{path}, 0) catch return;
        defer self.allocator.free(backup);
        if (before.len > 0 and glib.fileTest(backup, .{ .exists = true }) == 0 and !common.fsio.tryWrite(backup, before)) {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("The original could not be backed up, so nothing was changed"), backup);
            return;
        }

        if (!common.fsio.tryWrite(path, after)) {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot write the labwc configuration"), path);
            return;
        }
        common.appinfo.spawn(self.allocator, &.{ "labwc", "--reconfigure" });
    }

    // ---- sound ------------------------------------------------------------

    fn hasProgram(name: [:0]const u8) bool {
        const found = glib.findProgramInPath(name) orelse return false;
        glib.free(found);
        return true;
    }

    /// Picks the first tool that is installed *and* can reach a running
    /// sound server: wpctl for PipeWire, else pactl for PulseAudio (which
    /// is also what WSLg provides). Having a tool installed is not enough.
    fn detectBackend(self: *SettingsWindow) ?audio.Backend {
        if (hasProgram("wpctl") and self.readAudio(.wpctl) != null) return .wpctl;
        if (hasProgram("pactl") and self.readAudio(.pactl) != null) return .pactl;
        return null;
    }

    /// Runs a command and returns its output, or null.
    fn runCapture(self: *SettingsWindow, command: []const u8) ?[]u8 {
        return captureBriefly(self.allocator, command);
    }

    fn readAudio(self: *SettingsWindow, backend: audio.Backend) ?audio.State {
        switch (backend) {
            .wpctl => {
                const out = self.runCapture("wpctl get-volume @DEFAULT_AUDIO_SINK@") orelse return null;
                defer self.allocator.free(out);
                return audio.parseWpctl(out);
            },
            .pactl => {
                const vol = self.runCapture("pactl get-sink-volume @DEFAULT_SINK@") orelse return null;
                defer self.allocator.free(vol);
                const mute = self.runCapture("pactl get-sink-mute @DEFAULT_SINK@") orelse return null;
                defer self.allocator.free(mute);
                return .{ .volume_percent = audio.parsePactlVolume(vol) orelse return null, .muted = audio.parsePactlMute(mute) orelse false };
            },
        }
    }

    fn audioPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Sound"));
        self.audio_backend = self.detectBackend();
        const backend = self.audio_backend orelse {
            const note = gtk.Label.new(common.tr("No working sound control found. Install the package wireplumber (provides wpctl, for PipeWire) or pulseaudio-utils (provides pactl, for PulseAudio and WSL) and make sure a sound server is running."));
            note.setXalign(0);
            note.setWrap(1);
            note.as(gtk.Widget).addCssClass("dim-label");
            page.append(note.as(gtk.Widget));
            return page;
        };
        const state = self.readAudio(backend) orelse audio.State{ .volume_percent = 50, .muted = false };

        const scale = gtk.Scale.newWithRange(.horizontal, 0, 100, 1);
        scale.as(gtk.Widget).setSizeRequest(260, -1);
        scale.as(gtk.Range).setValue(@floatFromInt(@min(state.volume_percent, 100)));
        scale.setDrawValue(1);
        _ = gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *SettingsWindow, &onVolume, self, .{});
        addRow(page, common.tr("Volume"), scale.as(gtk.Widget));

        const mute = gtk.Switch.new();
        mute.setActive(@intFromBool(state.muted));
        _ = gtk.Switch.signals.state_set.connect(mute, *SettingsWindow, &onMute, self, .{});
        addRow(page, common.tr("Mute"), mute.as(gtk.Widget));
        hwpages.SoundDevices.add(self, page, backend);

        var buf: [96]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "Using {s}. This controls the default output device.", .{@tagName(backend)}, 0) catch "";
        const note = gtk.Label.new(text);
        note.setXalign(0);
        note.as(gtk.Widget).addCssClass("dim-label");
        page.append(note.as(gtk.Widget));
        return page;
    }

    fn onVolume(range: *gtk.Range, self: *SettingsWindow) callconv(.c) void {
        const backend = self.audio_backend orelse return;
        const percent: u32 = @intFromFloat(@max(0, range.getValue()));
        var arg_buf: [16]u8 = undefined;
        const arg = audio.volumeArg(&arg_buf, backend, percent);
        switch (backend) {
            .wpctl => common.appinfo.spawn(self.allocator, &.{ "wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", arg }),
            .pactl => common.appinfo.spawn(self.allocator, &.{ "pactl", "set-sink-volume", "@DEFAULT_SINK@", arg }),
        }
    }

    fn onMute(_: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        const backend = self.audio_backend orelse return 0;
        const flag: []const u8 = if (state != 0) "1" else "0";
        switch (backend) {
            .wpctl => common.appinfo.spawn(self.allocator, &.{ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", flag }),
            .pactl => common.appinfo.spawn(self.allocator, &.{ "pactl", "set-sink-mute", "@DEFAULT_SINK@", flag }),
        }
        return 0;
    }

    // ---- mouse -----------------------------------------------------------

    fn mousePage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Mouse & touchpad"));
        if (common.session.kind() == .dkde_wm) {
            // dkde-wm does not drive libinput: X11 pointer settings belong to the X server.
            const note = gtk.Label.new(common.tr("On X11 the pointer and touchpad are set with xinput or the X server's configuration, not here."));
            note.setWrap(1);
            note.setXalign(0);
            note.as(gtk.Widget).addCssClass("dim-label");
            page.append(note.as(gtk.Widget));
            const cfg = self.compositorConfig();
            defer shared.config.free(self.allocator, cfg);
            const shake = gtk.Switch.new();
            shake.setActive(@intFromBool(cfg.input.shake_to_find));
            _ = gtk.Switch.signals.state_set.connect(shake, *SettingsWindow, &onShake, self, .{});
            addRowDesc(page, common.tr("Shake to find the pointer"), common.tr("Shake the mouse hard and the pointer grows so it is easy to see; it shrinks back when you stop."), shake.as(gtk.Widget));
            self.shakeSizeRow(page, cfg.input.shake_size);
            self.pointerLookRows(page);
            return page;
        }
        const rc = self.readLabwcFile("rc.xml") catch null;
        defer if (rc) |c| self.allocator.free(c);
        const own_cfg: ?shared.config.Config = if (self.ownSession()) self.compositorConfig() else null;
        defer if (own_cfg) |c| shared.config.free(self.allocator, c);

        const speed = gtk.Scale.newWithRange(.horizontal, -1, 1, 0.1);
        speed.as(gtk.Widget).setSizeRequest(240, -1);
        speed.as(gtk.Range).setValue(if (own_cfg) |c| (c.input.pointer_speed orelse 0.4) else if (rc) |c| (xmlValueFloat(c, "pointerSpeed") orelse 0.4) else 0.4);
        _ = gtk.Range.signals.value_changed.connect(speed.as(gtk.Range), *SettingsWindow, &onSpeed, self, .{});
        addRow(page, common.tr("Pointer speed"), speed.as(gtk.Widget));

        const natural = gtk.Switch.new();
        natural.setActive(@intFromBool(if (own_cfg) |c| (c.input.natural_scrolling orelse false) else if (rc) |c| xmlValueBool(c, "naturalScroll") else false));
        _ = gtk.Switch.signals.state_set.connect(natural, *SettingsWindow, &onNatural, self, .{});
        addRow(page, common.tr("Natural scrolling"), natural.as(gtk.Widget));

        const tap = gtk.Switch.new();
        tap.setActive(@intFromBool(if (own_cfg) |c| (c.input.tap_to_click orelse true) else if (rc) |c| xmlValueBool(c, "tap") else true));
        _ = gtk.Switch.signals.state_set.connect(tap, *SettingsWindow, &onTap, self, .{});
        addRow(page, common.tr("Tap to click"), tap.as(gtk.Widget));

        if (own_cfg != null or rc == null) {
            const shake = gtk.Switch.new();
            shake.setActive(@intFromBool(if (own_cfg) |c| c.input.shake_to_find else true));
            _ = gtk.Switch.signals.state_set.connect(shake, *SettingsWindow, &onShake, self, .{});
            addRowDesc(page, common.tr("Shake to find the pointer"), common.tr("Shake the mouse hard and the pointer grows so it is easy to see; it shrinks back when you stop."), shake.as(gtk.Widget));
            self.shakeSizeRow(page, if (own_cfg) |c| c.input.shake_size else 0);
        }
        self.pointerLookRows(page);
        return page;
    }

    fn shakeSizeRow(self: *SettingsWindow, page: *gtk.Box, size: u32) void {
        const button = gtk.SpinButton.newWithRange(0, 64, 1);
        button.setValue(@floatFromInt(size));
        _ = gtk.SpinButton.signals.value_changed.connect(button, *SettingsWindow, &onShakeSize, self, .{});
        addRowDesc(page, common.tr("Largest size when shaken (times)"), common.tr("How large shaking can make the pointer: 6 is six times its size. 0 lets it grow to a third of the screen's height."), button.as(gtk.Widget));
    }

    fn onShakeSize(button: *gtk.SpinButton, self: *SettingsWindow) callconv(.c) void {
        var size = button.getValueAsInt();
        if (size == 1) size = 2;
        var line: [32]u8 = undefined;
        self.setCompositorValue("input", "shake_size", std.fmt.bufPrint(&line, "shake_size = {d}", .{size}) catch return);
    }

    fn pointerLookRows(self: *SettingsWindow, page: *gtk.Box) void {
        addRowDesc(page, common.tr("Pointer size (pixels)"), common.tr("The size of the mouse pointer in pixels: 24 is usual, 48 is twice as large. 0 keeps the system's size."), self.spin(&self.shared, "accessibility", "cursor-size", 0, 96, 0).as(gtk.Widget));
        addRowDesc(page, common.tr("Pointer theme"), common.tr("The look of the mouse pointer. Programs already open may keep the old one until they are started again."), self.pointerThemeRow());
    }

    fn xmlValue(content: []const u8, tag: []const u8) ?[]const u8 {
        var open_buf: [64]u8 = undefined;
        var close_buf: [64]u8 = undefined;
        const open = std.fmt.bufPrint(&open_buf, "<{s}>", .{tag}) catch return null;
        const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch return null;
        const start = std.mem.indexOf(u8, content, open) orelse return null;
        const end = std.mem.indexOfPos(u8, content, start, close) orelse return null;
        return std.mem.trim(u8, content[start + open.len .. end], " \t\r\n");
    }

    fn xmlValueFloat(content: []const u8, tag: []const u8) ?f64 {
        return std.fmt.parseFloat(f64, xmlValue(content, tag) orelse return null) catch null;
    }

    fn xmlValueBool(content: []const u8, tag: []const u8) bool {
        return std.mem.eql(u8, xmlValue(content, tag) orelse return false, "yes");
    }

    /// Dragging the slider fires constantly; apply once it settles.
    fn onSpeed(range: *gtk.Range, self: *SettingsWindow) callconv(.c) void {
        self.speed_pending = range.getValue();
        if (self.debounce_source != 0) _ = glib.Source.remove(self.debounce_source);
        self.debounce_source = glib.timeoutAdd(400, applySpeed, self);
    }

    fn applySpeed(data: ?*anyopaque) callconv(.c) c_int {
        const self: *SettingsWindow = @ptrCast(@alignCast(data.?));
        self.debounce_source = 0;
        self.writeSpeed();
        return 0;
    }

    /// Writes a speed still waiting, before the window goes.
    fn flushSpeed(self: *SettingsWindow) void {
        if (self.debounce_source == 0) return;
        _ = glib.Source.remove(self.debounce_source);
        self.debounce_source = 0;
        self.writeSpeed();
    }

    fn writeSpeed(self: *SettingsWindow) void {
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d:.1}", .{self.speed_pending}) catch return;
        if (self.ownSession()) {
            var line: [48]u8 = undefined;
            self.setCompositorValue("input", "pointer_speed", std.fmt.bufPrint(&line, "pointer_speed = {s}", .{text}) catch return);
            return;
        }
        self.editLabwcFile("rc.xml", LibinputEdit, .{ .tag = "pointerSpeed", .value = text });
    }

    fn onNatural(_: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        if (self.ownSession()) {
            self.setCompositorValue("input", "natural_scrolling", if (state != 0) "natural_scrolling = true" else "natural_scrolling = false");
            return 0;
        }
        self.editLabwcFile("rc.xml", LibinputEdit, .{ .tag = "naturalScroll", .value = if (state != 0) "yes" else "no" });
        return 0;
    }

    fn onTap(_: *gtk.Switch, state: c_int, self: *SettingsWindow) callconv(.c) c_int {
        if (self.ownSession()) {
            self.setCompositorValue("input", "tap_to_click", if (state != 0) "tap_to_click = true" else "tap_to_click = false");
            return 0;
        }
        self.editLabwcFile("rc.xml", LibinputEdit, .{ .tag = "tap", .value = if (state != 0) "yes" else "no" });
        return 0;
    }

    // ---- default apps ----------------------------------------------------

    const Role = struct { label: [:0]const u8, mime: []const [:0]const u8, category: ?[]const u8 };
    const roles = [_]Role{
        .{ .label = "Web browser", .mime = &.{ "x-scheme-handler/http", "x-scheme-handler/https", "text/html" }, .category = "WebBrowser" },
        .{ .label = "Email", .mime = &.{"x-scheme-handler/mailto"}, .category = "Email" },
        .{ .label = "File manager", .mime = &.{"inode/directory"}, .category = "FileManager" },
        .{ .label = "Text editor", .mime = &.{"text/plain"}, .category = "TextEditor" },
        .{ .label = "Image viewer", .mime = &.{ "image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp", "image/svg+xml" }, .category = "Viewer" },
        .{ .label = "PDF viewer", .mime = &.{"application/pdf"}, .category = "Viewer" },
        .{ .label = "Terminal", .mime = &.{}, .category = "TerminalEmulator" },
    };

    fn filesPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Files"));
        addRowDesc(page, common.tr("Show hidden files"), common.tr("Also Ctrl+H in a Files window"), self.toggle(&self.files, "files", "show-hidden", false).as(gtk.Widget));
        addRowDesc(page, common.tr("Show picture thumbnails"), common.tr("In the icon views, for pictures on this computer. They are kept in ~/.cache/thumbnails, as other file managers do. Applies to new windows"), self.toggle(&self.files, "files", "thumbnails", true).as(gtk.Widget));
        addRowDesc(page, common.tr("Largest picture to make a thumbnail of (MB)"), null, self.spin(&self.files, "files", "thumbnail-max-size", 1, 4096, 50).as(gtk.Widget));
        addRowDesc(page, common.tr("View"), null, self.labelledChoice(&self.files, "files", "view", &.{ "details", "list", "small", "medium", "large" }, &.{ common.tr("Details"), common.tr("List"), common.tr("Small Icons"), common.tr("Medium Icons"), common.tr("Large Icons") }, "details").as(gtk.Widget));
        addRowDesc(page, common.tr("Sort by"), null, self.labelledChoice(&self.files, "files", "sort", &.{ "name-asc", "name-desc", "modified-desc", "modified-asc", "size-desc", "kind-asc" }, &.{ common.tr("A\u{2013}Z"), common.tr("Z\u{2013}A"), common.tr("Last Modified"), common.tr("First Modified"), common.tr("Size"), common.tr("Type") }, "name-asc").as(gtk.Widget));
        addRowDesc(page, common.tr("Show EFI and recovery partitions"), common.tr("List them in the sidebar so they can be mounted. Changing what is on them can stop the computer from starting."), self.toggle(&self.files, "files", "show-system-partitions", false).as(gtk.Widget));

        addSection(page, common.tr("Sidebar folders"));
        self.bookmark_box = gtk.Box.new(.vertical, 6);
        page.append(self.bookmark_box.?.as(gtk.Widget));
        const add_folder = gtk.Button.newWithLabel(common.tr("Add folder\u{2026}"));
        add_folder.as(gtk.Widget).setHalign(.start);
        _ = gtk.Button.signals.clicked.connect(add_folder, *SettingsWindow, &onAddBookmark, self, .{});
        page.append(add_folder.as(gtk.Widget));

        addSection(page, common.tr("Right-click menu"));
        const menus = [_]struct { key: [:0]const u8, title: [:0]const u8 }{
            .{ .key = "quick", .title = common.tr("Top row of buttons") },
            .{ .key = "item", .title = common.tr("On a file or folder") },
            .{ .key = "folder", .title = common.tr("On empty space") },
        };
        for (menus) |menu| {
            const entry = self.textEntry(&self.files, "context", menu.key, "");
            entry.as(gtk.Widget).setSizeRequest(420, -1);
            addRowDesc(page, menu.title, common.tr("Entry names separated by ; with -- for a line (see the files.toml manual)"), entry.as(gtk.Widget));
        }

        addSection(page, common.tr("Your own menu commands"));
        self.command_box = gtk.Box.new(.vertical, 6);
        page.append(self.command_box.?.as(gtk.Widget));
        const name = gtk.Entry.new();
        name.setPlaceholderText(common.tr("Name"));
        const line = gtk.Entry.new();
        line.setPlaceholderText(common.tr("Command: %f file, %F files, %d folder"));
        line.as(gtk.Widget).setHexpand(1);
        const add = gtk.Button.newWithLabel(common.tr("Add"));
        _ = gtk.Button.signals.clicked.connect(add, *SettingsWindow, &onAddCommand, self, .{});
        const row = gtk.Box.new(.horizontal, 8);
        row.append(name.as(gtk.Widget));
        row.append(line.as(gtk.Widget));
        row.append(add.as(gtk.Widget));
        page.append(row.as(gtk.Widget));
        self.command_name = name;
        self.command_line = line;

        self.fillBookmarks();
        self.fillCommands();
        return page;
    }

    /// A row of a list on the Files page: what it is, and a button that removes it. The button's widget
    /// name carries the value.
    fn removableRow(self: *SettingsWindow, box: *gtk.Box, text: []const u8, value: []const u8, handler: *const fn (*gtk.Button, *SettingsWindow) callconv(.c) void) void {
        const shown = self.allocator.dupeSentinel(u8, text, 0) catch return;
        defer self.allocator.free(shown);
        const name = self.allocator.dupeSentinel(u8, value, 0) catch return;
        defer self.allocator.free(name);
        const label = gtk.Label.new(shown);
        label.setXalign(0);
        label.setEllipsize(.middle);
        label.as(gtk.Widget).setHexpand(1);
        const button = gtk.Button.newWithLabel(common.tr("Remove"));
        button.as(gtk.Widget).setName(name);
        _ = gtk.Button.signals.clicked.connect(button, *SettingsWindow, handler, self, .{});
        const row = gtk.Box.new(.horizontal, 12);
        row.append(label.as(gtk.Widget));
        row.append(button.as(gtk.Widget));
        box.append(row.as(gtk.Widget));
    }

    fn emptyBox(box: *gtk.Box) void {
        common.widgets.clear(box);
    }

    fn fillBookmarks(self: *SettingsWindow) void {
        const box = self.bookmark_box orelse return;
        emptyBox(box);
        const list = (self.files.getStringList(self.allocator, "bookmarks", "paths") catch null) orelse return;
        defer common.config.freeStringList(self.allocator, list);
        for (list) |path| self.removableRow(box, path, path, &onRemoveBookmark);
    }

    /// Adds `add` to the sidebar folders, or takes `remove` out, going by the file as it is now.
    fn editBookmarks(self: *SettingsWindow, add: ?[]const u8, remove: ?[]const u8) !void {
        try self.files.reload();
        const old = try self.files.getStringList(self.allocator, "bookmarks", "paths");
        defer if (old) |o| common.config.freeStringList(self.allocator, o);
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(self.allocator);
        for (old orelse &.{}) |p| {
            if (remove) |r| if (std.mem.eql(u8, p, r)) continue;
            if (add) |a| if (std.mem.eql(u8, p, a)) continue;
            try list.append(self.allocator, p);
        }
        if (add) |a| try list.append(self.allocator, a);
        try self.files.setStringList("bookmarks", "paths", list.items);
    }

    fn onRemoveBookmark(button: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        self.editBookmarks(null, std.mem.span(button.as(gtk.Widget).getName())) catch |e| log.warn("cannot save the sidebar folders: {s}", .{@errorName(e)});
        self.fillBookmarks();
    }

    fn onAddBookmark(button: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Choose a folder"));
        const parent: ?*gtk.Window = if (button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        dialog.selectFolder(parent, null, onBookmarkChosen, self);
    }

    fn onBookmarkChosen(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *SettingsWindow = @ptrCast(@alignCast(data.?));
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const file = dialog.selectFolderFinish(result, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer file.as(gobject.Object).unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        self.editBookmarks(std.mem.span(path), null) catch |e| log.warn("cannot save the sidebar folders: {s}", .{@errorName(e)});
        self.fillBookmarks();
    }

    fn fillCommands(self: *SettingsWindow) void {
        const box = self.command_box orelse return;
        emptyBox(box);
        const names = self.files.groupKeys(self.allocator, "context-commands") catch return;
        defer common.config.freeStringList(self.allocator, names);
        for (names) |name| {
            const key = self.allocator.dupeSentinel(u8, name, 0) catch continue;
            defer self.allocator.free(key);
            const command = self.files.getString(self.allocator, "context-commands", key, "") catch continue;
            defer self.allocator.free(command);
            const text = std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ name, command }) catch continue;
            defer self.allocator.free(text);
            self.removableRow(box, text, name, &onRemoveCommand);
        }
    }

    /// Puts `cmd:<name>` at the end of the file menu, or takes it out of all three menus.
    fn listCommand(self: *SettingsWindow, name: []const u8, add: bool) !void {
        const id = try std.fmt.allocPrint(self.allocator, "cmd:{s}", .{name});
        defer self.allocator.free(id);
        for ([_][:0]const u8{ "quick", "item", "folder" }) |key| {
            const old = try self.files.getString(self.allocator, "context", key, "");
            defer self.allocator.free(old);
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(self.allocator);
            var parts = std.mem.splitScalar(u8, old, ';');
            while (parts.next()) |part| {
                const t = std.mem.trim(u8, part, " ");
                if (t.len == 0 or std.mem.eql(u8, t, id)) continue;
                if (text.items.len > 0) try text.append(self.allocator, ';');
                try text.appendSlice(self.allocator, t);
            }
            // An empty list means the built-in one, which is left alone.
            if (add and std.mem.eql(u8, key, "item") and text.items.len > 0) {
                try text.append(self.allocator, ';');
                try text.appendSlice(self.allocator, id);
            }
            const new = try self.allocator.dupeSentinel(u8, text.items, 0);
            defer self.allocator.free(new);
            try self.files.setString("context", key, new);
        }
    }

    fn onAddCommand(_: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        const name_entry = self.command_name orelse return;
        const line_entry = self.command_line orelse return;
        const name = std.mem.trim(u8, std.mem.span(name_entry.as(gtk.Editable).getText()), " ");
        const line = std.mem.span(line_entry.as(gtk.Editable).getText());
        if (name.len == 0 or line.len == 0 or std.mem.indexOfScalar(u8, name, ';') != null) return;
        self.addCommand(name, line) catch |e| return log.warn("cannot save the command: {s}", .{@errorName(e)});
        name_entry.as(gtk.Editable).setText("");
        line_entry.as(gtk.Editable).setText("");
        self.fillCommands();
        self.rebuildFilesPage();
    }

    fn addCommand(self: *SettingsWindow, name: []const u8, line: [:0]const u8) !void {
        try self.files.reload();
        const key = try self.allocator.dupeSentinel(u8, name, 0);
        defer self.allocator.free(key);
        try self.files.setString("context-commands", key, line);
        try self.listCommand(name, true);
    }

    fn onRemoveCommand(button: *gtk.Button, self: *SettingsWindow) callconv(.c) void {
        self.removeCommand(std.mem.span(button.as(gtk.Widget).getName())) catch |e| log.warn("cannot remove the command: {s}", .{@errorName(e)});
        self.rebuildFilesPage();
    }

    fn removeCommand(self: *SettingsWindow, name: []const u8) !void {
        try self.files.reload();
        const key = try self.allocator.dupeSentinel(u8, name, 0);
        defer self.allocator.free(key);
        try self.listCommand(name, false);
        try self.files.removeKey("context-commands", key);
    }

    /// The menu boxes show what was just written. Built again after the click has been handled: the
    /// button clicked is on the page.
    fn rebuildFilesPage(self: *SettingsWindow) void {
        _ = glib.idleAdd(rebuildFilesIdle, self);
    }

    fn rebuildFilesIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *SettingsWindow = @ptrCast(@alignCast(data.?));
        const old = self.stack.getChildByName("files") orelse return 0;
        const shown = self.stack.getVisibleChild() == old;
        self.stack.remove(old);
        _ = self.stack.addNamed(self.filesPage().as(gtk.Widget), "files");
        if (shown) self.stack.setVisibleChildName("files");
        return 0;
    }

    fn defaultsPage(self: *SettingsWindow) *gtk.Box {
        const page = newPage(common.tr("Default apps"));
        inline for (roles, 0..) |role, i| {
            const picker = self.appPicker(role.category);
            // Show the current default when there is one, else a dash: showing the first app as the current
            // one would make choosing it do nothing.
            var shown = false;
            if (role.mime.len > 0) {
                if (gio.AppInfo.getDefaultForType(role.mime[0], 0)) |current| {
                    defer current.as(gobject.Object).unref();
                    shown = self.selectApp(picker, role.category, current);
                }
            } else {
                // The terminal is dkde's own setting; empty means dkde-term.
                const id = self.shared.getString(self.allocator, "default-apps", "terminal", "") catch null;
                defer if (id) |text| self.allocator.free(text);
                const wanted = if (id) |text| (if (text.len > 0) text else "dkde-term.desktop") else "dkde-term.desktop";
                var index: u32 = 0;
                while (self.appAt(role.category, index)) |candidate| : (index += 1) {
                    if (std.mem.eql(u8, std.mem.span(candidate.getId() orelse ""), wanted)) {
                        picker.setSelected(index);
                        shown = true;
                        break;
                    }
                }
            }
            if (!shown) if (picker.getModel()) |model| {
                // Past the apps, so `appAt` knows no app for it.
                const list: *gtk.StringList = @ptrCast(@alignCast(model));
                list.append(no_choice);
                picker.setSelected(model.getNItems() - 1);
            };
            const ctx = self.allocator.create(RoleCtx) catch @panic("OOM");
            ctx.* = .{ .window = self, .dropdown = picker, .role = i };
            _ = gobject.Object.signals.notify.connect(picker, *RoleCtx, &onRolePicked, ctx, .{ .detail = "selected" });
            _ = gtk.Widget.signals.destroy.connect(picker, *RoleCtx, &onRoleDestroy, ctx, .{});
            addRow(page, common.tr(role.label), picker.as(gtk.Widget));
        }
        return page;
    }

    const RoleCtx = struct { window: *SettingsWindow, dropdown: *gtk.DropDown, role: usize };

    fn onRoleDestroy(_: *gtk.DropDown, ctx: *RoleCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    /// Whether `app` is in the picker and is now selected.
    fn selectApp(self: *SettingsWindow, picker: *gtk.DropDown, category: ?[]const u8, app: *gio.AppInfo) bool {
        const wanted = std.mem.span(app.getId() orelse return false);
        var index: u32 = 0;
        while (self.appAt(category, index)) |candidate| : (index += 1) {
            if (std.mem.eql(u8, std.mem.span(candidate.getId() orelse ""), wanted)) {
                picker.setSelected(index);
                return true;
            }
        }
        return false;
    }

    fn onRolePicked(picker: *gtk.DropDown, _: *gobject.ParamSpec, ctx: *RoleCtx) callconv(.c) void {
        const self = ctx.window;
        const role = roles[ctx.role];
        const app = self.appAt(role.category, picker.getSelected()) orelse return;
        if (role.mime.len == 0) {
            // No MIME type names "the terminal": dkde keeps its own setting.
            const id = std.mem.span(app.getId() orelse return);
            self.shared.setString("default-apps", "terminal", id) catch {};
            return;
        }
        if (std.mem.eql(u8, role.mime[0], "inode/directory")) common.fmservice.sync(self.allocator, std.mem.span(app.getId() orelse ""));
        for (role.mime) |mime| {
            var err: ?*glib.Error = null;
            if (app.setAsDefaultForType(mime, &err) == 0) {
                if (err) |e| {
                    log.warn("cannot set default for {s}: {s}", .{ mime, e.f_message orelse "unknown" });
                    e.free();
                }
            }
        }
    }
};

/// What a list shows when none of its entries is the current value.
const no_choice = "\u{2014}";

/// How long a question that holds up the window may take, in seconds.
const brief_seconds = "3";

/// The output of `command`, or null if it fails or has not answered in a few
/// seconds: a sound or network service that hangs must not hang Settings.
pub fn captureBriefly(allocator: std.mem.Allocator, command: []const u8) ?[]u8 {
    const line = std.fmt.allocPrintSentinel(allocator, "timeout " ++ brief_seconds ++ " {s}", .{command}, 0) catch return null;
    defer allocator.free(line);
    var stdout: [*:0]u8 = undefined;
    var status: c_int = 0;
    if (glib.spawnCommandLineSync(line, &stdout, null, &status, null) == 0) return null;
    defer glib.free(stdout);
    if (status != 0) {
        std.log.warn("no answer from: {s}", .{command});
        return null;
    }
    return allocator.dupe(u8, std.mem.span(stdout)) catch null;
}

/// A typed keyboard layout without its blanks, or null when it holds anything
/// XKB names do not: it goes into a TOML string and a shell-read file.
fn cleanLayout(out: []u8, typed: []const u8) ?[]const u8 {
    var len: usize = 0;
    for (typed) |c| {
        if (c == ' ' or c == '\t') continue;
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, ",()_-+:.", c) != null)) return null;
        if (len == out.len) return null;
        out[len] = c;
        len += 1;
    }
    return if (len == 0) null else out[0..len];
}

test "a keyboard layout cannot break the files it is written to" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("us,de(nodeadkeys)", cleanLayout(&buf, " us, de(nodeadkeys) ").?);
    for ([_][]const u8{ "us\"", "us\nx = 1", "$(id)", "us;ls", "a\\b", "", "   " }) |bad| try std.testing.expectEqual(@as(?[]const u8, null), cleanLayout(&buf, bad));
}

test "the Start menu's page list names only pages Settings has" {
    for (common.settingspages.all) |e| {
        if (!std.mem.eql(u8, e.program, "dkde-settings")) continue;
        var known = false;
        for (pages) |p| if (std.mem.eql(u8, p.id, e.id)) {
            known = true;
        };
        try std.testing.expect(known);
    }
}
