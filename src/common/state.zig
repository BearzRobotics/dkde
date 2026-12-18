// SPDX-License-Identifier: GPL-2.0-or-later
//! Small persistent state (recent apps, window sizes) kept in
//! `$XDG_STATE_HOME/dkde/`, apart from configuration (SPEC.md 6.1).

const std = @import("std");
const glib = @import("glib2");

const paths = @import("paths.zig");
const fsio = @import("fsio.zig");

const log = std.log.scoped(.state);

/// Reads the list at `[group] key` of state file `file`. Missing or unreadable
/// state is an empty list. Free with `Config.freeStringList`-style cleanup.
pub fn loadList(allocator: std.mem.Allocator, file: []const u8, group: [:0]const u8, key: [:0]const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer freeList(allocator, &out);

    const path = try paths.userStateFile(allocator, file);
    defer allocator.free(path);

    const keyfile = glib.KeyFile.new();
    defer keyfile.free();
    if (keyfile.loadFromFile(path, .{}, null) == 0) return out;

    var len: usize = 0;
    const list = keyfile.getStringList(group, key, &len, null) orelse return out;
    defer glib.strfreev(list);
    for (list[0..len]) |item| try out.append(allocator, try allocator.dupe(u8, std.mem.span(item.?)));
    return out;
}

pub fn saveList(allocator: std.mem.Allocator, file: []const u8, group: [:0]const u8, key: [:0]const u8, items: []const []u8) !void {
    const path = try paths.userStateFile(allocator, file);
    defer allocator.free(path);

    const dir = glib.pathGetDirname(path);
    defer glib.free(dir);
    _ = glib.mkdirWithParents(dir, 0o755);

    const z = try allocator.alloc(?[*:0]const u8, items.len + 1);
    defer allocator.free(z);
    var owned: usize = 0;
    defer for (z[0..owned]) |p| allocator.free(std.mem.span(p.?));
    for (items, 0..) |item, i| {
        z[i] = (try allocator.dupeSentinel(u8, item, 0)).ptr;
        owned += 1;
    }
    z[items.len] = null;

    const keyfile = glib.KeyFile.new();
    defer keyfile.free();
    // The file holds other lists too: they are read first and written back.
    // A file that is there but cannot be read as a key file is not replaced:
    // that would lose every other list in it. (A missing one starts fresh.)
    if (keyfile.loadFromFile(path, .{ .keep_comments = true }, null) == 0 and fsio.exists(path)) {
        log.warn("{s}: not saving; the file cannot be read. Fix or remove it.", .{path});
        return;
    }
    keyfile.setStringList(group, key, @ptrCast(z.ptr), items.len);
    // Not saveToFile: GLib flushes the file to the disk (fsync) before it renames it, and on a slow
    // or busy disk that stalls the program for seconds, once for each of the several saves a window makes
    // as it opens. This is only what the window remembers; a power cut costing the last change is fine.
    var length: usize = 0;
    const data = keyfile.toData(&length, null) orelse return;
    defer glib.free(data);
    const old = fsio.readFile(allocator, path, 1 << 20) catch null;
    defer if (old) |o| allocator.free(o);
    if (old) |o| if (std.mem.eql(u8, o, data[0..length])) return;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    fsio.writeFileAtomic(fsio.linkTarget(path, &link_buf), data[0..length]) catch |e| log.warn("cannot save {s}: {s}", .{ path, @errorName(e) });
}

pub fn freeList(allocator: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

test "saving one list keeps the others" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    // An absolute name stands for itself.
    const file = try std.fmt.allocPrint(a, "{s}/t.state", .{dir});
    defer a.free(file);
    var one = [_][]u8{@constCast("name")};
    var two = [_][]u8{ @constCast("cpu"), @constCast("memory") };
    try saveList(a, file, "processes", "columns", &two);
    try saveList(a, file, "processes", "sort", &one);
    try saveList(a, file, "startup", "off", &one);
    var got = try loadList(a, file, "processes", "columns");
    defer freeList(a, &got);
    try std.testing.expectEqual(@as(usize, 2), got.items.len);
}

test "a state file that cannot be read is not replaced by one list" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const file = try std.fmt.allocPrint(a, "{s}/t.state", .{dir});
    defer a.free(file);
    const damaged = "[processes]\ncolumns=cpu;memory;\noops\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "t.state", .data = damaged });
    var one = [_][]u8{@constCast("name")};
    try saveList(a, file, "processes", "sort", &one);
    const after = (try fsio.readFile(a, file, 4096)).?;
    defer a.free(after);
    try std.testing.expectEqualStrings(damaged, after);
}
