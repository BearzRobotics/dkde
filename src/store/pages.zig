// SPDX-License-Identifier: GPL-2.0-or-later
//! What dkde-store shows: the rows of the list, the Home page and an app's page.
//!
//! A button on a page that leads to another page must not rebuild the page itself: destroying a button while
//! GTK still handles its click crashed the program. Such buttons call `Store.showLater`.

const std = @import("std");
const common = @import("common");
const gdk = @import("gdk4");
const gio = @import("gio2");
const giounix = @import("giounix2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

const backend = @import("backend.zig");
const licenses = @import("licenses.zig");
const flatpak = @import("flatpak.zig");
const Store = @import("main.zig").Store;

/// Well-known apps, offered on the Home page. Only those the sources have are shown.
const featured = [_][]const u8{ "firefox", "thunderbird", "libreoffice", "gimp", "inkscape", "vlc", "blender", "kdenlive", "obs studio" };

/// Where `featured[i]` is in the list, if a source has it.
fn featuredIndex(apps: []const backend.App, want: []const u8) ?usize {
    for (apps, 0..) |a, i| {
        if (a.is_app and (std.ascii.eqlIgnoreCase(a.name, want) or std.ascii.eqlIgnoreCase(a.id, want) or
            (std.mem.eql(u8, want, "firefox") and std.ascii.eqlIgnoreCase(a.name, "Firefox Web Browser")))) return i;
    }
    return null;
}

// ---- icons ---------------------------------------------------------------------------------------------------

/// Other icon themes to look in when the one in use has no icon by that name (Fluent has far fewer app
/// icons than Papirus or Breeze). Made once; a theme that is not installed simply finds nothing.
var fallback_themes: [3]?*gtk.IconTheme = .{ null, null, null };
var fallback_made = false;
const fallback_names = [_][:0]const u8{ "Papirus", "breeze", "hicolor" };

fn fallbacks() []const ?*gtk.IconTheme {
    if (!fallback_made) {
        fallback_made = true;
        for (fallback_names, 0..) |n, i| {
            const theme = gtk.IconTheme.new();
            theme.setThemeName(n.ptr);
            fallback_themes[i] = theme;
        }
    }
    return &fallback_themes;
}

/// An image for `app`: its appstream icon, else a theme icon, else a generic one.
fn iconFor(app: backend.App, size: c_int) *gtk.Image {
    // A Flatpak app has an icon file in the remote's appstream data even before it is installed.
    if (app.source == .flatpak) {
        var path_buf: [400]u8 = undefined;
        if (flatpak.iconFile(&path_buf, app.id, size)) |path| {
            const image = gtk.Image.newFromFile(path.ptr);
            image.setPixelSize(size);
            return image;
        }
    }
    return iconNamed(app.icon, size);
}

fn iconNamed(icon: []const u8, size: c_int) *gtk.Image {
    var buf: [200]u8 = undefined;
    const fallback: [:0]const u8 = "application-x-executable";
    var name: [:0]const u8 = fallback;
    if (icon.len > 0) if (std.fmt.bufPrintSentinel(&buf, "{s}", .{icon}, 0)) |z| {
        if (gdk.Display.getDefault()) |d| {
            if (gtk.IconTheme.getForDisplay(d).hasIcon(z.ptr) != 0) {
                name = z;
            } else for (fallbacks()) |maybe| {
                const theme = maybe orelse continue;
                if (theme.hasIcon(z.ptr) == 0) continue;
                const paintable = theme.lookupIcon(z.ptr, null, size, 1, .none, .{});
                const image = gtk.Image.newFromPaintable(paintable.as(gdk.Paintable));
                image.setPixelSize(size);
                return image;
            }
        }
    } else |_| {};
    const image = gtk.Image.newFromIconName(name.ptr);
    image.setPixelSize(size);
    return image;
}

// ---- small pieces --------------------------------------------------------------------------------------------

fn label(text: [:0]const u8, class: ?[:0]const u8) *gtk.Label {
    const l = gtk.Label.new(text);
    l.setXalign(0);
    if (class) |c| l.as(gtk.Widget).addCssClass(c);
    return l;
}

/// A label that wraps, for text from a source.
fn paragraph(box: *gtk.Box, text: [:0]const u8, class: ?[:0]const u8) void {
    const l = label(text, class);
    l.setWrap(1);
    l.setWrapMode(.word_char);
    l.setMaxWidthChars(40);
    box.append(l.as(gtk.Widget));
}

fn cut(text: [:0]const u8, class: ?[:0]const u8, width: c_int) *gtk.Label {
    const l = label(text, class);
    l.setEllipsize(.end);
    l.setMaxWidthChars(width);
    return l;
}

fn badge(text: [:0]const u8, class: ?[:0]const u8) *gtk.Widget {
    const b = gtk.Label.new(text);
    b.as(gtk.Widget).addCssClass("dkde-badge");
    if (class) |c| b.as(gtk.Widget).addCssClass(c);
    b.as(gtk.Widget).setValign(.center);
    return b.as(gtk.Widget);
}

/// The source in a word, for badges and the source switch.
fn shortSource(source: backend.Source) [:0]const u8 {
    return switch (source) {
        .apk, .apt => common.tr("System"),
        .flatpak => "Flathub",
    };
}

/// "53 MB", "1.2 GB", "400 kB".
pub fn sizeText(buf: []u8, kb: u64) [:0]const u8 {
    if (kb >= 1_000_000) return backend.fitPrintZ(buf, "{d}.{d} GB", .{ kb / 1_000_000, kb % 1_000_000 / 100_000 });
    if (kb >= 1000) return backend.fitPrintZ(buf, "{d} MB", .{kb / 1000});
    return backend.fitPrintZ(buf, "{d} kB", .{kb});
}

/// A card for a grid: icon, name and summary. Its name holds the app's place in the list.
fn card(app: backend.App, index: usize) *gtk.Button {
    const box = gtk.Box.new(.horizontal, 10);
    box.append(iconFor(app, 40).as(gtk.Widget));
    const words = gtk.Box.new(.vertical, 2);
    words.as(gtk.Widget).setValign(.center);
    var nb: [160]u8 = undefined;
    words.append(cut(backend.fitPrintZ(&nb, "{s}", .{app.name}), "heading", 16).as(gtk.Widget));
    var sb: [200]u8 = undefined;
    words.append(cut(backend.fitPrintZ(&sb, "{s}", .{app.summary}), "dim-label", 18).as(gtk.Widget));
    box.append(words.as(gtk.Widget));
    const button = gtk.Button.new();
    button.setChild(box.as(gtk.Widget));
    button.as(gtk.Widget).addCssClass("dkde-card");
    var ib: [24]u8 = undefined;
    button.as(gtk.Widget).setName(backend.fitPrintZ(&ib, "{d}", .{index}));
    return button;
}

fn onCard(button: *gtk.Button, store: *Store) callconv(.c) void {
    const index = std.fmt.parseInt(usize, std.mem.span(button.as(gtk.Widget).getName()), 10) catch return;
    store.showLater(index);
}

// ---- the list ------------------------------------------------------------------------------------------------

pub fn row(app: backend.App) *gtk.Widget {
    const outer = gtk.Box.new(.horizontal, 12);
    outer.as(gtk.Widget).addCssClass("dkde-store-row");
    outer.append(iconFor(app, 32).as(gtk.Widget));
    const words = gtk.Box.new(.vertical, 2);
    words.as(gtk.Widget).setHexpand(1);
    words.as(gtk.Widget).setValign(.center);
    var nb: [160]u8 = undefined;
    words.append(cut(backend.fitPrintZ(&nb, "{s}", .{app.name}), "heading", 20).as(gtk.Widget));
    var sb: [200]u8 = undefined;
    words.append(cut(backend.fitPrintZ(&sb, "{s}", .{app.summary}), "dim-label", 20).as(gtk.Widget));
    // The warning goes under the summary: beside the name it left the name no room in a narrow list.
    if (app.freedom == .nonfree) {
        const nf = badge(common.tr("Not free software"), "dkde-badge-nonfree");
        var tip: [300]u8 = undefined;
        nf.setTooltipText(backend.fitPrintZ(&tip, "{s}", .{if (app.free_reason.len > 0) app.free_reason else "The repository marks this package as not free software."}));
        nf.setHalign(.start);
        words.append(nf);
    }
    outer.append(words.as(gtk.Widget));
    outer.append(if (app.update_available)
        badge(common.tr("Update"), "dkde-badge-update")
    else if (app.installed)
        badge(common.tr("Installed"), "dkde-badge-installed")
    else
        badge(shortSource(app.source), null));
    return outer.as(gtk.Widget);
}

// ---- Home ----------------------------------------------------------------------------------------------------

const categories = [_]backend.Category{ .internet, .office, .graphics, .media, .games, .development, .system, .utilities };

fn onCategory(button: *gtk.Button, store: *Store) callconv(.c) void {
    const want = std.fmt.parseInt(usize, std.mem.span(button.as(gtk.Widget).getName()), 10) catch return;
    store.showCategory(want);
}

fn onUpdates(_: *gtk.Button, store: *Store) callconv(.c) void {
    store.showUpdates();
}

fn onUpdateAll(button: *gtk.Button, store: *Store) callconv(.c) void {
    store.updateAll();
    if (store.busy) button.as(gtk.Widget).setSensitive(0);
}

fn heading(box: *gtk.Box, text: [:0]const u8) void {
    const l = label(text, "dkde-store-heading");
    box.append(l.as(gtk.Widget));
}

fn flow(max: c_uint) *gtk.FlowBox {
    const grid = gtk.FlowBox.new();
    grid.setSelectionMode(.none);
    grid.setHomogeneous(1);
    grid.setMaxChildrenPerLine(max);
    grid.setMinChildrenPerLine(1);
    grid.setColumnSpacing(8);
    grid.setRowSpacing(8);
    return grid;
}

/// The page shown when no app is chosen.
pub fn home(store: *Store, box: *gtk.Box) void {
    if (store.apps.len == 0) {
        const wait = gtk.Box.new(.vertical, 12);
        wait.as(gtk.Widget).setValign(.center);
        wait.as(gtk.Widget).setVexpand(1);
        if (store.job != null) {
            const spinner = gtk.Spinner.new();
            spinner.start();
            spinner.as(gtk.Widget).setSizeRequest(32, 32);
            spinner.as(gtk.Widget).setHalign(.center);
            wait.append(spinner.as(gtk.Widget));
        }
        const text = gtk.Label.new(if (store.job != null) common.tr("Reading the package lists…") else if (store.problem_text.len > 0) store.problem_text else common.tr("No apps were found."));
        text.setWrap(1);
        text.as(gtk.Widget).addCssClass("dim-label");
        wait.append(text.as(gtk.Widget));
        box.append(wait.as(gtk.Widget));
        return;
    }

    const updates = backend.count(store.apps, .updates);
    if (updates > 0) {
        const banner = gtk.Box.new(.horizontal, 12);
        banner.as(gtk.Widget).addCssClass("dkde-store-banner");
        var b: [96]u8 = undefined;
        const text = label(backend.fitPrintZ(&b, "{s}: {d}", .{ common.tr("Updates available"), updates }), "heading");
        text.as(gtk.Widget).setHexpand(1);
        text.setEllipsize(.end);
        banner.append(text.as(gtk.Widget));
        const in_view = store.filter.view == .updates;
        const button = gtk.Button.newWithLabel(if (in_view) common.tr("Update all") else common.tr("Show"));
        if (in_view) button.as(gtk.Widget).addCssClass("suggested-action");
        button.as(gtk.Widget).setSensitive(@intFromBool(!in_view or !store.busy));
        _ = gtk.Button.signals.clicked.connect(button, *Store, if (in_view) &onUpdateAll else &onUpdates, store, .{});
        banner.append(button.as(gtk.Widget));
        box.append(banner.as(gtk.Widget));
    }

    // The first well-known app not yet installed leads the page.
    var lead: ?usize = null;
    for (featured) |want| if (featuredIndex(store.apps, want)) |i| {
        if (!store.apps[i].installed) {
            lead = i;
            break;
        }
    };
    if (lead) |index| {
        const app = store.apps[index];
        const hero = gtk.Box.new(.horizontal, 16);
        hero.as(gtk.Widget).addCssClass("dkde-store-hero");
        hero.append(iconFor(app, 72).as(gtk.Widget));
        const words = gtk.Box.new(.vertical, 4);
        words.as(gtk.Widget).setHexpand(1);
        words.as(gtk.Widget).setValign(.center);
        var nb: [160]u8 = undefined;
        words.append(cut(backend.fitPrintZ(&nb, "{s}", .{app.name}), "title-2", 24).as(gtk.Widget));
        var sb: [300]u8 = undefined;
        paragraph(words, backend.fitPrintZ(&sb, "{s}", .{app.summary}), null);
        const view = gtk.Button.newWithLabel(common.tr("View"));
        view.as(gtk.Widget).addCssClass("suggested-action");
        view.as(gtk.Widget).setHalign(.start);
        view.as(gtk.Widget).setMarginTop(6);
        var ib: [24]u8 = undefined;
        view.as(gtk.Widget).setName(backend.fitPrintZ(&ib, "{d}", .{index}));
        _ = gtk.Button.signals.clicked.connect(view, *Store, &onCard, store, .{});
        words.append(view.as(gtk.Widget));
        hero.append(words.as(gtk.Widget));
        box.append(hero.as(gtk.Widget));
    }

    const grid = flow(3);
    var found: usize = 0;
    for (featured) |want| {
        const index = featuredIndex(store.apps, want) orelse continue;
        if (index == lead) continue;
        const button = card(store.apps[index], index);
        _ = gtk.Button.signals.clicked.connect(button, *Store, &onCard, store, .{});
        grid.insert(button.as(gtk.Widget), -1);
        found += 1;
    }
    if (found > 0) {
        heading(box, common.tr("Featured apps"));
        box.append(grid.as(gtk.Widget));
    }

    heading(box, common.tr("Browse by category"));
    const chips = flow(4);
    for (categories) |c| {
        const button = gtk.Button.newWithLabel(c.label());
        button.as(gtk.Widget).addCssClass("dkde-chip");
        var ib: [24]u8 = undefined;
        button.as(gtk.Widget).setName(backend.fitPrintZ(&ib, "{d}", .{@intFromEnum(c)}));
        _ = gtk.Button.signals.clicked.connect(button, *Store, &onCategory, store, .{});
        chips.insert(button.as(gtk.Widget), -1);
    }
    box.append(chips.as(gtk.Widget));
}

// ---- an app's page -------------------------------------------------------------------------------------------

/// The desktop entry that starts an installed app: its Flatpak ID, or for a package its name or catalog icon.
fn launcher(app: backend.App) ?*giounix.DesktopAppInfo {
    for ([_][]const u8{ app.id, app.icon }) |stem| {
        if (stem.len == 0) continue;
        var buf: [300]u8 = undefined;
        const file = std.fmt.bufPrintSentinel(&buf, "{s}.desktop", .{stem}, 0) catch continue;
        if (giounix.DesktopAppInfo.new(file.ptr)) |info| return info;
    }
    return null;
}

fn onOpen(_: *gtk.Button, store: *Store) callconv(.c) void {
    const index = store.selected orelse return;
    if (index >= store.apps.len) return;
    const info = launcher(store.apps[index]) orelse return;
    defer info.as(gobject.Object).unref();
    var err: ?*glib.Error = null;
    if (info.as(gio.AppInfo).launch(null, null, &err) == 0) {
        common.dialogs.showError(store.window.as(gtk.Window), common.tr("The app could not be started"), if (err) |e| if (e.f_message) |m| std.mem.span(m) else null else null);
        if (err) |e| e.free();
    }
}

fn onInstall(button: *gtk.Button, store: *Store) callconv(.c) void {
    const index = store.selected orelse return;
    store.act(index, .install);
    if (store.busy) button.as(gtk.Widget).setSensitive(0);
}

fn onUpdate(button: *gtk.Button, store: *Store) callconv(.c) void {
    const index = store.selected orelse return;
    store.act(index, .upgrade);
    if (store.busy) button.as(gtk.Widget).setSensitive(0);
}

fn onRemove(_: *gtk.Button, store: *Store) callconv(.c) void {
    const index = store.selected orelse return;
    store.act(index, .remove);
}

fn onOtherSource(button: *gtk.ToggleButton, store: *Store) callconv(.c) void {
    // Only the choice that was switched on, and only the other source's.
    if (button.getActive() == 0) return;
    const index = std.fmt.parseInt(usize, std.mem.span(button.as(gtk.Widget).getName()), 10) catch return;
    if (store.selected != index) store.showLater(index);
}

fn fact(grid: *gtk.FlowBox, key: [:0]const u8, value: [:0]const u8) void {
    const box = gtk.Box.new(.vertical, 2);
    box.as(gtk.Widget).addCssClass("dkde-card");
    box.append(label(key, "dim-label").as(gtk.Widget));
    const v = cut(value, null, 24);
    v.as(gtk.Widget).setTooltipText(value);
    box.append(v.as(gtk.Widget));
    grid.insert(box.as(gtk.Widget), -1);
}

/// Where the picture at `url` is kept once fetched.
pub fn screenshotPath(buf: []u8, url: []const u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/dkde/store/shots/{x}", .{ std.mem.span(glib.getUserCacheDir()), std.hash.Wyhash.hash(0, url) }, 0) catch null;
}

fn joined(buf: []u8, items: []const []const u8) []const u8 {
    var n: usize = 0;
    for (items, 0..) |item, i| {
        const text = std.fmt.bufPrint(buf[n..], "{s}{s}", .{ if (i == 0) "" else "; ", item }) catch break;
        n += text.len;
    }
    return buf[0..n];
}

/// The licence of the package, what it means in plain words, and the repository's verdict on it being free.
fn licenceSection(box: *gtk.Box, a: backend.App) void {
    if (a.freedom == .nonfree) {
        heading(box, common.tr("Not free software"));
        var rb: [600]u8 = undefined;
        paragraph(box, backend.fitPrintZ(&rb, "{s}", .{if (a.free_reason.len > 0) a.free_reason else "The repository marks this package as not free software: you may not be able to study, change or share it."}), null);
    }
    if (a.license.len == 0) return;
    var part_buf: [8][]const u8 = undefined;
    const parts = licenses.parts(a.license, &part_buf);
    if (parts.len == 0) return;
    heading(box, common.tr("About the licence"));
    for (parts) |id| {
        var buf: [900]u8 = undefined;
        if (licenses.summaryFor(id)) |sum| {
            box.append(label(backend.fitPrintZ(&buf, "{s}", .{sum.name}), "heading").as(gtk.Widget));
            var about: [600]u8 = undefined;
            const note = licenses.versionNote(id);
            paragraph(box, backend.fitPrintZ(&about, "{s}{s}{s}", .{ sum.about, if (note.len > 0) " " else "", note }), null);
            var lines: [700]u8 = undefined;
            paragraph(box, backend.fitPrintZ(&lines, "You can: {s}.", .{joined(&buf, sum.permits)}), null);
            if (sum.requires.len > 0) paragraph(box, backend.fitPrintZ(&lines, "You must: {s}.", .{joined(&buf, sum.requires)}), null);
            paragraph(box, backend.fitPrintZ(&lines, "You may not hold the authors to: {s}.", .{joined(&buf, sum.forbids)}), "dim-label");
        } else {
            box.append(label(backend.fitPrintZ(&buf, "{s}", .{id}), "heading").as(gtk.Widget));
            paragraph(box, common.tr("The terms of this licence are the package's own: read its text before you use or share it."), null);
        }
        var url_buf: [200]u8 = undefined;
        if (!std.mem.startsWith(u8, id, "custom:")) {
            const link = gtk.LinkButton.newWithLabel(backend.fitPrintZ(&url_buf, "{s}", .{licenses.fullTextUrl(&buf, id)}), common.tr("Full text of the licence"));
            common.widgets.quietLink(link);
            link.as(gtk.Widget).setHalign(.start);
            box.append(link.as(gtk.Widget));
        }
    }
    paragraph(box, common.tr("A summary, not legal advice."), "dim-label");
}

pub fn detail(store: *Store, box: *gtk.Box, index: usize) void {
    const a = store.apps[index];
    var buf: [512]u8 = undefined;

    const head = gtk.Box.new(.horizontal, 16);
    const big = iconFor(a, 64);
    big.as(gtk.Widget).setValign(.start);
    head.append(big.as(gtk.Widget));
    const words = gtk.Box.new(.vertical, 4);
    words.as(gtk.Widget).setHexpand(1);
    paragraph(words, backend.fitPrintZ(&buf, "{s}", .{a.name}), "title-2");
    if (a.developer.len > 0) words.append(cut(backend.fitPrintZ(&buf, "{s}", .{a.developer}), "dim-label", 30).as(gtk.Widget));
    if (a.summary.len > 0) paragraph(words, backend.fitPrintZ(&buf, "{s}", .{a.summary}), null);
    head.append(words.as(gtk.Widget));
    box.append(head.as(gtk.Widget));

    // The buttons, on a line of their own so they are never squeezed out of a narrow window.
    const actions = gtk.Box.new(.horizontal, 8);
    if (a.installed) {
        if (launcher(a)) |info| {
            info.as(gobject.Object).unref();
            const open = gtk.Button.newWithLabel(common.tr("Open"));
            open.as(gtk.Widget).addCssClass("suggested-action");
            _ = gtk.Button.signals.clicked.connect(open, *Store, &onOpen, store, .{});
            actions.append(open.as(gtk.Widget));
        }
        if (a.update_available) {
            const update = gtk.Button.newWithLabel(common.tr("Update"));
            update.as(gtk.Widget).addCssClass("suggested-action");
            update.as(gtk.Widget).setSensitive(@intFromBool(!store.busy));
            _ = gtk.Button.signals.clicked.connect(update, *Store, &onUpdate, store, .{});
            actions.append(update.as(gtk.Widget));
        }
    }
    const main_button = gtk.Button.newWithLabel(if (a.installed) common.tr("Remove") else common.tr("Install"));
    main_button.as(gtk.Widget).addCssClass(if (a.installed) "destructive-action" else "suggested-action");
    main_button.as(gtk.Widget).setSensitive(@intFromBool(!store.busy));
    _ = gtk.Button.signals.clicked.connect(main_button, *Store, if (a.installed) &onRemove else &onInstall, store, .{});
    actions.append(main_button.as(gtk.Widget));

    if (backend.alsoOn(store.apps, index)) |other| {
        const choice = gtk.Box.new(.horizontal, 0);
        choice.as(gtk.Widget).addCssClass("linked");
        choice.as(gtk.Widget).setHexpand(1);
        choice.as(gtk.Widget).setHalign(.end);
        // Always in the same order, so a button does not move when it is pressed.
        const pair: [2]usize = if (@intFromEnum(a.source) < @intFromEnum(store.apps[other].source)) .{ index, other } else .{ other, index };
        var first: ?*gtk.ToggleButton = null;
        for (pair) |which| {
            const one = gtk.ToggleButton.newWithLabel(shortSource(store.apps[which].source));
            if (first) |f| one.setGroup(f) else first = one;
            var ib: [24]u8 = undefined;
            one.as(gtk.Widget).setName(backend.fitPrintZ(&ib, "{d}", .{which}));
            if (which == index) one.setActive(1);
            _ = gtk.ToggleButton.signals.toggled.connect(one, *Store, &onOtherSource, store, .{});
            choice.append(one.as(gtk.Widget));
        }
        actions.append(choice.as(gtk.Widget));
    }
    box.append(actions.as(gtk.Widget));

    if (a.screenshot.len > 0) {
        var path_buf: [500]u8 = undefined;
        if (screenshotPath(&path_buf, a.screenshot)) |path| {
            const picture = gtk.Picture.new();
            picture.setContentFit(.contain);
            picture.setCanShrink(1);
            picture.as(gtk.Widget).setSizeRequest(-1, 260);
            const frame = gtk.Box.new(.vertical, 0);
            frame.as(gtk.Widget).addCssClass("dkde-store-shot");
            picture.as(gtk.Widget).setHexpand(1);
            frame.append(picture.as(gtk.Widget));
            box.append(frame.as(gtk.Widget));
            store.showScreenshot(picture, path, a.screenshot);
        }
    }

    const facts = flow(4);
    if (a.source == .apk) fact(facts, common.tr("Package"), backend.fitPrintZ(&buf, "{s}", .{a.id}));
    if (a.version.len > 0) fact(facts, common.tr("Version"), backend.fitPrintZ(&buf, "{s}", .{a.version}));
    if (a.size_kb > 0) fact(facts, common.tr("Size"), sizeText(&buf, a.size_kb));
    if (a.license.len > 0) fact(facts, common.tr("License"), backend.fitPrintZ(&buf, "{s}", .{a.license}));
    fact(facts, common.tr("Source"), backend.fitPrintZ(&buf, "{s}", .{a.source.label()}));
    box.append(facts.as(gtk.Widget));

    licenceSection(box, a);

    if (a.description.len > 0 and !std.mem.eql(u8, a.description, a.summary)) {
        heading(box, common.tr("About"));
        var long: [4096]u8 = undefined;
        paragraph(box, backend.fitPrintZ(&long, "{s}", .{a.description}), null);
    }

    if (std.mem.startsWith(u8, a.homepage, "https://") or std.mem.startsWith(u8, a.homepage, "http://")) {
        const link = gtk.LinkButton.newWithLabel(backend.fitPrintZ(&buf, "{s}", .{a.homepage}), common.tr("Website"));
        common.widgets.quietLink(link);
        link.as(gtk.Widget).setHalign(.start);
        link.as(gtk.Widget).setTooltipText(backend.fitPrintZ(&buf, "{s}", .{a.homepage}));
        box.append(link.as(gtk.Widget));
    }
}

test "sizes read well" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("400 kB", sizeText(&b, 400));
    try std.testing.expectEqualStrings("53 MB", sizeText(&b, 53_000));
    try std.testing.expectEqualStrings("1.2 GB", sizeText(&b, 1_250_000));
}
