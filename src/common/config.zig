// SPDX-License-Identifier: GPL-2.0-or-later
//! TOML configuration (ai/DKDE-SPEC.md section 23).
//!
//! A `Config` is the system defaults overlaid with the user's file, so the
//! user's file only has to hold what they changed. Missing or invalid values
//! fall back to the caller's default and log a warning; they never fail.
//!
//! Layout: a "group" is a top-level TOML table (`[panel]`), a key is a key in
//! it. A group name may be any string (`[ "profile:Default" ]`).
//!
//! Safety rules this module enforces:
//!  - A malformed user file is reported (file, line, column) and the defaults
//!    are used. It is never overwritten: every `set*` fails with
//!    `error.MalformedConfig` until the file is fixed.
//!  - Writes are read-modify-write under an advisory lock, so two programs
//!    saving different keys do not lose each other's change, and land with an
//!    atomic rename.
//!  - A parsed file keeps keys this program does not know. Saving edits the
//!    file as text (see tomltext.zig), so comments, blank lines and the order
//!    of keys survive; only a layout the text editor does not understand falls
//!    back to rewriting the file from the parsed document, which keeps the
//!    comments the TOML library keeps (all but those inside arrays and inline
//!    tables).

const std = @import("std");
const toml = @import("toml");
const theme_mod = @import("theme.zig");
const glib = @import("glib2");
const gio = @import("gio2");
const gobject = @import("gobject2");

const paths = @import("paths.zig");
const migrate = @import("migrate.zig");
const fsio = @import("fsio.zig");
const testtmp = @import("testtmp.zig");
const tomltext = @import("tomltext.zig");

const log = std.log.scoped(.config);

const builtin = @import("builtin");
/// The standalone Windows calendar uses this file too: it has no GIO file monitor
/// and no flock, and keeps its files under %APPDATA% (see paths.zig).
const is_windows = builtin.os.tag == .windows;
const Monitor = if (is_windows) opaque {} else gio.FileMonitor;

extern "c" fn flock(fd: c_int, operation: c_int) c_int;
extern "c" fn close(fd: c_int) c_int;
const LOCK_EX = 2;

pub const Error = error{
    /// The user's file does not parse; it was left untouched.
    MalformedConfig,
    SaveFailed,
    OutOfMemory,
    NoSystemDefaults,
};

pub const Config = struct {
    allocator: std.mem.Allocator,
    /// File name inside the dkde directories, e.g. "panel.toml".
    name: []const u8,
    /// System defaults with the user's file on top.
    doc: toml.Document,
    /// The user's file exists but did not parse at the last reload.
    user_malformed: bool = false,
    /// The user's file as it was when last loaded.
    user_stamp: Stamp = .{},
    monitor: ?*Monitor = null,
    /// A second watch, on the file a linked config points at.
    target_monitor: ?*Monitor = null,
    /// The watch callback's context and how to free it.
    watch_ctx: ?*anyopaque = null,
    watch_free: ?*const fn (std.mem.Allocator, *anyopaque) void = null,
    /// Tests point this at a temporary file instead of `$XDG_CONFIG_HOME`.
    user_path_override: ?[:0]const u8 = null,
    /// Staged mode (the Settings app): `set*` changes the values in memory and
    /// queues the change; nothing is written until `apply`.
    staged: bool = false,
    ops: std.ArrayList(Op) = .empty,
    staged_callback: ?*const fn (*anyopaque) void = null,
    staged_data: ?*anyopaque = null,

    /// One queued change.
    const Op = union(enum) {
        string: struct { group: [:0]u8, key: [:0]u8, value: [:0]u8 },
        int: struct { group: [:0]u8, key: [:0]u8, value: i32 },
        boolean: struct { group: [:0]u8, key: [:0]u8, value: bool },
        list: struct { group: [:0]u8, key: [:0]u8, values: [][:0]u8 },
        remove_group: [:0]u8,
        remove_key: struct { group: [:0]u8, key: [:0]u8 },
    };

    pub fn load(allocator: std.mem.Allocator, name: []const u8) !Config {
        var self: Config = .{
            .allocator = allocator,
            .name = try allocator.dupe(u8, name),
            .doc = try toml.Document.init(allocator),
        };
        errdefer self.deinit();
        try self.reload();
        // One written by an earlier version may be readable by everyone.
        if (!is_windows and isPrivate(name)) self.makeUserFilePrivate();
        if (!is_windows and migrate.legacyPending(allocator, std.fs.path.stem(name)))
            log.warn("found an old {s}.conf and no {s}; convert it with `dkde-setup --migrate-config`", .{ std.fs.path.stem(name), name });
        return self;
    }

    /// Where the user's own copy of this file is (owned by the caller).
    /// Whether the user's own file has this key, as against a shipped default.
    pub fn userSets(self: *const Config, group: []const u8, key: []const u8) bool {
        const path = self.userPath() catch return false;
        defer self.allocator.free(path);
        var doc = (readDocument(self.allocator, path) catch return false) orelse return false;
        defer doc.deinit();
        const table = doc.root.getTable(group) orelse return false;
        return table.get(key) != null;
    }

    pub fn userPath(self: *const Config) ![:0]u8 {
        if (self.user_path_override) |path| return self.allocator.dupeSentinel(u8, path, 0);
        return paths.userConfigFile(self.allocator, self.name);
    }

    fn unwatch(self: *Config) void {
        if (comptime !is_windows) for ([_]?*Monitor{ self.monitor, self.target_monitor }) |maybe| if (maybe) |m| {
            _ = gobject.signalHandlersDisconnectMatched(m.as(gobject.Object), .{ .data = true }, 0, 0, null, null, self.watch_ctx);
            _ = m.cancel();
            m.as(gobject.Object).unref();
        };
        self.monitor = null;
        self.target_monitor = null;
        if (self.watch_ctx) |ctx| self.watch_free.?(self.allocator, ctx);
        self.watch_ctx = null;
    }

    pub fn deinit(self: *Config) void {
        self.unwatch();
        self.clearOps();
        self.ops.deinit(self.allocator);
        self.doc.deinit();
        self.allocator.free(self.name);
        self.* = undefined;
    }

    /// Re-reads the system defaults and then the user's file on top of them.
    /// Whether the person's own file is there. A program must not take a missing file for "they removed everything".
    pub fn userFileExists(self: *Config) !bool {
        const path = try self.userPath();
        defer self.allocator.free(path);
        return std.c.access(path, 0) == 0;
    }

    pub fn reload(self: *Config) !void {
        var fresh = try toml.Document.init(self.allocator);
        errdefer fresh.deinit();

        if (try paths.systemDataFile(self.allocator, self.name)) |path| {
            defer self.allocator.free(path);
            // A broken system file was already logged; the defaults stay empty.
            mergeFile(self.allocator, &fresh, path) catch |err| switch (err) {
                error.MalformedConfig => {},
                else => |e| return e,
            };
        }

        self.overlayTheme(&fresh);

        const user_path = try self.userPath();
        defer self.allocator.free(user_path);
        // Taken before the reading: a change during it is seen next time.
        const stamp = Stamp.of(user_path);
        self.user_malformed = false;
        mergeFile(self.allocator, &fresh, user_path) catch |err| switch (err) {
            error.MalformedConfig => self.user_malformed = true,
            else => |e| return e,
        };
        if (self.user_malformed) log.warn("{s}: using the defaults until the file is fixed; settings will not be saved", .{user_path});

        self.doc.deinit();
        self.doc = fresh;
        self.user_stamp = stamp;
        // Staged changes are not on disk yet: keep them on top.
        if (self.staged) for (self.ops.items) |op| applyOp(&self.doc, op);
    }

    /// Puts the chosen theme's values over the system defaults in `doc` (the user's file goes
    /// on top afterwards, so what the user set still wins). Only the four files a theme speaks
    /// for are touched, and only the keys a theme may set.
    fn overlayTheme(self: *const Config, doc: *toml.Document) void {
        // The Windows calendar has no themes (and theme.zig needs GLib).
        if (comptime is_windows) return;
        const wanted = for ([_][]const u8{ "dkde.toml", "panel.toml", "greeter.toml", "term.toml" }) |n| {
            if (std.mem.eql(u8, self.name, n)) break true;
        } else false;
        if (!wanted) return;
        const id = chosenTheme(self.allocator) orelse return;
        defer self.allocator.free(id);
        var theme = theme_mod.load(self.allocator, id) orelse return;
        defer theme.deinit();
        if (std.mem.eql(u8, self.name, "dkde.toml")) {
            overlayGroup(doc, &theme, "appearance", "appearance", &theme_mod.appearance_keys);
        } else if (std.mem.eql(u8, self.name, "panel.toml")) {
            overlayGroup(doc, &theme, "wallpaper", "wallpaper", &theme_mod.wallpaper_keys);
        } else if (std.mem.eql(u8, self.name, "greeter.toml")) {
            overlayGroup(doc, &theme, "greeter", "theme", &theme_mod.greeter_keys);
            overlayGroup(doc, &theme, "greeter-colors", "colors", &theme_mod.greeter_color_keys);
        } else {
            // A terminal profile that does not set a key itself takes the theme's (profile.zig).
            overlayGroup(doc, &theme, "terminal", theme_group_terminal, &theme_mod.terminal_keys);
        }
    }

    /// Reads the files again if the user's has changed since they were read. On
    /// failure what is in memory stands, and the save itself reports what is wrong.
    fn refresh(self: *Config) void {
        const path = self.userPath() catch return;
        defer self.allocator.free(path);
        if (std.meta.eql(Stamp.of(path), self.user_stamp)) return;
        self.reload() catch |e| log.debug("{s}: could not be read again: {s}", .{ self.name, @errorName(e) });
    }

    // ---- staged changes ---------------------------------------------------------------

    /// Turns on staged mode. `callback(data)` runs whenever the number of
    /// queued changes changes.
    pub fn stage(self: *Config, comptime Data: type, callback: *const fn (*Data) void, data: *Data) void {
        self.staged = true;
        self.staged_callback = @ptrCast(callback);
        self.staged_data = data;
    }

    pub fn pendingCount(self: *const Config) usize {
        return self.ops.items.len;
    }

    fn notifyStaged(self: *Config) void {
        if (self.staged_callback) |cb| cb(self.staged_data.?);
    }

    fn freeOp(a: std.mem.Allocator, op: Op) void {
        switch (op) {
            .string => |o| {
                a.free(o.group);
                a.free(o.key);
                a.free(o.value);
            },
            .int => |o| {
                a.free(o.group);
                a.free(o.key);
            },
            .boolean => |o| {
                a.free(o.group);
                a.free(o.key);
            },
            .list => |o| {
                a.free(o.group);
                a.free(o.key);
                for (o.values) |v| a.free(v);
                a.free(o.values);
            },
            .remove_group => |g| a.free(g),
            .remove_key => |o| {
                a.free(o.group);
                a.free(o.key);
            },
        }
    }

    fn clearOps(self: *Config) void {
        for (self.ops.items) |op| freeOp(self.allocator, op);
        self.ops.clearRetainingCapacity();
    }

    /// Applies a change to `doc`. Out-of-memory leaves the document as it was
    /// for that one change; the caller's value is simply not stored.
    fn applyOp(doc: *toml.Document, op: Op) void {
        switch (op) {
            .string => |o| setValue(doc, o.group, o.key, .{ .string = doc.dupe(o.value) catch return }) catch return,
            .int => |o| setValue(doc, o.group, o.key, .{ .integer = o.value }) catch return,
            .boolean => |o| setValue(doc, o.group, o.key, .{ .boolean = o.value }) catch return,
            .list => |o| setList(doc, o.group, o.key, o.values) catch return,
            .remove_group => |g| _ = doc.root.remove(g),
            .remove_key => |o| if (doc.root.getPtr(o.group)) |v| switch (v.*) {
                .table => |table| _ = table.remove(o.key),
                else => {},
            },
        }
    }

    const Names = struct { group: [:0]u8, key: [:0]u8 };

    /// Owned copies of a group and a key, both or neither.
    fn dupeNames(self: *Config, group: []const u8, key: []const u8) !Names {
        const g = try self.allocator.dupeSentinel(u8, group, 0);
        errdefer self.allocator.free(g);
        return .{ .group = g, .key = try self.allocator.dupeSentinel(u8, key, 0) };
    }

    /// Queues `op` and shows its effect in memory.
    /// Takes `op` (its strings are owned): freed again when it cannot be queued.
    fn queue(self: *Config, op: Op) !void {
        self.ops.append(self.allocator, op) catch |e| {
            freeOp(self.allocator, op);
            return e;
        };
        applyOp(&self.doc, op);
        self.notifyStaged();
    }

    /// Writes the queued changes to the user's file (only what changed).
    pub fn apply(self: *Config) !void {
        if (self.ops.items.len == 0) return;
        var user = try self.beginWrite();
        defer user.end();
        for (self.ops.items) |op| applyOp(&user.doc, op);
        // Written first: a change that could not be saved is still pending.
        try self.finishWrite(&user);
        self.clearOps();
        self.notifyStaged();
    }

    /// Drops the queued changes and returns to what is on disk.
    pub fn discard(self: *Config) !void {
        if (self.ops.items.len == 0) return;
        self.clearOps();
        try self.reload();
        self.notifyStaged();
    }

    /// Calls `callback(data)` after the config has been reloaded because the
    /// user's file changed. Only one watch per config.
    pub fn watch(self: *Config, comptime Data: type, callback: *const fn (*Data) void, data: *Data) !void {
        if (comptime is_windows) return; // no file monitor there; the program rereads when it needs to
        const path = try self.userPath();
        defer self.allocator.free(path);

        // The directory has to exist for the monitor to see the file appear.
        if (std.fs.path.dirname(path)) |dir| fsio.makePath(dir) catch {};

        // Watching again replaces the watch: the earlier one's callback went on
        // being called, with data that might be gone by then.
        self.unwatch();

        const file = gio.File.newForPath(path);
        defer file.as(gobject.Object).unref();

        var err: ?*glib.Error = null;
        const monitor = file.monitorFile(.{}, null, &err) orelse {
            log.warn("cannot watch {s}: {s}", .{ path, errMessage(err) });
            if (err) |e| e.free();
            return;
        };
        self.monitor = monitor;

        const Ctx = struct {
            config: *Config,
            data: *Data,
            callback: *const fn (*Data) void,

            fn free(allocator: std.mem.Allocator, raw: *anyopaque) void {
                allocator.destroy(@as(*@This(), @ptrCast(@alignCast(raw))));
            }

            fn onChanged(_: *gio.FileMonitor, _: *gio.File, _: ?*gio.File, event: gio.FileMonitorEvent, ctx: *@This()) callconv(.c) void {
                // `changed` fires per write; wait for the burst to finish.
                switch (event) {
                    .changes_done_hint, .created, .deleted, .renamed, .moved_in, .moved_out => {},
                    else => return,
                }
                // An invalid reload keeps nothing half-read: `reload` builds a
                // new document and only replaces the old one when it is whole,
                // and a malformed user file falls back to the defaults.
                ctx.config.reload() catch |e| {
                    log.warn("reloading {s} failed: {s}", .{ ctx.config.name, @errorName(e) });
                    return;
                };
                ctx.callback(ctx.data);
            }
        };
        const ctx = try self.allocator.create(Ctx);
        ctx.* = .{ .config = self, .data = data, .callback = callback };
        self.watch_ctx = ctx;
        self.watch_free = Ctx.free;
        _ = gio.FileMonitor.signals.changed.connect(monitor, *Ctx, &Ctx.onChanged, ctx, .{});

        // A link's own folder sees nothing when the file it points at is
        // replaced, which is how a save through a link writes it.
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target = fsio.linkTarget(path, &link_buf);
        if (std.mem.eql(u8, target, path)) return;
        const target_z = try self.allocator.dupeSentinel(u8, target, 0);
        defer self.allocator.free(target_z);
        const target_file = gio.File.newForPath(target_z);
        defer target_file.as(gobject.Object).unref();
        const second = target_file.monitorFile(.{}, null, &err) orelse {
            log.warn("cannot watch {s}: {s}", .{ target, errMessage(err) });
            if (err) |e| e.free();
            return;
        };
        self.target_monitor = second;
        _ = gio.FileMonitor.signals.changed.connect(second, *Ctx, &Ctx.onChanged, ctx, .{});
    }

    // ---- reading ----------------------------------------------------------------------

    fn find(self: *const Config, group: []const u8, key: []const u8) ?toml.Value {
        const table = self.doc.root.getTable(group) orelse return null;
        return table.get(key);
    }

    fn wrongType(self: *const Config, group: []const u8, key: []const u8, want: []const u8, got: toml.Value) void {
        log.warn("{s}: [{s}] {s}: expected {s}, found {s}; using default", .{ self.name, group, key, want, got.typeName() });
    }

    pub fn getBool(self: *const Config, group: [:0]const u8, key: [:0]const u8, default: bool) bool {
        const v = self.find(group, key) orelse return default;
        return switch (v) {
            .boolean => |b| b,
            else => {
                self.wrongType(group, key, "a boolean", v);
                return default;
            },
        };
    }

    /// `getBool` that also takes "true" and "false" in quotes, for files that were written that way.
    pub fn getBoolOrText(self: *const Config, group: [:0]const u8, key: [:0]const u8, default: bool) bool {
        const v = self.find(group, key) orelse return default;
        if (v == .string) {
            if (std.mem.eql(u8, v.string, "true")) return true;
            if (std.mem.eql(u8, v.string, "false")) return false;
        }
        return self.getBool(group, key, default);
    }

    /// `getInt` that also takes a number in quotes, for files that were written that way.
    pub fn getIntOrText(self: *const Config, group: [:0]const u8, key: [:0]const u8, default: i32) i32 {
        const v = self.find(group, key) orelse return default;
        if (v == .string) {
            if (std.fmt.parseInt(i32, v.string, 10)) |n| return n else |_| {}
        }
        return self.getInt(group, key, default);
    }

    pub fn getInt(self: *const Config, group: [:0]const u8, key: [:0]const u8, default: i32) i32 {
        const v = self.find(group, key) orelse return default;
        switch (v) {
            .integer => |i| return std.math.cast(i32, i) orelse {
                log.warn("{s}: [{s}] {s}: {d} is out of range; using default", .{ self.name, group, key, i });
                return default;
            },
            else => {
                self.wrongType(group, key, "an integer", v);
                return default;
            },
        }
    }

    /// A number; an integer reads as a float.
    pub fn getFloat(self: *const Config, group: [:0]const u8, key: [:0]const u8, default: f64) f64 {
        const v = self.find(group, key) orelse return default;
        return switch (v) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => {
                self.wrongType(group, key, "a number", v);
                return default;
            },
        };
    }

    /// Returns a copy owned by the caller, or `default` duplicated when the
    /// key is missing. Integers and booleans are returned as their text, so a
    /// value such as `name = 5` still reads as a string.
    pub fn getString(self: *const Config, allocator: std.mem.Allocator, group: [:0]const u8, key: [:0]const u8, default: []const u8) ![]u8 {
        const v = self.find(group, key) orelse return allocator.dupe(u8, default);
        return switch (v) {
            .string => |s| allocator.dupe(u8, s),
            .integer => |i| std.fmt.allocPrint(allocator, "{d}", .{i}),
            .boolean => |b| allocator.dupe(u8, if (b) "true" else "false"),
            else => {
                self.wrongType(group, key, "a string", v);
                return allocator.dupe(u8, default);
            },
        };
    }

    /// A copy of an array of integers, or null when the key is missing or is not an array.
    /// Entries that are not integers are left out. Free with `allocator.free`.
    pub fn getIntList(self: *const Config, allocator: std.mem.Allocator, group: [:0]const u8, key: [:0]const u8) !?[]i64 {
        const v = self.find(group, key) orelse return null;
        const arr = switch (v) {
            .array => |a| a,
            else => {
                self.wrongType(group, key, "an array", v);
                return null;
            },
        };
        var out: std.ArrayList(i64) = .empty;
        errdefer out.deinit(allocator);
        for (arr.items.items) |item| switch (item) {
            .integer => |n| try out.append(allocator, n),
            else => {},
        };
        return try out.toOwnedSlice(allocator);
    }

    /// A copy of an array of strings, or null when the key is missing or is
    /// not an array of strings. Free with `freeStringList`.
    pub fn getStringList(self: *const Config, allocator: std.mem.Allocator, group: [:0]const u8, key: [:0]const u8) !?[][]u8 {
        const v = self.find(group, key) orelse return null;
        const arr = switch (v) {
            .array => |a| a,
            else => {
                self.wrongType(group, key, "an array", v);
                return null;
            },
        };
        var out: std.ArrayList([]u8) = .empty;
        errdefer dropStringList(allocator, &out);
        for (arr.items.items) |item| switch (item) {
            .string => |s| try out.append(allocator, try allocator.dupe(u8, s)),
            else => {
                self.wrongType(group, key, "an array of strings", item);
                dropStringList(allocator, &out);
                return null;
            },
        };
        return try out.toOwnedSlice(allocator);
    }

    // ---- writing ----------------------------------------------------------------------

    /// Writes one value into the user's file, keeping everything else in it,
    /// then reloads. The settings app and the file manager's bookmarks use
    /// this; running components pick the change up through their monitors.
    pub fn setString(self: *Config, group: [:0]const u8, key: [:0]const u8, value: [:0]const u8) !void {
        // Text the file cannot hold is refused now, not when everything staged is saved.
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidValue;
        // A value already in effect is not written, going by the file as it is
        // now: what is in memory may be old.
        self.refresh();
        if (self.find(group, key)) |cur| switch (cur) {
            .string => |s| if (std.mem.eql(u8, s, value)) return,
            else => {},
        };
        if (self.staged) {
            const n = try self.dupeNames(group, key);
            const v = self.allocator.dupeSentinel(u8, value, 0) catch |e| {
                self.allocator.free(n.group);
                self.allocator.free(n.key);
                return e;
            };
            return self.queue(.{ .string = .{ .group = n.group, .key = n.key, .value = v } });
        }
        var user = try self.beginWrite();
        defer user.end();
        try setValue(&user.doc, group, key, .{ .string = try user.doc.dupe(value) });
        try self.finishWrite(&user);
    }

    pub fn setInt(self: *Config, group: [:0]const u8, key: [:0]const u8, value: i32) !void {
        self.refresh();
        if (self.find(group, key)) |cur| switch (cur) {
            .integer => |i| if (i == value) return,
            else => {},
        };
        if (self.staged) {
            const n = try self.dupeNames(group, key);
            return self.queue(.{ .int = .{ .group = n.group, .key = n.key, .value = value } });
        }
        var user = try self.beginWrite();
        defer user.end();
        try setValue(&user.doc, group, key, .{ .integer = value });
        try self.finishWrite(&user);
    }

    pub fn setBool(self: *Config, group: [:0]const u8, key: [:0]const u8, value: bool) !void {
        self.refresh();
        if (self.find(group, key)) |cur| switch (cur) {
            .boolean => |b| if (b == value) return,
            else => {},
        };
        if (self.staged) {
            const n = try self.dupeNames(group, key);
            return self.queue(.{ .boolean = .{ .group = n.group, .key = n.key, .value = value } });
        }
        var user = try self.beginWrite();
        defer user.end();
        try setValue(&user.doc, group, key, .{ .boolean = value });
        try self.finishWrite(&user);
    }

    pub fn setStringList(self: *Config, group: [:0]const u8, key: [:0]const u8, values: []const []const u8) !void {
        if (self.staged) {
            const copy = try self.allocator.alloc([:0]u8, values.len);
            var made: usize = 0;
            const n = blk: {
                errdefer {
                    for (copy[0..made]) |c| self.allocator.free(c);
                    self.allocator.free(copy);
                }
                for (values, 0..) |v, i| {
                    copy[i] = try self.allocator.dupeSentinel(u8, v, 0);
                    made += 1;
                }
                break :blk try self.dupeNames(group, key);
            };
            return self.queue(.{ .list = .{ .group = n.group, .key = n.key, .values = copy } });
        }
        var user = try self.beginWrite();
        defer user.end();
        try setList(&user.doc, group, key, values);
        try self.finishWrite(&user);
    }

    pub const Pair = struct {
        key: [:0]const u8,
        value: [:0]const u8,
        /// What `value` is written as. For `.integer` and `.boolean` it holds the value's text.
        kind: enum { string, integer, boolean } = .string,
    };

    /// Replaces a whole group in the user's file with `pairs` in one write
    /// (one file change, so a watcher reloads once). Not for staged configs.
    pub fn setGroup(self: *Config, group: [:0]const u8, pairs: []const Pair) !void {
        var user = try self.beginWrite();
        defer user.end();
        try replaceGroup(&user.doc, group, pairs);
        try self.finishWrite(&user);
    }

    pub const GroupItem = struct { group: [:0]const u8, pairs: []const Pair };

    /// `setGroup` for many groups, in one write.
    pub fn setGroups(self: *Config, items: []const GroupItem) !void {
        var user = try self.beginWrite();
        defer user.end();
        for (items) |item| try replaceGroup(&user.doc, item.group, item.pairs);
        try self.finishWrite(&user);
    }

    /// Removes one key from the user's file, then reloads. Staged, it is queued like a change.
    pub fn removeKey(self: *Config, group: [:0]const u8, key: [:0]const u8) !void {
        if (self.staged) {
            const n = try self.dupeNames(group, key);
            return self.queue(.{ .remove_key = .{ .group = n.group, .key = n.key } });
        }
        var user = try self.beginWrite();
        defer user.end();
        if (user.doc.root.entries.get(group)) |v| if (v == .table) {
            _ = v.table.remove(key);
        };
        try self.finishWrite(&user);
    }

    /// Removes a whole group from the user's file, then reloads.
    pub fn removeGroup(self: *Config, group: [:0]const u8) !void {
        if (self.staged) return self.queue(.{ .remove_group = try self.allocator.dupeSentinel(u8, group, 0) });
        var user = try self.beginWrite();
        defer user.end();
        _ = user.doc.root.remove(group);
        try self.finishWrite(&user);
    }

    /// `removeGroup` for many groups, in one write.
    pub fn removeGroups(self: *Config, groups: []const [:0]const u8) !void {
        if (self.staged) {
            for (groups) |group| try self.queue(.{ .remove_group = try self.allocator.dupeSentinel(u8, group, 0) });
            return;
        }
        var user = try self.beginWrite();
        defer user.end();
        for (groups) |group| _ = user.doc.root.remove(group);
        try self.finishWrite(&user);
    }

    /// Names of the groups starting with `prefix` (prefix removed), in file
    /// order. Free with `freeStringList`.
    pub fn groupsWithPrefix(self: *const Config, allocator: std.mem.Allocator, prefix: []const u8) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer dropStringList(allocator, &out);
        for (self.doc.root.entries.keys(), self.doc.root.entries.values()) |name, v| {
            if (v != .table) continue;
            if (std.mem.startsWith(u8, name, prefix)) try out.append(allocator, try allocator.dupe(u8, name[prefix.len..]));
        }
        return try out.toOwnedSlice(allocator);
    }

    /// The keys of `group`, in file order. Free with `freeStringList`.
    pub fn groupKeys(self: *const Config, allocator: std.mem.Allocator, group: []const u8) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer dropStringList(allocator, &out);
        if (self.doc.root.getTable(group)) |table| for (table.entries.keys()) |key| {
            try out.append(allocator, try allocator.dupe(u8, key));
        };
        return try out.toOwnedSlice(allocator);
    }

    // ---- the user's file --------------------------------------------------------------

    /// The user's file opened for one read-modify-write, under an advisory
    /// lock held until `end`.
    const UserFile = struct {
        doc: toml.Document,
        path: [:0]u8,
        /// The document as first read, serialized; a write that changes
        /// nothing is skipped.
        before: []u8,
        /// The file's text as first read ("" when it does not exist).
        orig: []u8,
        lock_fd: c_int,
        allocator: std.mem.Allocator,

        fn end(self: *UserFile) void {
            if (comptime !is_windows) if (self.lock_fd >= 0) {
                _ = close(self.lock_fd); // closing releases the lock
            };
            self.allocator.free(self.before);
            self.allocator.free(self.orig);
            self.allocator.free(self.path);
            self.doc.deinit();
        }
    };

    fn makeUserFilePrivate(self: *Config) void {
        if (comptime is_windows) return;
        const path = self.userPath() catch return;
        defer self.allocator.free(path);
        const st = std.Io.Dir.cwd().statFile(fsio.io(), path, .{}) catch return;
        if (st.permissions.toMode() & 0o077 == 0) return;
        std.Io.Dir.cwd().setFilePermissions(fsio.io(), path, .fromMode(0o600), .{}) catch |e|
            log.warn("{s}: others can read it, and it could not be changed: {s}", .{ self.name, @errorName(e) });
    }

    fn beginWrite(self: *Config) !UserFile {
        const path = try self.userPath();
        errdefer self.allocator.free(path);
        if (std.fs.path.dirname(path)) |dir| fsio.makePath(dir) catch {};

        // One lock file per config. A failure to lock is logged
        // and the write goes ahead: losing the race is better than no save.
        const lock_fd = lockFile(path);
        errdefer if (comptime !is_windows) if (lock_fd >= 0) {
            _ = close(lock_fd);
        };

        // Read under the lock, so the latest saved state is what is modified.
        // A file with a syntax error is never written over; one since repaired is
        // read like any other.
        var doc = if (readDocument(self.allocator, path)) |maybe| (maybe orelse try toml.Document.init(self.allocator)) else |err| {
            if (err == error.MalformedConfig) {
                log.warn("{s}: not saving; the file has a syntax error. Fix or remove it.", .{self.name});
                self.user_malformed = true;
            }
            return err;
        };
        errdefer doc.deinit();
        const before = try doc.toOwnedString(self.allocator);
        errdefer self.allocator.free(before);
        const orig = (fsio.readFile(self.allocator, path, maxBytes(path)) catch null) orelse try self.allocator.dupe(u8, "");
        return .{ .doc = doc, .path = path, .before = before, .orig = orig, .lock_fd = lock_fd, .allocator = self.allocator };
    }

    /// Writes the user's file, but only when its content actually changes.
    fn finishWrite(self: *Config, user: *UserFile) !void {
        const after = try user.doc.toOwnedString(self.allocator);
        defer self.allocator.free(after);
        if (std.mem.eql(u8, user.before, after)) {
            // Nothing to write; the in-memory values are still right.
            return self.reload();
        }
        // Prefer editing the file's own text, which keeps its comments.
        const patched = patchText(self.allocator, user.orig, user.before, after);
        defer if (patched) |p| self.allocator.free(p);
        const out = patched orelse after;
        // A file saved but not readable would take everything in it with it:
        // shown as empty, and every later save refused.
        if (!readsBack(self.allocator, user.path, out)) {
            log.warn("{s}: not saved: the result, {d} bytes, could not be read back (the most is {d} bytes). The file is as it was.", .{ self.name, out.len, maxBytes(user.path) });
            return error.SaveFailed;
        }
        // Writes a temporary file and renames it over the target.
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const into = fsio.linkTarget(user.path, &link_buf);
        (if (isPrivate(self.name)) fsio.writePrivateFile(into, out) else fsio.writeFileAtomic(into, out)) catch |e| {
            log.warn("cannot save {s}: {s}", .{ user.path, @errorName(e) });
            return error.SaveFailed;
        };
        try self.reload();
    }
};

/// What tells two states of a file apart without reading it.
const Stamp = struct {
    there: bool = false,
    inode: u64 = 0,
    size: u64 = 0,
    changed_ns: i96 = 0,

    fn of(path: []const u8) Stamp {
        const st = std.Io.Dir.cwd().statFile(fsio.io(), path, .{}) catch return .{};
        return .{ .there = true, .inode = @intCast(st.inode), .size = st.size, .changed_ns = st.mtime.nanoseconds };
    }
};

// ---- helpers -------------------------------------------------------------------------------

/// Files that hold what is nobody else's to read: dkde.toml the secret
/// addresses of online calendars, calendar.toml appointments and notes.
fn isPrivate(name: []const u8) bool {
    return std.mem.eql(u8, name, "dkde.toml") or std.mem.eql(u8, name, "calendar.toml");
}

/// `key = value` for one entry, as the TOML library writes it. Tables cannot be
/// rendered on one line, so they are unsupported here.
fn renderEntry(a: std.mem.Allocator, key: []const u8, v: toml.Value) tomltext.Error![]u8 {
    if (v == .table) return error.Unsupported;
    var tmp = toml.Document.init(a) catch return error.OutOfMemory;
    defer tmp.deinit();
    const copy = cloneValue(&tmp, v) catch return error.OutOfMemory;
    setValue(&tmp, "g", key, copy) catch return error.OutOfMemory;
    const text = tmp.toOwnedString(a) catch return error.OutOfMemory;
    defer a.free(text);
    const prefix = "[g]\n";
    if (!std.mem.startsWith(u8, text, prefix)) return error.Unsupported;
    const body = std.mem.trimEnd(u8, text[prefix.len..], "\n");
    // Another header in the output would mean a nested table.
    if (std.mem.indexOf(u8, body, "\n[") != null) return error.Unsupported;
    return a.dupe(u8, body);
}

/// Whether two values are plainly the same, without writing them out. False
/// for tables, and for arrays holding anything but text and numbers.
fn sameValue(x: toml.Value, y: toml.Value) bool {
    return switch (x) {
        .string => |s| y == .string and std.mem.eql(u8, s, y.string),
        .integer => |n| y == .integer and n == y.integer,
        .boolean => |b| y == .boolean and b == y.boolean,
        else => false,
    };
}

/// Applies the difference between two serialized documents to `orig`, the
/// file's own text. Null when that cannot be done safely (an unsupported
/// layout, or the result does not parse back to exactly `after`); the caller
/// then writes `after`.
fn patchText(a: std.mem.Allocator, orig: []const u8, before_text: []const u8, after_text: []const u8) ?[]u8 {
    if (std.mem.trim(u8, orig, " \t\r\n").len == 0) return null;
    return patchTextInner(a, orig, before_text, after_text) catch null;
}

fn patchTextInner(a: std.mem.Allocator, orig: []const u8, before_text: []const u8, after_text: []const u8) ![]u8 {
    var before = try toml.Document.parse(a, before_text, .{}, null);
    defer before.deinit();
    var after = try toml.Document.parse(a, after_text, .{}, null);
    defer after.deinit();

    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    // Each table is edited on its own, so that many changes cost no more than
    // the tables they are in.
    const parts = try tomltext.segments(scratch, orig);
    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    for (parts, 0..) |p, n| if (p.name) |name| try by_name.put(scratch, name, n);
    // Tables the file does not have yet, in order, after the others.
    var added: std.ArrayList([]const u8) = .empty;

    // Gone tables and keys first, then new and changed values.
    for (before.root.entries.keys(), before.root.entries.values()) |group, bv| {
        const bt = switch (bv) {
            .table => |t| t,
            else => continue,
        };
        const n = by_name.get(group) orelse continue;
        const at: ?*toml.Table = if (after.root.get(group)) |av| switch (av) {
            .table => |t| t,
            else => null,
        } else null;
        if (at == null) {
            parts[n].text = try tomltext.removeGroup(scratch, parts[n].text, group);
            continue;
        }
        for (bt.entries.keys()) |k| {
            if (at.?.get(k) != null) continue;
            parts[n].text = try tomltext.removeKey(scratch, parts[n].text, group, k);
        }
    }
    for (after.root.entries.keys(), after.root.entries.values()) |group, av| {
        const at = switch (av) {
            .table => |t| t,
            else => continue,
        };
        const bt: ?*toml.Table = if (before.root.get(group)) |bv| switch (bv) {
            .table => |t| t,
            else => null,
        } else null;
        var fresh: []const u8 = "";
        for (at.entries.keys(), at.entries.values()) |k, v| {
            if (bt) |b| if (b.get(k)) |old| if (sameValue(v, old)) continue;
            const new_text = try renderEntry(scratch, k, v);
            if (by_name.get(group)) |n| {
                parts[n].text = try tomltext.setKey(scratch, parts[n].text, group, k, new_text);
            } else fresh = try tomltext.setKey(scratch, fresh, group, k, new_text);
        }
        if (fresh.len > 0) try added.append(scratch, fresh);
    }

    var whole: std.ArrayList(u8) = .empty;
    errdefer whole.deinit(a);
    for (parts) |p| try whole.appendSlice(a, p.text);
    for (added.items) |table| {
        // A blank line before each table.
        if (whole.items.len > 0 and !std.mem.endsWith(u8, whole.items, "\n\n")) try whole.append(a, '\n');
        try whole.appendSlice(a, table);
    }
    const text = try whole.toOwnedSlice(a);
    errdefer a.free(text);

    // The edited text must mean exactly what the document says. Comments are
    // not part of the meaning (the file keeps its own, the document may differ).
    var check = try toml.Document.parse(a, text, .{}, null);
    defer check.deinit();
    stripComments(check.root);
    stripComments(after.root);
    const check_text = try check.toOwnedString(a);
    defer a.free(check_text);
    const after_plain = try after.toOwnedString(a);
    defer a.free(after_plain);
    if (!std.mem.eql(u8, check_text, after_plain)) return error.Unsupported;
    return text;
}

/// Clears every comment in `t` and below, so two documents compare by their values only.
fn stripComments(t: *toml.Table) void {
    t.header = .{};
    t.key_comments = .empty;
    t.footer = &.{};
    for (t.entries.values()) |v| switch (v) {
        .table => |sub| stripComments(sub),
        .array => |arr| for (arr.items.items) |item| switch (item) {
            .table => |sub| stripComments(sub),
            else => {},
        },
        else => {},
    };
}

/// The largest file read, and so the largest written: calendar.toml holds
/// every event and its notes, the others hold settings.
fn maxBytes(path: []const u8) usize {
    return if (std.mem.endsWith(u8, path, "calendar.toml")) 64 << 20 else 4 << 20;
}

/// Whether `text` could be read again once it is the file at `path`.
fn readsBack(a: std.mem.Allocator, path: []const u8, text: []const u8) bool {
    var doc = toml.Document.parse(a, text, .{ .max_bytes = maxBytes(path) }, null) catch return false;
    doc.deinit();
    return true;
}

/// Reads and parses `path`. A missing file gives null; unreadable or invalid
/// ones are logged with file, line and column and give `error.MalformedConfig`.
/// The group of term.toml that holds the theme's terminal colours.
pub const theme_group_terminal = "theme-terminal";

/// The id of the chosen theme: `$DKDE_THEME`, else `[appearance] theme` of the user's
/// dkde.toml, else of the system's. Null for none. Free with `allocator.free`.
pub fn chosenTheme(allocator: std.mem.Allocator) ?[]u8 {
    if (glib.getenv("DKDE_THEME")) |id| {
        const s = std.mem.span(id);
        return if (s.len == 0) null else allocator.dupe(u8, s) catch null;
    }
    const user = paths.userConfigFile(allocator, "dkde.toml") catch return null;
    defer allocator.free(user);
    const system = (paths.systemDataFile(allocator, "dkde.toml") catch null);
    defer if (system) |s| allocator.free(s);
    const files = [_]?[:0]const u8{ user, system };
    for (files) |maybe| {
        const path = maybe orelse continue;
        var doc = (readDocument(allocator, path) catch continue) orelse continue;
        defer doc.deinit();
        const table = doc.root.getTable("appearance") orelse continue;
        const v = table.get("theme") orelse continue;
        switch (v) {
            .string => |s| return if (s.len == 0) null else allocator.dupe(u8, s) catch null,
            else => {},
        }
    }
    return null;
}

/// Copies the theme's `[from]` keys listed in `keys` into `[to]` of `doc`; paths in them are
/// taken from the theme's folder.
fn overlayGroup(doc: *toml.Document, theme: *const theme_mod.Theme, from: []const u8, to: []const u8, keys: []const []const u8) void {
    const table = theme.doc.root.getTable(from) orelse return;
    for (keys) |key| {
        const v = table.get(key) orelse continue;
        const value: toml.Value = switch (v) {
            .string => |s| blk: {
                const text = if (theme_mod.isPathKey(key)) theme.resolve(doc.allocator(), s) catch continue else s;
                break :blk .{ .string = doc.dupe(text) catch continue };
            },
            .integer, .boolean => v,
            else => continue,
        };
        setValue(doc, to, key, value) catch continue;
    }
}

fn readDocument(allocator: std.mem.Allocator, path: [:0]const u8) !?toml.Document {
    var file = (fsio.openRead(path) catch |e| {
        log.warn("cannot read {s}: {s}", .{ path, @errorName(e) });
        return error.MalformedConfig;
    }) orelse return null;
    const io = fsio.io();
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    var diag: toml.Diagnostic = .{};
    return toml.Document.parseReader(allocator, &reader.interface, .{ .max_bytes = maxBytes(path) }, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => {
            log.warn("cannot read {s}: {s}", .{ path, @errorName(reader.err orelse error.Unexpected) });
            return error.MalformedConfig;
        },
        else => {
            log.warn("{s}:{f}: {s}", .{ path, diag, @errorName(e) });
            return error.MalformedConfig;
        },
    };
}

fn groupTable(doc: *toml.Document, group: []const u8) !*toml.Table {
    if (doc.root.getPtr(group)) |existing| switch (existing.*) {
        .table => |t| return t,
        else => {}, // a stray top-level value of that name is replaced by a table
    };
    const a = doc.allocator();
    const t = try a.create(toml.Table);
    t.* = .{ .kind = .explicit };
    try doc.root.put(a, try doc.dupe(group), .{ .table = t });
    return t;
}

fn setValue(doc: *toml.Document, group: []const u8, key: []const u8, v: toml.Value) !void {
    const t = try groupTable(doc, group);
    try t.put(doc.allocator(), try doc.dupe(key), v);
}

fn setList(doc: *toml.Document, group: []const u8, key: []const u8, values: anytype) !void {
    const a = doc.allocator();
    const arr = try a.create(toml.Array);
    arr.* = .{};
    for (values) |item| try arr.items.append(a, .{ .string = try doc.dupe(item) });
    try setValue(doc, group, key, .{ .array = arr });
}

fn replaceGroup(doc: *toml.Document, group: []const u8, pairs: []const Config.Pair) !void {
    _ = doc.root.remove(group);
    const t = try groupTable(doc, group);
    for (pairs) |pair| try t.put(doc.allocator(), try doc.dupe(pair.key), switch (pair.kind) {
        .string => .{ .string = try doc.dupe(pair.value) },
        .integer => .{ .integer = std.fmt.parseInt(i64, pair.value, 10) catch return error.InvalidValue },
        .boolean => .{ .boolean = std.mem.eql(u8, pair.value, "true") },
    });
}

/// Copies a value into `doc`'s arena.
fn cloneValue(doc: *toml.Document, v: toml.Value) !toml.Value {
    const a = doc.allocator();
    return switch (v) {
        .string => |s| .{ .string = try doc.dupe(s) },
        .array => |src| blk: {
            const arr = try a.create(toml.Array);
            arr.* = .{ .is_table_array = src.is_table_array };
            for (src.items.items) |item| try arr.items.append(a, try cloneValue(doc, item));
            break :blk .{ .array = arr };
        },
        .table => |src| blk: {
            const t = try a.create(toml.Table);
            t.* = .{ .kind = src.kind };
            for (src.entries.keys(), src.entries.values()) |k, item| try t.put(a, try doc.dupe(k), try cloneValue(doc, item));
            break :blk .{ .table = t };
        },
        else => v,
    };
}

/// Reads `path` (a missing file is fine) and overlays it on `dst`.
fn mergeFile(allocator: std.mem.Allocator, dst: *toml.Document, path: [:0]const u8) !void {
    var src = (try readDocument(allocator, path)) orelse return;
    defer src.deinit();
    try mergeInto(dst, &src);
}

/// Overlays `src` on `dst`: each key of each group replaces the same key in
/// `dst`; other keys of `dst` stay. Top-level non-table values are ignored.
fn mergeInto(dst: *toml.Document, src: *const toml.Document) !void {
    for (src.root.entries.keys(), src.root.entries.values()) |group, v| {
        const table = switch (v) {
            .table => |t| t,
            else => {
                log.warn("ignoring top-level key '{s}': settings belong in a [group]", .{group});
                continue;
            },
        };
        const out = try groupTable(dst, group);
        for (table.entries.keys(), table.entries.values()) |k, item| {
            try out.put(dst.allocator(), try dst.dupe(k), try cloneValue(dst, item));
        }
    }
}

// ---- complete, hand-editable files -------------------------------------------------------------

pub const Written = enum { created, merged, unchanged };

/// A complete `[profile:dksh]` for term.toml, which the system defaults do
/// not carry (a system profile could not be deleted by the user).
pub const term_profile_template =
    \\
    \\# A terminal profile. Add more tables named ["profile:<name>"].
    \\["profile:dksh"]
    \\# Empty runs your login shell.
    \\command = ""
    \\# Starting folder; empty is your home.
    \\directory = ""
    \\font = "Monospace 11"
    \\color-scheme = "linux"
    \\# block, bar or underline
    \\cursor-style = "block"
    \\# Window title and tab icon; empty uses the program's own.
    \\title = ""
    \\icon = ""
    \\tab-color = ""
    \\# NAME=value pairs separated by ;
    \\environment = ""
    \\# windowed, maximized or fullscreen
    \\startup = "windowed"
    \\# always, success (only when the program ended normally) or never
    \\close-on-exit = "always"
    \\# Let programs set the clipboard (OSC 52).
    \\osc52 = true
    \\# 20 to 100; below 100 the background is see-through.
    \\opacity = 100
    \\# Start size; 0 lets the window decide.
    \\columns = 0
    \\rows = 0
    \\padding = 4
    \\copy-on-select = true
    \\
;

/// Writes the user's file for `name` with every default in it, so it can be
/// edited by hand. A missing file becomes a copy of the system defaults (with
/// their comments); an existing one only gains the keys it lacks. Run on
/// request, never automatically.
pub fn writeAllDefaults(allocator: std.mem.Allocator, name: []const u8, extra: []const u8) !Written {
    const system = (try paths.systemDataFile(allocator, name)) orelse return error.NoSystemDefaults;
    defer allocator.free(system);
    const user = try paths.userConfigFile(allocator, name);
    defer allocator.free(user);
    return mergeDefaults(allocator, system, user, extra);
}

/// Takes the lock that goes with the file at `path` (a config, or saved
/// state); -1 where there is none to take. Closing the descriptor lets it go.
pub fn lockFile(path: []const u8) c_int {
    if (comptime is_windows) return -1;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const lock_path = lockPathFor(&buf, path) orelse {
        log.warn("{s}: no safe folder for its lock", .{path});
        return -1;
    };
    // NOFOLLOW: a link put where the lock goes is not opened.
    const fd = std.c.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0o600));
    if (fd >= 0 and flock(fd, LOCK_EX) != 0) {
        _ = close(fd);
        log.warn("cannot lock {s}", .{lock_path});
        return -1;
    }
    if (fd < 0) log.warn("cannot open {s}", .{lock_path});
    return fd;
}

/// The lock file that goes with the file at `path`, for a caller that takes
/// the lock itself; null where there is no safe place for it.
pub fn lockPathFor(buf: []u8, path: []const u8) ?[:0]const u8 {
    if (comptime is_windows) return std.fmt.bufPrintSentinel(buf, "{s}.lock", .{path}, 0) catch null;
    const env = if (std.c.getenv("XDG_RUNTIME_DIR")) |v| std.mem.span(v) else null;
    var run_buf: [64]u8 = undefined;
    return lockPath(buf, runtimeDir(&run_buf, env, "/run/user", std.c.getuid()), "/tmp", path);
}

/// $XDG_RUNTIME_DIR; without it (a console login with no logind, cron) the
/// usual place under `run_user` when it is there and this user's, so that the
/// lock is the same one the session's programs take.
fn runtimeDir(buf: []u8, env: ?[]const u8, run_user: []const u8, uid: u32) ?[]const u8 {
    if (env) |dir| if (std.fs.path.isAbsolute(dir)) return dir;
    const usual = std.fmt.bufPrintSentinel(buf, "{s}/{d}", .{ run_user, uid }, 0) catch return null;
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, usual, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    if (st.uid != uid or st.mode & std.os.linux.S.IFMT != std.os.linux.S.IFDIR or st.mode & 0o077 != 0) return null;
    return usual;
}

/// Where the lock for the file at `path` goes: in `runtime`
/// ($XDG_RUNTIME_DIR), or without one in this user's own folder under `tmp`.
/// The hash of the whole path keeps configs of the same name apart. Null when
/// the folder under `tmp` is not safely this user's.
fn lockPath(buf: []u8, runtime: ?[]const u8, tmp: []const u8, path: []const u8) ?[:0]const u8 {
    const name = std.fs.path.basename(path);
    const hash = std.hash.Wyhash.hash(0, path);
    if (runtime) |dir| if (std.fs.path.isAbsolute(dir))
        return std.fmt.bufPrintSentinel(buf, "{s}/dkde-{s}-{x}.lock", .{ dir, name, hash }, 0) catch null;
    // /tmp is shared: another user may have made this name first.
    const uid = std.c.getuid();
    const own = std.fmt.bufPrintSentinel(buf, "{s}/dkde-{d}", .{ tmp, uid }, 0) catch return null;
    _ = std.c.mkdir(own, 0o700);
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, own, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    if (st.uid != uid or st.mode & std.os.linux.S.IFMT != std.os.linux.S.IFDIR or st.mode & 0o022 != 0) return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/dkde-{d}/{s}-{x}.lock", .{ tmp, uid, name, hash }, 0) catch null;
}

fn mergeDefaults(allocator: std.mem.Allocator, system: [:0]const u8, user: [:0]const u8, extra: []const u8) !Written {
    const contents = (fsio.readFile(allocator, system, 1 << 20) catch return error.NoSystemDefaults) orelse return error.NoSystemDefaults;
    defer allocator.free(contents);
    const wanted_text = try std.mem.concat(allocator, u8, &.{ contents, extra });
    defer allocator.free(wanted_text);

    if (std.fs.path.dirname(user)) |dir| fsio.makePath(dir) catch {};
    // The same lock a save takes, from the reading to the writing.
    const lock_fd = lockFile(user);
    defer if (comptime !is_windows) if (lock_fd >= 0) {
        _ = close(lock_fd);
    };

    if (!fsio.exists(user)) {
        var link_buf_wanted_text: [std.fs.max_path_bytes]u8 = undefined;
        fsio.writeFileAtomic(fsio.linkTarget(user, &link_buf_wanted_text), wanted_text) catch return error.SaveFailed;
        return .created;
    }

    // Add what is missing to the existing file, as text, so its comments and
    // layout stay and the new keys arrive with their explaining comments. A
    // file that does not parse is left alone.
    var have = (try readDocument(allocator, user)) orelse return error.SaveFailed;
    have.deinit();
    const current = (fsio.readFile(allocator, user, maxBytes(user)) catch return error.SaveFailed) orelse return error.SaveFailed;
    defer allocator.free(current);
    const merged = tomltext.addMissing(allocator, current, wanted_text) catch return error.SaveFailed;
    defer allocator.free(merged);
    if (std.mem.eql(u8, current, merged)) return .unchanged;
    // The result has to parse; otherwise leave the user's file as it is.
    var check = toml.Document.parse(allocator, merged, .{}, null) catch return error.SaveFailed;
    check.deinit();
    var link_buf_merged: [std.fs.max_path_bytes]u8 = undefined;
    fsio.writeFileAtomic(fsio.linkTarget(user, &link_buf_merged), merged) catch return error.SaveFailed;
    return .merged;
}

/// Frees a list that is still being built (its buffer may be larger than its length).
fn dropStringList(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

pub fn freeStringList(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |item| allocator.free(item);
    allocator.free(list);
}

fn errMessage(err: anytype) [*:0]const u8 {
    return switch (@typeInfo(@TypeOf(err))) {
        .optional => if (err) |e| e.f_message orelse "unknown error" else "unknown error",
        else => err.f_message orelse "unknown error",
    };
}

// ---- tests ---------------------------------------------------------------------------------

extern fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

fn tmpPath(a: std.mem.Allocator, name: []const u8) ![:0]u8 {
    // Under the build's own cache, not /tmp: a test run leaves nothing outside the project (each test removes its folder with `dropTmp`).
    var template = ".zig-cache/dkde-config-XXXXXX".*;
    const dir = mkdtemp(&template) orelse return error.NoTmp;
    // Absolute: a test makes a symbolic link to one of these paths, and a relative target is read from the link's folder.
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.c.realpath(dir, &real_buf) orelse return error.NoTmp;
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ std.mem.span(real), name }, 0);
}

/// Frees a path made by `tmpPath` and removes the folder it was made in.
fn dropTmp(a: std.mem.Allocator, path: [:0]u8) void {
    if (std.fs.path.dirname(path)) |dir| if (a.dupeSentinel(u8, dir, 0)) |z| {
        defer a.free(z);
        testtmp.wipe(z);
    } else |_| {};
    a.free(path);
}

fn fileText(a: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return a.dupe(u8, "");
    defer glib.free(contents);
    return a.dupe(u8, contents[0..length]);
}

fn writeText(path: [:0]const u8, text: []const u8) void {
    _ = glib.fileSetContents(path, text.ptr, @intCast(text.len), null);
}

fn testConfig(a: std.mem.Allocator, path: [:0]const u8) !Config {
    var cfg = try Config.load(a, "user.toml");
    cfg.user_path_override = path;
    try cfg.reload();
    return cfg;
}

test "missing file and keys fall back to defaults" {
    const a = std.testing.allocator;
    var cfg = try Config.load(a, "does-not-exist.toml");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(i32, 40), cfg.getInt("panel", "height", 40));
    try std.testing.expectEqual(true, cfg.getBool("panel", "visible", true));
    const s = try cfg.getString(a, "panel", "clock-format", "%H:%M");
    defer a.free(s);
    try std.testing.expectEqualStrings("%H:%M", s);
}

test "user values overlay system defaults" {
    const a = std.testing.allocator;
    var base = try toml.Document.parse(a, "[panel]\nheight = 40\nextra = 1\n", .{}, null);
    defer base.deinit();
    var over = try toml.Document.parse(a, "[panel]\nheight = 48\n[new]\nk = \"v\"\n", .{}, null);
    defer over.deinit();
    try mergeInto(&base, &over);
    try std.testing.expectEqual(@as(i64, 48), base.root.lookup("panel.height").?.integer);
    try std.testing.expectEqual(@as(i64, 1), base.root.lookup("panel.extra").?.integer);
    try std.testing.expectEqualStrings("v", base.root.lookup("new.k").?.string);
}

test "writing a value keeps the rest of the user file and reads back" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    writeText(path, "[panel]\nheight = 48\nclock-format = \"%H\"\nfuture-key = [1, 2]\n");
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(i32, 48), cfg.getInt("panel", "height", 40));

    try cfg.setInt("panel", "height", 64);
    try cfg.setBool("menu", "flag", true);
    try cfg.setStringList("menu", "pinned", &.{ "a.desktop", "b.desktop" });

    try std.testing.expectEqual(@as(i32, 64), cfg.getInt("panel", "height", 40));
    try std.testing.expectEqual(true, cfg.getBool("menu", "flag", false));
    const list = (try cfg.getStringList(a, "menu", "pinned")).?;
    defer freeStringList(a, list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("b.desktop", list[1]);
    const clock = try cfg.getString(a, "panel", "clock-format", "x");
    defer a.free(clock);
    try std.testing.expectEqualStrings("%H", clock);

    // A key this program does not know is still in the file.
    const text = try fileText(a, path);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "future-key = [1, 2]") != null);

    try cfg.removeGroup("menu");
    try std.testing.expect((try cfg.getStringList(a, "menu", "pinned")) == null);
    _ = std.c.unlink(path);
}

test "a linked config is watched where it points" {
    const a = std.testing.allocator;
    const real = try tmpPath(a, "real.toml");
    defer dropTmp(a, real);
    const linked = try tmpPath(a, "user.toml");
    defer dropTmp(a, linked);
    writeText(real, "[panel]\nheight = 48\n");
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(real, linked));
    var cfg = try testConfig(a, linked);
    defer cfg.deinit();
    var changes: u32 = 0;
    const Seen = struct {
        fn changed(count: *u32) void {
            count.* += 1;
        }
    };
    try cfg.watch(u32, Seen.changed, &changes);
    // Replaced by a rename in the target's folder, as an editor or a save does.
    writeText(real, "[panel]\nheight = 64\n");
    const end = glib.getMonotonicTime() + 5 * 1000 * 1000;
    while (cfg.getInt("panel", "height", 0) != 64 and glib.getMonotonicTime() < end) {
        _ = glib.MainContext.iteration(null, 0);
        glib.usleep(5000);
    }
    try std.testing.expectEqual(@as(i32, 64), cfg.getInt("panel", "height", 0));
    try std.testing.expect(changes > 0);
    _ = std.c.unlink(linked);
    _ = std.c.unlink(real);
}

test "a value already in effect is not written, and a file is not created for nothing" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    var cfg = try testConfig(a, path);
    defer cfg.deinit();

    try cfg.setInt("panel", "height", 48);
    const first = try fileText(a, path);
    defer a.free(first);
    try std.testing.expect(first.len > 0);
    try cfg.setInt("panel", "height", 48);
    const second = try fileText(a, path);
    defer a.free(second);
    try std.testing.expectEqualStrings(first, second);
    _ = std.c.unlink(path);

    try cfg.reload();
    try setValue(&cfg.doc, "panel", "width", .{ .integer = 10 }); // stands for a system default
    try cfg.setInt("panel", "width", 10);
    const none = try fileText(a, path);
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "a malformed user file is not overwritten" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    const broken = "[panel]\nheight = 48\nheight = 49\n"; // duplicate key
    writeText(path, broken);
    var cfg = try testConfig(a, path);
    defer cfg.deinit();

    // Reads fall back to the defaults...
    try std.testing.expectEqual(@as(i32, 40), cfg.getInt("panel", "height", 40));
    try std.testing.expect(cfg.user_malformed);
    // ...and writes are refused instead of replacing the user's text.
    try std.testing.expectError(error.MalformedConfig, cfg.setInt("panel", "height", 64));
    try std.testing.expectError(error.MalformedConfig, cfg.setString("x", "y", "z"));
    const after = try fileText(a, path);
    defer a.free(after);
    try std.testing.expectEqualStrings(broken, after);

    // Fixing the file makes it usable again.
    writeText(path, "[panel]\nheight = 50\n");
    try cfg.reload();
    try std.testing.expect(!cfg.user_malformed);
    try std.testing.expectEqual(@as(i32, 50), cfg.getInt("panel", "height", 40));
    _ = std.c.unlink(path);
}

test "wrong types use the default instead of failing" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    writeText(path, "[g]\nnum = \"abc\"\nflag = 3\nbig = 99999999999\ntext = 5\nlist = \"x\"\n");
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(i32, 7), cfg.getInt("g", "num", 7));
    try std.testing.expectEqual(true, cfg.getBool("g", "flag", true));
    try std.testing.expectEqual(false, cfg.getBool("g", "flag", false)); // 3 is not "true"
    try std.testing.expectEqual(@as(i32, 7), cfg.getInt("g", "big", 7));
    try std.testing.expectEqual(@as(i32, -1), cfg.getInt("g", "num", -1));
    const text = try cfg.getString(a, "g", "text", "d");
    defer a.free(text);
    try std.testing.expectEqualStrings("5", text); // an integer reads as text
    try std.testing.expect((try cfg.getStringList(a, "g", "list")) == null);
    _ = std.c.unlink(path);
}

test "group names with a colon and prefix listing" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    try cfg.setString("profile:Work", "font", "Mono 10");
    try cfg.setString("profile:Home", "font", "Mono 12");
    try cfg.setString("terminal", "default-profile", "Work");
    const names = try cfg.groupsWithPrefix(a, "profile:");
    defer freeStringList(a, names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("Work", names[0]);
    _ = std.c.unlink(path);
}

test "setGroup replaces a whole group in one write" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    writeText(path, "[context-commands]\nOld = \"x\"\n[keep]\nk = 1\n");
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    try cfg.setGroup("context-commands", &.{.{ .key = "New", .value = "y %f" }});
    const s = try cfg.getString(a, "context-commands", "Old", "gone");
    defer a.free(s);
    try std.testing.expectEqualStrings("gone", s);
    try std.testing.expectEqual(@as(i32, 1), cfg.getInt("keep", "k", 0));
    _ = std.c.unlink(path);
}

test "staged changes show at once and are written only on apply" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    const initial = "[panel]\nheight = 48\n";
    writeText(path, initial);
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    var changes: usize = 0;
    cfg.stage(usize, struct {
        fn note(p: *usize) void {
            p.* += 1;
        }
    }.note, &changes);

    try cfg.setInt("panel", "height", 64);
    try cfg.setString("panel", "clock-format", "%H");
    try std.testing.expectEqual(@as(usize, 2), cfg.pendingCount());
    try std.testing.expectEqual(@as(i32, 64), cfg.getInt("panel", "height", 0));
    const before = try fileText(a, path);
    defer a.free(before);
    try std.testing.expectEqualStrings(initial, before);
    try cfg.reload(); // a file event keeps the staged values
    try std.testing.expectEqual(@as(i32, 64), cfg.getInt("panel", "height", 0));

    try cfg.discard();
    try std.testing.expectEqual(@as(i32, 48), cfg.getInt("panel", "height", 0));
    try std.testing.expectEqual(@as(usize, 0), cfg.pendingCount());

    try cfg.setInt("panel", "height", 70);
    try cfg.apply();
    try std.testing.expectEqual(@as(usize, 0), cfg.pendingCount());
    const after = try fileText(a, path);
    defer a.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "height = 70") != null);
    try std.testing.expect(changes >= 3);
    _ = std.c.unlink(path);
}

test "changes that cannot be written stay pending" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(fsio.io(), "locked");
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(fsio.io(), &dir_buf)];
    const path = try std.fmt.allocPrintSentinel(a, "{s}/locked/user.toml", .{dir}, 0);
    defer a.free(path);
    const folder = try std.fmt.allocPrintSentinel(a, "{s}/locked", .{dir}, 0);
    defer a.free(folder);
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    cfg.staged = true;
    try cfg.setInt("panel", "height", 52);
    if (std.c.chmod(folder, 0o500) != 0) return error.NoMode;
    defer _ = std.c.chmod(folder, 0o755);
    try std.testing.expect(std.meta.isError(cfg.apply()));
    try std.testing.expectEqual(@as(usize, 1), cfg.pendingCount());
    try std.testing.expectEqual(@as(i32, 52), cfg.getInt("panel", "height", 40));
    // Once it can be written, the same change goes in.
    _ = std.c.chmod(folder, 0o755);
    try cfg.apply();
    try std.testing.expectEqual(@as(usize, 0), cfg.pendingCount());
    try std.testing.expectEqual(@as(i32, 52), cfg.getInt("panel", "height", 40));
}

test "two configs saving different keys do not lose each other's change" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    var first = try testConfig(a, path);
    defer first.deinit();
    var second = try testConfig(a, path);
    defer second.deinit();
    // Both loaded the (empty) state before either saved.
    try first.setInt("a", "x", 1);
    try second.setInt("b", "y", 2); // reads the file again under the lock
    try first.reload();
    try std.testing.expectEqual(@as(i32, 1), first.getInt("a", "x", 0));
    try std.testing.expectEqual(@as(i32, 2), first.getInt("b", "y", 0));
    _ = std.c.unlink(path);
}

test "without XDG_RUNTIME_DIR the lock goes in this user's /run/user folder" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = dir_buf[0..try tmp.dir.realPath(fsio.io(), &dir_buf)];
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const uid = std.c.getuid();
    try std.testing.expectEqualStrings("/given", runtimeDir(&buf, "/given", root, uid).?);
    try std.testing.expectEqual(@as(?[]const u8, null), runtimeDir(&buf, null, root, uid));
    var name_buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "{d}", .{uid});
    try tmp.dir.createDir(fsio.io(), name, .fromMode(0o700));
    try std.testing.expect(std.mem.endsWith(u8, runtimeDir(&buf, null, root, uid).?, name));
    // Another user's folder is not used.
    try std.testing.expectEqual(@as(?[]const u8, null), runtimeDir(&buf, null, root, uid + 1));
}

test "a lock goes in the runtime folder, or a private one under /tmp" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(fsio.io(), &dir_buf)];
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    var b_buf: [std.fs.max_path_bytes]u8 = undefined;

    const one = lockPath(&a_buf, "/run/user/7", dir, "/home/a/.config/dkde/edit.toml").?;
    try std.testing.expect(std.mem.startsWith(u8, one, "/run/user/7/dkde-edit.toml-"));
    const two = lockPath(&b_buf, "/run/user/7", dir, "/home/b/.config/dkde/edit.toml").?;
    try std.testing.expect(!std.mem.eql(u8, one, two));

    // Unset, empty or relative: the folder under the one given for /tmp.
    for ([_]?[]const u8{ null, "", "run" }) |runtime| {
        const path = lockPath(&a_buf, runtime, dir, "/x/edit.toml").?;
        try std.testing.expect(std.mem.startsWith(u8, path, dir));
    }
    var name_buf: [32]u8 = undefined;
    const own = try std.fmt.bufPrint(&name_buf, "dkde-{d}", .{std.c.getuid()});
    const st = try tmp.dir.statFile(fsio.io(), own, .{});
    try std.testing.expectEqual(@as(u32, 0), st.permissions.toMode() & 0o077);

    // A link planted under that name is refused.
    try tmp.dir.deleteDir(fsio.io(), own);
    try tmp.dir.symLink(fsio.io(), ".", own, .{});
    try std.testing.expect(lockPath(&a_buf, null, dir, "/x/edit.toml") == null);
}

test "setting a value to what it already is does not write the file" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    try cfg.setInt("panel", "height", 52);
    try cfg.setStringList("menu", "pinned", &.{"a"});
    const first = try std.Io.Dir.cwd().statFile(fsio.io(), path, .{});
    try cfg.setInt("panel", "height", 52);
    try cfg.setStringList("menu", "pinned", &.{"a"});
    try cfg.removeKey("panel", "absent");
    // A save replaces the file, so the same inode means nothing was written.
    const second = try std.Io.Dir.cwd().statFile(fsio.io(), path, .{});
    try std.testing.expectEqual(first.inode, second.inode);
    try std.testing.expectEqual(first.mtime.nanoseconds, second.mtime.nanoseconds);
    _ = std.c.unlink(path);
}

test "defaults fill a missing file, then only add what is missing" {
    const a = std.testing.allocator;
    const dirfile = try tmpPath(a, "system.toml");
    defer dropTmp(a, dirfile);
    const dir = std.fs.path.dirname(dirfile).?;
    const user = try std.fmt.allocPrintSentinel(a, "{s}/sub/user.toml", .{dir}, 0);
    defer a.free(user);
    writeText(dirfile, "# comment\n[panel]\nheight = 40\nposition = \"bottom\"\n");

    try std.testing.expectEqual(Written.created, try mergeDefaults(a, dirfile, user, "[extra]\nk = 1\n"));
    const first = try fileText(a, user);
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "# comment") != null and std.mem.indexOf(u8, first, "k = 1") != null);
    try std.testing.expectEqual(Written.unchanged, try mergeDefaults(a, dirfile, user, "[extra]\nk = 1\n"));

    writeText(user, "# mine\n[panel]\nheight = 64 # tall\n");
    try std.testing.expectEqual(Written.merged, try mergeDefaults(a, dirfile, user, ""));
    const second = try fileText(a, user);
    defer a.free(second);
    try std.testing.expect(std.mem.indexOf(u8, second, "height = 64 # tall") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "# mine") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "position = \"bottom\"") != null);
    _ = std.c.unlink(user);
}

test "saving a setting keeps the file's comments" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    writeText(path, "# mine\n[a]\n# the x\nx = \"old\" # why\n\n# the y\ny = 2\n");
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    try cfg.setString("a", "x", "new");
    try cfg.setBool("a", "z", true);
    try cfg.setInt("b", "n", 3);
    const text = try fileText(a, path);
    defer a.free(text);
    try std.testing.expectEqualStrings("# mine\n[a]\n# the x\nx = \"new\" # why\n\n# the y\ny = 2\nz = true\n\n[b]\nn = 3\n", text);
    _ = std.c.unlink(path);
}

test "a layout the text editor does not handle still keeps comments (rewritten from the document)" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    // An array of tables makes tomltext give up, so the document is written back.
    writeText(path, "# mine\n[a]\n# the x\nx = 1 # why\n\n# first\n[[items]]\nn = 1\n");
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    try cfg.setInt("a", "x", 2);
    const text = try fileText(a, path);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "# mine\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "# the x\nx = 2 # why") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "# first\n[[items]]") != null);
    _ = std.c.unlink(path);
}

test "nothing is saved that could not be read back" {
    const a = std.testing.allocator;
    const path = try tmpPath(a, "user.toml");
    defer dropTmp(a, path);
    writeText(path, "[g]\nkeep = \"me\"\n");
    var cfg = try testConfig(a, path);
    defer cfg.deinit();
    // Past a mebibyte, which was once the most that could be read back.
    const big = try a.allocSentinel(u8, 2 << 20, 0);
    defer a.free(big);
    @memset(big, 'x');
    try cfg.setString("g", "some", big);
    {
        const got = try cfg.getString(a, "g", "some", "");
        defer a.free(got);
        try std.testing.expectEqual(big.len, got.len);
    }
    // Past the limit: refused, and the file stays as it was.
    const huge = try a.allocSentinel(u8, 5 << 20, 0);
    defer a.free(huge);
    @memset(huge, 'y');
    const before = try fileText(a, path);
    defer a.free(before);
    try std.testing.expectError(error.SaveFailed, cfg.setString("g", "other", huge));
    const after = try fileText(a, path);
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    const kept = try cfg.getString(a, "g", "keep", "");
    defer a.free(kept);
    try std.testing.expectEqualStrings("me", kept);
    _ = std.c.unlink(path);
}

test "the shipped defaults parse" {
    // Every data/*.toml must be valid TOML with only [group] tables at the top.
    const a = std.testing.allocator;
    inline for (.{ "dkde", "panel", "term", "files", "edit", "calendar" }) |name| {
        const text = @embedFile("data-" ++ name ++ ".toml");
        var doc = toml.Document.parse(a, text, .{}, null) catch |e| {
            std.debug.print("data/{s}.toml: {s}\n", .{ name, @errorName(e) });
            return e;
        };
        defer doc.deinit();
        for (doc.root.entries.values()) |v| try std.testing.expect(v == .table);
    }
}

test "a save compares with the file as it is now, not as this program last saw it" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const path = try std.fmt.allocPrintSentinel(a, "{s}/x.toml", .{dir}, 0);
    defer a.free(path);
    var first: Config = .{ .allocator = a, .name = try a.dupe(u8, "x.toml"), .doc = try toml.Document.init(a), .user_path_override = path };
    defer first.deinit();
    var second: Config = .{ .allocator = a, .name = try a.dupe(u8, "x.toml"), .doc = try toml.Document.init(a), .user_path_override = path };
    defer second.deinit();
    try first.setInt("g", "n", 1);
    try second.reload();
    try first.setInt("g", "n", 2);
    // `second` still believes n is 1, and is asked to make it 1.
    try second.setInt("g", "n", 1);
    try first.reload();
    try std.testing.expectEqual(@as(i32, 1), first.getInt("g", "n", 0));

    // A broken file is left alone; once repaired it is saved again, with no reload between.
    try fsio.writeFileAtomic(path, "[g\n");
    try std.testing.expectError(error.MalformedConfig, first.setInt("g", "n", 3));
    try fsio.writeFileAtomic(path, "[g]\nn = 5\nkeep = true\n");
    try first.setInt("g", "n", 6);
    try first.removeKey("g", "n");
    const text = (try fsio.readFile(a, path, 4096)).?;
    defer a.free(text);
    try std.testing.expectEqualStrings("[g]\nkeep = true\n", text);
    try std.testing.expectError(error.InvalidValue, first.setString("g", "s", "bad \xff"));
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "a theme sits between the system defaults and the user's own file" {
    const a = std.testing.allocator;
    const made = glib.Dir.makeTmp("dkde-themecfg-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(made);
    defer testtmp.wipe(made);
    const root = std.mem.span(made);
    const theme_file = try std.fmt.allocPrintSentinel(a, "{s}/night/theme.toml", .{root}, 0);
    defer a.free(theme_file);
    const theme_dir = try std.fmt.allocPrintSentinel(a, "{s}/night", .{root}, 0);
    defer a.free(theme_dir);
    _ = glib.mkdirWithParents(theme_dir, 0o755);
    writeText(theme_file,
        \\[appearance]
        \\accent = "#c678dd"
        \\dark = true
        \\font = "Serif 12"
        \\export-toolkits = false
        \\[wallpaper]
        \\image = "w/a.png"
        \\color = "#101010"
        \\[terminal]
        \\color-scheme = "linux"
    );
    try std.testing.expectEqual(@as(c_int, 0), setenv("DKDE_THEME_PATH", made, 1));
    defer _ = unsetenv("DKDE_THEME_PATH");
    try std.testing.expectEqual(@as(c_int, 0), setenv("DKDE_THEME", "night", 1));
    defer _ = unsetenv("DKDE_THEME");

    // The user set the accent themselves: it wins. The theme's dark and font show through.
    const user = try std.fmt.allocPrintSentinel(a, "{s}/dkde-user.toml", .{root}, 0);
    defer a.free(user);
    writeText(user, "[appearance]\naccent = \"#112233\"\n");
    var cfg = try Config.load(a, "dkde.toml");
    defer cfg.deinit();
    cfg.user_path_override = user;
    try cfg.reload();
    const accent = try cfg.getString(a, "appearance", "accent", "");
    defer a.free(accent);
    try std.testing.expectEqualStrings("#112233", accent);
    try std.testing.expect(cfg.getBool("appearance", "dark", false));
    const font = try cfg.getString(a, "appearance", "font", "");
    defer a.free(font);
    try std.testing.expectEqualStrings("Serif 12", font);
    // A key a theme may not set (it is about the machine) is not taken.
    try std.testing.expect(cfg.getBool("appearance", "export-toolkits", true));

    // panel.toml: the picture is found in the theme's folder.
    var panel = try Config.load(a, "panel.toml");
    defer panel.deinit();
    panel.user_path_override = user;
    try panel.reload();
    const image = try panel.getString(a, "wallpaper", "image", "");
    defer a.free(image);
    const want = try std.fmt.allocPrint(a, "{s}/w/a.png", .{theme_dir});
    defer a.free(want);
    try std.testing.expectEqualStrings(want, image);
    const terminal = try cfg.getString(a, theme_group_terminal, "color-scheme", "");
    defer a.free(terminal);
    try std.testing.expectEqualStrings("", terminal); // only term.toml takes the group

    var term = try Config.load(a, "term.toml");
    defer term.deinit();
    term.user_path_override = user;
    try term.reload();
    const scheme = try term.getString(a, theme_group_terminal, "color-scheme", "");
    defer a.free(scheme);
    try std.testing.expectEqualStrings("linux", scheme);
}
