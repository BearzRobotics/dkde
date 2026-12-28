// SPDX-License-Identifier: GPL-2.0-or-later
//! The editor's side panels, as in Kate and gedit: a folder tree on the
//! left (F9) and the results of Find in Files at the bottom.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const textfile = @import("textfile.zig");
const search = @import("search.zig");
const replacefiles = @import("replacefiles.zig");

/// The command line of one Find in Files search. Every piece it allocated is released by `deinit`.
const GrepArgs = struct {
    gpa: std.mem.Allocator,
    strings: std.ArrayList([:0]u8) = .empty,
    list: std.ArrayList(?[*:0]const u8) = .empty,
    argv: []const ?[*:0]const u8 = &.{},

    const Options = struct { ignore_case: bool, word: bool, regex: bool };
    const skipped = [_][]const u8{ ".git", ".hg", ".svn", "node_modules", ".zig-cache", "zig-out", "zig-pkg", "__pycache__", "target", ".cache" };

    fn build(gpa: std.mem.Allocator, needle: []const u8, folder: [:0]const u8, o: Options) !GrepArgs {
        var self: GrepArgs = .{ .gpa = gpa };
        errdefer self.deinit();
        try self.list.appendSlice(gpa, &.{ "grep", "-rnIZ", "--color=never" });
        if (o.ignore_case) try self.list.append(gpa, "-i");
        if (o.word) try self.list.append(gpa, "-w");
        try self.list.append(gpa, if (o.regex) "-E" else "-F");
        for (skipped) |d| try self.add(try std.fmt.allocPrintSentinel(gpa, "--exclude-dir={s}", .{d}, 0));
        try self.list.append(gpa, "-e");
        try self.add(try gpa.dupeSentinel(u8, needle, 0));
        try self.list.appendSlice(gpa, &.{ "--", folder.ptr, null });
        self.argv = self.list.items;
        return self;
    }

    fn add(self: *GrepArgs, owned: [:0]u8) !void {
        self.strings.append(self.gpa, owned) catch |e| {
            self.gpa.free(owned);
            return e;
        };
        try self.list.append(self.gpa, owned.ptr);
    }

    fn deinit(self: *GrepArgs) void {
        for (self.strings.items) |x| self.gpa.free(x);
        self.strings.deinit(self.gpa);
        self.list.deinit(self.gpa);
    }
};

test "a search for text that looks like an option is passed whole" {
    var args = try GrepArgs.build(std.testing.allocator, "--exclude-dir=x", "/tmp", .{ .ignore_case = true, .word = false, .regex = false });
    defer args.deinit();
    var found = false;
    for (args.argv, 0..) |a, i| {
        const arg = a orelse continue;
        if (std.mem.eql(u8, std.mem.span(arg), "--exclude-dir=x")) {
            found = true;
            try std.testing.expectEqualStrings("-e", std.mem.span(args.argv[i - 1].?));
        }
    }
    try std.testing.expect(found);
    try std.testing.expect(args.argv[args.argv.len - 1] == null);
}

/// True when `path`, as grep printed it for a search of `folder`, lies under that folder and does not climb out.
fn hitInside(folder: []const u8, path: []const u8) bool {
    if (folder.len == 0 or !std.mem.startsWith(u8, path, folder) or path.len <= folder.len) return false;
    const rest = path[folder.len..];
    // "/a/b" and "/a/b/" both name the folder; the next piece must start a name.
    if (rest[0] != '/' and folder[folder.len - 1] != '/') return false;
    var parts = std.mem.splitScalar(u8, rest, '/');
    while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
    return true;
}

test "a hit must be under the searched folder" {
    try std.testing.expect(hitInside("/home/u/p", "/home/u/p/src/a.zig"));
    try std.testing.expect(hitInside("/home/u/p/", "/home/u/p/a.zig"));
    try std.testing.expect(!hitInside("/home/u/p", "/home/u/p"));
    try std.testing.expect(!hitInside("/home/u/p", "/home/u/pp/a.zig"));
    try std.testing.expect(!hitInside("/home/u/p", "/etc/passwd"));
    try std.testing.expect(!hitInside("/home/u/p", "/home/u/p/../../.bashrc"));
    try std.testing.expect(hitInside("/home/u/p", "/home/u/p/..a/b"));
    try std.testing.expect(!hitInside("", "/etc/passwd"));
}

const Editor = @import("editor.zig").Editor;

const attributes = "standard::name,standard::display-name,standard::type,standard::icon,standard::is-hidden";

fn fileOf(info: *gio.FileInfo) ?*gio.File {
    const obj = info.getAttributeObject("standard::file") orelse return null;
    return @ptrCast(@alignCast(obj));
}

// ---- folder tree -------------------------------------------------------------

pub const FilePanel = struct {
    editor: *Editor,
    box: *gtk.Box,
    title: *gtk.Label,
    list: *gtk.ListView,
    tree: ?*gtk.TreeListModel = null,
    root: ?*gio.File = null,

    pub fn create(editor: *Editor) !*FilePanel {
        const self = try editor.allocator.create(FilePanel);
        self.* = .{
            .editor = editor,
            .box = gtk.Box.new(.vertical, 0),
            .title = gtk.Label.new(""),
            .list = gtk.ListView.new(null, null),
        };
        const head = gtk.Box.new(.horizontal, 2);
        head.as(gtk.Widget).setMarginStart(6);
        head.as(gtk.Widget).setMarginEnd(4);
        head.as(gtk.Widget).setMarginTop(4);
        head.as(gtk.Widget).setMarginBottom(4);
        self.title.setEllipsize(.start);
        self.title.setXalign(0);
        self.title.as(gtk.Widget).setHexpand(1);
        self.title.as(gtk.Widget).addCssClass("heading");
        head.append(self.title.as(gtk.Widget));
        head.append(self.headButton("go-up-symbolic", "Parent folder", onUp));
        head.append(self.headButton("go-home-symbolic", "Home folder", onHome));
        head.append(self.headButton("go-jump-symbolic", "The open file's folder", onActiveFolder));

        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, ?*anyopaque, &onSetup, null, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, ?*anyopaque, &onBind, null, .{});
        self.list.setFactory(factory.as(gtk.ListItemFactory));
        factory.as(gobject.Object).unref();
        _ = gtk.ListView.signals.activate.connect(self.list, *FilePanel, &onActivate, self, .{});
        self.list.as(gtk.Widget).addCssClass("navigation-sidebar");

        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(self.list.as(gtk.Widget));
        scroller.setPolicy(.never, .automatic);
        scroller.as(gtk.Widget).setVexpand(1);
        self.box.append(head.as(gtk.Widget));
        self.box.append(scroller.as(gtk.Widget));
        self.box.as(gtk.Widget).setSizeRequest(200, -1);
        self.box.as(gtk.Widget).setVisible(0);
        return self;
    }

    fn headButton(self: *FilePanel, icon: [:0]const u8, comptime tip: [:0]const u8, comptime handler: fn (*gtk.Button, *FilePanel) callconv(.c) void) *gtk.Widget {
        const button = gtk.Button.newFromIconName(icon);
        button.setHasFrame(0);
        button.as(gtk.Widget).setTooltipText(common.tr(tip));
        _ = gtk.Button.signals.clicked.connect(button, *FilePanel, &handler, self, .{});
        return button.as(gtk.Widget);
    }

    pub fn destroy(self: *FilePanel) void {
        if (self.root) |r| r.as(gobject.Object).unref();
        self.editor.allocator.destroy(self);
    }

    pub fn widget(self: *FilePanel) *gtk.Widget {
        return self.box.as(gtk.Widget);
    }

    /// Shows the folder `path` at the top of the tree.
    pub fn setRoot(self: *FilePanel, path: []const u8) void {
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return;
        const file = gio.File.newForPath(z);
        if (self.root) |r| r.as(gobject.Object).unref();
        self.root = file;
        const model = folderModel(file);
        const tree = gtk.TreeListModel.new(model, 0, 0, &childModel, null, null);
        const sel = gtk.SingleSelection.new(tree.as(gio.ListModel));
        self.list.setModel(sel.as(gtk.SelectionModel));
        sel.as(gobject.Object).unref();
        self.tree = tree;
        const base = std.fs.path.basename(path);
        self.title.as(gtk.Widget).setTooltipText(z);
        var title_buf: [256]u8 = undefined;
        self.title.setText(std.fmt.bufPrintSentinel(&title_buf, "{s}", .{if (base.len > 0) base else path}, 0) catch "");
    }

    pub fn rootPath(self: *FilePanel, buf: *[4096]u8) ?[]const u8 {
        const r = self.root orelse return null;
        const p = r.getPath() orelse return null;
        defer glib.free(p);
        const s = std.mem.span(p);
        if (s.len > buf.len) return null;
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }

    /// A folder's entries: hidden ones left out, folders first, by name.
    fn folderModel(file: *gio.File) *gio.ListModel {
        const dir = gtk.DirectoryList.new(attributes, file);
        const filter = gtk.CustomFilter.new(&keep, null, null);
        const filtered = gtk.FilterListModel.new(dir.as(gio.ListModel), filter.as(gtk.Filter));
        const sorter = gtk.CustomSorter.new(&order, null, null);
        const sorted = gtk.SortListModel.new(filtered.as(gio.ListModel), sorter.as(gtk.Sorter));
        return sorted.as(gio.ListModel);
    }

    fn keep(item: *gobject.Object, _: ?*anyopaque) callconv(.c) c_int {
        const info: *gio.FileInfo = @ptrCast(@alignCast(item));
        return @intFromBool(info.getIsHidden() == 0);
    }

    fn order(a: ?*const anyopaque, b: ?*const anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const ia: *gio.FileInfo = @ptrCast(@alignCast(@constCast(a.?)));
        const ib: *gio.FileInfo = @ptrCast(@alignCast(@constCast(b.?)));
        const da = ia.getFileType() == .directory;
        const db = ib.getFileType() == .directory;
        if (da != db) return if (da) -1 else 1;
        const r = glib.utf8Collate(ia.getDisplayName(), ib.getDisplayName());
        return if (r < 0) -1 else if (r > 0) @as(c_int, 1) else 0;
    }

    fn childModel(item: *gobject.Object, _: ?*anyopaque) callconv(.c) ?*gio.ListModel {
        const info: *gio.FileInfo = @ptrCast(@alignCast(item));
        if (info.getFileType() != .directory) return null;
        const file = fileOf(info) orelse return null;
        return folderModel(file);
    }

    fn onSetup(_: *gtk.SignalListItemFactory, obj: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
        const li: *gtk.ListItem = @ptrCast(@alignCast(obj));
        const expander = gtk.TreeExpander.new();
        const row = gtk.Box.new(.horizontal, 6);
        row.append(gtk.Image.new().as(gtk.Widget));
        const label = gtk.Label.new("");
        label.setXalign(0);
        label.setEllipsize(.end);
        row.append(label.as(gtk.Widget));
        expander.setChild(row.as(gtk.Widget));
        li.setChild(expander.as(gtk.Widget));
    }

    fn onBind(_: *gtk.SignalListItemFactory, obj: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
        const li: *gtk.ListItem = @ptrCast(@alignCast(obj));
        const row: *gtk.TreeListRow = @ptrCast(@alignCast(li.getItem() orelse return));
        const expander: *gtk.TreeExpander = @ptrCast(@alignCast(li.getChild() orelse return));
        expander.setListRow(row);
        const item = row.getItem() orelse return;
        defer item.unref();
        const info: *gio.FileInfo = @ptrCast(@alignCast(item));
        const box = expander.getChild() orelse return;
        const image: *gtk.Image = @ptrCast(@alignCast(box.getFirstChild() orelse return));
        const label: *gtk.Label = @ptrCast(@alignCast(image.as(gtk.Widget).getNextSibling() orelse return));
        if (info.getIcon()) |icon| image.setFromGicon(icon);
        label.setText(info.getDisplayName());
    }

    fn onActivate(_: *gtk.ListView, position: c_uint, self: *FilePanel) callconv(.c) void {
        const tree = self.tree orelse return;
        const row = tree.getRow(position) orelse return;
        defer row.as(gobject.Object).unref();
        const item = row.getItem() orelse return;
        defer item.unref();
        const info: *gio.FileInfo = @ptrCast(@alignCast(item));
        if (info.getFileType() == .directory) {
            row.setExpanded(@intFromBool(row.getExpanded() == 0));
            return;
        }
        const file = fileOf(info) orelse return;
        self.editor.openFile(file, null);
    }

    fn onUp(_: *gtk.Button, self: *FilePanel) callconv(.c) void {
        var buf: [4096]u8 = undefined;
        const p = self.rootPath(&buf) orelse return;
        if (std.fs.path.dirname(p)) |parent| self.setRoot(parent);
    }

    fn onHome(_: *gtk.Button, self: *FilePanel) callconv(.c) void {
        self.setRoot(std.mem.span(glib.getHomeDir()));
    }

    fn onActiveFolder(_: *gtk.Button, self: *FilePanel) callconv(.c) void {
        const path = self.editor.cur.path orelse return;
        if (std.fs.path.dirname(path)) |dir| self.setRoot(dir);
    }
};

// ---- find in files -------------------------------------------------------------

pub const GrepPanel = struct {
    editor: *Editor,
    box: *gtk.Box,
    entry: *gtk.SearchEntry,
    folder_button: *gtk.Button,
    folder_label: *gtk.Label,
    case_check: *gtk.CheckButton,
    word_check: *gtk.CheckButton,
    regex_check: *gtk.CheckButton,
    status: *gtk.Label,
    list: *gtk.ListBox,
    replace_entry: *gtk.Entry,
    replace_row: *gtk.Box,
    folder: ?[:0]u8 = null,
    results: std.ArrayList(Hit) = .empty,
    job: ?*Job = null,
    /// The Replace in Files window while it is open (it can outlive this panel when the editor is destroyed).
    review: ?*Review = null,

    const Hit = struct { path: [:0]u8, line: u32 };
    const max_hits = 2000;

    /// One run of grep; outlives the panel's interest in it when cancelled.
    const Job = struct {
        panel: ?*GrepPanel,
        sub: *gio.Subprocess,
        stream: *gio.DataInputStream,
        cancellable: *gio.Cancellable,
    };

    pub fn create(editor: *Editor) !*GrepPanel {
        const self = try editor.allocator.create(GrepPanel);
        self.* = .{
            .editor = editor,
            .box = gtk.Box.new(.vertical, 4),
            .entry = gtk.SearchEntry.new(),
            .folder_button = gtk.Button.new(),
            .folder_label = gtk.Label.new(""),
            .case_check = gtk.CheckButton.newWithMnemonic(common.tr("Match _Case")),
            .word_check = gtk.CheckButton.newWithMnemonic(common.tr("_Whole Words")),
            .regex_check = gtk.CheckButton.newWithMnemonic(common.tr("Regular E_xpression")),
            .status = gtk.Label.new(""),
            .list = gtk.ListBox.new(),
            .replace_entry = gtk.Entry.new(),
            .replace_row = gtk.Box.new(.horizontal, 6),
        };
        const bar = gtk.Box.new(.horizontal, 6);
        bar.as(gtk.Widget).setMarginStart(6);
        bar.as(gtk.Widget).setMarginEnd(6);
        bar.as(gtk.Widget).setMarginTop(4);
        self.entry.setPlaceholderText(common.tr("Find in files"));
        self.entry.as(gtk.Widget).setSizeRequest(200, -1);
        // A long folder shows its end; the window must not grow for it.
        self.folder_label.setEllipsize(.start);
        self.folder_label.setMaxWidthChars(28);
        self.folder_button.setChild(self.folder_label.as(gtk.Widget));
        self.folder_button.as(gtk.Widget).setTooltipText(common.tr("The folder to search"));
        const close = gtk.Button.newFromIconName("window-close-symbolic");
        close.setHasFrame(0);
        close.as(gtk.Widget).setTooltipText(common.tr("Close"));
        self.status.as(gtk.Widget).addCssClass("dim-label");
        self.status.as(gtk.Widget).setHexpand(1);
        self.status.setXalign(1);
        self.status.setEllipsize(.end);
        bar.append(self.entry.as(gtk.Widget));
        bar.append(gtk.Label.new(common.tr("in")).as(gtk.Widget));
        bar.append(self.folder_button.as(gtk.Widget));
        bar.append(self.case_check.as(gtk.Widget));
        bar.append(self.word_check.as(gtk.Widget));
        bar.append(self.regex_check.as(gtk.Widget));
        bar.append(self.status.as(gtk.Widget));
        bar.append(close.as(gtk.Widget));
        _ = gtk.SearchEntry.signals.activate.connect(self.entry, *GrepPanel, &onRun, self, .{});
        _ = gtk.Button.signals.clicked.connect(self.folder_button, *GrepPanel, &onPickFolder, self, .{});
        _ = gtk.Button.signals.clicked.connect(close, *GrepPanel, &onClose, self, .{});
        _ = gtk.ListBox.signals.row_activated.connect(self.list, *GrepPanel, &onRow, self, .{});
        self.list.as(gtk.Widget).addCssClass("dkde-edit-grep");

        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(self.list.as(gtk.Widget));
        scroller.as(gtk.Widget).setVexpand(1);
        // The second row: what to replace the matches with, shown for a preview first.
        self.replace_entry.setPlaceholderText(common.tr("Replace with"));
        self.replace_entry.as(gtk.Widget).setSizeRequest(200, -1);
        const replace_button = gtk.Button.newWithLabel(common.tr("Replace in Files\u{2026}"));
        replace_button.as(gtk.Widget).setTooltipText(common.tr("Shows every change before anything is written"));
        self.replace_row.as(gtk.Widget).setMarginStart(6);
        self.replace_row.as(gtk.Widget).setMarginEnd(6);
        self.replace_row.append(self.replace_entry.as(gtk.Widget));
        self.replace_row.append(replace_button.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(replace_button, *GrepPanel, &onReplaceFiles, self, .{});
        _ = gtk.Entry.signals.activate.connect(self.replace_entry, *GrepPanel, &onReplaceEntry, self, .{});
        self.box.append(bar.as(gtk.Widget));
        self.box.append(self.replace_row.as(gtk.Widget));
        self.box.append(scroller.as(gtk.Widget));
        self.box.as(gtk.Widget).setSizeRequest(-1, 180);
        self.box.as(gtk.Widget).setVisible(0);
        return self;
    }

    pub fn destroy(self: *GrepPanel) void {
        self.stop();
        // The review window may be destroyed after this: it must not look at the panel then.
        if (self.review) |r| r.panel = null;
        // The list widget is already gone when the window is destroyed: only free the results.
        for (self.results.items) |h| self.editor.allocator.free(h.path);
        self.results.deinit(self.editor.allocator);
        if (self.folder) |f| self.editor.allocator.free(f);
        self.editor.allocator.destroy(self);
    }

    pub fn widget(self: *GrepPanel) *gtk.Widget {
        return self.box.as(gtk.Widget);
    }

    pub fn open(self: *GrepPanel, folder: []const u8, needle: ?[]const u8) void {
        self.setFolder(folder);
        if (needle) |n| if (n.len > 0 and n.len < 200 and std.mem.indexOfScalar(u8, n, '\n') == null) {
            var buf: [256]u8 = undefined;
            self.entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{n}, 0) catch "");
        };
        self.box.as(gtk.Widget).setVisible(1);
        _ = self.entry.as(gtk.Widget).grabFocus();
    }

    fn setFolder(self: *GrepPanel, folder: []const u8) void {
        const gpa = self.editor.allocator;
        const z = gpa.dupeSentinel(u8, folder, 0) catch return;
        if (self.folder) |f| gpa.free(f);
        self.folder = z;
        var buf: [300]u8 = undefined;
        const home = std.mem.span(glib.getHomeDir());
        const shown = if (textfile.underHome(folder, home)) |rest|
            std.fmt.bufPrintSentinel(&buf, "~{s}", .{rest}, 0) catch ""
        else
            std.fmt.bufPrintSentinel(&buf, "{s}", .{folder}, 0) catch "";
        self.folder_label.setText(shown);
        self.folder_button.as(gtk.Widget).setTooltipText(z);
    }

    fn clear(self: *GrepPanel) void {
        self.list.removeAll();
        for (self.results.items) |h| self.editor.allocator.free(h.path);
        self.results.clearRetainingCapacity();
    }

    fn stop(self: *GrepPanel) void {
        if (self.job) |job| {
            job.panel = null;
            job.cancellable.cancel();
            job.sub.forceExit();
            self.job = null;
        }
    }

    fn onClose(_: *gtk.Button, self: *GrepPanel) callconv(.c) void {
        self.stop();
        self.box.as(gtk.Widget).setVisible(0);
        _ = self.editor.cur.focused.as(gtk.Widget).grabFocus();
    }

    fn onPickFolder(_: *gtk.Button, self: *GrepPanel) callconv(.c) void {
        var opts: common.filepicker.Options = .{ .kind = .select_folder, .parent = self.editor.window.as(gtk.Window) };
        var initial: ?*gio.File = null;
        defer if (initial) |f| f.as(gobject.Object).unref();
        if (self.folder) |f| {
            initial = gio.File.newForPath(f);
            opts.initial_folder = initial;
        }
        common.filepicker.show(opts, GrepPanel, onFolderChosen, self);
    }

    fn onFolderChosen(self: *GrepPanel, files: []const *gio.File) void {
        if (files.len == 0) return;
        const p = files[0].getPath() orelse return;
        defer glib.free(p);
        self.setFolder(std.mem.span(p));
    }

    fn onRun(_: *gtk.SearchEntry, self: *GrepPanel) callconv(.c) void {
        self.run();
    }

    fn run(self: *GrepPanel) void {
        self.stop();
        self.clear();
        const needle = std.mem.span(self.entry.as(gtk.Editable).getText());
        const folder = self.folder orelse return;
        if (needle.len == 0) return self.status.setText("");
        const gpa = self.editor.allocator;
        var args = GrepArgs.build(gpa, needle, folder, .{
            .ignore_case = self.case_check.getActive() == 0,
            .word = self.word_check.getActive() != 0,
            .regex = self.regex_check.getActive() != 0,
        }) catch return;
        defer args.deinit();
        const argv = args.argv;

        var err: ?*glib.Error = null;
        const sub = gio.Subprocess.newv(@ptrCast(argv.ptr), .{ .stdout_pipe = true, .stderr_silence = true }, &err) orelse {
            if (err) |e| e.free();
            self.status.setText(common.tr("grep could not be started."));
            return;
        };
        const job = std.heap.c_allocator.create(Job) catch {
            sub.forceExit();
            sub.as(gobject.Object).unref();
            return;
        };
        job.* = .{
            .panel = self,
            .sub = sub,
            .stream = gio.DataInputStream.new(sub.getStdoutPipe().?),
            .cancellable = gio.Cancellable.new(),
        };
        self.job = job;
        self.status.setText(common.tr("Searching\u{2026}"));
        job.stream.readLineAsync(glib.PRIORITY_DEFAULT, job.cancellable, onLine, job);
    }

    fn onLine(source_obj: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(data.?));
        const stream: *gio.DataInputStream = @ptrCast(@alignCast(source_obj.?));
        var len: usize = 0;
        const line = stream.readLineFinish(result, &len, null);
        const self = job.panel orelse {
            // Cancelled, but a line had arrived.
            if (line) |l| glib.free(l);
            return finishJob(job);
        };
        if (line == null) {
            self.job = null;
            // grep has closed its output, so this does not wait long. Status 2 and up is an error.
            const failed = job.sub.wait(null, null) != 0 and job.sub.getIfExited() != 0 and job.sub.getExitStatus() >= 2;
            finishJob(job);
            self.showCount(false);
            if (failed) self.status.setText(if (self.results.items.len == 0)
                common.tr("The search failed: check the pattern, and that the folder can be read.")
            else
                common.tr("Some files could not be searched; the matches found are listed."));
            return;
        }
        defer glib.free(line);
        self.addHit(line.?[0..len]);
        if (self.results.items.len >= max_hits) {
            // No read is pending now, so nothing else will release the job.
            self.stop();
            finishJob(job);
            return self.showCount(true);
        }
        job.stream.readLineAsync(glib.PRIORITY_DEFAULT, job.cancellable, onLine, job);
    }

    fn finishJob(job: *Job) void {
        job.stream.as(gobject.Object).unref();
        job.sub.as(gobject.Object).unref();
        job.cancellable.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(job);
    }

    fn showCount(self: *GrepPanel, capped: bool) void {
        var buf: [96]u8 = undefined;
        const n = self.results.items.len;
        self.status.setText(if (n == 0) common.tr("Nothing found.") else std.fmt.bufPrintSentinel(&buf, "{d}{s} match{s}", .{ n, if (capped) "+" else "", if (n == 1) "" else "es" }, 0) catch "");
    }

    /// One line of `grep -nZ`: "path\0line:text".
    fn addHit(self: *GrepPanel, raw: []const u8) void {
        const gpa = self.editor.allocator;
        const nul = std.mem.indexOfScalar(u8, raw, 0) orelse return;
        const path = raw[0..nul];
        // A file name with a line break in it can make grep print a line that looks like a hit in some other
        // file: only paths under the searched folder, with no ".." in them, are taken.
        if (!hitInside(self.folder orelse "", path)) return;
        const rest = raw[nul + 1 ..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return;
        const line = std.fmt.parseInt(u32, rest[0..colon], 10) catch return;
        const content = std.mem.trim(u8, rest[colon + 1 ..], " \t\r");
        const folder = self.folder orelse "";
        var rel = path;
        if (std.mem.startsWith(u8, path, folder) and path.len > folder.len) rel = std.mem.trimStart(u8, path[folder.len..], "/");
        // A row is found again by its place in the list, so a result and its row
        // are added together or not at all.
        const shown = std.fmt.allocPrintSentinel(gpa, "{s}:{d}:  {s}", .{ rel, line, textfile.cut(content, 400) }, 0) catch return;
        defer gpa.free(shown);
        const owned = gpa.dupeSentinel(u8, path, 0) catch return;
        self.results.append(gpa, .{ .path = owned, .line = line }) catch return gpa.free(owned);
        // Text that is not UTF-8 is shown without its odd bytes.
        const label = gtk.Label.new(if (std.unicode.utf8ValidateSlice(shown)) shown.ptr else "(binary text)");
        label.setXalign(0);
        label.setEllipsize(.end);
        label.as(gtk.Widget).addCssClass("monospace");
        self.list.append(label.as(gtk.Widget));
    }

    fn onReplaceEntry(_: *gtk.Entry, self: *GrepPanel) callconv(.c) void {
        self.replaceInFiles();
    }

    fn onReplaceFiles(_: *gtk.Button, self: *GrepPanel) callconv(.c) void {
        self.replaceInFiles();
    }

    /// What the dialog that shows the change holds until it is closed.
    const Review = struct {
        /// Null once the panel has gone (the editor was destroyed with the window still open).
        panel: ?*GrepPanel,
        gpa: std.mem.Allocator,
        plan: replacefiles.Plan,
        window: *gtk.Window,
    };

    fn replaceInFiles(self: *GrepPanel) void {
        const gpa = self.editor.allocator;
        if (self.job != null) return self.status.setText(common.tr("Wait for the search to finish."));
        if (self.results.items.len == 0) return self.status.setText(common.tr("Search first: the files found are the ones changed."));
        if (self.results.items.len >= max_hits) return self.status.setText(common.tr("Too many matches to be sure of: narrow the search."));
        const needle = std.mem.span(self.entry.as(gtk.Editable).getText());
        const replacement = std.mem.span(self.replace_entry.as(gtk.Editable).getText());
        const opts: search.Options = .{
            .case_sensitive = self.case_check.getActive() != 0,
            .whole_word = self.word_check.getActive() != 0,
            .regex = self.regex_check.getActive() != 0,
        };
        var why: [200]u8 = undefined;
        var why_len: usize = 0;
        const re = (search.compile(needle, opts, &why, &why_len) catch return self.status.setText(common.tr("That is not a valid pattern."))) orelse return;
        defer re.unref();
        if (search.replacementProblem(replacement, opts, &why)) |_| return self.status.setText(common.tr("The replacement has a bad escape."));
        // Each file once.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(gpa);
        for (self.results.items) |h| {
            const e = seen.getOrPut(gpa, h.path) catch return;
            if (!e.found_existing) paths.append(gpa, h.path) catch return;
        }
        const plan = replacefiles.plan(gpa, paths.items, re, replacement, opts) catch return self.status.setText(common.tr("Out of memory."));
        if (plan.changes.len == 0) {
            const skipped = plan.skipped;
            plan.deinit(gpa);
            if (skipped == 0) return self.status.setText(common.tr("Nothing to replace."));
            var buf: [160]u8 = undefined;
            return self.status.setText(std.fmt.bufPrintSentinel(&buf, "Nothing to replace. Not looked at (not UTF-8, too large or unreadable): {d}.", .{skipped}, 0) catch "");
        }
        self.showReview(plan);
    }

    fn showReview(self: *GrepPanel, plan: replacefiles.Plan) void {
        const gpa = self.editor.allocator;
        const folder = self.folder orelse "";
        const text = replacefiles.preview(gpa, plan, folder, 400 * 1024) catch {
            plan.deinit(gpa);
            return;
        };
        defer gpa.free(text);
        const review = gpa.create(Review) catch {
            plan.deinit(gpa);
            return;
        };
        const window = gtk.Window.new();
        review.* = .{ .panel = self, .gpa = gpa, .plan = plan, .window = window };
        self.review = review;
        window.setTitle(common.tr("Replace in Files"));
        window.setModal(1);
        window.setTransientFor(self.editor.window.as(gtk.Window));
        // It holds this panel: it goes when the editor does.
        window.setDestroyWithParent(1);
        window.setDefaultSize(820, 560);
        const box = gtk.Box.new(.vertical, 8);
        common.widgets.margins(box.as(gtk.Widget), 12);
        var buf: [200]u8 = undefined;
        const summary = std.fmt.bufPrintSentinel(&buf, "{d} replacements in {d} files. Nothing is written until you agree.", .{ plan.total(), plan.changes.len }, 0) catch "";
        const label = gtk.Label.new(summary);
        label.setXalign(0);
        box.append(label.as(gtk.Widget));
        if (plan.skipped > 0) {
            var skipped_buf: [160]u8 = undefined;
            const skipped = gtk.Label.new(std.fmt.bufPrintSentinel(&skipped_buf, "Left unchanged because they are not UTF-8, too large or unreadable: {d} files.", .{plan.skipped}, 0) catch "");
            skipped.setXalign(0);
            skipped.setWrap(1);
            box.append(skipped.as(gtk.Widget));
        }
        const view = gtk.TextView.new();
        view.setEditable(0);
        view.setMonospace(1);
        view.setCursorVisible(0);
        view.getBuffer().setText(@ptrCast(text.ptr), @intCast(text.len));
        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(view.as(gtk.Widget));
        scroller.as(gtk.Widget).setVexpand(1);
        box.append(scroller.as(gtk.Widget));
        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
        const accept = gtk.Button.newWithLabel(common.tr("Replace"));
        accept.as(gtk.Widget).addCssClass("suggested-action");
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(accept.as(gtk.Widget));
        box.append(buttons.as(gtk.Widget));
        window.setChild(box.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(cancel, *Review, &onReviewCancel, review, .{});
        _ = gtk.Button.signals.clicked.connect(accept, *Review, &onReviewAccept, review, .{});
        _ = gtk.Widget.signals.destroy.connect(window, *Review, &onReviewDestroy, review, .{});
        window.present();
    }

    fn onReviewCancel(_: *gtk.Button, review: *Review) callconv(.c) void {
        review.window.destroy();
    }

    fn onReviewDestroy(_: *gtk.Window, review: *Review) callconv(.c) void {
        if (review.panel) |p| p.review = null;
        review.plan.deinit(review.gpa);
        review.gpa.destroy(review);
    }

    fn busyPath(self: *GrepPanel, path: []const u8) bool {
        const doc = self.editor.docFor(path) orelse return false;
        return doc.buffer.getModified() != 0;
    }

    fn wrotePath(self: *GrepPanel, path: []const u8) void {
        if (self.editor.docFor(path)) |doc| self.editor.reloadDoc(doc, null);
    }

    fn onReviewAccept(_: *gtk.Button, review: *Review) callconv(.c) void {
        const self = review.panel orelse return;
        const o = replacefiles.apply(review.plan, self, busyPath, wrotePath);
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrintSentinel(&buf, "Changed {d} files. Skipped: {d} open with unsaved changes, {d} changed on disk meanwhile, {d} read-only, {d} failed.", .{ o.written, o.left_open, o.changed_since, o.read_only, o.failed }, 0) catch "";
        self.status.setText(msg);
        review.window.destroy();
        // The results are stale now.
        self.clear();
    }

    fn onRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *GrepPanel) callconv(.c) void {
        const i: usize = @intCast(@max(0, row.getIndex()));
        if (i >= self.results.items.len) return;
        const hit = self.results.items[i];
        const file = gio.File.newForPath(hit.path);
        defer file.as(gobject.Object).unref();
        self.editor.openFile(file, .{ .line = hit.line -| 1, .column = 0 });
    }
};
