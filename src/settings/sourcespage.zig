// SPDX-License-Identifier: GPL-2.0-or-later
//! The Software sources page (Apps, in Settings): where dkde-store gets its packages. The apk
//! repositories live in /etc/apk/repositories and the Flatpak remotes in the system's Flatpak
//! configuration; both need the administrator, so every change goes through `common.elevate`
//! (the padlock in the header covers it). Nothing is written without a click on Add or Remove.
//!
//! apk: the file is read and rewritten whole, so its comments and the disc line stay; only the
//! line that was added or removed changes. Flatpak: `flatpak remote-add` and `remote-delete`
//! on the system installation.

const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const common = @import("common");

const win = @import("window.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;
const t = common.tr;

pub const apk_file = "/etc/apk/repositories";
pub const flathub_url = "https://dl.flathub.org/repo/flathub.flatpakrepo";

// ---- text handling (tested below) ---------------------------------------------------------------

/// The repositories in the file: the lines that are not empty and not comments, trimmed.
pub fn repositoryLines(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        try out.append(a, line);
    }
    return out.toOwnedSlice(a);
}

/// `text` without the line `line` (compared trimmed); everything else, comments included, stays.
pub fn withoutLine(a: std.mem.Allocator, text: []const u8, line: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r"), line)) continue;
        if (!first) try out.append(a, '\n');
        first = false;
        try out.appendSlice(a, raw);
    }
    return out.toOwnedSlice(a);
}

/// `text` with `line` added at the end (after a newline if the file did not end with one).
pub fn withLine(a: std.mem.Allocator, text: []const u8, line: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, text);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
    try out.appendSlice(a, line);
    try out.append(a, '\n');
    return out.toOwnedSlice(a);
}

/// A repository line apk accepts and this page will write: an optional `@tag`, then an http(s) URL or an
/// absolute path, with no spaces inside either.
pub fn validRepository(line: []const u8) bool {
    var rest = line;
    if (rest.len == 0) return false;
    if (rest[0] == '@') {
        const space = std.mem.indexOfAny(u8, rest, " \t") orelse return false;
        if (space == 1) return false;
        // The tag is written to the file as it is: no newline or other control byte may ride in it.
        for (rest[0..space]) |c| if (c < ' ' or c == 0x7f) return false;
        rest = std.mem.trim(u8, rest[space..], " \t");
    }
    if (rest.len == 0) return false;
    for (rest) |c| if (c <= ' ' or c == 0x7f) return false;
    return std.mem.startsWith(u8, rest, "http://") or std.mem.startsWith(u8, rest, "https://") or rest[0] == '/';
}

pub fn validRemoteName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    // Not "-": a name that starts with one would be taken for an option of flatpak.
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return false;
    }
    return true;
}

pub fn validRemoteUrl(url: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |c| if (c <= ' ' or c == 0x7f) return false;
    return std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "file:///");
}

pub const Remote = struct { name: []const u8, url: []const u8 };

/// `flatpak remotes --columns=name,url`: tab-separated, no header.
pub fn parseRemotes(a: std.mem.Allocator, text: []const u8) ![]Remote {
    var out: std.ArrayList(Remote) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r");
        if (line.len == 0) continue;
        var cols = std.mem.splitScalar(u8, line, '\t');
        const name = std.mem.trim(u8, cols.next() orelse continue, " ");
        const url = std.mem.trim(u8, cols.next() orelse "", " ");
        if (name.len == 0) continue;
        try out.append(a, .{ .name = name, .url = url });
    }
    return out.toOwnedSlice(a);
}

test "repository lines keep comments and the rest" {
    const a = std.testing.allocator;
    const text = "# header\n\n@cdrom /mnt/cdrom/Packages.adb\nhttp://h:8080/x86_64/Packages.adb\n";
    const lines = try repositoryLines(a, text);
    defer a.free(lines);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("@cdrom /mnt/cdrom/Packages.adb", lines[0]);

    const removed = try withoutLine(a, text, "http://h:8080/x86_64/Packages.adb");
    defer a.free(removed);
    try std.testing.expectEqualStrings("# header\n\n@cdrom /mnt/cdrom/Packages.adb\n", removed);

    const added = try withLine(a, "# header", "https://x/y/Packages.adb");
    defer a.free(added);
    try std.testing.expectEqualStrings("# header\nhttps://x/y/Packages.adb\n", added);
    const into_empty = try withLine(a, "", "/srv/Packages.adb");
    defer a.free(into_empty);
    try std.testing.expectEqualStrings("/srv/Packages.adb\n", into_empty);
}

test "what may be added" {
    try std.testing.expect(validRepository("http://192.168.0.160:8080/x86_64/Packages.adb"));
    try std.testing.expect(validRepository("@cdrom /mnt/cdrom/data/apks/x86_64/Packages.adb"));
    try std.testing.expect(validRepository("/srv/repo/Packages.adb"));
    try std.testing.expect(!validRepository(""));
    try std.testing.expect(!validRepository("ftp://x/Packages.adb"));
    try std.testing.expect(!validRepository("http://x y/Packages.adb"));
    try std.testing.expect(!validRepository("http://x/a\nhttp://evil/b"));
    try std.testing.expect(!validRepository("@ http://x/Packages.adb"));
    try std.testing.expect(!validRepository("@tag"));
    try std.testing.expect(!validRepository("@a\nhttp://evil/b http://x/Packages.adb"));
    try std.testing.expect(validRemoteName("flathub"));
    try std.testing.expect(validRemoteName("my-remote_2.beta"));
    try std.testing.expect(!validRemoteName(""));
    try std.testing.expect(!validRemoteName("--user"));
    try std.testing.expect(!validRemoteName("--no-gpg-verify"));
    try std.testing.expect(!validRemoteName("-x"));
    try std.testing.expect(!validRemoteName(".hidden"));
    try std.testing.expect(!validRemoteName("a b"));
    try std.testing.expect(validRemoteUrl("https://dl.flathub.org/repo/flathub.flatpakrepo"));
    try std.testing.expect(!validRemoteUrl("-oFoo"));
    try std.testing.expect(!validRemoteUrl("https://a b"));
}

test "remotes" {
    const a = std.testing.allocator;
    const list = try parseRemotes(a, "flathub\thttps://dl.flathub.org/repo/\nlocal\t\n\n");
    defer a.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("flathub", list[0].name);
    try std.testing.expectEqualStrings("https://dl.flathub.org/repo/", list[0].url);
    try std.testing.expectEqualStrings("", list[1].url);
}

// ---- the page -------------------------------------------------------------------------------------

pub const SourcesPage = struct {
    window: *SettingsWindow,
    guard: *common.proc.Guard(SourcesPage),
    closed: bool = false,
    /// A write of /etc/apk/repositories is waiting or running: no second one may be built from the same text.
    apk_busy: bool = false,
    /// The file could not be read (not merely missing): Add and Remove stay off so nothing is written over it.
    apk_unreadable: bool = false,
    /// /etc/apk/repositories as read (owned), "" when there is none.
    apk_text: []u8 = &.{},
    apk_list: *gtk.ListBox,
    apk_entry: *gtk.Entry,
    apk_status: *gtk.Label,
    fp_list: *gtk.ListBox,
    fp_name: *gtk.Entry,
    fp_url: *gtk.Entry,
    fp_status: *gtk.Label,
    fp_remotes: []Remote = &.{},
    fp_text: []u8 = &.{},

    const RowCtx = struct { page: *SourcesPage, text: [:0]u8 };

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = SettingsWindow.newPage(t("Software sources"));
        const self = gpa.create(SourcesPage) catch @panic("OOM");
        self.* = .{
            .window = window,
            .guard = undefined,
            .apk_list = gtk.ListBox.new(),
            .apk_entry = gtk.Entry.new(),
            .apk_status = gtk.Label.new(""),
            .fp_list = gtk.ListBox.new(),
            .fp_name = gtk.Entry.new(),
            .fp_url = gtk.Entry.new(),
            .fp_status = gtk.Label.new(""),
        };
        self.guard = common.proc.Guard(SourcesPage).create(self);
        _ = gtk.Widget.signals.destroy.connect(page, *SourcesPage, &onDestroy, self, .{});

        const intro = gtk.Label.new(t("Where Software finds apps. Changing a source needs the administrator password; the padlock at the top of this window keeps it for a while."));
        intro.setXalign(0);
        intro.setWrap(1);
        intro.as(gtk.Widget).addCssClass("dim-label");
        page.append(intro.as(gtk.Widget));

        // apk
        _ = heading(page, t("System packages (apk)"));
        note(page, t("One repository per line in /etc/apk/repositories: the address of a Packages.adb, a folder, or a mounted disc. Software reads the catalog.json that sits beside it to tell apps from libraries."));
        self.apk_list.setSelectionMode(.none);
        self.apk_list.as(gtk.Widget).addCssClass("boxed-list");
        page.append(self.apk_list.as(gtk.Widget));
        self.apk_entry.setPlaceholderText(t("http://host:8080/x86_64/Packages.adb"));
        _ = gtk.Entry.signals.activate.connect(self.apk_entry, *SourcesPage, &onApkActivate, self, .{});
        const apk_add = gtk.Button.newWithLabel(t("Add repository"));
        apk_add.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(apk_add, *SourcesPage, &onApkAdd, self, .{});
        self.apk_entry.as(gtk.Widget).setHexpand(1);
        common.elevate.gate(apk_add.as(gtk.Widget));
        const apk_bar = gtk.Box.new(.horizontal, 6);
        apk_bar.append(self.apk_entry.as(gtk.Widget));
        apk_bar.append(apk_add.as(gtk.Widget));
        page.append(apk_bar.as(gtk.Widget));
        statusLine(page, self.apk_status);

        // Flatpak
        const fp_head = heading(page, t("Flatpak"));
        fp_head.as(gtk.Widget).setMarginTop(18);
        note(page, t("Remotes of the system-wide Flatpak installation (for every user)."));
        self.fp_list.setSelectionMode(.none);
        self.fp_list.as(gtk.Widget).addCssClass("boxed-list");
        page.append(self.fp_list.as(gtk.Widget));
        self.fp_name.setPlaceholderText(t("Name, e.g. flathub"));
        self.fp_url.setPlaceholderText(t("Address of the remote or its .flatpakrepo file"));
        self.fp_url.as(gtk.Widget).setHexpand(1);
        _ = gtk.Entry.signals.activate.connect(self.fp_url, *SourcesPage, &onFpActivate, self, .{});
        const fp_add = gtk.Button.newWithLabel(t("Add remote"));
        fp_add.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(fp_add, *SourcesPage, &onFpAdd, self, .{});
        common.elevate.gate(fp_add.as(gtk.Widget));
        const fp_bar = gtk.Box.new(.horizontal, 6);
        fp_bar.append(self.fp_name.as(gtk.Widget));
        fp_bar.append(self.fp_url.as(gtk.Widget));
        fp_bar.append(fp_add.as(gtk.Widget));
        page.append(fp_bar.as(gtk.Widget));
        const flathub = gtk.Button.newWithLabel(t("Add Flathub"));
        flathub.as(gtk.Widget).setHalign(.start);
        common.elevate.gate(flathub.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(flathub, *SourcesPage, &onAddFlathub, self, .{});
        page.append(flathub.as(gtk.Widget));
        statusLine(page, self.fp_status);

        self.readApk();
        self.readFlatpak();
        return page;
    }

    fn heading(page: *gtk.Box, text: [:0]const u8) *gtk.Label {
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.as(gtk.Widget).addCssClass("title-4");
        page.append(label.as(gtk.Widget));
        return label;
    }

    fn note(page: *gtk.Box, text: [:0]const u8) void {
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.setWrap(1);
        label.as(gtk.Widget).addCssClass("dim-label");
        page.append(label.as(gtk.Widget));
    }

    fn statusLine(page: *gtk.Box, label: *gtk.Label) void {
        label.setXalign(0);
        label.setWrap(1);
        label.as(gtk.Widget).addCssClass("dim-label");
        page.append(label.as(gtk.Widget));
    }

    fn onDestroy(_: *gtk.Box, self: *SourcesPage) callconv(.c) void {
        self.closed = true;
        self.guard.kill();
        // An elevated change may still be running with its callback pointing here.
        common.elevate.whenIdle(freePage, self);
    }

    fn freePage(data: *anyopaque) void {
        const self: *SourcesPage = @ptrCast(@alignCast(data));
        if (self.apk_text.len > 0) gpa.free(self.apk_text);
        if (self.fp_remotes.len > 0) gpa.free(self.fp_remotes);
        if (self.fp_text.len > 0) gpa.free(self.fp_text);
        gpa.destroy(self);
    }

    fn margins(w: *gtk.Widget, n: c_int) void {
        w.setMarginTop(n);
        w.setMarginBottom(n);
        w.setMarginStart(n);
        w.setMarginEnd(n);
    }

    fn clear(list: *gtk.ListBox) void {
        common.widgets.clear(list);
    }

    // ---- apk ----

    fn readApk(self: *SourcesPage) void {
        if (self.apk_text.len > 0) gpa.free(self.apk_text);
        self.apk_text = &.{};
        clear(self.apk_list);
        if (!common.proc.hasProgram("apk")) {
            self.apk_status.setText(t("apk is not installed on this system."));
            return;
        }
        self.apk_unreadable = false;
        const text = readRepositories() catch |e| {
            self.apk_unreadable = true;
            var eb: [300]u8 = undefined;
            self.apk_status.setText(std.fmt.bufPrintSentinel(&eb, "{s} ({s})", .{ t("The repository list could not be read, so it is not changed here"), @errorName(e) }, 0) catch t("The repository list could not be read."));
            return;
        };
        self.apk_text = text;
        const lines = repositoryLines(gpa, text) catch return;
        defer gpa.free(lines);
        if (lines.len == 0) {
            const none = gtk.Label.new(t("No repository is set."));
            margins(none.as(gtk.Widget), 12);
            none.as(gtk.Widget).addCssClass("dim-label");
            self.apk_list.append(none.as(gtk.Widget));
        }
        for (lines) |line| self.apk_list.append(self.rowFor(line, onApkRemove).as(gtk.Widget));
    }

    /// The file now (owned); "" when it does not exist. Any other failure is an error, never "empty".
    fn readRepositories() ![]u8 {
        if (try common.fsio.readFile(gpa, apk_file, 1 << 20)) |text| return text;
        return try gpa.dupe(u8, "");
    }

    /// The text to build an edit from: read again now, so a change made since the page opened (by another tool, or
    /// by the write before) is kept. Null (and a message) when an edit must not go ahead.
    fn textForEdit(self: *SourcesPage) ?[]u8 {
        if (self.apk_busy) {
            self.apk_status.setText(t("Wait for the change in progress to finish."));
            return null;
        }
        if (self.apk_unreadable) {
            self.apk_status.setText(t("The repository list could not be read, so it is not changed here."));
            return null;
        }
        return readRepositories() catch {
            self.apk_status.setText(t("The repository list could not be read, so it is not changed here."));
            return null;
        };
    }

    fn rowFor(self: *SourcesPage, text: []const u8, comptime onRemove: fn (*gtk.Button, *RowCtx) callconv(.c) void) *gtk.Box {
        const row = gtk.Box.new(.horizontal, 12);
        margins(row.as(gtk.Widget), 8);
        const z = gpa.dupeSentinel(u8, text, 0) catch @panic("OOM");
        const label = gtk.Label.new(z);
        label.setXalign(0);
        label.setSelectable(1);
        label.setEllipsize(.middle);
        label.as(gtk.Widget).setHexpand(1);
        row.append(label.as(gtk.Widget));
        const ctx = gpa.create(RowCtx) catch @panic("OOM");
        ctx.* = .{ .page = self, .text = z };
        _ = gtk.Widget.signals.destroy.connect(row, *RowCtx, &onRowDestroy, ctx, .{});
        const remove = gtk.Button.newWithLabel(t("Remove"));
        remove.as(gtk.Widget).addCssClass("destructive-action");
        _ = gtk.Button.signals.clicked.connect(remove, *RowCtx, &onRemove, ctx, .{});
        row.append(remove.as(gtk.Widget));
        return row;
    }

    fn onRowDestroy(_: *gtk.Box, ctx: *RowCtx) callconv(.c) void {
        gpa.free(ctx.text);
        gpa.destroy(ctx);
    }

    fn onApkActivate(_: *gtk.Entry, self: *SourcesPage) callconv(.c) void {
        self.addApk();
    }

    fn onApkAdd(_: *gtk.Button, self: *SourcesPage) callconv(.c) void {
        self.addApk();
    }

    fn addApk(self: *SourcesPage) void {
        const line = std.mem.trim(u8, std.mem.span(self.apk_entry.as(gtk.Editable).getText()), " \t");
        if (!validRepository(line)) {
            self.apk_status.setText(t("That is not a repository: use an http(s) address or a full path to a Packages.adb, optionally after @tag and a space."));
            return;
        }
        const current = self.textForEdit() orelse return;
        defer gpa.free(current);
        const lines = repositoryLines(gpa, current) catch return;
        defer gpa.free(lines);
        for (lines) |l| if (std.mem.eql(u8, l, line)) {
            self.apk_status.setText(t("That repository is already in the list."));
            return;
        };
        const next = withLine(gpa, current, line) catch return;
        defer gpa.free(next);
        self.writeApk(next, t("Add an apk repository."));
    }

    fn onApkRemove(_: *gtk.Button, ctx: *RowCtx) callconv(.c) void {
        const self = ctx.page;
        const current = self.textForEdit() orelse return;
        defer gpa.free(current);
        const next = withoutLine(gpa, current, ctx.text) catch return;
        defer gpa.free(next);
        self.writeApk(next, t("Remove an apk repository."));
    }

    /// Writes the whole file through a temporary one (a reader never sees half of it), then reads the index again.
    fn writeApk(self: *SourcesPage, text: []const u8, reason: [:0]const u8) void {
        self.apk_status.setText(t("Waiting for the administrator…"));
        self.apk_busy = true;
        const script = "cat > " ++ apk_file ++ ".dkde && chmod 644 " ++ apk_file ++ ".dkde && mv " ++ apk_file ++ ".dkde " ++ apk_file ++ " && apk update";
        common.elevate.run(self.window.window.as(gtk.Window), reason, &.{ "sh", "-c", script }, text, SourcesPage, onApkDone, self);
    }

    fn onApkDone(self: *SourcesPage, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) return;
        self.apk_busy = false;
        var buf: [400]u8 = undefined;
        switch (outcome) {
            .ok => {
                self.apk_entry.as(gtk.Editable).setText("");
                self.apk_status.setText(t("Saved, and the package index was updated."));
            },
            .cancelled => self.apk_status.setText(""),
            // The file is replaced before `apk update` runs, so a failure here may still have saved it.
            .failed => self.apk_status.setText(std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ t("Not completed (the list may have been saved; the index could not be updated)"), message }, 0) catch t("Not completed.")),
        }
        self.readApk();
    }

    // ---- Flatpak ----

    fn readFlatpak(self: *SourcesPage) void {
        clear(self.fp_list);
        if (self.fp_remotes.len > 0) gpa.free(self.fp_remotes);
        self.fp_remotes = &.{};
        if (!common.proc.hasProgram("flatpak")) {
            self.fp_status.setText(t("Flatpak is not installed on this system."));
            return;
        }
        common.proc.run(SourcesPage, self.guard, &.{ "flatpak", "remotes", "--system", "--columns=name,url" }, onRemotes);
    }

    fn onRemotes(self: *SourcesPage, ok: bool, out: []const u8) void {
        clear(self.fp_list);
        if (!ok) {
            self.fp_status.setText(t("Could not read the Flatpak remotes."));
            return;
        }
        if (self.fp_text.len > 0) gpa.free(self.fp_text);
        self.fp_text = gpa.dupe(u8, out) catch return;
        const remotes = parseRemotes(gpa, self.fp_text) catch return;
        if (self.fp_remotes.len > 0) gpa.free(self.fp_remotes);
        self.fp_remotes = remotes;
        if (remotes.len == 0) {
            const none = gtk.Label.new(t("No remote is set up."));
            margins(none.as(gtk.Widget), 12);
            none.as(gtk.Widget).addCssClass("dim-label");
            self.fp_list.append(none.as(gtk.Widget));
        }
        for (remotes) |r| {
            var buf: [600]u8 = undefined;
            const shown = std.fmt.bufPrint(&buf, "{s}   {s}", .{ r.name, r.url }) catch r.name;
            self.fp_list.append(self.rowFor(shown, onFpRemove).as(gtk.Widget));
        }
    }

    fn nameFor(ctx: *RowCtx) ?[]const u8 {
        // The shown text is "name   url": the name is the part before the first space.
        const end = std.mem.indexOfScalar(u8, ctx.text, ' ') orelse ctx.text.len;
        return ctx.text[0..end];
    }

    fn onFpActivate(_: *gtk.Entry, self: *SourcesPage) callconv(.c) void {
        self.addFlatpak();
    }

    fn onFpAdd(_: *gtk.Button, self: *SourcesPage) callconv(.c) void {
        self.addFlatpak();
    }

    fn onAddFlathub(_: *gtk.Button, self: *SourcesPage) callconv(.c) void {
        self.runFlatpak(&.{ "flatpak", "remote-add", "--system", "--if-not-exists", "flathub", flathub_url }, t("Add the Flathub remote."));
    }

    fn addFlatpak(self: *SourcesPage) void {
        const name = std.mem.trim(u8, std.mem.span(self.fp_name.as(gtk.Editable).getText()), " \t");
        const url = std.mem.trim(u8, std.mem.span(self.fp_url.as(gtk.Editable).getText()), " \t");
        if (!validRemoteName(name)) {
            self.fp_status.setText(t("The name may use letters, digits, - _ and . only."));
            return;
        }
        if (!validRemoteUrl(url)) {
            self.fp_status.setText(t("The address must start with https:// (or http://, file:///) and have no spaces."));
            return;
        }
        // `--if-not-exists` would change nothing for a used name and still report success.
        for (self.fp_remotes) |r| if (std.mem.eql(u8, r.name, name)) {
            self.fp_status.setText(t("A remote of this name is set up already. Remove it first, or use another name."));
            return;
        };
        self.runFlatpak(&.{ "flatpak", "remote-add", "--system", "--if-not-exists", name, url }, t("Add a Flatpak remote."));
    }

    fn onFpRemove(_: *gtk.Button, ctx: *RowCtx) callconv(.c) void {
        const name = nameFor(ctx) orelse return;
        if (!validRemoteName(name)) return;
        // Without --force flatpak refuses while apps from the remote are installed, and says so.
        ctx.page.runFlatpak(&.{ "flatpak", "remote-delete", "--system", name }, t("Remove a Flatpak remote."));
    }

    fn runFlatpak(self: *SourcesPage, argv: []const []const u8, reason: [:0]const u8) void {
        self.fp_status.setText(t("Waiting for the administrator…"));
        common.elevate.run(self.window.window.as(gtk.Window), reason, argv, "", SourcesPage, onFpDone, self);
    }

    fn onFpDone(self: *SourcesPage, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) return;
        var buf: [400]u8 = undefined;
        switch (outcome) {
            .ok => {
                self.fp_name.as(gtk.Editable).setText("");
                self.fp_url.as(gtk.Editable).setText("");
                self.fp_status.setText(t("Done."));
            },
            .cancelled => self.fp_status.setText(""),
            .failed => self.fp_status.setText(std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ t("Not completed"), message }, 0) catch t("Not completed.")),
        }
        self.readFlatpak();
    }
};
